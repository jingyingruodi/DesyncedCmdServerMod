-- Desynced Command Console - Core Logic (v1.10.8)
-- 职责：外置存储 + 随机密钥 + 自动登出 + 权限系统 + 密码脱敏 + 暂停兼容
--
-- v1.9.0 变更（每条都有代码级或游戏源码级证据，详见 notes/接手现状与发现.md）：
--   1. setup key 改用幂等 ensure_init()，并在指令入口兜底调用
--      原来只在 OnTick 首帧生成 —— 模拟不推进（暂停/无人连接）时全服无人能注册超管
--   2. 机密结果（/account export、/setupkey show）不再走 srv_print。
--      Simulation 层 print 会同步到所有客户端调试日志（用户 2026-07 的客户端日志已证实），
--      原实现等于把账户数据与 setup key 广播给全服 → 拿到 key 即可提权
--   3. setup key 支持服务器命令行 -SetupKey=xxx 注入（推荐）；此路径下**绝不打印**
--   4. /settings set 改为「白名单 + 回读比对」判成败，并拒绝世界生成类键
--      （原来用 pcall 判成功，未知键也报成功；会话设置分支还是死代码）
--   5. 指令通道 FactionAction → PlayerAction：player_id 由引擎提供，客户端无法冒充
--   6. 存档读写改用 Map.GetSave() 的 mod 专属子表（原来多套一层）
--   7. KickPlayer 不再 pcall 吞错后谎报成功

local package = ...
_G.CmdServerMod = _G.CmdServerMod or {}
local version = "1.10.8"
local tick_counter = 0

---------------------------------------------------------------------------
-- 0. 基础工具
---------------------------------------------------------------------------
local function srv_print(tag, msg)
    print(string.format("[%s] %s", tostring(tag), tostring(msg)))
end

local function hash_password(password)
    local hash = 5381
    for i = 1, #password do
        hash = ((hash * 33) + string.byte(password, i)) % 4294967296
    end
    return hash
end

local function safe_pairs(tbl)
    if type(tbl) ~= "table" then return function() end end
    return pairs(tbl)
end

