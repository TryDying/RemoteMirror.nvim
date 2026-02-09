local path = require("remote_mirror.path")
local runner = require("remote_mirror.runner")
local state = require("remote_mirror.state")
local sync = require("remote_mirror.sync")
local util = require("remote_mirror.util")

local uv = vim.uv or vim.loop

local M = {
  _setup_done = false,
  ssh_args = { "-o", "BatchMode=yes", "-o", "ConnectTimeout=5" },

  -- Backwards compatible command aliases (RemoteConnect/RemoteEdit/...) are kept
  -- but not exposed by default to avoid user confusion.
  enable_legacy_commands = false,

  -- Pull strategy:
  -- - full: rsync entire project on connect (default)
  -- - lazy: only pull on demand (file/dir), suitable for huge repos
  pull_mode = "full",
  lazy_pull_mode = "dir", -- dir | file

  -- In lazy pull mode, build a placeholder file tree on connect so file explorers
  -- (coc-explorer, etc.) can see the full project structure without full content sync.
  lazy_index = true,

  -- Bidirectional sync means: pull remote changes + push local saves.
  -- When enabled, pushes will not overwrite newer remote files.
  bidirectional = true,

  -- Optional periodic pull (off by default)
  auto_pull = false,
  auto_pull_interval_ms = 5000,

  _auto_pull_timer = nil,
  _synced_dirs = {},
  _index_cache = nil,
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

local function merge_global_opts(opts)
  local g = vim.g
  local merged = {}

  -- globals (lowest precedence)
  if type(g.RMC_IgnoreFiles) == "table" then
    merged.ignore = g.RMC_IgnoreFiles
  end
  local use_gitignore = util.to_bool(g.RMC_UseGitignore)
  if use_gitignore ~= nil then
    merged.use_gitignore = use_gitignore
  end
  if g.RMC_MaxFileSize ~= nil then
    merged.max_file_size = g.RMC_MaxFileSize
  end
  if type(g.RMC_PullMode) == "string" then
    merged.pull_mode = g.RMC_PullMode
  end
  if type(g.RMC_LazyPullMode) == "string" then
    merged.lazy_pull_mode = g.RMC_LazyPullMode
  end
  local lazy_index = util.to_bool(g.RMC_LazyIndex)
  if lazy_index ~= nil then
    merged.lazy_index = lazy_index
  end
  local bidirectional = util.to_bool(g.RMC_Bidirectional)
  if bidirectional ~= nil then
    merged.bidirectional = bidirectional
  end
  local auto_pull = util.to_bool(g.RMC_AutoPull)
  if auto_pull ~= nil then
    merged.auto_pull = auto_pull
  end
  if type(g.RMC_AutoPullIntervalMs) == "number" then
    merged.auto_pull_interval_ms = g.RMC_AutoPullIntervalMs
  end

  local rsync_compress = util.to_bool(g.RMC_RsyncCompress)
  if rsync_compress ~= nil then
    merged.rsync_compress = rsync_compress
  end
  if g.RMC_RsyncBwlimit ~= nil then
    merged.rsync_bwlimit = g.RMC_RsyncBwlimit
  end
  local rsync_resume = util.to_bool(g.RMC_RsyncResume)
  if rsync_resume ~= nil then
    merged.rsync_resume = rsync_resume
  end
  local progress_ui = util.to_bool(g.RMC_ProgressUI)
  if progress_ui ~= nil then
    merged.progress_ui = progress_ui
  end

  -- existing knobs also configurable by globals
  if type(g.RMC_DebounceMs) == "number" then
    merged.debounce_ms = g.RMC_DebounceMs
  end
  local legacy = util.to_bool(g.RMC_EnableLegacyCommands)
  if legacy ~= nil then
    merged.enable_legacy_commands = legacy
  end

  -- setup() opts override globals
  for k, v in pairs(opts or {}) do
    merged[k] = v
  end
  return merged
end

local function stop_auto_pull()
  if M._auto_pull_timer then
    M._auto_pull_timer:stop()
    M._auto_pull_timer:close()
    M._auto_pull_timer = nil
  end
end

local function start_auto_pull(session)
  stop_auto_pull()
  if not M.auto_pull then
    return
  end
  if type(M.auto_pull_interval_ms) ~= "number" or M.auto_pull_interval_ms < 500 then
    return
  end

  M._auto_pull_timer = uv.new_timer()
  M._auto_pull_timer:start(
    M.auto_pull_interval_ms,
    M.auto_pull_interval_ms,
    vim.schedule_wrap(function()
      local active = state.ensure_session()
      if not active or active.target_id ~= session.target_id then
        stop_auto_pull()
        return
      end
      sync.pull_project(active, { exclude = M._modified_buffer_excludes(active) }, function(result)
        if result.code ~= 0 then
          return
        end
        vim.cmd("checktime")
      end)
    end)
  )
end

function M._modified_buffer_excludes(session, local_root)
  local excludes = {}
  if not session then
    return excludes
  end

  local prefix = local_root or session.project_root
  if not prefix then
    return excludes
  end
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(bufnr) and vim.bo[bufnr].modified then
      local name = vim.api.nvim_buf_get_name(bufnr)
      if name ~= "" and name:sub(1, #prefix) == prefix then
        local rel = name:sub(#prefix + 2)
        if rel and rel ~= "" then
          excludes[#excludes + 1] = rel
        end
      end
    end
  end

  return excludes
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

  local function open_after_pull()
    if vim.fn.filereadable(local_file) ~= 1 then
      local hint = ""
      if type(sync.max_file_size_bytes) == "number" and sync.max_file_size_bytes > 0 then
        hint = " (maybe skipped due to max file size)"
      end
      notify("pull did not create local file for " .. remote_abs .. hint, vim.log.levels.ERROR)
      return
    end
    vim.cmd("edit " .. vim.fn.fnameescape(local_file))
    set_buffer_metadata(vim.api.nvim_get_current_buf(), session, remote_abs)
    notify("pulled " .. remote_abs)
  end

  if M.pull_mode == "lazy" and M.lazy_pull_mode == "dir" then
    local remote_dir = vim.fn.fnamemodify(remote_abs, ":h")
    local local_dir = path.remote_to_local(session.rootfs, remote_dir)
    local key = session.target_id .. ":" .. remote_dir
    if not M._synced_dirs[key] then
      M._synced_dirs[key] = true
      sync.pull_dir(session, remote_dir, local_dir, { exclude = M._modified_buffer_excludes(session, local_dir) }, function(result)
        if result.code ~= 0 then
          M._synced_dirs[key] = nil
          notify("pull failed for dir " .. remote_dir .. "\n" .. (result.stderr or ""), vim.log.levels.ERROR)
          return
        end
        vim.cmd("checktime")
        open_after_pull()
      end)
      return
    end
  end

  sync.pull_file(session, remote_abs, local_file, function(result)
    if result.code ~= 0 then
      notify("pull failed for " .. remote_abs .. "\n" .. (result.stderr or ""), vim.log.levels.ERROR)
      return
    end
    vim.cmd("checktime")
    open_after_pull()
  end)
end

function M.pull(arg)
  local session = ensure_session()
  if not session then
    return
  end
  if not session.remote_root then
    notify("no remote_root in session; reconnect with :RemoteMirrorConnect {host} {remote_root}", vim.log.levels.ERROR)
    return
  end

  if not arg or arg == "" then
    sync.pull_project(session, { exclude = M._modified_buffer_excludes(session) }, function(result)
      if result.code ~= 0 then
        notify("pull failed\n" .. (result.stderr or ""), vim.log.levels.ERROR)
        return
      end
      vim.cmd("checktime")
      notify("pulled project")
    end)
    return
  end

  notify("usage: :RemoteMirrorPull (no args) or :RemoteMirrorPullDir {dir}", vim.log.levels.WARN)
end

function M.pull_dir(arg)
  if not arg or arg == "" then
    notify("usage: :RemoteMirrorPullDir {/abs/dir|rel/dir}", vim.log.levels.ERROR)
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
  local remote_dir = parsed.remote_abs
  local local_dir = path.remote_to_local(session.rootfs, remote_dir)
  sync.pull_dir(session, remote_dir, local_dir, { exclude = M._modified_buffer_excludes(session, local_dir) }, function(result)
    if result.code ~= 0 then
      notify("pull failed for dir " .. remote_dir .. "\n" .. (result.stderr or ""), vim.log.levels.ERROR)
      return
    end
    vim.cmd("checktime")
    notify("pulled dir " .. remote_dir)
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

  local s = sync.status and sync.status() or nil
  if type(s) == "table" then
    local extra = {
      "Sync: running=" .. tostring(s.running)
        .. ", queue="
        .. tostring(s.queue_len)
        .. ", pending_push="
        .. tostring(s.pending_push)
        .. ", op="
        .. tostring(s.current_op or "(none)"),
    }
    if type(s.running_for_ms) == "number" then
      extra[#extra + 1] = "Sync: running_for_ms=" .. tostring(s.running_for_ms)
    end
    if s.last_op ~= nil then
      extra[#extra + 1] = "Sync: last_op=" .. tostring(s.last_op) .. ", code=" .. tostring(s.last_op_code)
    end
    for i = 1, #extra do
      lines[#lines + 1] = extra[i]
    end
  end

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

    -- Session-scoped caches
    M._synced_dirs = {}
    M._index_cache = nil

    start_auto_pull(session)

    if M.pull_mode ~= "lazy" then
      sync.pull_project(session, { exclude = M._modified_buffer_excludes(session) }, function(sync_result)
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

        vim.cmd("checktime")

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
      return
    end

    if open_after then
      notify("connected (lazy pull; remote_root is file; using parent dir as project root)")
      open_remote(session, open_after)
    else
      notify(
        "connected to " .. session.host .. " (target " .. session.target_id .. "). lazy pull enabled.",
        vim.log.levels.INFO
      )
    end

    if M.lazy_index then
      M.index()
    end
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

local function split_lines_keep_empty(s)
  if s == nil then
    return {}
  end
  if s == "" then
    return { "" }
  end
  local out = vim.split(s, "\n", { plain = true })
  -- vim.system() and jobstart() may or may not include a trailing newline.
  -- Keep a single trailing empty line if present, but avoid duplicates.
  if #out > 1 and out[#out] == "" and out[#out - 1] == "" then
    while #out > 1 and out[#out] == "" and out[#out - 1] == "" do
      table.remove(out, #out)
    end
  end
  return out
end

function M.diff(arg)
  local session = ensure_session()
  if not session then
    return
  end

  local remote_abs = nil
  if arg and arg ~= "" then
    local parsed, err = parse_remote_target(arg, session)
    if not parsed then
      notify(err, vim.log.levels.ERROR)
      return
    end
    remote_abs = parsed.remote_abs
  else
    remote_abs = vim.b.remote_mirror_remote_abs
    if type(remote_abs) ~= "string" or remote_abs == "" then
      local local_name = vim.api.nvim_buf_get_name(0)
      if local_name ~= "" then
        remote_abs = path.local_to_remote(session.rootfs, local_name)
      end
    end
  end

  if type(remote_abs) ~= "string" or remote_abs == "" then
    notify("usage: :RemoteMirrorDiff {/abs/path|rel/path} (or run inside a remote_mirror buffer)", vim.log.levels.ERROR)
    return
  end

  local quoted_abs, err = path.posix_single_quote(remote_abs)
  if not quoted_abs then
    notify(err, vim.log.levels.ERROR)
    return
  end

  local script = "cat " .. quoted_abs
  runner.run("ssh", build_ssh_args(session.host, "sh", "-lc", script), {}, function(result)
    if result.code ~= 0 then
      notify("diff failed\n" .. (result.stderr or ""), vim.log.levels.ERROR)
      return
    end

    local local_buf = vim.api.nvim_get_current_buf()
    local local_ft = vim.bo[local_buf].filetype

    local remote_buf = vim.api.nvim_create_buf(false, true)
    vim.bo[remote_buf].buftype = "nofile"
    vim.bo[remote_buf].bufhidden = "wipe"
    vim.bo[remote_buf].swapfile = false
    vim.bo[remote_buf].modifiable = true
    vim.bo[remote_buf].filetype = local_ft
    vim.api.nvim_buf_set_name(remote_buf, "remote://" .. session.host .. remote_abs)
    vim.api.nvim_buf_set_lines(remote_buf, 0, -1, false, split_lines_keep_empty(result.stdout or ""))
    vim.bo[remote_buf].modifiable = false
    vim.bo[remote_buf].readonly = true

    vim.schedule(function()
      local local_win = vim.api.nvim_get_current_win()
      vim.cmd("vsplit")
      local remote_win = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(remote_win, remote_buf)

      vim.api.nvim_set_current_win(local_win)
      pcall(vim.cmd, "diffthis")
      vim.api.nvim_set_current_win(remote_win)
      pcall(vim.cmd, "diffthis")
    end)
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

local function on_buf_read_post(event)
  if M.pull_mode ~= "lazy" then
    return
  end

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

  if vim.bo[event.buf].modified then
    return
  end

  if vim.b[event.buf].remote_mirror_pulled_once then
    return
  end

  local st = uv.fs_stat(local_file)
  if not st or st.type ~= "file" then
    return
  end

  -- Heuristic: placeholder files created by lazy index are empty.
  -- We pull once on first open to hydrate real content.
  if st.size ~= 0 then
    return
  end

  local remote_abs = path.local_to_remote(session.rootfs, local_file)
  if not remote_abs then
    return
  end

  vim.b[event.buf].remote_mirror_pulled_once = true
  sync.pull_file(session, remote_abs, local_file, function(result)
    if result.code ~= 0 then
      notify("pull failed for " .. remote_abs .. "\n" .. (result.stderr or ""), vim.log.levels.ERROR)
      return
    end

    local st2 = uv.fs_stat(local_file)
    if
      st2
      and st2.type == "file"
      and st2.size == 0
      and type(sync.max_file_size_bytes) == "number"
      and sync.max_file_size_bytes > 0
      and type(result.stderr) == "string"
      and result.stderr ~= ""
    then
      local msg = result.stderr:lower()
      if msg:find("max%-size", 1, true) or msg:find("skipping", 1, true) then
        notify("file may be skipped due to max size: " .. remote_abs, vim.log.levels.WARN)
      end
    end

    vim.api.nvim_buf_call(event.buf, function()
      vim.cmd("checktime")
    end)
  end)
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

  vim.api.nvim_create_autocmd("BufReadPost", {
    group = group,
    callback = on_buf_read_post,
  })

  vim.api.nvim_create_autocmd("BufReadCmd", {
    group = group,
    pattern = "rssh://*",
    callback = function(event)
      M.edit(event.match)
    end,
  })
end

local function ensure_telescope()
  local ok, pickers = pcall(require, "telescope.pickers")
  if not ok then
    return nil
  end

  local finders = require("telescope.finders")
  local conf = require("telescope.config").values
  local actions = require("telescope.actions")
  local action_state = require("telescope.actions.state")
  return {
    pickers = pickers,
    finders = finders,
    conf = conf,
    actions = actions,
    action_state = action_state,
  }
end

local function materialize_placeholder_tree(session, paths)
  if not session or not session.project_root then
    return 0, 0
  end

  local created_dirs = 0
  local created_files = 0

  for _, rel in ipairs(paths or {}) do
    if type(rel) == "string" and rel ~= "" and rel ~= "." then
      if rel:sub(-1) == "/" then
        local dir = session.project_root .. "/" .. rel:sub(1, -2)
        if vim.fn.isdirectory(dir) ~= 1 then
          vim.fn.mkdir(dir, "p")
          created_dirs = created_dirs + 1
        end
      else
        local local_file = session.project_root .. "/" .. rel
        local parent = vim.fn.fnamemodify(local_file, ":h")
        if vim.fn.isdirectory(parent) ~= 1 then
          vim.fn.mkdir(parent, "p")
          created_dirs = created_dirs + 1
        end
        if vim.fn.filereadable(local_file) ~= 1 then
          local fd = uv.fs_open(local_file, "a", 420)
          if fd then
            uv.fs_close(fd)
            created_files = created_files + 1
          end
        end
      end
    end
  end

  return created_dirs, created_files
end

function M.index(cb)
  local session = ensure_session()
  if not session then
    return
  end

  notify("indexing remote tree (dry-run rsync)...")
  sync.list_project(session, function(result)
    if result.code ~= 0 then
      notify("index failed\n" .. (result.stderr or ""), vim.log.levels.ERROR)
      return
    end

    local dirs, files = materialize_placeholder_tree(session, result.paths)
    M._index_cache = { target_id = session.target_id, paths = result.paths }
    notify("index ready (" .. tostring(dirs) .. " dirs, " .. tostring(files) .. " files)")

    if cb then
      cb(result)
    end
  end)
end

function M.browse()
  local session = ensure_session()
  if not session then
    return
  end

  local function open_picker(items)
    local t = ensure_telescope()
    if t then
      t.pickers
        .new({}, {
          prompt_title = "RemoteMirror files",
          finder = t.finders.new_table({ results = items }),
          sorter = t.conf.generic_sorter({}),
          attach_mappings = function(prompt_bufnr)
            t.actions.select_default:replace(function()
              t.actions.close(prompt_bufnr)
              local entry = t.action_state.get_selected_entry()
              local choice = nil
              if type(entry) == "table" then
                choice = entry.value or entry[1]
              else
                choice = entry
              end
              if choice and choice ~= "" then
                M.edit(choice)
              end
            end)
            return true
          end,
        })
        :find()
      return
    end

    vim.ui.select(items, { prompt = "RemoteMirror files" }, function(choice)
      if choice and choice ~= "" then
        M.edit(choice)
      end
    end)
  end

  local function open_from_paths(paths)
    local items = {}
    for _, rel in ipairs(paths or {}) do
      if type(rel) == "string" and rel ~= "" and rel ~= "." and rel:sub(-1) ~= "/" then
        items[#items + 1] = rel
      end
    end
    open_picker(items)
  end

  if M._index_cache and M._index_cache.target_id == session.target_id and type(M._index_cache.paths) == "table" then
    open_from_paths(M._index_cache.paths)
    return
  end

  sync.list_project(session, function(result)
    if result.code ~= 0 then
      notify("browse failed\n" .. (result.stderr or ""), vim.log.levels.ERROR)
      return
    end
    M._index_cache = { target_id = session.target_id, paths = result.paths }
    open_from_paths(result.paths)
  end)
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

  vim.api.nvim_create_user_command("RemoteMirrorPull", function(opts)
    M.pull(opts.args)
  end, {
    nargs = "?",
    desc = "Pull remote project into local mirror",
  })

  vim.api.nvim_create_user_command("RemoteMirrorPullDir", function(opts)
    M.pull_dir(opts.args)
  end, {
    nargs = 1,
    complete = "file",
    desc = "Pull a remote directory subtree into local mirror",
  })

  vim.api.nvim_create_user_command("RemoteMirrorIndex", function()
    M.index()
  end, {
    nargs = 0,
    desc = "Index remote project tree (create placeholders in local mirror)",
  })

  vim.api.nvim_create_user_command("RemoteMirrorBrowse", function()
    M.browse()
  end, {
    nargs = 0,
    desc = "Browse remote project files (telescope if available)",
  })

  vim.api.nvim_create_user_command("RemoteMirrorDiff", function(opts)
    M.diff(opts.args)
  end, {
    nargs = "?",
    complete = "file",
    desc = "Diff local mirror against remote file content",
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
  opts = merge_global_opts(opts or {})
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

  if type(opts.pull_mode) == "string" then
    local s = opts.pull_mode:lower()
    if s == "full" or s == "lazy" then
      M.pull_mode = s
    end
  end

  if type(opts.lazy_pull_mode) == "string" then
    local s = opts.lazy_pull_mode:lower()
    if s == "dir" or s == "file" then
      M.lazy_pull_mode = s
    end
  end

  if type(opts.bidirectional) == "boolean" then
    M.bidirectional = opts.bidirectional
  end

  if type(opts.auto_pull) == "boolean" then
    M.auto_pull = opts.auto_pull
  end

  if type(opts.auto_pull_interval_ms) == "number" then
    M.auto_pull_interval_ms = opts.auto_pull_interval_ms
  end

  if type(opts.ignore) == "table" then
    local cleaned = {}
    for _, v in ipairs(opts.ignore) do
      if type(v) == "string" and v ~= "" then
        cleaned[#cleaned + 1] = v
      end
    end
    sync.set_ignore(cleaned)
  end

  if type(opts.use_gitignore) == "boolean" then
    sync.use_gitignore = opts.use_gitignore
  end

  if opts.max_file_size ~= nil then
    local bytes, err = util.parse_human_size(opts.max_file_size)
    if not bytes then
      notify("invalid max file size: " .. tostring(err), vim.log.levels.WARN)
    elseif bytes <= 0 then
      sync.max_file_size_bytes = 0
    else
      sync.max_file_size_bytes = bytes
    end
  end

  local rsync_compress = util.to_bool(opts.rsync_compress)
  if rsync_compress ~= nil then
    sync.rsync_compress = rsync_compress
  end
  if opts.rsync_bwlimit ~= nil then
    sync.rsync_bwlimit = opts.rsync_bwlimit
  end
  local rsync_resume = util.to_bool(opts.rsync_resume)
  if rsync_resume ~= nil then
    sync.rsync_resume = rsync_resume
  end
  local progress_ui = util.to_bool(opts.progress_ui)
  if progress_ui ~= nil then
    sync.progress_ui = progress_ui
  end

  sync.push_use_update = M.bidirectional

  create_commands()
  setup_autocmds()
  M._setup_done = true
end

return M
