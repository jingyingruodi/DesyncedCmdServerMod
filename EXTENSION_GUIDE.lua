-- ============================================================================
-- Desynced Command Console - 扩展开发指南 (v1.10.7)
-- ============================================================================

--[[
本文件说明如何为 v1.10.7+ 架构的命令台模组添加新功能。

【核心规则】
1. 所有逻辑必须在 data/main.lua（Simulation 环境）里实现。
2. UI 层（ui/main.lua）只做输入拦截 + 脱敏 + 转发，**不执行任何管理逻辑**。
3. 两层运行在各自独立的 Lua VM 里 —— 不能直接读对方的全局变量。
4. 机密（密码/密钥/账户导出）**绝不能**进 print()：Simulation 层的 print 会被引擎
   镜像到所有客户端的调试控制台。

【没有 register_command】
本模组**不是**表驱动的。代码里没有 `commands` 表，也没有 `register_command()` 函数。
新指令的做法是在 `execute_command()` 里加一个 `if cmd == "..."` 分支。
]]

-- ============================================================================
-- 示例 1：无权限的信息查询
-- ============================================================================
--[[
-- 在 data/main.lua 的 execute_command 里加：
if cmd == "tick" then
    return "Current Server Tick: " .. tostring(Map.GetTick())
end
]]

-- ============================================================================
-- 示例 2：带参数与校验（并登记到脱敏白名单）
-- ============================================================================
--[[
if cmd == "echo" then
    if #parts < 2 then return "Usage: /echo <message>" end
    local message = table.concat(parts, " ", 2)
    return "You said: " .. message
end

-- ⚠️ 同时要做三件事，否则会被审查打回：
--   a) 若参数不敏感，把它加进 SAFE_ARGS_COMMANDS（ui/main.lua 与 data/main.lua 两层都要加）
--      —— 不加的话参数会被隐藏（失败关闭），用户看不到自己的输入回显。
--   b) 更新 `execute_command` 内联的 help 分支（没有独立的 cmd_help 函数）。
--   c) 在 tools/lua_stub/run_tests.lua 里补断言。
]]

-- ============================================================================
-- 示例 3：需要管理员权限 + 修改游戏状态
-- ============================================================================
--[[
if cmd == "setspeed" then
    if not rank_at_least(p_id, "admin") then return "Access denied. Admin+ only." end
    local speed = tonumber(parts[2])
    if not speed then return "Usage: /setspeed <number>" end
    local ok, err = pcall(function() Map.SetGameSpeed(speed) end)
    if not ok then return "Failed: " .. tostring(err) end
    return "Game speed set to " .. tostring(speed)
end
]]

-- ============================================================================
-- 示例 4：返回机密结果（不进广播日志）
-- ============================================================================
--[[
-- execute_command 的返回签名是 (ok, text, secret)。
-- 只要第三位返回 SECRET，调用方（PlayerAction / console / autorun）就必须隐藏该文本。
if cmd == "mysecret" then
    return true, "机密内容……", SECRET
end

-- ⚠️ 调用方铁律：必须接住第三个返回值！
--    local ok, result, secret = _G.CmdServerMod.execute_command(text, p_id)
--    if secret == SECRET then 只打「已隐藏」 else 才允许 print(result) end
]]

-- ============================================================================
-- 最佳实践
-- ============================================================================
--[[
1. 私密回复：用 Action.RunUI + Chat.Text，只发给指令发起者。
2. 广播日志：srv_print() = print()，会同步给所有客户端 —— 只放非机密内容。
3. 引擎调用尽量 pcall 保护；OnTick 整体已包在 pcall 里，但子调用也要自己兜。
   ⚠️ 例外：**不要 `pcall(Map.GetSave)`**（直接以 Map.GetSave 为 pcall 目标会崩服）；
   包在 Lua 函数里是安全的（见 DEVELOPMENT.md §5）。
4. 不要 pairs() 遍历引擎 userdata，也不要用 pcall(pairs(...)) 这种反模式。
5. 不要注册 package:init()：模组在这里抛错会导致存档加载失败、服务器退出。
6. 存档只通过 Map.GetSave() 返回的表读写；注意 lrdb 调试器上下文可能返回另一张表。
7. 跨包调用本模组：_G.CmdServerMod.execute_command(text, player_id)
]]

print("[CmdServerMod] Extension Guide updated to v1.10.7 standard.")
