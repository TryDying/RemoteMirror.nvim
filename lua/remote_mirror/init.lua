local path = require("remote_mirror.path")
local runner = require("remote_mirror.runner")
local state = require("remote_mirror.state")
local sync = require("remote_mirror.sync")

local M = {
  _setup_done = false,
  ssh_args = { "-o", "BatchMode=yes", "-o", "ConnectTimeout=5" },

  -- Backwards compatible command aliases (RemoteConnect/RemoteEdit/...) are kept
  -- but not exposed by default to avoid user confusion.
  enable_legacy_commands = false,
}

local function build_ssh_args(...)
  local args = {}
  for _, v in ipairs(M.ssh_args or {}) do
    args[#args + 1] = v
  end
  local extra = { ... }
  for i = 1, #extra do
    args[#args + 1] = extra[i]
  end
  return args
end

local function notify(msg, level)
  vim.notify("remote_mirror: " .. msg, level or vim.log.levels.INFO)
end

local function ensure_session()
  local session = state.ensure_session()
  if not session then
    notify("no active session. run :RemoteMirrorConnect {host} {remote_root} first", vim.log.levels.WARN)
    return nil
  end
  return session
end

local function set_buffer_metadata(bufnr, session, remote_abs)
  vim.bo[bufnr].bufhidden = "hide"
  vim.b[bufnr].remote_mirror_remote_abs = remote_abs
  vim.b[bufnr].remote_mirror_host = session.host
  vim.b[bufnr].remote_mirror_local_rootfs = session.rootfs
  vim.b[bufnr].remote_mirror_target_id = session.target_id
end

local function open_remote(session, remote_abs)
  local local_file = path.remote_to_local(session.rootfs, remote_abs)

  if vim.fn.filereadable(local_file) == 1 then
    vim.cmd("edit " .. vim.fn.fnameescape(local_file))
    set_buffer_metadata(vim.api.nvim_get_current_buf(), session, remote_abs)
    return
  end

  sync.pull_file(session, remote_abs, local_file, function(result)
    if result.code ~= 0 then
      notify("pull failed for " .. remote_abs .. "\n" .. (result.stderr or ""), vim.log.levels.ERROR)
      return
    end
    vim.cmd("edit " .. vim.fn.fnameescape(local_file))
    set_buffer_metadata(vim.api.nvim_get_current_buf(), session, remote_abs)
    notify("pulled " .. remote_abs)
  end)
end

local function parse_remote_target(arg, session)
  local parsed, err = path.parse_remote_input(arg)
  if not parsed then
    return nil, err
  end

  if parsed.host and parsed.host ~= session.host then
    return nil, "host mismatch: active=" .. session.host .. ", input=" .. parsed.host
  end

  if parsed.input_type == "rel" then
    if not session.remote_root then
      return nil, "relative path requires remote_root (connect with :RemoteMirrorConnect {host} {remote_root})"
    end
    local joined, join_err = path.join_remote(session.remote_root, parsed.remote_rel)
    if not joined then
      return nil, join_err
    end
    parsed.remote_abs = joined
  end

  local ok, check_err = path.posix_single_quote(parsed.remote_abs)
  if not ok then
    return nil, check_err
  end

  return parsed
end

local function status_lines(session)
  local lines = {
    "Session: " .. session.target_id,
    "Host: " .. session.host,
    "Remote root: " .. (session.remote_root or "(none)"),
    "Project root: " .. (session.project_root or "(none)"),
    "Rootfs: " .. session.rootfs,
    "State: " .. state.state_dir(),
  }

  local bufnr = vim.api.nvim_get_current_buf()
  local local_name = vim.api.nvim_buf_get_name(bufnr)
  if local_name ~= "" then
    local remote_abs = path.local_to_remote(session.rootfs, local_name)
    if remote_abs then
      lines[#lines + 1] = "Current buffer mapping: " .. remote_abs
    end
  end

  return lines
end

function M.connect(host, remote_root, target_id)
  if not host or host == "" or not remote_root or remote_root == "" then
    notify("usage: :RemoteMirrorConnect {host} {remote_root} [target_id]", vim.log.levels.ERROR)
    return
  end

  if host:sub(1, 1) == "-" or host:find("%s") or host:find("%c") then
    notify("invalid host (must not start with '-' and must not contain whitespace/control chars)", vim.log.levels.ERROR)
    return
  end

  local quoted_input, quote_err = path.posix_single_quote(remote_root)
  if not quoted_input then
    notify("invalid remote_root: " .. tostring(quote_err), vim.log.levels.ERROR)
    return
  end

  local script = table.concat({
    "root=" .. quoted_input,
    "root=${root%/}; if test -z \"$root\"; then root=/; fi",
    "command -v rsync >/dev/null 2>&1",
    "command -v tar >/dev/null 2>&1",
    "if test -d \"$root\"; then echo DIR; exit 0; fi",
    "if test -f \"$root\"; then echo FILE; exit 0; fi",
    "echo MISSING",
    "echo \"root: $root\"",
    "echo \"user: $(id -un 2>/dev/null || whoami)\"",
    "parent=${root%/*}; if test -z \"$parent\"; then parent=/; fi",
    "echo \"parent: $parent\"",
    "ls -ld \"$parent\" 2>&1 || true",
    "ls -ld \"$root\" 2>&1 || true",
    "exit 3",
  }, "; ")

  runner.run("ssh", build_ssh_args(host, "sh", "-lc", script), {}, function(result)
    if result.code ~= 0 then
      local details = ""
      if result.stdout and result.stdout ~= "" then
        details = details .. "\nstdout:\n" .. result.stdout
      end
      if result.stderr and result.stderr ~= "" then
        details = details .. "\nstderr:\n" .. result.stderr
      end

      if result.stdout and result.stdout:match("MISSING") then
        notify(
          "connect failed: remote_root does not exist on remote (expected a directory). If you meant to open a file, use :RemoteMirrorEdit ..." .. details,
          vim.log.levels.ERROR
        )
        return
      end

      notify(
        "connect failed (exit " .. tostring(result.code) .. "): cannot validate ssh/rsync/tar/remote_root" .. details,
        vim.log.levels.ERROR
      )
      return
    end

    local kind = (result.stdout or ""):gsub("%s+$", "")
    local open_after = nil

    local chosen_root = remote_root
    if kind == "FILE" then
      open_after = remote_root
      chosen_root = vim.fn.fnamemodify(remote_root, ":h")
      if chosen_root == "." or chosen_root == "" then
        chosen_root = "/"
      end
    end

    local normalized_root, root_err = path.normalize_remote_root(chosen_root)
    if not normalized_root then
      notify("invalid remote_root: " .. tostring(root_err), vim.log.levels.ERROR)
      return
    end

    local session = state.build_session(host, target_id)
    session.remote_root = normalized_root
    session.project_root = path.remote_to_local(session.rootfs, normalized_root)

    state.set_current(session)
    vim.fn.mkdir(session.project_root, "p")
    vim.cmd("cd " .. vim.fn.fnameescape(session.project_root))

    sync.pull_project(session, function(sync_result)
      if sync_result.code ~= 0 then
        local details = ""
        if sync_result.stdout and sync_result.stdout ~= "" then
          details = details .. "\nstdout:\n" .. sync_result.stdout
        end
        if sync_result.stderr and sync_result.stderr ~= "" then
          details = details .. "\nstderr:\n" .. sync_result.stderr
        end
        notify("project sync failed" .. details, vim.log.levels.ERROR)
        return
      end

      if open_after then
        notify("connected (remote_root is file; using parent dir as project root)")
        open_remote(session, open_after)
      else
        notify(
          "connected to " .. session.host .. " (target " .. session.target_id .. "). project synced.",
          vim.log.levels.INFO
        )
      end
    end)
  end)
end

function M.edit(arg)
  if not arg or arg == "" then
    notify("usage: :RemoteMirrorEdit {/abs/path|rel/path|rssh://host//abs/path}", vim.log.levels.ERROR)
    return
  end

  local session = ensure_session()
  if not session then
    return
  end

  local parsed, err = parse_remote_target(arg, session)
  if not parsed then
    notify(err, vim.log.levels.ERROR)
    return
  end

  open_remote(session, parsed.remote_abs)
end

function M.status()
  local session = ensure_session()
  if not session then
    return
  end

  notify(table.concat(status_lines(session), "\n"))
end

function M.exec(cmdline)
  local session = ensure_session()
  if not session then
    return
  end

  if not cmdline or cmdline == "" then
    notify("usage: :RemoteMirrorExec {remote shell command}", vim.log.levels.ERROR)
    return
  end

  if not session.remote_root then
    notify("no remote_root in session; reconnect with :RemoteMirrorConnect {host} {remote_root}", vim.log.levels.ERROR)
    return
  end

  local quoted_root, err = path.posix_single_quote(session.remote_root)
  if not quoted_root then
    notify(err, vim.log.levels.ERROR)
    return
  end

  local script = "cd " .. quoted_root .. " && " .. cmdline
  runner.run("ssh", build_ssh_args(session.host, "sh", "-lc", script), {}, function(result)
    if result.code ~= 0 then
      notify("exec failed\n" .. (result.stderr or ""), vim.log.levels.ERROR)
      return
    end
    local out = result.stdout ~= "" and result.stdout or "(no output)"
    notify(out)
  end)
end

local function on_buf_write(event)
  local session = state.ensure_session()
  if not session then
    return
  end

  local local_file = vim.api.nvim_buf_get_name(event.buf)
  if local_file == "" then
    return
  end

  if local_file:sub(1, #session.rootfs) ~= session.rootfs then
    return
  end

  sync.enqueue_push(session, local_file)
end

local function on_buf_enter(event)
  local session = state.ensure_session()
  if not session then
    return
  end

  local local_file = vim.api.nvim_buf_get_name(event.buf)
  if local_file == "" then
    return
  end

  local remote_abs = path.local_to_remote(session.rootfs, local_file)
  if not remote_abs then
    return
  end

  set_buffer_metadata(event.buf, session, remote_abs)
end

local function setup_autocmds()
  local group = vim.api.nvim_create_augroup("RemoteMirror", { clear = true })

  vim.api.nvim_create_autocmd("BufWritePost", {
    group = group,
    callback = on_buf_write,
  })

  vim.api.nvim_create_autocmd({ "BufEnter", "BufNewFile" }, {
    group = group,
    callback = on_buf_enter,
  })

  vim.api.nvim_create_autocmd("BufReadCmd", {
    group = group,
    pattern = "rssh://*",
    callback = function(event)
      M.edit(event.match)
    end,
  })
end

local function create_commands()
  vim.api.nvim_create_user_command("RemoteMirrorConnect", function(opts)
    M.connect(opts.fargs[1], opts.fargs[2], opts.fargs[3])
  end, {
    nargs = "+",
    desc = "Connect remote mirror session",
  })

  vim.api.nvim_create_user_command("RemoteMirrorEdit", function(opts)
    M.edit(opts.args)
  end, {
    nargs = 1,
    complete = "file",
    desc = "Edit remote path through local mirror",
  })

  vim.api.nvim_create_user_command("RemoteMirrorStatus", function()
    M.status()
  end, {
    nargs = 0,
    desc = "Show current remote mirror status",
  })

  vim.api.nvim_create_user_command("RemoteMirrorExec", function(opts)
    M.exec(opts.args)
  end, {
    nargs = "+",
    desc = "Run a remote command over ssh",
  })

  if M.enable_legacy_commands then
    vim.api.nvim_create_user_command("RemoteConnect", function(opts)
      M.connect(opts.fargs[1], opts.fargs[2], opts.fargs[3])
    end, { nargs = "+", desc = "Alias of RemoteMirrorConnect" })

    vim.api.nvim_create_user_command("RemoteEdit", function(opts)
      M.edit(opts.args)
    end, { nargs = 1, complete = "file", desc = "Alias of RemoteMirrorEdit" })

    vim.api.nvim_create_user_command("RemoteStatus", function()
      M.status()
    end, { nargs = 0, desc = "Alias of RemoteMirrorStatus" })

    vim.api.nvim_create_user_command("RemoteExec", function(opts)
      M.exec(opts.args)
    end, { nargs = "+", desc = "Alias of RemoteMirrorExec" })
  end
end

function M.setup(opts)
  opts = opts or {}
  if M._setup_done then
    return
  end

  if type(opts.debounce_ms) == "number" and opts.debounce_ms > 0 then
    sync.debounce_ms = opts.debounce_ms
  end

  if type(opts.ssh_args) == "table" then
    local cleaned = {}
    for _, v in ipairs(opts.ssh_args) do
      if type(v) == "string" and v ~= "" then
        cleaned[#cleaned + 1] = v
      end
    end
    if #cleaned > 0 then
      M.ssh_args = cleaned
    end
  end

  if type(opts.enable_legacy_commands) == "boolean" then
    M.enable_legacy_commands = opts.enable_legacy_commands
  end

  if type(opts.ignore) == "table" then
    local cleaned = {}
    for _, v in ipairs(opts.ignore) do
      if type(v) == "string" and v ~= "" then
        cleaned[#cleaned + 1] = v
      end
    end
    if #cleaned > 0 then
      sync.ignore = cleaned
    end
  end

  if type(opts.use_gitignore) == "boolean" then
    sync.use_gitignore = opts.use_gitignore
  end

  create_commands()
  setup_autocmds()
  M._setup_done = true
end

return M
