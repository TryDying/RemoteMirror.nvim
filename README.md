# remote_mirror

`remote_mirror` is a minimal Neovim plugin for editing remote files through a local mirror backed by `rsync` over `ssh`.

## Features

- Mirror root under: `stdpath('cache') .. '/remote-mirror/<target_id>/rootfs'`
- Session state under: `stdpath('data') .. '/remote-mirror'`
- Pseudo-root mapping:
  - Remote `/home/u/p/a.lua`
  - Local `<rootfs>/home/u/p/a.lua`
- Sync entire project on `:RemoteMirrorConnect` via rsync
- Open a remote file via `:RemoteMirrorEdit` (after project sync it should be local already; fallback pull still exists)
- Auto-push on `BufWritePost` with debounce and serialized rsync execution
- Optional URI input: `rssh://host//abs/path`

## Install

Place this repository in your `runtimepath` (or install with your plugin manager).

Then call setup:

```lua
require("remote_mirror").setup({
  debounce_ms = 400,
  -- By default we DO NOT expose legacy aliases (:RemoteConnect/:RemoteEdit/...)
  -- enable_legacy_commands = true,

  -- Ignore rules for project sync (rsync exclude patterns)
  -- These required ignores are ALWAYS applied:
  --   .git/  .root/  .opencode/  .sisyphus/
  -- `ignore` adds more patterns on top (union).
  -- ignore = { "build/" },
  -- use_gitignore = true,

  -- ssh_args defaults to key-based auth and a short timeout:
  -- { "-o", "BatchMode=yes", "-o", "ConnectTimeout=5" }
  -- ssh_args = { "-o", "BatchMode=yes", "-o", "ConnectTimeout=10" },
})
```

## Commands

- `:RemoteMirrorConnect {host} {remote_root} [target_id]` (remote_root should be a directory; if you pass a file path, it will connect to its parent dir and open that file)
- `:RemoteMirrorEdit {/abs/path | rel/path | rssh://host//abs/path}`
- `:RemoteMirrorStatus`
- `:RemoteMirrorExec {remote shell command}`

Legacy aliases (`:RemoteConnect`, `:RemoteEdit`, `:RemoteStatus`, `:RemoteExec`) are kept for backwards compatibility but disabled by default.

## Example

```vim
:RemoteMirrorConnect devbox /home/u/project
:RemoteMirrorEdit lua/main.lua
" Or: :RemoteMirrorEdit /home/u/project/lua/main.lua
```

After saving the buffer, the file is pushed back to `devbox` automatically.

## Notes

- `:RemoteMirrorConnect` validates connectivity by running `ssh` and checking that `rsync`, `tar`, and `remote_root` exist on the remote.
- The default `ssh_args` uses `BatchMode=yes` (no interactive password prompts). Set up SSH keys or override `ssh_args`.
- `rsync` is invoked with argument vectors (no local shell) and `--protect-args`.
- For push, remote parent directories are created using:
  - `--rsync-path=mkdir -p '<escaped-dir>' && rsync`
- Remote paths with NUL or newline are rejected.