-- 随机字符串生成 (用于 setup key)
local function random_str(len)
    len = len or 12
    local chars = "ABCDEFGHJKMNPQRSTUVWXYZabcdefghjkmnpqrstuvwxyz23456789"
    local t = {}
    for i = 1, len do
        local idx = math.random(1, #chars)
        t[i] = chars:sub(idx, idx)
    end
    return table.concat(t)
end

-- 私有结果标记：命令返回 (true, text, SECRET) 表示该文本**不得**进入会广播的 print，
-- 只能通过 Action.RunUI 私聊给发起者。（Simulation 层 print 会同步到所有客户端日志）
local SECRET = {}

-- 从 GameSettings（服务器命令行 -GameSettings="{...}"）读一个字符串配置项。
--
-- ⚠️ 为什么不用 Game.GetCommandLineArguments()：
--    它是 **UI 层专属** API。在 Simulation 层调用会抛
--      "This functionality can only be used in UI code, it is not available inside the simulation"
--    （2026-10-07 在真实专用服务器上实测确认，控制台有 traceback）。
--    而 Map.GetSettings() 在 Simulation 层可读，所以运维配置一律走 -GameSettings。
--
-- 运维用法（无泄露，密钥不会被打印）：
--   -GameSettings="{ ... , 'CmdServerMod_setupkey': '你的密钥' }"
local function setting_str(key, min_len)
    local ok, ms = pcall(function() return Map.GetSettings() end)
    if not ok or type(ms) ~= "table" then return nil end
    local ok2, v = pcall(function() return ms[key] end)
    if not ok2 or type(v) ~= "string" or v == "" then return nil end
    if min_len and #v < min_len then return nil end
    return v
end

srv_print("CmdServerMod", "Data Layer Booting v" .. version)

---------------------------------------------------------------------------
-- 1. 数据访问层 (Map.GetSave 存档内持久化，跨存档用 /account export/import)
---------------------------------------------------------------------------
-- Map.GetSave() 无参时，对「不含当前 scenario 的 mod」返回本 mod 的专属子表
-- parent.mods[mod_id]，因此直接用它的字段即可，不必再套一层。
-- ★ 存档表引用缓存。
--
-- 为什么需要：`Map.GetSave()` 返回的是「**当前执行上下文所属模组**的子表」。
-- 从 lrdb 调试器（后台控制台）里调用模组函数时，并没有「当前模组包」这个上下文，
-- 于是拿到的是**另一张表** —— 在那里读写都不会影响真正的存档状态。
-- 实测表现：`/whoami` 会把控制台身份认成 guest，`console_set_setupkey` 写的键
-- 模组自己也读不到（2026-10-07）。
--
-- 所以：只要在**真实上下文**（OnTick / 玩家动作）里成功拿到过一次，就把它缓存下来，
-- 之后一律复用这个引用。控制台路径因此能操作到正确的表。
local _save_ref = nil

local function get_ms()
    local save = _save_ref
    if type(save) ~= "table" then
        -- ★★ 必须**直接调用** Map.GetSave()，不要包 pcall！
        --   2026-12-18 实测：v1.10.4 按审查建议把它包成 pcall(Map.GetSave) 后，
        --   服务端在客户端连入时立刻复现 EXIT_CODE=3 崩溃（日志停在
        --   `Finished sending map state`）—— 与 v1.10.1 崩服时 mark_save_ref() 里的
        --   pcall(Map.GetSave) 是同一个模式；v1.10.2 改成直接调用才活下来。
        save = Map.GetSave()
        if type(save) == "table" then _save_ref = save end
    end
    -- 一次性迁移：v1.8.0 曾写到 save.CmdServerMod.*
    if type(save.CmdServerMod) == "table" then
        local old = save.CmdServerMod
        if old.accounts and not save.accounts then save.accounts = old.accounts end
        if old.setup_key and old.setup_key ~= "" and not save.setup_key then
            save.setup_key = old.setup_key
        end
        save.CmdServerMod = nil
    end
    if not save.accounts then save.accounts = {} end
    if not save.setup_key then save.setup_key = "" end
    return save
end

local function get_account(name)
    return get_ms().accounts[name]
end

local function set_account(name, data)
    get_ms().accounts[name] = data
end

local RANK_LEVEL = { guest = 0, player = 1, admin = 2, superadmin = 3 }

-- 后台控制台的保留身份（负数，绝不与真实玩家 id >= 0 冲突）。
-- 定义必须早于 execute_command，因为后者要据此跳过 ensure_session。
local CONSOLE_ID = -1000
local CONSOLE_NAME = "__console__"

-- 供控制台判断「存档引用是否来自真实上下文」
local function save_ref_ready() return type(_save_ref) == "table" end
-- ★ 存档引用缓存。
--   注意：从 lrdb 调试器上下文调用 Map.GetSave() 可能拿到**另一张表**，
--   若把它缓存下来，之后所有读写都会落到错误的表上（2026-12-12 发布前审查发现）。
--   因此：
--     * **不要**在 tick 里调用它（v1.10.2 崩服根因）；
--     * 真实的「确认」由 CmdServerExec（玩家 action 路径）置位 _save_ref_confirmed，
--       console 侧在未确认时一律拒绝执行。
-- ★★ 同样：**不要**包 pcall。2026-12-18 实测：console_exec → mark_save_ref() →
--   pcall(Map.GetSave) 直接把服务端崩了（和 get_ms 那条是同一个陷阱）。
--   直接调用即可；拿不到表时 type() 检查会兜住。
local function mark_save_ref(force)
    if force or type(_save_ref) ~= "table" then
        local v = Map.GetSave()
        if type(v) == "table" then _save_ref = v end
    end
    return save_ref_ready()
end

local function get_session(p_id)
    if not _G.CmdServerMod._sessions then return nil end
    return _G.CmdServerMod._sessions[p_id]
end

local function get_session_rank(p_id)
    local sess = get_session(p_id)
    if not sess or not sess.logged_in then return "guest" end
    -- 用「登录成功时认证过的账号名」，而不是当前显示名 ——
    -- 否则玩家改名后权限会跟着漂移
    local acct = get_account(sess.acct_name or sess.name)
    if not acct then return "guest" end
    return acct.rank or "guest"
end

local function rank_at_least(p_id, required)
    return (RANK_LEVEL[get_session_rank(p_id)] or 0) >= (RANK_LEVEL[required] or 0)
end

---------------------------------------------------------------------------
-- 2. 会话管理 + 自动登出
---------------------------------------------------------------------------
_G.CmdServerMod._sessions = _G.CmdServerMod._sessions or {}

local function init_session(p_id, p_name)
    local sess = _G.CmdServerMod._sessions[p_id]
    if sess and sess.name == p_name then
        sess.last_seen = Map.GetTick()
    else
        sess = { name = p_name, acct_name = nil, logged_in = false, last_seen = Map.GetTick() }
        _G.CmdServerMod._sessions[p_id] = sess
    end
    if sess.logged_in then return end

    local acct = get_account(p_name)
    if not acct then return end

    if acct.auto_logged_out then
        -- 曾被自动登出，需手动 /login
        sess._notify_relogin = true
        srv_print("LOGIN", string.format("%s (P%d) was auto-logged out, manual /login required", p_name, p_id))
        return
    end

    -- ★ 自动登录必须同时满足「账号存在」**和**「账号绑定的 player id 与当前一致」。
    -- 只看名字是严重的认证漏洞：任何玩家只要把自己改名成别人的名字，
    -- 就会在 init_session 里被自动登录成对方（无需密码）。
    if acct.bound_player_id ~= p_id then
        srv_print("LOGIN", string.format(
            "%s (P%d) 未自动登录：账号已绑定到另一个 player id，需手动 /login", p_name, p_id))
        sess._notify_relogin = true
        return
    end

    if not AUTO_LOGIN then
        -- 默认路径：即使名字和 player id 都对上了，也要求手动 /login
        sess._notify_relogin = true
        srv_print("LOGIN", string.format("%s (P%d) 已注册账号，等待手动 /login", p_name, p_id))
        return
    end

    sess.logged_in = true
    sess.acct_name = p_name
    srv_print("LOGIN", string.format("%s (P%d) auto-logged as [%s]", p_name, p_id, acct.rank or "player"))
end

-- 已认证的账号名（改名不改变已登录身份）
local function my_account_name(p_id, p_name)
    local sess = get_session(p_id)
    if sess and sess.logged_in and sess.acct_name then return sess.acct_name end
    return p_name
end
_G.CmdServerMod._my_account_name = my_account_name

local function touch_session(p_id)
    if _G.CmdServerMod._sessions[p_id] then
        _G.CmdServerMod._sessions[p_id].last_seen = Map.GetTick()
    end
end

-- 惰性会话初始化：游戏暂停时 OnTick 不触发，须在指令处理时补建 session
local function ensure_session(p_id, p_name)
    if not _G.CmdServerMod._sessions[p_id] then
        init_session(p_id, p_name)
    end
end

---------------------------------------------------------------------------
-- 服务端审计日志开关
---------------------------------------------------------------------------
-- ⚠️ 2026-10-07 在真实联机中实测确认：Simulation 层的 print() 会同步到**所有客户端**
--    的调试日志 —— 玩家在游戏内打开调试台就能看到彼此的指令输入与输出
--    （但**看不到**聊天栏里的私密回复，那部分是走 Action.RunUI 点对点投递的）。
-- 真正机密的内容（/account export、/setupkey show、/setupkey regen）一律走 SECRET 路径，
-- 从不经过这里。下面三个开关只影响「普通」审计播报，介意被玩家看到就关掉。
local LOG_CHAT     = true   -- 播报玩家聊天
local LOG_COMMANDS = true   -- 播报指令输入（密码类已脱敏）
local LOG_RESULTS  = true   -- 播报指令结果（SECRET 类永远不走这里）

---------------------------------------------------------------------------
-- ★ 后台输入通道：引擎自带的 Lua 调试器（lrdb）
---------------------------------------------------------------------------
-- 问题：专用服务器**后台无法输入**（用户实测 + 我们也确认 stdin 无效），
--       而模组沙箱既没有文件 I/O 也没有网络，所以没有任何「从外部送指令进去」的路。
--
-- 引擎其实自带了解法：lrdb 调试服务器（127.0.0.1:21110，换行分隔 JSON-RPC）。
-- 客户端加 -moddev 就会开；但**多人游戏里引擎默认把它关掉**，需要用
--   Debug.AllowDebuggerInMultiplayer()  -- 官方文档："Enable the LUA debugger server
--                                          even while playing multiplayer"
-- 显式打开。打开后即可用 tools/lrdb.py 在**运行中的服务器里直接 eval Lua**，
-- 这就等价于一个可编程的后台控制台。
--
-- ⚠️ 安全：调试器可以执行任意 Lua，等于把服务器完全交出去。
--    只在确实需要时打开，并且**绝不要**把 21110 暴露到本机之外。
-- ★ 2026-12-19：默认打开（配合 console bridge 方案 B）。
--   引擎的 lrdb 调试口**还要求启动参数带 -moddev**；普通客户端/玩家不传 -moddev，
--   所以只有运维显式加 -moddev 的服务器才会真正监听 127.0.0.1:21110（只绑本机）。
--   不需要后台控制台的服务器，可以不传 -moddev（端口就不会开）。
local ENABLE_LUA_DEBUGGER = true

-- 必须在**文件加载时**就调用：ensure_init 依赖 OnTick，而无人连接时 OnTick 不触发，
-- 那样调试器永远不会被打开（实测：放在 ensure_init 里完全不生效）。
if ENABLE_LUA_DEBUGGER then
    pcall(function()
        Debug.AllowDebuggerInMultiplayer()
        print("[CmdServerMod] 已请求开启 Lua 调试器 (Debug.AllowDebuggerInMultiplayer)")
    end)
end

-- 模拟速率：游戏本体 data/instructions.lua 里写明 "5 simulation ticks per second"
local TICKS_PER_SECOND = 5

-- ★ 自动登录开关（默认关闭，且**不建议**在没有稳定身份前打开）
-- 原因：Desynced 没有向模组暴露 SteamID 之类的稳定身份。可用的只有
--   (a) 玩家显示名 —— 谁都能改名冒充；
--   (b) player.id  —— 会被回收再利用。
-- 现有 API 里 player 对象只有 id / name / faction_id / ready / is_local / is_host，
-- 所以「自动登录」在当前版本下**无法做到安全**。默认强制每次连接 /login。
-- 将来若引擎暴露了稳定账号标识，把这个开关打开并改用该标识即可。
local AUTO_LOGIN = false

-- 各种周期（原来的 5 / 150 / 300 / 600 都是从这个 5 推出来的魔数）
local PRESENCE_CHECK_TICKS = TICKS_PER_SECOND          -- 每秒检查一次在线状态
local AUTO_LOGOUT_TICKS    = 30 * TICKS_PER_SECOND     -- 离线 30 秒自动登出
local SESSION_GC_TICKS     = 120 * TICKS_PER_SECOND    -- 登出且离线 2 分钟后回收 session
local HEARTBEAT_TICKS      = 60 * TICKS_PER_SECOND     -- 每 60 秒心跳
-- 注意：若将来引擎改了这个速率，这里要同步改（已列为待实测项）

---------------------------------------------------------------------------
-- 3. 安全导出：仅输出到服务端后台控制台
---------------------------------------------------------------------------
local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"

local function encode_accounts(accounts)
    local parts = {}
    for name, acct in safe_pairs(accounts) do
        -- 跳过控制台保留账号：它不是真人账号，不该被导出/迁移
        if not acct.__console then
            parts[#parts + 1] = name .. ":" .. acct.hash .. ":" .. (acct.rank or "player")
        end
    end
    local raw = table.concat(parts, "|")
    local enc = {}
    for i = 1, #raw do
        local b = string.byte(raw, i)
        enc[#enc + 1] = B64:sub((b % 64) + 1, (b % 64) + 1)
        enc[#enc + 1] = B64:sub(((b // 64) % 64) + 1, ((b // 64) % 64) + 1)
    end
    return table.concat(enc)
end

local function decode_accounts(encoded)
    if not encoded or #encoded % 2 ~= 0 then return nil end
    local raw = {}
    for i = 1, #encoded, 2 do
        local v1 = (B64:find(encoded:sub(i, i), 1, true) or 1) - 1
        local v2 = (B64:find(encoded:sub(i+1, i+1), 1, true) or 1) - 1
        raw[#raw + 1] = string.char(v1 + v2 * 64)
    end
    local accounts = {}
    for seg in table.concat(raw):gmatch("[^|]+") do
        local name, hs, rank = seg:match("^([^:]+):([^:]+):([^:]+)$")
        if name and hs and rank then
            accounts[name] = { hash = tonumber(hs) or 0, rank = rank }
        end
    end
    return accounts
end

-- 【安全注意】Simulation 层 print() 会同步到所有客户端调试日志。
-- 账户数据绝不通过 print 输出。仅通过 /account export 私聊反馈给超管。

-- 导入账户（通用逻辑）
local function do_import(encoded, source)
    local accounts = decode_accounts(encoded)
    if not accounts then return false, "Invalid data" end
    local ms = get_ms()
    local count = 0
    for name, acct in pairs(accounts) do
        ms.accounts[name] = acct
        count = count + 1
    end
    srv_print("IMPORT", "Imported " .. count .. " accounts from " .. (source or "unknown"))
    return true, count
end

---------------------------------------------------------------------------
-- 3.5 运行期诊断（用于在真实服务器上确认引擎行为）
---------------------------------------------------------------------------
-- 输出**只含结构与计数，绝不含任何值**（账号哈希、setup key 都不会出现），
-- 因此可以安全地进服务端控制台（那份日志会同步到所有客户端调试日志）。
-- 触发方式：
--   * 服务器命令行带 -CmdServerMod_Diag  → 首个 OnTick 自动打印一次
--   * 游戏内 /diag（仅超管）
-- 服务器命令行（**脱敏**：命令行里可能带 -SetupKey=<密钥>）
-- 服务器命令行在 Simulation 层读不到（Game.GetCommandLineArguments 是 UI 专属）。
-- 这里返回一句说明 + 模组实际能读到的配置，避免给出错误信息。
local function cmdline_report()
    local lines = {
        "Simulation 层无法读取服务器命令行：",
        "  Game.GetCommandLineArguments() 是 UI 层专属 API，在 Data 层会抛错。",
        "运维配置请改走 -GameSettings，例如：",
        "  -GameSettings=\"{ ... , 'CmdServerMod_setupkey': '你的密钥' }\"",
        "",
        "模组当前从 GameSettings 读到的键：",
    }
    local k = setting_str("CmdServerMod_setupkey", 4)
    lines[#lines + 1] = "  CmdServerMod_setupkey : " ..
        (k and ("已设置（" .. #k .. " 字符，值不外显）") or "未设置")
    local imp = setting_str("CmdServerMod_import", 11)
    lines[#lines + 1] = "  CmdServerMod_import  : " ..
        (imp and ("已设置（" .. #imp .. " 字符）") or "未设置")
    return table.concat(lines, "\n")
end

local function collect_diag()
    local lines = {}
    local function add(k, fn)
        local ok, v = pcall(fn)
        lines[#lines + 1] = k .. "=" .. (ok and tostring(v) or ("ERR:" .. tostring(v)))
    end
    add("version", function() return version end)
    add("tick", function() return Map.GetTick() end)
    add("is_simulation", function() return Map.IsSimulation() end)
    -- ★ Game.GetNetMode / Game.GetMultiplayerSession 也是 **UI 专属** API：
    --   在 Simulation 层调用会抛 "This functionality can only be used in UI code"
    --   并在控制台留 traceback（2026-10-07 本地专用服务器实测）。
    --   所以不再调用 —— 在服务端它们本来也没有信息量（网络层由引擎管）。
    add("net_apis", function() return "UI-only (skipped)" end)
    add("speed", function() return Map.GetGameSpeed() end)
    add("players", function() return #Game.GetAllPlayers() end)
    -- 命令行在 Simulation 层读不到（UI 专属 API），不再尝试 —— 否则每次都刷 traceback
    add("setupkey_set", function() return setting_str("CmdServerMod_setupkey", 4) ~= nil end)
    add("settings_cmdserver_keys", function()
        local ok, ms = pcall(function() return Map.GetSettings() end)
        if not ok or type(ms) ~= "table" then return "(settings unavailable)" end
        local found = {}
        for k in safe_pairs(ms) do
            if tostring(k):find("CmdServerMod", 1, true) then found[#found + 1] = tostring(k) end
        end
        table.sort(found)
        return "[" .. table.concat(found, ", ") .. "]"
    end)
    add("settings_total", function()
        local ok, ms = pcall(function() return Map.GetSettings() end)
        if not ok or type(ms) ~= "table" then return "?" end
        local n = 0
        for _ in safe_pairs(ms) do n = n + 1 end
        return n
    end)

    -- 存档结构：只列键名与类型
    -- ★ 不要包 pcall(Map.GetSave)（2026-12-18 实测会崩服）；直接调，用 type 判空。
    -- ★ 优先用 _save_ref：在 console（调试器）上下文里 Map.GetSave() 可能是另一张表，
    --   而 _save_ref 一旦被确认为真实表就是模组真正用的那张（2026-12-18 第四轮复审 N3）。
    local save = _save_ref
    if type(save) ~= "table" then save = Map.GetSave() end
    if type(save) ~= "table" then
        lines[#lines + 1] = "GetSave=type(" .. type(save) .. ")"
        return lines
    end
    local ks, n_accounts, has_key = {}, 0, false
    -- 注意：不要用 pcall 去包 pairs —— pcall 只保留第一个返回值，
    -- 泛型 for 会拿到 (next, nil) 从而报 "table expected, got nil"。
    -- safe_pairs 对 table 原样返回 pairs 的三个值，对非 table 返回空迭代器。
    for k, v in safe_pairs(save) do ks[#ks + 1] = tostring(k) .. ":" .. type(v) end
    table.sort(ks)
    if type(save.accounts) == "table" then
        for _ in safe_pairs(save.accounts) do n_accounts = n_accounts + 1 end
    end
    if type(save.setup_key) == "string" and #save.setup_key > 0 then has_key = true end
    lines[#lines + 1] = "save_keys=[" .. table.concat(ks, ", ") .. "]"
    lines[#lines + 1] = "accounts=" .. n_accounts
    lines[#lines + 1] = "setup_key_present=" .. tostring(has_key)
    -- v1.8.0 曾把数据写在 save.CmdServerMod 下；如果它还在，说明**嵌套表确实被持久化了**
    if type(save.CmdServerMod) == "table" then
        local ks2 = {}
        for k, v in safe_pairs(save.CmdServerMod) do
            ks2[#ks2 + 1] = tostring(k) .. ":" .. type(v)
        end
        table.sort(ks2)
        lines[#lines + 1] = "LEGACY_nested_keys=[" .. table.concat(ks2, ", ") .. "]"
    end
    return lines
end
_G.CmdServerMod._collect_diag = collect_diag

-- 是否要求开机自动打印一次诊断：GameSettings 里给 CmdServerMod_diag = "1" 即可
local function diag_requested()
    return setting_str("CmdServerMod_diag", 1) ~= nil
end

-- 现场调试开关：true 时，每个服务器进程在首个 tick 自动打印一次 collect_diag()。
-- 只在「需要抓现场数据」的阶段临时打开，**正式发布应保持 false**
-- （输出本身无害：只有结构、计数和命令行，不含任何机密）。
local STARTUP_DIAG = false  -- 曾临时置 true 用于现场取证；/diag 与 -CmdServerMod_Diag 仍可用

-- 是否要自动打印：命令行开关 -CmdServerMod_Diag，或上面的现场调试开关
local function diag_auto_enabled()
    return STARTUP_DIAG or diag_requested()
end

---------------------------------------------------------------------------
-- 3.6 幂等初始化（必须在游戏已开始之后调用；Map.GetSave 在此之前不可用）
---------------------------------------------------------------------------
-- 既从 MapMsg.OnTick 调用，也从指令入口调用 —— 因为游戏暂停/无人连接时 OnTick 不触发，
-- 而 setup key 只在初始化时生成，否则 /register 会永远返回「Server initializing」，
-- 全服没有人能成为超管。
local function ensure_init()
    if _G.CmdServerMod._init_done then return true end
    local ok, err = pcall(function()
        local ms = get_ms()

        if ms.setup_key == "" then
            local from_cfg = setting_str("CmdServerMod_setupkey", 4)
            if from_cfg then
                ms.setup_key = from_cfg
                srv_print("SYSTEM", "Setup key loaded from GameSettings (CmdServerMod_setupkey). It is never printed.")
            else
                ms.setup_key = random_str(12)
                -- ★★ 安全修复（2026-10-19，v1.10.3）：**密钥绝不能广播给客户端**。
                --
                -- 背景：srv_print() → print()，而 Simulation 层的 print 会被引擎
                -- **镜像到所有客户端的调试控制台**。实测（隔离 display + -log 抓客户端
                -- 控制台）确认：客户端能看到 `[SYSTEM] INITIAL SETUP KEY: <明文>`。
                --
                -- 危害：在运维用密钥注册超管之前，**第一个连入的玩家就能在自己的控制台
                -- 看到它并抢先注册成超管**。而 run_without_players=false 意味着
                -- 「有人连入」恰恰就是「第一次 tick、第一次执行 ensure_init」的时刻 ——
                -- 也就是说旧代码几乎**总是在有人在线时**打印密钥。
                --
                -- 现在的策略（失败关闭）：**有任何玩家在线就绝不打印明文**，只给提示。
                -- 运维获取密钥的正道：
                --   a) 启动参数 -GameSettings "... 'CmdServerMod_setupkey': '<key>' ..."
                --      （推荐；此时根本不生成随机密钥，也不打印）
                --   b) 服务器后台 tools/console.sh --raw 'return
                --      CmdServerMod.console_get_setupkey()'（需 ENABLE_LUA_DEBUGGER）
                -- ★★ 确定性地**永不明文打印**。
                --
                -- 曾经尝试「数一下在线玩家，没人才打印」，但真机上不可靠：
                -- 实测日志顺序是 `Sending map state` → `INITIAL SETUP KEY` → `[JOIN]`，
                -- 即首次 tick 执行 ensure_init 时，**正在连入的那个玩家还没进入
                -- Game.GetAllPlayers()**。于是「没人在线」的判断在真实引擎里形同虚设，
                -- 明文密钥照样被广播出去（这个竞态是 mock 测试发现不了的）。
                --
                -- 结论：只要 print() 会镜像到客户端，就不存在「安全打印」的时机。
                -- 因此这里只打占位，密钥一律通过下列方式取回：
                --   a) 启动参数 -GameSettings "... 'CmdServerMod_setupkey': '<key>' ..."（推荐）
                --   b) 服务器后台 console.sh --raw 'return CmdServerMod.console_get_setupkey()'
                --   c) 直接读存档里的 setup_key 字段
                srv_print("SYSTEM", "========================================================")
                if not _G.CmdServerMod._setupkey_from_console then
                    srv_print("SYSTEM", "INITIAL SETUP KEY: [已隐藏 —— 绝不明文打印，因为 print 会广播给所有客户端]")
                    srv_print("SYSTEM", "  取回方式：a) 启动参数 -GameSettings \"'CmdServerMod_setupkey': '<key>'\"（推荐）")
                    srv_print("SYSTEM", "            b) 后台 console.sh --raw 'return CmdServerMod.console_get_setupkey()'")
                    srv_print("SYSTEM", "            c) 直接读存档的 setup_key 字段")
                end
                srv_print("SYSTEM", "========================================================")
            end
        else
            srv_print("SYSTEM", "Setup key loaded from save.")
        end

        -- GameSettings 命令行导入
        local ok_gs, gs = pcall(function() return Map.GetSettings() end)
        if ok_gs and gs and gs.CmdServerMod_import then
            local data = tostring(gs.CmdServerMod_import)
            if #data > 10 then
                local ok_imp, count = do_import(data, "GameSettings")
                if ok_imp then
                    srv_print("SYSTEM", "GameSettings import: " .. tostring(count) .. " accounts loaded")
                end
            end
        end
    end)
    if not ok then
        -- 典型：Unable to access save table before game has started —— 下次再试
        if os.getenv and os.getenv("CmdServerMod_DEBUG") then
            srv_print("DEBUG", "ensure_init deferred: " .. tostring(err))
        end
        return false
    end
    _G.CmdServerMod._init_done = true

    -- 命令行要求诊断时，在首个 tick 自动打印一次运行期事实（只含结构，无值）
    if diag_auto_enabled() and not _G.CmdServerMod._diag_done then
        _G.CmdServerMod._diag_done = true
        pcall(function() srv_print("DIAG", table.concat(collect_diag(), " | ")) end)
    end
    return true
end

-- 供调试/测试使用
_G.CmdServerMod._ensure_init = ensure_init

---------------------------------------------------------------------------
-- 4. 账户命令
---------------------------------------------------------------------------
local function cmd_register(p_id, p_name, parts)
    if #parts < 3 then return "Usage: /register <password> <confirm_password> [setup_key]" end
    local pw, cfm, key = parts[2], parts[3], parts[4] or ""
    if pw ~= cfm then return "Passwords do not match." end
    if #pw < 3 then return "Password must be >= 3 chars." end
    if get_account(p_name) then return "Account '" .. p_name .. "' exists. Use /login." end

    local setup_key = get_ms().setup_key
    local rank = "player"

    -- 仅拥有正确 setup_key 的注册者成为 SuperAdmin
    if setup_key == "" then
        return "Server initializing, please wait a moment and retry."
    end
    if key == setup_key then
        rank = "superadmin"
        srv_print("SYSTEM", "SuperAdmin registered via setup key: " .. p_name)
    end

    set_account(p_name, {
        hash = hash_password(pw), rank = rank, created = Map.GetTick(),
        bound_player_id = p_id,   -- 自动登录的身份锚点（见 init_session）
    })
    local sess = _G.CmdServerMod._sessions[p_id]
    if sess then
        sess.logged_in = true
        sess.acct_name = p_name
    end
    touch_session(p_id)
    return "Registered! Name: " .. p_name .. " | Rank: " .. rank
end

local function cmd_login(p_id, p_name, parts)
    if #parts < 2 then return "Usage: /login <password>" end
    local acct = get_account(p_name)
    if not acct then return "Account not found. Use /register." end
    if acct.hash ~= hash_password(parts[2]) then return "Incorrect password." end
    local sess = _G.CmdServerMod._sessions[p_id]
    if sess then
        sess.logged_in = true
        sess.acct_name = p_name
    end
    acct.auto_logged_out = false            -- 手动登录成功，清除自动登出标记
    acct.bound_player_id = p_id             -- 密码已验证过，把绑定刷新到本次连接
    set_account(p_name, acct)
    touch_session(p_id)
    return "Welcome, " .. p_name .. "! Rank: [" .. (acct.rank or "player") .. "]"
end

local function cmd_changepass(p_id, p_name, parts)
    if not rank_at_least(p_id, "player") then return "Login required." end
    if #parts < 3 then return "Usage: /changepass <old> <new>" end
    local acct = get_account(my_account_name(p_id, p_name))
    if not acct then return "Account error." end
    if acct.hash ~= hash_password(parts[2]) then return "Old password incorrect." end
    if #parts[3] < 3 then return "New password must be >= 3 chars." end
    acct.hash = hash_password(parts[3])
    set_account(p_name, acct)
    touch_session(p_id)
    return "Password changed."
end

local function cmd_whoami(p_id, p_name)
    local sess = get_session(p_id)
    local acct_name = my_account_name(p_id, p_name)
    local acct = get_account(acct_name)
    local rank = acct and (acct.rank or "player") or "guest"
    local status = (sess and sess.logged_in) and "Logged in" or "Not logged in"
    return string.format("%s | %s | Rank: %s | P_ID: %d | display: %s",
        acct_name, status, rank, p_id, p_name)
end

---------------------------------------------------------------------------
-- 5. 管理命令
---------------------------------------------------------------------------
local function cmd_admin_add(parts, p_id)
    if not rank_at_least(p_id, "superadmin") then return "Access denied." end
    if #parts < 2 then return "Usage: /admin add <name>" end
    local acct = get_account(parts[2])
    if not acct then return "Player not registered." end
    if acct.rank == "superadmin" then return "Cannot modify SuperAdmin." end
    acct.rank = "admin"
    set_account(parts[2], acct)
    srv_print("ADMIN", "Promoted " .. parts[2] .. " to admin")
    return "Promoted '" .. parts[2] .. "' to Admin."
end

local function cmd_admin_remove(parts, p_id)
    if not rank_at_least(p_id, "superadmin") then return "Access denied." end
    if #parts < 2 then return "Usage: /admin remove <name>" end
    local acct = get_account(parts[2])
    if not acct then return "Player not registered." end
    if acct.rank == "superadmin" then return "Cannot modify SuperAdmin." end
    acct.rank = "player"
    set_account(parts[2], acct)
    srv_print("ADMIN", "Demoted " .. parts[2] .. " to player")
    return "Demoted '" .. parts[2] .. "' to Player."
end

local function cmd_admin_list(p_id)
    if not rank_at_least(p_id, "superadmin") then return "Access denied." end
    local lines = { "=== Admins ===" }
    local count = 0
    for name, acct in safe_pairs(get_ms().accounts) do
        if acct.rank == "superadmin" or acct.rank == "admin" then
            count = count + 1
            lines[#lines + 1] = "  [" .. acct.rank .. "] " .. name
        end
    end
    if count == 0 then lines[#lines + 1] = "  (none)" end
    return table.concat(lines, "\n")
end

local function cmd_kick(parts, p_id)
    if not rank_at_least(p_id, "admin") then return "Access denied." end
    if #parts < 2 then return "Usage: /kick <name> [ban]" end
    local tname, do_ban = parts[2], (parts[3] or ""):lower() == "ban"
    local tid = nil
    pcall(function()
        for _, p in ipairs(Game.GetAllPlayers()) do
            if p.name == tname then tid = p.id; break end
        end
    end)
    if not tid then return "Player '" .. tname .. "' not online." end
    if rank_at_least(tid, "superadmin") then return "Cannot kick SuperAdmin." end
    if rank_at_least(tid, "admin") and not rank_at_least(p_id, "superadmin") then
        return "Cannot kick another Admin."
    end

    -- 不要 pcall 吞错后谎报成功。文档明确 KickPlayer「only available to the host of a
    -- locally running session」，专用服务器上很可能是空操作，所以要复查结果。
    local ok, err = pcall(function() Game.KickPlayer(tid, do_ban) end)
    if not ok then
        srv_print("ADMIN", "KickPlayer failed: " .. tostring(err))
        return "Kick failed: " .. tostring(err)
    end

    local still_online = false
    pcall(function()
        for _, p in ipairs(Game.GetAllPlayers()) do
            if p.id == tid then still_online = true; break end
        end
    end)

    if still_online then
        srv_print("ADMIN", "KickPlayer had no effect (host-only API?) for " .. tname)
        return "Kick was accepted but '" .. tname .. "' is still online "
            .. "(Game.KickPlayer only works for the host of a locally running session)."
    end
    srv_print("ADMIN", (do_ban and "Banned " or "Kicked ") .. tname .. " (by P" .. tostring(p_id) .. ")")
    return "Player '" .. tname .. "' " .. (do_ban and "banned." or "kicked.")
end

-- 存储暂停前速度，用于恢复
local speed_before_pause = 1

local function cmd_speed(parts, p_id)
    if not rank_at_least(p_id, "admin") then return "Access denied." end
    if #parts < 2 then
        local cur = 1
        pcall(function() cur = Map.GetGameSpeed() end)
        return "Current speed: " .. (cur == 0 and "PAUSE" or "x" .. cur) .. ". Usage: /speed <0|1|2|...>"
    end
    local spd = tonumber(parts[2])
    if not spd or spd < 0 then return "Speed must be >= 0 (integer, 0 = pause)." end
    spd = math.floor(spd)
    -- 上界：本体自己用 0/1/2/5/10；超出引擎会拒绝。这里先挡一道，并且不用裸调用。
    local MAX_SPEED = 32
    if spd > MAX_SPEED then
        return string.format("Speed must be between 0 and %d (0 = pause).", MAX_SPEED)
    end
    if spd == 0 then
        pcall(function() speed_before_pause = Map.GetGameSpeed() end)
        if speed_before_pause == 0 then speed_before_pause = 1 end
    end
    local ok_set, err_set = pcall(function() Map.SetGameSpeed(spd) end)
    if not ok_set then
        return "SetGameSpeed failed: " .. tostring(err_set)
    end
    local desc
    if spd == 0 then desc = "PAUSE (was x" .. speed_before_pause .. ")"
    elseif spd == 1 then desc = "NORMAL"
    else desc = "x" .. spd end
    srv_print("ADMIN", "Speed set to " .. desc .. " (by P" .. tostring(p_id) .. ")")
    return "Game speed: " .. desc
end

---------------------------------------------------------------------------
-- 6. 游戏规则查看/修改
---------------------------------------------------------------------------
-- 只允许改动「运行期安全」的键。其余一律拒绝：
--   文档 Map.ModifySettings 明确警告：影响世界生成或太阳模拟的设置在开局后修改会导致
--   游戏崩溃或不同步（seed / elevation_params_* / blight_threshold / plateau_level /
--   landscape / resource_* / enable_day_night / day_period / days_per_year ...）。
local MAP_SETTING_ALLOW = {
    peaceful = true, creep = true, difficulty = true, disable_minigames = true,
}
-- 会话设置（Game.GetHostSessionSettings），不是地图设置
local SESSION_SETTING_ALLOW = {
    allow_faction_switch = true, disable_client_save = true, behavior_limit = true,
}

-- 用「改前改后回读比对」判定成败。
-- 原来用 pcall 的返回值判定是不可靠的：Map.ModifySettings 对未知键既不报错也不生效。
local function apply_map_setting(key, val)
    local ok, before = pcall(function() return Map.GetSettings()[key] end)
    if not ok then return false, "Map.GetSettings() unavailable" end
    if before == nil then return false, "'" .. key .. "' is not a map setting" end
    local ok2, err = pcall(function() Map.ModifySettings(key, val) end)
    if not ok2 then return false, tostring(err) end
    local ok3, after = pcall(function() return Map.GetSettings()[key] end)
    if not ok3 then return false, "cannot read back the setting" end
    if after == val then return true end
    pcall(function() Map.ModifySettings(key, before) end) -- 回滚
    return false, string.format("engine kept %s (asked for %s)", tostring(after), tostring(val))
end

local function apply_session_setting(key, val)
    local ok, ss = pcall(function() return Game.GetHostSessionSettings() end)
    if not ok or type(ss) ~= "table" then return false, "session settings unavailable" end
    if ss[key] == nil then return false, "'" .. key .. "' is not a session setting" end
    local before = ss[key]
    local ok2, err = pcall(function() Game.ModifyHostSessionSettings({ [key] = val }) end)
    if not ok2 then return false, tostring(err) end
    local ok3, ss2 = pcall(function() return Game.GetHostSessionSettings() end)
    if ok3 and type(ss2) == "table" and ss2[key] == val then return true end
    pcall(function() Game.ModifyHostSessionSettings({ [key] = before }) end) -- 回滚
    return false, "engine rejected the change"
end

-- 格式化一个设置值（表格只显示类型，避免刷屏）
local function fmt_setting(v)
    local t = type(v)
    if t == "table" then return "{table}" end
    if t == "string" then return v end
    return tostring(v)
end

-- 列出某个设置表的全部键（排序、带可写标记、限长）
local function list_settings(title, tbl, allow, max_lines)
    local lines = { title }
    if type(tbl) ~= "table" then
        -- 引擎可能把它做成 userdata：那就退回白名单键（索引是安全的）
        for k in pairs(allow) do
            local ok, v = pcall(function() return tbl[k] end)
            if ok and v ~= nil then
                lines[#lines + 1] = "  " .. k .. " = " .. fmt_setting(v) .. (allow[k] and " *" or "")
            end
        end
        if #lines == 1 then lines[#lines + 1] = "  (不可枚举，且白名单键也读不到)" end
        return lines
    end
    local ks = {}
    for k in safe_pairs(tbl) do ks[#ks + 1] = tostring(k) end
    table.sort(ks)
    for i, k in ipairs(ks) do
        if max_lines and i > max_lines then
            lines[#lines + 1] = "  … 以及另外 " .. (#ks - max_lines) .. " 项"
            break
        end
        local v = tbl[k]
        lines[#lines + 1] = "  " .. k .. " = " .. fmt_setting(v) .. (allow[k] and " *" or "")
    end
    if #ks == 0 then lines[#lines + 1] = "  (空)" end
    return lines
end

local function cmd_settings(p_id, parts)
    -- ★ 查看模式也必须校验权限：原实现只在「修改模式」校验，
    --   导致 guest 也能列出全部地图设置（含 seed / elevation_params_* 等世界生成参数）。
    --   README 与 /help 都标注为 admin，这里统一成 admin。
    if not rank_at_least(p_id, "admin") then return "Access denied. Admin+ only." end
    if #parts < 2 then
        -- 查看模式：**列出全部键**（只读安全），带 * 的才是可改的。
        -- 原实现只列 4 个地图键 + 3 个会话键，管理员看不到全貌。
        local ok, ms = pcall(function() return Map.GetSettings() end)
        local lines = list_settings("=== Game Settings (map) ===",
            ok and ms or nil, MAP_SETTING_ALLOW, 60)
        local ok2, ss = pcall(function() return Game.GetHostSessionSettings() end)
        local slines = list_settings("=== Session Settings ===",
            ok2 and ss or nil, SESSION_SETTING_ALLOW, 30)
        for _, l in ipairs(slines) do lines[#lines + 1] = l end
        lines[#lines + 1] = "* = 可用 /settings set <key> <value> 修改；其余为只读"
        return table.concat(lines, "\n")
    end

    -- 修改模式: /settings set <key> <value>
    local sub = parts[2]:lower()
    if sub ~= "set" then return "Usage: /settings [set <key> <value>]" end
    if not rank_at_least(p_id, "admin") then return "Access denied. Admin+ only." end
    if #parts < 4 then return "Usage: /settings set <key> <value>" end

    local key = parts[3]
    local val_str = parts[4]
    local val
    if val_str == "true" then val = true
    elseif val_str == "false" then val = false
    else val = tonumber(val_str) or val_str end

    local is_map = MAP_SETTING_ALLOW[key] == true
    local is_session = SESSION_SETTING_ALLOW[key] == true
    if not is_map and not is_session then
        return "'" .. key .. "' is not runtime-changeable. Allowed: "
            .. "peaceful, creep, difficulty, disable_minigames (map); "
            .. "allow_faction_switch, disable_client_save, behavior_limit (session)"
    end

    -- 会话键优先走会话 API：allow_faction_switch 这类键**不在** Map.GetSettings() 里
    local order = is_session and { apply_session_setting, apply_map_setting }
                             or  { apply_map_setting, apply_session_setting }
    local last_err
    for _, fn in ipairs(order) do
        local ok, err = fn(key, val)
        if ok then
            srv_print("SETTINGS", key .. " = " .. tostring(val) .. " (by P" .. tostring(p_id) .. ")")
            return key .. " = " .. tostring(val)
        end
        last_err = err
    end
    return "Failed to modify '" .. key .. "': " .. tostring(last_err)
end

local function cmd_setup_key(p_id, parts)
    if not rank_at_least(p_id, "superadmin") then return "Access denied." end
    local ms = get_ms()
    if #parts < 2 then
        if ms.setup_key == "" then return "No setup key configured." end
        return "Setup key is set. Use /setupkey show to reveal it privately."
    end
    local sub = parts[2]:lower()
    if sub == "show" then
        if ms.setup_key == "" then return "No setup key configured." end
        -- ★ 机密：不能走 srv_print（会同步给所有客户端）
        srv_print("SECRET", "P" .. tostring(p_id) .. " revealed the setup key (value withheld from log)")
        return "Setup key: " .. ms.setup_key, SECRET
    elseif sub == "regen" then
        ms.setup_key = random_str(12)
        srv_print("SYSTEM", "Setup key regenerated by P" .. tostring(p_id))
        return "New setup key generated. Use /setupkey show to view it privately.", SECRET
    else
        return "Usage: /setupkey <show|regen>"
    end
end

local function cmd_account_export(p_id)
    if not rank_at_least(p_id, "superadmin") then return "Access denied." end
    local data = encode_accounts(get_ms().accounts)
    -- ★ 机密：账户数据绝不能进入会广播的 print
    srv_print("SECRET", "P" .. tostring(p_id) .. " exported accounts (" .. #data .. " chars, withheld)")
    return "[EXPORT]\n" .. data .. "\n[END]", SECRET
end

local function cmd_account_import(p_id, parts)
    if not rank_at_least(p_id, "superadmin") then return "Access denied." end
    if #parts < 2 then return "Usage: /account import <data>" end
    local ok, result = do_import(parts[2], "command")
    if not ok then return "Import failed: " .. (result or "invalid data") end
    return "Imported " .. result .. " accounts."
end

---------------------------------------------------------------------------
-- 7. 命令路由器
---------------------------------------------------------------------------
_G.CmdServerMod.execute_command = function(text, p_id)
    if not text or text:sub(1, 1) ~= "/" then return false end
    local cmd_line = text:sub(2)
    local parts = {}
    for part in cmd_line:gmatch("%S+") do table.insert(parts, part) end
    if #parts == 0 then return true, "No command. Try /help" end

    local cmd = parts[1]:lower()
    local p_name = "Unknown"
    pcall(function() local p = Game.GetPlayerById(p_id); if p then p_name = p.name or "?" end end)

    -- 惰性初始化会话（游戏暂停时 OnTick 不触发，在此补建）
    -- ⚠️ 控制台身份必须跳过：ensure_session 会拿 Game.GetPlayerById 的名字
    --    （控制台没有对应玩家 → "Unknown"）与现会话比较，不一致就**整条重建**成访客，
    --    于是 console_exec 永远拿不到超管权限（实测踩过）。
    if p_id ~= CONSOLE_ID then
        ensure_session(p_id, p_name)
    end

    -- ★ 兜底初始化：OnTick 可能永不触发（暂停 / run_without_players=false 且无人连接），
    -- 那时 setup key 就不存在，/register 会永远返回 "Server initializing"，全服没人能当超管。
    ensure_init()

    -- 更新活跃时间（除 help/ping 外均视为活跃）
    if cmd ~= "help" and cmd ~= "ping" then touch_session(p_id) end

    if cmd == "help" then
        local rank = get_session_rank(p_id)
        local lines = { "=== Commands [" .. rank .. "] ===" }
        lines[#lines + 1] = "/register <pw> <pw> [key] - Create account"
        lines[#lines + 1] = "/login <pw> - Log in"
        lines[#lines + 1] = "/whoami - Account info"
        lines[#lines + 1] = "/ping - Server check"
        if rank_at_least(p_id, "player") then
            lines[#lines + 1] = "/changepass <old> <new>"
        end
        if rank_at_least(p_id, "admin") then
            lines[#lines + 1] = "/kick <name> [ban]"
            lines[#lines + 1] = "/speed <0|1|2|...> (0=pause, N=Nx)"
            lines[#lines + 1] = "/settings [set <key> <val>]"
        end
        if rank_at_least(p_id, "superadmin") then
            lines[#lines + 1] = "/admin add|remove|list"
            lines[#lines + 1] = "/account export|import"
            lines[#lines + 1] = "/setupkey show|regen"
            lines[#lines + 1] = "/playerinfo [id] (debug)"
            lines[#lines + 1] = "/players (debug)"
            lines[#lines + 1] = "/probe [tag] (channel visibility probe)"
            lines[#lines + 1] = "/cmdline (server command line)"
            lines[#lines + 1] = "/diag (engine/save diagnostics)"
        end
        return true, table.concat(lines, "\n")

    elseif cmd == "ping" then
        return true, "PONG | Server Online | P" .. p_id

    elseif cmd == "register" then
        return true, cmd_register(p_id, p_name, parts)
    elseif cmd == "login" then
        return true, cmd_login(p_id, p_name, parts)
    elseif cmd == "whoami" then
        return true, cmd_whoami(p_id, p_name)
    elseif cmd == "changepass" then
        return true, cmd_changepass(p_id, p_name, parts)

    elseif cmd == "kick" then
        return true, cmd_kick(parts, p_id)
    elseif cmd == "speed" then
        return true, cmd_speed(parts, p_id)

    elseif cmd == "settings" then
        return true, cmd_settings(p_id, parts)

    elseif cmd == "admin" then
        local sub = (parts[2] or ""):lower()
        if sub == "add" then return true, cmd_admin_add(parts, p_id)
        elseif sub == "remove" then return true, cmd_admin_remove(parts, p_id)
        elseif sub == "list" then return true, cmd_admin_list(p_id)
        else return true, "Usage: /admin <add|remove|list>" end

    elseif cmd == "account" then
        local sub = (parts[2] or ""):lower()
        if sub == "export" then
            local text_out, secret = cmd_account_export(p_id)
            return true, text_out, secret
        elseif sub == "import" then return true, cmd_account_import(p_id, parts)
        else return true, "Usage: /account <export|import>" end

    elseif cmd == "setupkey" then
        local text_out, secret = cmd_setup_key(p_id, parts)
        return true, text_out, secret

    elseif cmd == "playerinfo" then
        if not rank_at_least(p_id, "superadmin") then return true, "Access denied." end
        return true, _G.CmdServerMod._dump_player(parts, p_id)
    elseif cmd == "players" then
        if not rank_at_least(p_id, "superadmin") then return true, "Access denied." end
        return true, _G.CmdServerMod._dump_all_players()

    elseif cmd == "probe" then
        ---------------------------------------------------------------------------
        -- /probe [标记] —— 通道可见性探针（仅超管）
        --
        -- 动机：服务器后台无法输入，所以探查只能靠模组自己发信号再对照观察。
        -- 每条通道用不同的可搜索前缀，跑一次就能确定「谁能看到什么」。
        ---------------------------------------------------------------------------
        if not rank_at_least(p_id, "superadmin") then return true, "Access denied." end

        local tag = parts[2]
        if not tag or tag == "" then
            _G.CmdServerMod._probe_n = (_G.CmdServerMod._probe_n or 0) + 1
            tag = "auto" .. tostring(_G.CmdServerMod._probe_n)
        end
        tag = tag:gsub("[^%w_%-]", "")   -- 只留安全字符，方便 grep
        if tag == "" then tag = "empty" end

        -- 找另一个在线玩家（用于 U4 定向探针）
        local other_id, other_name = nil, "(none)"
        pcall(function()
            for _, pl in ipairs(Game.GetAllPlayers()) do
                if pl.id ~= p_id then other_id = pl.id; other_name = pl.name; break end
            end
        end)

        -- 通道 S1：Simulation 层 print
        -- 预期：服务端控制台 + **所有客户端**调试日志（2026-10-07 实测确认）
        srv_print("PROBE", "[PROBE:sim-print] " .. tag .. " | requested by P" .. tostring(p_id))

        -- 通道 S2：Simulation 层能不能直接私聊？（预期：不行，Chat 是 UI 层 API）
        local s2 = "not attempted"
        local ok2, err2 = pcall(function()
            Chat.Text({ txt = "[PROBE:sim-chat] " .. tag, player_id = p_id }, p_id)
        end)
        if ok2 then s2 = "OK（Simulation 层竟然能直接 Chat.Text）"
        else s2 = "ERR: " .. tostring(err2) end

        -- 通道 U1..U4：在**发起者客户端**的 UI 上下文里执行。
        -- ★ Action.RunUI 只能在动作执行期间调用，否则引擎报
        --   "This functionality can only be used from inside an action function"
        --   并留 traceback（2026-10-07 本地实测）。所以先检查上下文。
        if not _G.CmdServerMod._in_action then
            return true, table.concat({
                "探针已发出（仅 Simulation 层），标记 tag = " .. tag,
                "",
                "⚠️ UI 层探针被跳过：当前不在动作上下文里。",
                "  Action.RunUI 要求「正在执行某个动作」，而这条指令是从 OnTick",
                "  或自动脚本里调用的 —— 引擎会直接报错。",
                "  请由玩家在游戏内敲 /probe " .. tag .. " 来跑完整矩阵。",
                "",
                "Simulation 层直接 Chat.Text：" .. tostring(s2),
            }, "\n")
        end

        local ui_ok, ui_err = pcall(function()
            Action.RunUI(function(t, sid, oid)
                if _G.CmdServerProbeUI then
                    _G.CmdServerProbeUI(t, sid, oid)
                else
                    print("[PROBE:ui-missing] " .. tostring(t) ..
                          " —— UI 层未加载探针函数（模组版本不一致？）")
                end
            end, tag, p_id, other_id)
        end)

        -- ★ 自回执通道：用我们自己的聊天类型 CmdServerProbe 广播/定向，
        -- 由每个客户端的 UI VM 执行并回报 —— 结果直接出现在**服务端控制台**，
        -- 不需要去翻任何客户端日志。
        local dispatched = {}
        -- 注意：pcall 里的匿名函数不是变参函数，不能直接用 ...，所以打包成表传
        local function ui_probe(fn, args)
            local ok, err = pcall(function()
                Action.RunUI(fn, table.unpack(args or {}))
            end)
            dispatched[#dispatched + 1] = ok and "ok" or ("ERR:" .. tostring(err))
            return ok
        end
        ui_probe(function(t)
            if UI and UI.SendChatGlobal then
                UI.SendChatGlobal("CmdServerProbe", { tag = t, channel = "global" })
            end
        end, { tag })
        ui_probe(function(t, oid)
            if UI and UI.SendChatPlayer and oid then
                UI.SendChatPlayer("CmdServerProbe", oid, { tag = t, channel = "directed" })
            end
        end, { tag, other_id })

        local lines = {
            "探针已发出，标记 tag = " .. tag,
            "对方玩家 = " .. tostring(other_name) .. (other_id and (" (P" .. other_id .. ")") or ""),
            "",
            "请对照以下 5 处，看哪些标签出现了：",
            "  [PROBE:sim-print]        Simulation 层 print",
            "  [PROBE:ui-print]         UI 层 print",
            "  [PROBE:ui-chat-self]     只私聊给发起者",
            "  [PROBE:ui-chat-global]   全服广播",
            "  [PROBE:ui-chat-other]    定向发给对方",
            "",
            "观察位置：服务端控制台 / 你客户端日志 / 对方客户端日志 /",
            "          你的聊天栏 / 对方的聊天栏",
            "",
            "预期（待验证）：sim-print 只进日志不进聊天栏且全客户端可见；",
            "                ui-chat-self 只你自己可见；ui-chat-global 所有人可见；",
            "                ui-chat-other 只有对方可见。",
            "",
            "★ 看服务端控制台里的 [PROBE-REPORT] 行即可知道谁收到了哪条：",
            "   channel=global    → 应当所有客户端都回报",
            "   channel=directed  → 应当只有对方客户端回报",
            "",
            "Simulation 层直接 Chat.Text：" .. tostring(s2),
            "UI 层探针调用：" .. (ui_ok and "已派发" or ("失败: " .. tostring(ui_err))),
        }
        return true, table.concat(lines, "\n")

    elseif cmd == "cmdline" then
        -- 交接包里列出的诊断指令之一（会话里出现过），v1.8.0 未实现
        if not rank_at_least(p_id, "superadmin") then return true, "Access denied." end
        -- 交接包的原始需求里列了 /cmdline；但命令行在 Simulation 层读不到，
        -- 所以这里改为报告「模组实际能读到的运维配置」，并说明原因。
        return true, cmdline_report()

    elseif cmd == "diag" then
        -- 运行期诊断：确认引擎行为（存档表语义、净模式、tick 等）。
        -- 输出只含结构与计数，不含任何机密，所以也可以安全进服务端控制台。
        if not rank_at_least(p_id, "superadmin") then return true, "Access denied." end
        local ok, lines = pcall(collect_diag)
        local text
        if ok then text = table.concat(lines, "\n")
        else text = "diag failed: " .. tostring(lines) end
        pcall(function() srv_print("DIAG", "requested by P" .. tostring(p_id) .. " | " ..
            table.concat(ok and lines or { tostring(lines) }, " | ")) end)
        return true, text

    else
        return true, "Unknown: /" .. cmd .. ". Try /help"
    end
end

---------------------------------------------------------------------------
-- 8. 调试工具
---------------------------------------------------------------------------
-- ⚠️ 引擎对象（player / entity / Chat 表 ...）很可能是 **userdata**。
-- 2026-03 的会话就是因为用 pairs() 遍历 Chat userdata 崩的：
--   bad argument #1 to 'for iterator' (table expected, got userdata)
-- 所以这里一律：先试 pairs，失败就退回「已知字段白名单」。
local PLAYER_FIELDS = { "id", "name", "faction_id", "ready", "is_local", "is_host" }

local function player_summary(p)
    local lines = {}
    local seen = {}
    for _, k in ipairs(PLAYER_FIELDS) do
        local ok, v = pcall(function() return p[k] end)
        if ok and v ~= nil then
            seen[k] = true
            lines[#lines + 1] = "  " .. k .. " = " .. tostring(v)
        end
    end
    -- 引擎对象可能是 userdata，甚至可能是带 __pairs 元方法且会抛错的表，
    -- 所以这里把**整个遍历**包进 pcall，而不是只包 pairs 本身。
    if type(p) == "table" then
        pcall(function()
            for k, v in pairs(p) do
                if not seen[k] then
                    lines[#lines + 1] = "  " .. tostring(k) .. " = " .. tostring(v)
                end
            end
        end)
    end
    if #lines == 0 then
        lines[1] = "  (无可读字段；对象类型 = " .. type(p) .. ")"
    end
    return table.concat(lines, "\n")
end

local function table_dump(tbl, indent)
    indent = indent or 0
    local prefix = string.rep("  ", indent)
    if type(tbl) ~= "table" then return prefix .. tostring(tbl) end
    if indent > 3 then return prefix .. "(...)" end
    local lines = {}
    -- 同样要用 safe_pairs：不能用 pcall 包装 pairs（会丢掉 state 与 control）
    for k, v in safe_pairs(tbl) do
        local vt = type(v)
        if vt == "table" then
            lines[#lines + 1] = prefix .. tostring(k) .. ": {"
            lines[#lines + 1] = table_dump(v, indent + 1)
            lines[#lines + 1] = prefix .. "}"
        elseif vt == "function" then
            lines[#lines + 1] = prefix .. tostring(k) .. ": [function]"
        else
            lines[#lines + 1] = prefix .. tostring(k) .. ": " .. tostring(v)
        end
    end
    return table.concat(lines, "\n")
end

_G.CmdServerMod._dump_player = function(parts, my_id)
    local tid = tonumber(parts[2]) or my_id
    local ok, p = pcall(function() return Game.GetPlayerById(tid) end)
    if not ok or not p then return "Player P" .. tid .. " not found" end
    return "=== P" .. tid .. " (type=" .. type(p) .. ") ===\n" .. player_summary(p)
end

_G.CmdServerMod._dump_all_players = function()
    local ok, pl = pcall(function() return Game.GetAllPlayers() end)
    if not ok or type(pl) ~= "table" then return "Error: GetAllPlayers unavailable" end
    local lines = { "=== Players (" .. #pl .. ") ===" }
    for i, p in ipairs(pl) do
        lines[#lines + 1] = "-- #" .. i .. " (type=" .. type(p) .. ") --"
        lines[#lines + 1] = player_summary(p)
    end
    return table.concat(lines, "\n")
end

---------------------------------------------------------------------------
-- 9. Action 处理器
---------------------------------------------------------------------------
-- 指令日志脱敏（★ 改成「失败关闭」策略）
--
-- 教训（2026-10-07 真实服务器上发生）：原来的实现用**精确命令名**匹配来脱敏，
-- 玩家把 /register 打成 /rgister，于是参数完全没被处理：
--     [COMMAND] <玩家>(P1): /rgister <明文密码已脱敏> <明文密码已脱敏> <setup key 已脱敏>
-- 明文密码就这样进了服务端控制台，并被 print 同步到所有在线客户端的调试日志。
-- 靠枚举「要脱敏的命令名」是防不住的 —— 打错一个字就漏。
--
-- 新策略：
--   * 只有明确列在 SAFE_ARGS 里的命令才原样记录参数；
--   * 已知的敏感命令只记录命令名与参数个数；
--   * **其它一切（含拼错的命令）一律不记录参数** —— 因为拼错的很可能正是 register/login。
local SAFE_ARGS_COMMANDS = {
    help = true, ping = true, whoami = true, players = true, playerinfo = true,
    diag = true, cmdline = true, probe = true,
    speed = true, settings = true, kick = true, admin = true,
}
local SECRET_ARG_COMMANDS = {
    register = true, login = true, changepass = true, account = true, setupkey = true,
}

local function sanitize_command(text)
    if type(text) ~= "string" or text:sub(1, 1) ~= "/" then return text end
    local parts = {}
    for part in text:sub(2):gmatch("%S+") do table.insert(parts, part) end
    if #parts == 0 then return text end
    local cmd = parts[1]:lower()
    local argc = #parts - 1
    if argc == 0 then return "/" .. parts[1] end
    if SAFE_ARGS_COMMANDS[cmd] then return text end
    if SECRET_ARG_COMMANDS[cmd] then
        return "/" .. parts[1] .. " (" .. argc .. " args hidden)"
    end
    return "/" .. parts[1] .. " (" .. argc .. " args hidden, unknown command)"
end

-- ★ v1.9.0：改用 PlayerAction。
-- 引擎签名：function PlayerAction.ACTIONID(player_id, faction, arg)
-- player_id 由引擎提供，**客户端无法冒充**；原来用的 FactionAction 是从 arg 里读
-- 客户端自填的 p_id/sender_name，任何人都能伪造成别人。
function PlayerAction.CmdServerExec(player_id, faction, arg)
    local rpid = tonumber(player_id) or 0
    arg = arg or {}

    -- 名字以服务端为准，不信任客户端传的 sender_name
    local pname = "Unknown"
    pcall(function()
        local p = Game.GetPlayerById(rpid)
        if p then pname = tostring(p.name or "?") end
    end)

    local text = tostring(arg.txt or "")

    if arg.is_command then
        if LOG_COMMANDS then
            srv_print("COMMAND", string.format("<%s>(P%d): %s", pname, rpid, sanitize_command(text)))
        end
    else
        if LOG_CHAT then
            srv_print("CHAT", string.format("<%s>(P%d): %s", pname, rpid, text))
        end
    end

    if arg.is_command and _G.CmdServerMod.execute_command then
        _G.CmdServerMod._in_action = true          -- 供 /probe 判断能否 RunUI
        -- ★ 真实 action 上下文：强制刷新存档引用，覆盖掉任何「调试器上下文」缓存下来的错误表。
        --   ⚠️ 必须 pcall 包**整个函数调用**（不是 pcall(Map.GetSave) —— 那会崩服，
        --   2026-12-18 实测）。这样 Map.GetSave 抛普通 Lua 错误也不会逃逸。
        local m_ok, m_res = pcall(mark_save_ref, true)
        if m_ok and m_res then _G.CmdServerMod._save_ref_confirmed = true end
        -- ★ 同理：execute_command 也包一层 pcall，保证 _in_action 一定会被复位。
        local p_ok, ok, result, secret = pcall(_G.CmdServerMod.execute_command, text, rpid)
        _G.CmdServerMod._in_action = false
        if not p_ok then
            srv_print("SYSTEM", "指令执行内部异常: " .. tostring(ok))
            return
        end
        if ok then
            -- 通知需要重新登录的玩家
            local sess = _G.CmdServerMod._sessions[rpid]
            if sess and sess._notify_relogin then
                sess._notify_relogin = nil
                pcall(function()
                    Action.RunUI(function(pid)
                        if Chat and Chat.Text then
                            Chat.Text({ txt = "[SERVER] 请使用 /login <密码> 登录。", player_id = pid }, pid)
                        end
                    end, rpid)
                end)
            end

            -- ★ 机密结果绝不进入 print（print 会同步到所有客户端调试日志）。
            -- 私密反馈仍然走 Action.RunUI —— 它只在发起该 action 的那个玩家的 UI 上下文执行。
            if secret ~= SECRET and LOG_RESULTS then
                srv_print("RESULT", "To P" .. rpid .. ": " .. tostring(result))
            end
            pcall(function()
                Action.RunUI(function(pid, res)
                    if Chat and Chat.Text then
                        Chat.Text({ txt = "[SERVER] " .. tostring(res), player_id = pid }, pid)
                    end
                end, rpid, result)
            end)
        end
    end
end

-- ★★ 后台控制台入口（服务器后台无法输入这件事的正式解法）★★
--
-- 链路：lrdb 调试器（127.0.0.1:21110，由 Debug.AllowDebuggerInMultiplayer 打开）
--       → eval _G.CmdServerMod.console_exec("/diag")
--       → 以「控制台」这个保留身份（超管）执行模组指令。
-- 于是专用服务器有了一个**可编程的后台控制台**，不需要任何玩家在线。
--
-- 安全性：
--   * 调试器是**默认关闭**的（ENABLE_LUA_DEBUGGER=false）；只有显式打开才会监听。
--   * 引擎的调试器只绑 127.0.0.1，不对公网开放。
--   * console_exec 存在与否本身无害 —— 够不到它（没有调试器）就无法利用。
--   * 控制台身份是一个保留的负数 id，绝不会与真实玩家（>=0）冲突。
local function ensure_console_session()
    local ms = get_ms()
    if type(ms.accounts) ~= "table" then ms.accounts = {} end
    local acct = ms.accounts[CONSOLE_NAME]
    if not acct then
        ms.accounts[CONSOLE_NAME] = {
            hash = 0, rank = "superadmin", bound_player_id = CONSOLE_ID,
            __console = true,   -- 标记：这不是真人账号，/account export 时跳过
        }
    elseif acct.rank ~= "superadmin" then
        acct.rank = "superadmin"
    end
    _G.CmdServerMod._sessions[CONSOLE_ID] = {
        name = CONSOLE_NAME, acct_name = CONSOLE_NAME,
        logged_in = true, last_seen = Map.GetTick(),
    }
end

-- 执行一条后台指令，**把结果返回给调用者**（而不是打印 —— 打印会广播给客户端）。
-- 返回值：ok(boolean), 结果文本(string)
-- ★ 控制台安全闸（2026-12-18 第三轮复审 B4）
--   lrdb 调试器上下文里的 Map.GetSave() 可能是**另一张表**（/diag 实测证实：
--   ensure_init 已往 get_ms() 缓存表写 setup_key，但 /diag 直接读 Map.GetSave() 看到空表）。
--   所以在拿到「真实上下文确认」之前，**拒绝**执行 console 指令，而不是执行后再警告 ——
--   否则 ensure_init 会把 _init_done 置真、把 key 写进错误的表，
--   真实存档可能永远拿不到 setup key。
--   确认标记 _save_ref_confirmed 由 CmdServerExec（真实玩家 action 路径）置位。
--   「已确认」的两条途径：
--     * `_init_done`        —— 真实 tick 里 ensure_init() 成功（已用真实表写好 key）
--     * `_save_ref_confirmed` —— 玩家 action 路径 mark_save_ref(true) 成功
--   两者都证明 _save_ref 是**真实上下文**那张表；console 入口在闸门之前进不到
--   ensure_init，所以仍能堵住「先于真实 tick」的污染。
--   另外必须确认 `_save_ref` 真的是表（mod chunk 重载会把它清成 nil，而 _G 上的
--   标记可能还在）—— 否则 mark_save_ref() 会把调试器表缓存进来。
local function console_guard()
    if (_G.CmdServerMod._save_ref_confirmed ~= true
        and _G.CmdServerMod._init_done ~= true) or type(_save_ref) ~= "table" then
        return false,
            "后台控制台暂不可用：尚未处于**已确认的真实上下文**。\n" ..
            "lrdb 调试器上下文的 Map.GetSave() 可能是另一张表，此时执行会写错表、\n" ..
            "还可能让真实存档拿不到 setup key。\n" ..
            "请等服务器跑过真实 tick（有人连入后会自动 tick）或玩家执行过任意指令后再用；\n" ..
            "首次引导密钥请用 GameSettings 'CmdServerMod_setupkey'。"
    end
    return true
end

_G.CmdServerMod.console_exec = function(text)
    if type(text) ~= "string" or text:sub(1, 1) ~= "/" then
        return false, "usage: console_exec('/命令 参数')"
    end
    local gok, gerr = console_guard()
    if not gok then return false, gerr end
    mark_save_ref()          -- 仅在还没缓存时初始化，不覆盖已确认的真实引用
    local ok0, err0 = pcall(function()
        ensure_init()
        ensure_console_session()
    end)
    if not ok0 then return false, "console init failed: " .. tostring(err0) end
    -- ⚠️ execute_command 自身返回 (ok, result[, secret])，外面再套 pcall 就多一层：
    --    pcall → (true, cmd_ok, result) —— 少取一层会把 cmd_ok 当成结果文本。
    local pcall_ok, cmd_ok, result = pcall(_G.CmdServerMod.execute_command, text, CONSOLE_ID)
    if not pcall_ok then return false, "exec failed: " .. tostring(cmd_ok) end
    if not cmd_ok then return false, tostring(result) end
    return true, tostring(result)
end

-- 由运维从调试器直接设定 setup key —— **完全不经过 print**，
-- 因此不会像「首次自动生成」那样把密钥广播给所有客户端。
-- 用法：_G.CmdServerMod.console_set_setupkey("你的密钥")
_G.CmdServerMod.console_set_setupkey = function(key)
    if type(key) ~= "string" or #key < 4 then
        return false, "密钥太短（至少 4 个字符）"
    end
    local gok, gerr = console_guard()
    if not gok then return false, gerr end
    -- ★ 先立标记再 ensure_init：ensure_init 在首次初始化时会打印自动生成的密钥，
    --   而运维既然从后台指定了密钥，就绝不该再打印任何东西。
    _G.CmdServerMod._setupkey_from_console = true
    local ok, err = pcall(function()
        ensure_init()
        get_ms().setup_key = key
    end)
    if not ok then
        _G.CmdServerMod._setupkey_from_console = nil
        return false, tostring(err)
    end
    return true, "已设定（不会打印）"
end

-- 当前 setup key（供运维从调试器私密读取；不会打印）
_G.CmdServerMod.console_get_setupkey = function()
    local gok, gerr = console_guard()
    if not gok then return nil, gerr end
    local ok, v = pcall(function() ensure_init(); return get_ms().setup_key end)
    if not ok then return nil end
    return v
end

-- ★ 联调自动执行（autorun）
--
-- 动机：专用服务器**后台无法输入**，一切只能靠游戏内敲字或自动定时器。
-- 但做自动化测试时，连"在游戏里敲字"都不方便（开场对话会抢走按键）。
-- 于是提供一个开关：首个玩家上线时，模组替他自动跑一串指令。
--
-- 用法（GameSettings）：
--   'CmdServerMod_autorun': '/register dev dev $SETUPKEY|/probe alpha'
--   - 用 | 分隔多条指令
--   - $SETUPKEY 会替换成当前 setup key
--   - 每条的结果都会打到服务端控制台（[AUTORUN]），无需人工观察客户端
--
-- 安全性：必须显式在 GameSettings 里给出才会执行；默认完全关闭。
-- ★ 开发期硬编码的自动脚本。正式发布必须保持 nil。
--
-- ⚠️ 2026-10-07 本地专用服务器实测（/diag 输出 settings_cmdserver_keys=[]）：
--   自定义 GameSettings 键的可见性**与游戏版本/平台有关**：
--     实测 2026-12-13 · Linux/Wine · 游戏 1.0.18485：Map.GetSettings() 返回 27 键，
--       自定义键 `CmdServerMod_setupkey` **可读**（值原样返回）→ GameSettings 注入有效。
--     早期记录 2026-10-07 · Windows 云端 · 游戏 1.0.18210：只返回 26 个已知键，
--       自定义键读不到（settings_cmdserver_keys=[]）。
--   所以：**不要把 GameSettings 当成唯一途径**。代码在这里仍走 setting_str 读，
--   读到就用；读不到就回退随机生成（见 ensure_init）。运维侧的可靠引导方式见 README。
--   本地联调时也可硬编码 DEV_AUTORUN（优先级低于 GameSettings）。
local DEV_AUTORUN = nil

local function run_autorun()
    if _G.CmdServerMod._autorun_done then return end
    -- 显式配置优先，DEV_AUTORUN 只是兜底
    local script = setting_str("CmdServerMod_autorun", 1) or DEV_AUTORUN
    if not script then return end
    local players = nil
    pcall(function() players = Game.GetAllPlayers() end)
    if type(players) ~= "table" or #players == 0 then
        _G.CmdServerMod._autorun_wait = 0
        return
    end
    -- ★ 必须等几秒：玩家刚 JOIN 时客户端 UI 还没就绪，
    --   此时发 UI 层探针会石沉大海（2026-10-07 实测：第一次跑探针时 Join 还没完成）。
    local waited = (_G.CmdServerMod._autorun_wait or 0) + 1
    _G.CmdServerMod._autorun_wait = waited
    if waited < 25 then return end   -- 25 tick ≈ 5 秒
    _G.CmdServerMod._autorun_done = true

    local target = players[1].id
    local key = ""
    pcall(function() key = get_ms().setup_key or "" end)

    srv_print("AUTORUN", string.format("开始为 P%s 自动执行 %d 条指令", tostring(target),
        select(2, script:gsub("|", "|")) + 1))
    for one in script:gmatch("[^|]+") do
        one = one:gsub("^%s+", ""):gsub("%s+$", "")
        if one ~= "" then
            local expanded = one:gsub("%$SETUPKEY", (key:gsub("%%", "%%%%")))
            -- ★ 必须接住第三个返回值 SECRET：否则 /register <key>、/setupkey show、
            --   /account export 这类「结果含机密」的指令会被这里原样 srv_print 出去，
            --   绕过全服的脱敏策略（2026-12-12 发布前审查发现）。
            local ok, result, secret = false, "?", nil
            pcall(function() ok, result, secret = _G.CmdServerMod.execute_command(expanded, target) end)
            local shown
            if secret == SECRET then
                shown = "[已隐藏 —— 该指令结果含机密，不进入会广播的 print]"
            else
                shown = tostring(result):gsub("\n", " / ")
            end
            srv_print("AUTORUN", string.format("P%s > %s\n    => %s", tostring(target),
                sanitize_command(expanded), shown))
        end
    end
    srv_print("AUTORUN", "自动执行结束")
end
_G.CmdServerMod._run_autorun = run_autorun

-- ★ 探针回执：客户端 UI 层收到探针后主动回报，汇总到服务端控制台。
-- 客户端没有可读日志文件，所以让每个客户端自己报告「我收到了什么」。
-- ★ 安全：这条日志走 srv_print → 会被广播给**所有客户端**。
--   而 arg 的内容完全由客户端构造 —— 若原样拼接，任何玩家都能伪造探针回执，
--   或用换行注入伪造日志行（2026-12-12 发布前审查 S4）。
--   因此：① 身份一律用引擎给的 player_id，不采信 arg.me；② 所有字段清洗+限长。
local function _probe_field(v, maxlen)
    local t = tostring(v == nil and "" or v)
    t = t:gsub("[\r\n\t]", " ")       -- 禁止换行注入
    t = t:gsub("%c", "?")               -- 其它控制字符
    if #t > (maxlen or 48) then t = t:sub(1, maxlen or 48) .. "…" end
    return t
end

function PlayerAction.CmdServerProbeReport(player_id, faction, arg)
    if type(arg) ~= "table" then return end
    srv_print("PROBE-REPORT", string.format(
        "P%s 收到 channel=%s tag=%s (来源P%s)",
        tostring(player_id), _probe_field(arg.channel, 32),
        _probe_field(arg.tag, 48), _probe_field(arg.sender, 16)))
end

-- 注意：**不能**再注册一个同名的 FactionAction.CmdServerExec 做兼容。
-- 引擎的 action 名是全局唯一的（同名重复注册会抛 "An action 'CmdServerExec' is already
-- registered"，而且这个错误会中断整个 chunk —— 后面的 MapMsg.OnTick 就永远不会被定义）。
-- 旧客户端用 Action.SendForLocalFaction("CmdServerExec") 时，引擎会自己报类型不匹配：
--   [Action] Received LUA action 'CmdServerExec' of type FactionAction but registered action is type PlayerAction

srv_print("CmdServerMod", "Data Layer Ready v" .. version)

---------------------------------------------------------------------------
-- 10. 定时器：心跳 + 加入/离开 + 自动登出
---------------------------------------------------------------------------
_G.CmdServerMod._known_players = _G.CmdServerMod._known_players or {}

local function on_tick_impl()
    -- ★ 回归修复：**不要**在这里调 mark_save_ref()！
    --   -SessionSettings 是 run_without_players=false，**没有玩家时仿真不 tick**，
    --   所以这段代码要等客户端连入后第一次 tick 才跑；而那一刻 Map.GetSave()
    --   会触发引擎级 ACCESS_VIOLATION（pcall 拦不住段错误），表现为
    --   「客户端一连入服务端就崩」。存档引用由 ensure_init() 里的 get_ms() 自然填充即可。
    -- 首次 Tick 执行初始化（Map.GetSave 在加载阶段不可用）
    if not _G.CmdServerMod._init_done then
        ensure_init()
    end

    -- ★★ 重要：**不要**在 tick 里调 mark_save_ref()（它会调 Map.GetSave()）。
    --   2026-12-18 实测：只在 tick 里加「等一帧后再刷新一次」的调用，服务端就复现了
    --   v1.10.2 的崩溃（客户端连入 → EXIT_CODE=3，日志停在 `Finished sending map state`），
    --   即使有 tick_counter>0 的保护也一样。存档引用只由 ensure_init() 的 get_ms() 自然填充；
    --   console 侧是否可信改用 _save_ref_confirmed（由 CmdServerExec 这条真实 action 路径置位）。
    tick_counter = tick_counter + 1

    -- 联调自动执行（需 GameSettings 显式给出 CmdServerMod_autorun）
    if not _G.CmdServerMod._autorun_done and _G.CmdServerMod._run_autorun then
        _G.CmdServerMod._run_autorun()
    end

    -- 每秒检测玩家加入/离开 + 自动登出
    if tick_counter % PRESENCE_CHECK_TICKS == 0 then
        local now = Map.GetTick()
        local ok, cur = pcall(function() return Game.GetAllPlayers() end)
        if ok and cur then
            local online_ids = {}
            for _, p in ipairs(cur) do
                online_ids[p.id] = p.name
                if not _G.CmdServerMod._known_players[p.id] then
                    _G.CmdServerMod._known_players[p.id] = p.name
                    init_session(p.id, p.name)
                    srv_print("JOIN", string.format("+ %s (P%d)", p.name, p.id))
                end
                -- 在线玩家持续刷新 last_seen
                if _G.CmdServerMod._sessions[p.id] then
                    _G.CmdServerMod._sessions[p.id].last_seen = now
                end
            end
            -- ★ 关键：任何「玩家已不在线」的 session 立即失效。
            -- 不能只依赖下面的 leave 检测 —— 它依赖 _known_players，而玩家完全可能在
            -- 两次检测之间进出（<1 秒），那样 session 会带着 logged_in=true 留下来；
            -- 之后 player id 被回收给另一个人，那人在 init_session 里就会命中早退分支
            -- 直接继承前一个人的登录身份。这里按「当前在线列表」兜底扫描。
            for sid, sess in safe_pairs(_G.CmdServerMod._sessions) do
                if online_ids[sid] == nil and sess.logged_in then
                    sess.logged_in = false
                    sess.acct_name = nil
                    srv_print("LOGOUT", string.format("session P%d 失效（玩家已离线）", sid))
                end
            end

            -- 检测离开
            -- 顺便清理 _known_players（同一 id 会被回收再利用）
            for kid, kname in pairs(_G.CmdServerMod._known_players) do
                if not online_ids[kid] then
                    _G.CmdServerMod._known_players[kid] = nil
                    local sess = _G.CmdServerMod._sessions[kid]
                    if sess then
                        sess.logged_in = false
                        sess.acct_name = nil
                    end
                    srv_print("LEAVE", string.format("- %s (P%d)", kname, kid))
                end
            end
        end

        -- 自动登出：last_seen 超时未更新的 session
        for pid, sess in safe_pairs(_G.CmdServerMod._sessions) do
            if sess.logged_in and sess.last_seen then
                if now - sess.last_seen > AUTO_LOGOUT_TICKS then
                    sess.logged_in = false
                    -- 永久标记：防止重连时 auto-login，需手动 /login 清除
                    local acct = get_account(sess.name)
                    if acct then acct.auto_logged_out = true end
                    srv_print("LOGOUT", string.format("Auto-logout %s (P%d) after %d ticks offline",
                        sess.name, pid, now - sess.last_seen))
                end
            end
            -- 清理彻底过期 session（登出且离线超 600 ticks）
            if not sess.logged_in and sess.last_seen then
                if now - sess.last_seen > SESSION_GC_TICKS then
                    _G.CmdServerMod._sessions[pid] = nil
                end
            end
        end
    end

    -- 每60秒心跳
    if tick_counter >= HEARTBEAT_TICKS then
        tick_counter = 0
        local pc, ac = 0, 0
        pcall(function()
            local pl = Game.GetAllPlayers()
            if pl then pc = #pl end
            for _ in safe_pairs(get_ms().accounts) do ac = ac + 1 end
        end)
        srv_print("HEARTBEAT", string.format("Tick: %d | Players: %d | Accounts: %d", Map.GetTick(), pc, ac))
    end
end

---------------------------------------------------------------------------
-- 11. 顶层兜底
---------------------------------------------------------------------------
-- ★ 教训（2026-10-07 云端实测）：模组在 package:init() 里抛一个错，
-- 竟然会让**存档加载失败、专用服务器直接退出**：
--   Critical error while executing CmdServerMod/data/main.lua:1021 ...
--   [BOOT] Failed to load save game from command line (Error code: 7)
--   [SERVER] Failed to start up dedicated server, shutting down
-- 所以本模组不注册 package:init()（只用 OnTick），并且把 OnTick 整体包进 pcall ——
-- 任何一行出错都只应影响本模组，绝不能影响引擎。
local tick_errors = 0

function MapMsg.OnTick()
    local ok, err = pcall(on_tick_impl)
    if not ok then
        tick_errors = tick_errors + 1
        -- 限流：前 5 次 + 之后每 5 分钟一次，避免刷爆控制台
        if tick_errors <= 5 or tick_errors % (300 * TICKS_PER_SECOND) == 0 then
            srv_print("ERROR", string.format("OnTick 第 %d 次失败: %s", tick_errors, tostring(err)))
        end
    end
end

_G.CmdServerMod._tick_errors = function() return tick_errors end
