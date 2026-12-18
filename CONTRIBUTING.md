# Contributing to Command Console Mod

⚠️ **Before contributing**, please read [DEVELOPMENT.md](DEVELOPMENT.md) to understand the current architecture and limitations.

Thank you for your interest in contributing! This guide explains how to contribute code, report issues, and work with the project.

## Table of Contents

- [Code of Conduct](#code-of-conduct)
- [Getting Started](#getting-started)
- [Development Workflow](#development-workflow)
- [Code Style Guide](#code-style-guide)
- [Testing Requirements](#testing-requirements)
- [Submitting Changes](#submitting-changes)
- [AI-Assisted Development](#ai-assisted-development)

---

## Code of Conduct

- Be respectful and inclusive
- Provide constructive feedback
- Report security issues privately (don't open public issues for vulnerabilities)
- No harassment, discrimination, or hate speech

---

## Getting Started

### Prerequisites

- Desynced (version 1.0.17604 or later)
- Lua knowledge (not required but helpful)
- Git

### Setup

1. **Fork and Clone**:
   ```bash
   git clone https://github.com/your-username/CmdServerMod.git
   cd CmdServerMod
   ```

2. **Install mod for testing**:
   - Copy to Desynced mods folder (see README.md)
   - Enable in game mod list
   - Test with `/help`

3. **Read the docs**:
   - README.md (user perspective)
   - [DEVELOPMENT.md](DEVELOPMENT.md) (architecture overview)
   - EXTENSION_GUIDE.lua (code examples)

---

## Development Workflow

### Important Notes on Architecture

- ℹ️ Current implementation is **server-authoritative**: the UI layer only forwards,
  every permission/execution check happens on the server (`PlayerAction.CmdServerExec`).
- 🔴 **Do NOT implement** permission/admin features without fixing architecture first
- 💡 See [DEVELOPMENT.md](DEVELOPMENT.md) for details

### Branch Strategy

- **`main`**: Stable, released version (protected; do not push unreviewed work here)
- **`beta`**: pre-release branch — reviewed builds land here first
- feature/fix branches: branch off `beta`, merge back into `beta`

### Workflow Steps

1. **Create a branch from `beta`**:
   ```bash
   git checkout beta
   git pull origin beta
   git checkout -b feature/my-feature
   ```

2. **Make changes**:
   - Edit code
   - Test locally in game
   - Commit frequently with clear messages

3. **Commit messages** (format):
   ```
   type: short description

   Longer explanation if needed.
   References: issue #123
   ```

   Types: `feat`, `fix`, `docs`, `style`, `refactor`, `test`, `chore`

   Examples:
   ```
   feat: add /echo command for testing
   fix: filter command results correctly in multiplayer
   docs: update DEVELOPMENT.md architecture section
   ```

4. **Push and create PR**:
   ```bash
   git push origin feature/my-feature
   ```
   Then on GitHub: Create PR against the `beta` branch

5. **Review and merge**:
   - Wait for code review
   - Address feedback
   - Merge to `beta`

6. **Release** (maintainers only):
   - Merge `beta` → `main` (only after a clean pre-release review)
   - Tag version: `v1.10.6`
   - Update `def.json` version_code

---

## Code Style Guide

### Lua Formatting

**Indentation**: 2 spaces (NOT tabs)

```lua
-- Good
local function my_function()
    if condition then
        do_something()
    end
end

-- Bad (4 spaces or tabs)
local function my_function()
    if condition then
        do_something()
    end
end
```

**Naming Conventions**:
- Functions: `snake_case`
- Variables: `snake_case`
- Constants: `UPPER_CASE`
- Classes/tables: `PascalCase` (if applicable)

```lua
local command_count = 0
local BUFFER_SIZE = 1024

local function execute_command(text, p_id)
    -- 指令是 execute_command 里的 if cmd == "..." 分支，没有 register_command
end
```

**Line Length**: Keep under 100 characters when possible

**Comments**:
- Use `--` for single line comments
- Use `--[[...]]` for multi-line
- Comment WHY, not WHAT (code shows what)

```lua
-- Good: explains the intent
-- Only admins may change the game speed
if not rank_at_least(p_id, "admin") then
    return "Access denied. Admin+ only."
end

-- Bad: just repeats code
-- Deny when not admin
if not rank_at_least(p_id, "admin") then
    return "Access denied. Admin+ only."
end
```

**Spacing**:
```lua
-- Good
local x = 1
local function foo(a, b)
    return a + b
end

-- Bad
local x=1
local function foo(a,b)
    return a+b
end
```

### File Structure

```lua
-- ============================================================================
-- Section header
-- ============================================================================

-- 没有全局 config 表；常量直接写在文件顶部
local state = { ... }

-- Helper functions
local function helper1() ... end
local function helper2() ... end

-- Main logic
local function main_function() ... end

-- Initialization
print("[CmdServerMod] Loading...")
```

### Error Handling

Always wrap risky operations:

```lua
-- Good
local success, result = pcall(function()
    return Map.GetSettings()
end)

if not success then
    output_to_chat("Error: " .. tostring(result))
    return
end

-- Use result safely...

-- Bad
local result = Map.GetSettings()  -- Could crash!
return result.some_property       -- Unsafe
```

---

## Testing Requirements

### Manual Testing Checklist

Before submitting a PR, test:

- [ ] **Single-player game**:
  - [ ] Command executes without errors
  - [ ] Output appears in chat
  - [ ] Normal chat still works

- [ ] **Multiplayer game** (2+ players):
  - [ ] Player A executes command
  - [ ] Only Player A sees result in chat
  - [ ] Player B does NOT see the command result
  - [ ] Normal chat is visible to everyone
  - [ ] No chat lag or crashes

- [ ] **Edge cases**:
  - [ ] Invalid command: `/invalidcmd` → Shows error
  - [ ] Wrong arguments: `/settings foo bar` → Shows help
  - [ ] Empty arguments: `/help` → Shows command list
  - [ ] Long output: `/settings` on large map → All text visible
  - [ ] Special characters: `/test é 中文` → Handles correctly

### Debug Logging

There is **no `config` table** in this mod. Logging is controlled by the flags near the
top of `data/main.lua`:

```lua
local LOG_COMMANDS = true   -- print every command line  ([COMMAND])
local LOG_RESULTS  = true   -- print every command result ([RESULT])
local LOG_CHAT     = true   -- print player chat
```

⚠️ All of these go through `print()`, which the engine mirrors to **every connected
client's debug console**. Confidential output (setup key, `/account export`) never uses
this path regardless of the flags.

Check the server log for:
- `[CmdServerMod]` - module load / boot
- `[COMMAND]` - command input line
- `[RESULT]`  - command result
- `[SYSTEM]` `[JOIN]` `[HEARTBEAT]` `[AUTORUN]` `[SECRET]` - other event tags
- `[CmdServerMod-UI]` - UI-layer forwarding

### Performance Testing

- [ ] Running mod does not cause noticeable lag
- [ ] Chat messages appear immediately (< 100ms)
- [ ] No memory leaks (check memory use after 1 hour gameplay)

---

## Submitting Changes

### PR Guidelines

**Title format**:
```
[feature/fix] Short description
```

Examples:
```
[feature] Add /echo command
[fix] Filter command results in multiplayer
[docs] Update API documentation
```

**Description template**:
```markdown
## Description
What does this PR do?

## Motivation
Why is this change needed?

## Testing
- [x] Tested in single-player
- [x] Tested in multiplayer (2 players)
- [x] No console errors
- [x] Command output correct

## Related Issues
Closes #123
```

**Code Review Checklist**:
- [ ] Code follows style guide
- [ ] No hardcoded values (put constants at the top of the file — there is no `config` table)
- [ ] Error handling included
- [ ] Comments explain complex logic
- [ ] No commented-out code left
- [ ] Tests pass
- [ ] Docs updated if needed

---

## AI-Assisted Development

This project welcomes AI-assisted development (using GitHub Copilot, ChatGPT, Claude, etc.).

### Guidelines for AI-Generated Code

1. **Label AI code**:
   ```lua
   -- generated with AI: GitHub Copilot [description of what was generated]
   local function foo()
       ...
   end
   -- /generated
   ```

2. **Always review**:
   - Don't accept AI code without reading it
   - Verify it matches style guide
   - Check for edge cases AI might miss
   - Test thoroughly

3. **Document assumptions**:
   ```lua
   -- AI generated this; Game.IsLocalPlayer is a UI-only API and throws in the Simulation layer
   ```

4. **Security review**:
   - Check for injection vulnerabilities
   - Verify no data is exposed unintentionally
   - Ensure multiplayer safety (no player-crossing logic)

5. **Use AI for**:
   - Boilerplate code (repetitive patterns)
   - Documentation (drafting comments)
   - Test cases (edge case ideas)
   - Refactoring suggestions (but review carefully!)

6. **Don't use AI for**:
   - Core game logic without full review
   - Security-sensitive code without expert review
   - Features you don't understand yet

### Example AI Disclosure

```markdown
## AI Assistance Used

- ChatGPT (GPT-4): Generated error handling pattern for command parser
  - Reviewed for: correctness, style compliance, edge cases
  - Modifications: Changed error message format to match project style
```

---

## Reporting Issues

### Bug Reports

Please include:
- **Desynced version**: (e.g., 1.0.17604)
- **Mod version**: (from def.json)
- **Steps to reproduce**: Clear, numbered steps
- **Expected vs actual**: What should happen vs what did
- **Logs**: Game log excerpt (look for `[CmdServerMod]` lines)
- **Screenshots**: If visual issue

### Feature Requests

Please include:
- **Use case**: Why is this needed?
- **Expected behavior**: How would it work?
- **Alternatives**: Other ways to solve this?
- **Additional context**: Any relevant info

---

## Questions?

- **Documentation unclear?** Open an issue
- **Need help?** Start a Discussion
- **Found a bug?** Open an Issue
- **Have an idea?** Open a Discussion or Issue with `[feature-request]` tag

---

## License

By contributing, you agree your code will be licensed under MIT License.

Happy coding! 🚀
