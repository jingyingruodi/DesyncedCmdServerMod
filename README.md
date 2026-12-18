# Desynced Command Console (v1.10.7)

[English](#english) | [中文](#中文)

A server-side command console and account/authority system for Desynced dedicated
servers. It logs player chat and commands to the server console and provides a
password-protected rank system with admin commands.

---

## English

### Features

- **Server-side monitoring** — player chat and commands are printed to the
  dedicated-server console.
- **Account system** — `/register` + `/login` with hashed passwords; players who
  do not log in keep playing with the lowest rank (`guest`).
- **Authority first** — every command is validated on the server. The command
  channel uses `Action.SendFromPlayer` → `PlayerAction`, so the player id comes
  from the engine and **cannot be spoofed by the client**.
- **Private chat reply** — the chat reply is delivered only to the player who ran
  the command, via `Action.RunUI` + `Chat.Text`. Ordinary command input/output also
  goes to `print()` (visible to clients unless `LOG_COMMANDS`/`LOG_RESULTS` are false);
  genuinely confidential output never does.
- **Confidentiality** — `/account export` and `/setupkey show` never go through
  `print` (which is mirrored to every client's debug log).
- **Pause-safe** — initialisation is idempotent and also runs on the command
  path, so it works even when the simulation is paused and `OnTick` never fires.
- **Crash-safe** — `MapMsg.OnTick` is fully wrapped in `pcall`; a mod error can
  never affect the engine.

### Commands

| Command | Description | Rank |
| :--- | :--- | :--- |
| `/help` `/ping` | list commands / check server | 0 guest |
| `/register <pw> <pw> [setupkey]` | create an account (with the setup key → superadmin) | guest |
| `/login <pw>` | log in | guest |
| `/whoami` | account info | guest |
| `/changepass <old> <new>` | change password | player |
| `/kick <name> [ban]` | kick / ban | admin |
| `/speed <0\|1\|2\|…>` | game speed (0 = pause) | admin |
| `/settings [set <key> <val>]` | view / change game rules | admin |
| `/admin add\|remove\|list` | manage admins | superadmin |
| `/account export\|import` | migrate accounts between saves | superadmin |
| `/setupkey show\|regen` | manage the bootstrap key | superadmin |
| `/playerinfo [id]` `/players` `/diag` `/cmdline` | diagnostics | superadmin |
| `/probe <tag>` | send a UI-layer probe and print every client's report | superadmin |

Ranks: `guest < player < admin < superadmin`.

The setup key is what turns the **first** account into a superadmin. It is **never
printed**: `print()` from the Simulation layer is mirrored to every connected
client's debug log, so there is no safe moment to print a secret.

**Recommended — inject it through GameSettings** (verified on Linux/Wine, game 1.0.18485):

```
DesyncedServer.exe save.desynced … -GameSettings="{ ..., 'CmdServerMod_setupkey': '<your-key>' }"
```

then `/register <pw> <pw> <your-key>` in game.

> ⚠️ Custom GameSettings keys are not visible on every build/platform. Check the boot
> log for `Setup key loaded from GameSettings (CmdServerMod_setupkey)`. If that line is
> missing, the key did not reach the mod — use the console method below.

**Fallback — set it from the operator console** (requires `ENABLE_LUA_DEBUGGER = true`
in `data/main.lua` + the `-moddev` launch flag; the debugger binds 127.0.0.1 only):

```
tools/console.sh --setkey '<your-key>'
```

If you do neither, a random key is generated and stored in the save — but it is
never printed, so the console method is then the only way to read it.

> ⚠️ **`-SetupKey=<key>` on the command line does NOT work.** `Game.GetCommandLineArguments()`
> is a UI-only API and throws when called from the Simulation layer (verified on a live
> dedicated server, 2026-10-07). Use GameSettings instead. Same for `-CmdServerMod_Diag` —
> use `'CmdServerMod_diag': '1'` in GameSettings.

### Server launch flags

- ✅ `-logsteam -moddev -log`
- ✅ `-NOSTEAM` is required when a Steam client is running on the same machine: the
  server's SteamWorks init fails and any client connecting then crashes the server
  (ACCESS_VIOLATION, verified 2026-10-10). It works fine; it only keeps the server out
  of the Steam server list.

### Log visibility (verified live, 2026-10-07)

`print()` from the Simulation layer is mirrored to **every connected client's debug
log** — players who open the in-game debug console can read all command inputs and
results. The private *chat* reply is not affected (that goes point-to-point through
`Action.RunUI`), and genuinely confidential output (`/account export`,
`/setupkey show|regen`) never goes through `print` at all.

If you do not want ordinary command input/output to be visible to players, set
`LOG_COMMANDS` / `LOG_RESULTS` / `LOG_CHAT` to `false` near the top of `data/main.lua`.

### Known limitations

- Accounts are keyed by **player display name**. The engine does not expose a
  stable identity (no SteamID), so automatic login cannot be made safe; players
  are required to `/login` on every connection (`AUTO_LOGIN = false`).
- `Game.KickPlayer` is documented as *"only available to the host of a locally
  running server"*; on a dedicated server it may have no effect. The mod reports
  that honestly instead of pretending success.
- `/settings set` only accepts runtime-safe keys. World-generation keys
  (`seed`, `elevation_params_*`, `blight_threshold`, …) are refused because
  changing them after the game has started breaks the game or desyncs clients.

---

## 中文

一个专为 Desynced **专用服务器**打造的服务端命令台与账号权限系统：
把玩家聊天与指令记录到服务器后台，并提供带密码的权限体系与管理指令。

### 核心特性

- **服务端监控**：玩家对话与指令实时打印到专用服务器控制台。
- **账号系统**：`/register` + `/login`，密码哈希存储；未登录玩家仍可游玩，权限最低。
- **权威执行**：指令全部在服务端校验。指令通道用 `Action.SendFromPlayer` →
  `PlayerAction`，**player id 由引擎提供，客户端无法冒充**。
- **私密聊天回复**：聊天回复只通过 `Action.RunUI` + `Chat.Text` 送回指令发起者本人；
  普通指令的输入/输出同时会进 `print()`（除非关掉 `LOG_COMMANDS`/`LOG_RESULTS`），
  真正的机密内容则永远不进。
- **机密不外泄**：`/account export` 与 `/setupkey show` 绝不走 `print`
  （`print` 会同步到所有客户端调试日志）。
- **暂停兼容**：初始化是幂等的，并且在指令入口也会兜底调用，
  所以即使模拟暂停、`OnTick` 不触发也能正常工作。
- **不拖垮引擎**：`MapMsg.OnTick` 整体包了 `pcall`，模组出错绝不影响服务器。

### 指令

| 指令 | 说明 | 所需权限 |
| :--- | :--- | :--- |
| `/help` `/ping` | 指令列表 / 探活 | 0 访客 |
| `/register <密码> <密码> [密钥]` | 注册（带 setup key 即为超管） | 访客 |
| `/login <密码>` | 登录 | 访客 |
| `/whoami` | 查看账号信息 | 访客 |
| `/changepass <旧> <新>` | 改密码 | player |
| `/kick <名字> [ban]` | 踢人 / 封禁 | admin |
| `/speed <0\|1\|2\|…>` | 游戏速度（0 = 暂停） | admin |
| `/settings [set <键> <值>]` | 查看 / 修改游戏规则 | admin |
| `/admin add\|remove\|list` | 管理管理员 | 超管 |
| `/account export\|import` | 跨存档迁移账号 | 超管 |
| `/setupkey show\|regen` | 管理引导密钥 | 超管 |
| `/playerinfo [id]` `/players` `/diag` `/cmdline` | 诊断 | 超管 |
| `/probe <tag>` | 发送 UI 层探针并汇总各客户端回执 | 超管 |

权限等级：`guest < player < admin < superadmin`。

### 成为第一个超管

推荐把密钥写进 **GameSettings**（此路径下**密钥绝不会被打印**）：

```
DesyncedServer.exe save.desynced … -GameSettings="{ ... , 'CmdServerMod_setupkey': '你的密钥' }"
```

然后游戏内 `/register <密码> <密码> <你的密钥>`。

不加参数时模组会随机生成一个并存进存档，但**永不打印**（`print` 会同步到所有客户端日志）。
所以请务必用上面两种方式之一显式提供密钥；否则你没有任何途径读回它。

**备用方案：用运维控制台设定**（需在 `data/main.lua` 里把 `ENABLE_LUA_DEBUGGER` 改为
`true`，并带 `-moddev` 启动参数；调试器只绑 127.0.0.1）：

```
tools/console.sh --setkey '你的密钥'
```

> ⚠️ **命令行的 `-SetupKey=<密钥>` 是无效的**：`Game.GetCommandLineArguments()` 是
> UI 层专属 API，在 Simulation 层调用会抛错（2026-10-07 真实专用服务器实测）。
> 请改用 GameSettings。命令行开关 `-CmdServerMod_Diag` 同理，应写成
> `'CmdServerMod_diag': '1'`。

### 服务器启动参数

- ✅ `-logsteam -moddev -log`
- ✅ 本机同时开着 Steam 客户端时**必须**用 `-NOSTEAM`：否则服务端 SteamWorks 初始化失败，
  任何客户端连入都会让服务端 ACCESS_VIOLATION 崩溃（2026-10-10 实测）。
  它本身工作正常，只是服务器不会出现在 Steam 服务器列表里。

### 日志可见性（2026-10-07 真实联机实测）

Simulation 层的 `print()` 会同步到**所有在线客户端的调试日志** —— 玩家打开游戏内调试台
就能看到彼此的指令输入与输出。**聊天栏里的私密回复不受影响**（那部分走 `Action.RunUI`
点对点投递），真正机密的内容（`/account export`、`/setupkey show|regen`）也从不经过 `print`。

如果你不希望普通指令的输入/输出被玩家看到，把 `data/main.lua` 顶部的
`LOG_COMMANDS` / `LOG_RESULTS` / `LOG_CHAT` 改成 `false`。

### 已知限制

- 账号以**玩家显示名**为键。引擎没有暴露稳定身份（无 SteamID），
  因此自动登录无法做到安全，默认要求每次连接手动 `/login`（`AUTO_LOGIN = false`）。
- `Game.KickPlayer` 文档限定「仅本地会话的 host 可用」，专用服务器上可能无效；
  模组会如实回报，不再谎报成功。
- `/settings set` 只接受运行期安全的键；世界生成类键（`seed`、
  `elevation_params_*`、`blight_threshold` 等）会被拒绝 —— 开局后改它们会让
  游戏崩溃或客户端不同步。

---

## ⚠️ version_code 与模组同步（改代码前必读）

Desynced 的专用服务器会**把自己的模组同步给连入的客户端** —— 客户端即使一个模组
都没装也能进服，因为服务器会把 mod 上传给它。

判断「要不要重新上传」的唯一依据是 `def.json` 里的 **`version_code`**：

| 情形 | 引擎行为 |
| :--- | :--- |
| `version_code` 与客户端已有的不同 | 服务器把自己的 mod 上传给客户端 |
| 客户端根本没有这个 mod | 同样由服务器上传 |
| **`version_code` 相同、但实际代码不同** | 客户端报「**运行代码不一致**」，并把玩家**卡回主菜单**（进不去游戏） |

Lua 没有编译器指纹，引擎只能信 `version_code`。因此：

> ### 🔴 任何对 `data/` 或 `ui/` 的改动，都必须同时提升 `def.json` 的 `version_code`（建议 `version_name` 一起改）。
> 否则已经持有同号版本的玩家会被踢回主菜单。

仓库提供了一个 `pre-commit` 钩子自动拦截这种提交：

```sh
cp tools/pre-commit-version-code.sh .git/hooks/pre-commit && chmod +x .git/hooks/pre-commit
```

（`tools/` 属于开发工作区，不在模组仓库内；如果你只在模组仓库里工作，
把该脚本内容直接放进 `.git/hooks/pre-commit` 即可。`tools/check.sh` 里还有一条
历史审计，会列出所有「改了代码却没升版本号」的提交。）

---

## Project structure

- `data/main.lua` — core logic (Simulation layer)
- `ui/main.lua` — UI interceptor, forwards input as a player action
- `def.json` — mod definition
- `AI_RULES.md` — guidelines for AI contributors
- `startServer.ps1` / `startServer.bat` — **not part of the mod**; these were the
  dedicated server's launcher scripts carried in during the v1.8.0 recovery.
  (`startServer.bat` is known-broken — see the recovery notes.)

**Author**: jingyingruodi (镜影若滴) · **License**: MIT
