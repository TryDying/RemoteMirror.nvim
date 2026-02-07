# Agent Guide (remote_mirror)

This repository is a small Neovim plugin written in Lua.
Use this file as the operating manual for agentic coding inside this repo.

## Repo Facts

- Plugin name: `remote_mirror`
- Core goal: edit remote files through a local mirror synced with `rsync` over `ssh`.
- Code locations:
  - Runtime plugin loader: `plugin/remote_mirror.lua`
  - Lua modules: `lua/remote_mirror/*.lua`
  - Dev helper config: `.root/vimrc`
- CI/build tooling: none found (no `.github/workflows`, `Makefile`, `justfile`, `package.json`).
- Cursor/Copilot rules: none found (`.cursor/rules/`, `.cursorrules`, `.github/copilot-instructions.md`).

## Build / Lint / Test Commands

There is no configured build, lint, or test runner in this repo.

### Smoke checks (recommended)

Run Neovim with the repo on runtimepath:

```sh
nvim -u .root/vimrc
```

Headless load check (ensures the plugin loads and `setup()` does not error):

```sh
nvim --headless -u .root/vimrc \
  "+lua require('remote_mirror').setup()" \
  +qa
```

### Single test

Not applicable: there are no tests in-tree.

If you add tests later (suggestion, not present today), common Neovim plugin patterns are:

```sh
# Example only (requires adding plenary.nvim + test files)
nvim --headless -u NONE \
  "+set rtp+=. | set rtp+=path/to/plenary.nvim" \
  "+lua require('plenary.busted').run('tests')" \
  +qa
```

## Runtime Dependencies (for functional testing)

The plugin invokes external programs at runtime:

- `ssh` is used for `:RemoteMirrorExec`.
- `rsync` is used for pulling/pushing mirrored files.

Functional manual testing requires access to a reachable SSH host.

## Project Structure and Entry Points

- Public API: `lua/remote_mirror/init.lua` exports `setup()`, `connect()`, `edit()`, `status()`, `exec()`.
- Path and safety helpers: `lua/remote_mirror/path.lua`.
- External process runner: `lua/remote_mirror/runner.lua`.
- State persistence: `lua/remote_mirror/state.lua`.
- Sync queue + debounced pushes: `lua/remote_mirror/sync.lua`.

## User-Facing Commands

- `:RemoteMirrorConnect {host} {remote_root} [target_id]`
- `:RemoteMirrorEdit {/abs/path | rel/path | rssh://host//abs/path}`
- `:RemoteMirrorStatus`
- `:RemoteMirrorExec {remote shell command}`

Compatibility aliases also exist: `:RemoteConnect`, `:RemoteEdit`, `:RemoteStatus`, `:RemoteExec`.

## State and Cache Locations

- Mirror root: `stdpath('cache') .. '/remote-mirror/<target_id>/rootfs'`
- Session state: `stdpath('data') .. '/remote-mirror'` (current session JSON)

## Code Style (match existing code)

### Formatting

- Indent: 2 spaces.
- Strings: generally use double quotes. Use single quotes only when intentionally constructing POSIX single-quoted literals.
- Prefer small, readable functions with guard clauses and early returns.

### Naming

- Use `snake_case` for locals and helpers.
- Module table is `local M = { ... }`.
- Exported functions are `function M.name(...) ... end`.
- Helper functions are `local function helper(...) ... end`.

### Imports

- `require()` at top-of-file into locals:

```lua
local path = require("remote_mirror.path")
local runner = require("remote_mirror.runner")
```

- Do not mutate `package.path`.

### Error handling and user messaging

- Synchronous validation helpers return `nil, err` (string) on failure.
- Async/process helpers pass a result table to callbacks:
  - `{ code = number, stdout = string, stderr = string }` where `code == 0` means success.
- User-facing messages go through a small wrapper around `vim.notify` and include the `remote_mirror:` prefix.
- Avoid throwing Lua errors for user input; prefer validation + notify + return.

### Neovim API usage and scheduling

- When invoking callbacks that touch Neovim state/UI, schedule them (`vim.schedule` / `vim.schedule_wrap`).
- Prefer `vim.system` when available; fall back to `vim.fn.jobstart` as in `lua/remote_mirror/runner.lua`.
- For timers, use `local uv = vim.uv or vim.loop`.

## Security / Safety Constraints (do not regress)

This plugin deals with user-provided remote paths and executes remote commands.
Follow the existing safety posture:

- Never build local shell command strings to run on the local machine.
  - Use argv-style process execution (`runner.run(cmd, {args...}, ...)`).
- Remote-side command execution is intentionally done via:
  - `ssh host sh -lc "cd <quoted_root> && <cmdline>"`.
  - Keep quoting strict; do not remove `posix_single_quote` usage.
- Path rules in `lua/remote_mirror/path.lua`:
  - Reject NUL/newline in remote paths.
  - Reject `..` traversal in relative paths.
  - Require absolute remote roots starting with `/`.
- Rsync rules in `lua/remote_mirror/sync.lua`:
  - Keep `--protect-args`.
  - Ensure remote parent dirs via `--rsync-path=mkdir -p <quoted_dir> && rsync`.

## Manual Functional Test Checklist

When you change behavior, validate with an actual remote host:

1. Start Neovim: `nvim -u .root/vimrc`
2. Connect: `:RemoteMirrorConnect myhost /remote/project [target_id]`
3. Edit an absolute path: `:RemoteMirrorEdit /remote/project/path/to/file.lua`
4. Edit a relative path: `:RemoteMirrorEdit path/to/file.lua`
5. Save the buffer and confirm a debounced push occurs.
6. Run a remote command: `:RemoteMirrorExec ls -la`
7. Verify status: `:RemoteMirrorStatus`

## Contributing Notes for Agents

- Keep changes minimal and consistent with existing patterns; this is a small, security-sensitive codebase.
- Do not introduce new dependencies unless there is a clear need.
- If you add tooling (Stylua/Selene/tests), also add the documented commands here.
