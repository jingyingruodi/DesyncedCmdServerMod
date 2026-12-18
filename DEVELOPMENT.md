# Command Console - 开发者技术文档 (v1.10.7)

[English](#english) | [中文](#中文)

## 🏗️ 架构设计 (Architecture)

本项目采用 **UI-Simulation 双层解耦架构**，以确保在多人游戏和专用服务器（Dedicated Server）环境下的绝对稳定性。
两层运行在**各自独立的 Lua VM** 里 —— 不能互相读全局变量，只能通过引擎提供的 Action 通道通信。

### 1. UI 层 (`ui/main.lua`)

- **职责**：本地输入拦截、脱敏、转发。**不执行任何管理逻辑。**
- **关键技术**：
    - Hook `UI.SendChatGlobal` 拦截所有文本输入（`ui/main.lua:53-54`）。
    - 用 `Action.SendFromPlayer("CmdServerExec", { txt = …, is_command = true })`
      把内容交给服务端（`ui/main.lua` 的 `UI.SendChatGlobal` 钩子内）。
    - **失败关闭的脱敏**：只有显式列进 `SAFE_ARGS_COMMANDS` 的命令才原样记录参数，
      其余（含拼错的命令）一律隐藏参数 —— 拼错的很可能正是 `/register`。
- ⚠️ **不要**在这里调 Simulation 专属 API，也不要假设引擎 API 一定存在（要 pcall / 判空）。

### 2. 逻辑层 (`data/main.lua`)

- **职责**：指令解析、权限校验、服务端播报、心跳维护、数据持久化、机密脱敏。
- **关键技术**：
    - **指令通道 `PlayerAction.CmdServerExec`**（`data/main.lua:1287`）：
      `player_id` 由**引擎**提供，客户端无法冒充。
      ⚠️ **不能**再注册一个同名的 `FactionAction.CmdServerExec` 做兼容 ——
      旧实现就是从 `arg` 里读 id，等于让客户端自填身份（已在 v1.9.5 修掉）。
    - **`MapMsg.OnTick` + 本地计数器**（`data/main.lua` 的 `MapMsg.OnTick` 注册处）：
      每秒做一次在线状态扫描（`PRESENCE_CHECK_TICKS`），每 60 秒打印一次心跳
      （`HEARTBEAT_TICKS`）。用计数器而不是 `Map.Delay`，避免被序列化进存档。
    - **私密回执**：`Action.RunUI` → `Chat.Text`，只发给指令发起者本人。
    - **广播日志**：`srv_print()` = `print()`，会被引擎镜像到**所有客户端**的调试控制台。
      机密内容（密钥、账户导出）**永远不走**这条路径，走 `SECRET` 标记。
    - **持久化**：一切写操作只通过 `Map.GetSave()` 返回的表（模组专属子表）。
    - **不注册 `package:init()`**：云端实测过，模组在 `package:init()` 里抛一个错会让
      存档加载失败、服务器直接退出。所以只用 OnTick，且把 OnTick 整体包进 `pcall`。

---

## 🛠️ 开发规范 (Standards)

### 1. 新增指令

指令**不是**表驱动的 —— 没有 `commands` 表，也没有 `register_command()`。
实际做法是在 `execute_command()` 里加分支：

```lua
if cmd == "mycommand" then
    if not rank_at_least(p_id, "admin") then return "Access denied. Admin+ only." end
    -- 逻辑
    return "反馈文本"
end
```

同时必须同步更新：
- `/help` 的分级展示（`execute_command` 内联的 help 分支，不在独立函数里）
- `SAFE_ARGS_COMMANDS` / `SECRET_ARG_COMMANDS` 脱敏分类（**两层都要改**：`ui/main.lua` 与 `data/main.lua`）
- `README.md` 的指令表
- 回归测试 `tools/lua_stub/run_tests.lua`

### 2. 机密处理铁律

- 任何密码 / 密钥 / 账户导出串**绝不能**出现在 `print()` 里（会被广播给所有客户端）。
- 机密结果用 `return true, text, SECRET` 标记；调用方必须**接住第三个返回值**，
  否则像 `run_autorun()` 那样会把机密原样打印出去（v1.10.4 修过这个 bug）。
- 脱敏必须是**失败关闭**：认不出来就隐藏，而不是放行。

### 3. 性能考量

- 游戏的 TPS (Ticks Per Second) 稳定在 **5**。
- `print()` 是监控玩家活动的唯一手段（服务端后台），但要记住它会同步到客户端。

### 4. 环境识别

- 永远不要在包加载阶段（Main Chunk）调用 `Map.Delay`。
- 模组**故意不注册** `package:init()`；需要初始化就放在 `ensure_init()` 里做成幂等的，
  并在 OnTick 与指令入口都兜底调用。

### 5. 存档与调试器上下文 ⚠️ 这条最容易写错

`Map.GetSave()` 在 **lrdb 调试器上下文**里可能返回**另一张表**（`/diag` 实测证实）。

**铁律**：

1. **不要把 `Map.GetSave` 直接作为 `pcall` 的目标** —— `pcall(Map.GetSave)` 会触发
   引擎级 ACCESS_VIOLATION 直接崩服。**包在 Lua 函数里的调用是安全的**
   （`pcall(function() ... Map.GetSave() ... end)`、`pcall(mark_save_ref, true)`、
   `ensure_init` 的 `pcall(function() ... get_ms() ... end)` 都已被真机验证可用）。
   正确写法：直接调用 `Map.GetSave()`，或 `pcall(some_lua_fn, ...)`。
   `tools/check.sh` 有静态检查守「直接形式」。
   > 历史：v1.10.1 崩服的根因就是 `mark_save_ref()` 里的 `pcall(Map.GetSave)`；
   > v1.10.2 改成直接调用才活下来。v1.10.4 曾把 `get_ms()` 也包成 `pcall(Map.GetSave)`，
   > 结果崩服复现。所以「直接目标」这一条是硬红线。
2. **不要在 `on_tick_impl` 里调 `mark_save_ref()`** —— 它内部会强制 `Map.GetSave()`。
   v1.10.2 的「客户端一连入就崩」就是首次 tick 过早走到这里。
   `ensure_init()` 里 `get_ms()` 的 `Map.GetSave()` 是允许的（已在真机验证）。
3. 调试器上下文先跑（`console_exec`）会缓存错的表并让 `_init_done=true`，
   所以 `console_exec` / `console_set_setupkey` / `console_get_setupkey`
   **在两个「已确认」标记之一为真之前一律拒绝执行**：
   - `_init_done` —— 真实 tick 里 `ensure_init()` 成功；
   - `_save_ref_confirmed` —— `CmdServerExec`（玩家 action）里 `mark_save_ref(true)` 成功。
   并且要求 `_save_ref` 真的是表（chunk 重载会把它清 nil）。
4. 首次引导密钥用 **GameSettings**（`CmdServerMod_setupkey`）—— 不依赖 console。

---

## 📅 未来路线 (Roadmap)

- [x] **Rank 权限分级**：`guest < player < admin < superadmin`（v1.9.5 完成）
- [x] **持久化管理**：管理员名单保存至 `Map.GetSave()`（v1.9.5 完成）
- [x] **指令扩展**：`/kick`、`/speed`、`/settings` 等（v1.9.5 完成）
- [ ] 密码哈希加固（当前是 DJB2 32 位无盐，抗字典攻击弱）
- [ ] 长输出分块（聊天框会截断 2048 字符，`/account export` 受影响）

---

*遵循 [AI_RULES.md](AI_RULES.md) 进行协作维护。*
