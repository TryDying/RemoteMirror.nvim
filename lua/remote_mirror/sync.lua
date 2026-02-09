local path = require("remote_mirror.path")
local runner = require("remote_mirror.runner")
local util = require("remote_mirror.util")

local uv = vim.uv or vim.loop

local M = {
  pending_push = {},
  queue = {},
  running = false,
  debounce_ms = 400,
  timer = nil,

  -- Rsync tuning knobs (applied to pull/push operations).
  rsync_compress = false,
  rsync_bwlimit = nil, -- number|string

  -- When enabled, pull operations are resumable via a local partial-dir.
  -- This avoids leaving partially-updated files at their final path.
  rsync_resume = false,

  -- Lightweight progress UI (spinner) for long-running pull/index operations.
  progress_ui = true,

  -- Status fields (best-effort; for :RemoteMirrorStatus).
  current_op = nil,
  current_op_started_ms = nil,
  last_op = nil,
  last_op_code = nil,
  last_op_finished_ms = nil,

  -- Ignore rules for project sync (pull_project)
  -- NOTE: these are rsync exclude patterns (glob-like).
  required_ignore = {
    ".git/",
    ".root/",
    ".opencode/",
    ".sisyphus/",
  },
  ignore = {},
  use_gitignore = true,

  -- Maximum file size to transfer (bytes). 0/nil means disabled.
  -- Default: 50m
  max_file_size_bytes = 50 * 1024 * 1024,

  -- When enabled, pushes use --update (do not overwrite newer remote files).
  push_use_update = false,
}

local function list_copy(xs)
  local out = {}
  for i = 1, #xs do
    out[i] = xs[i]
  end
  return out
end

function M.set_ignore(extra)
  local combined = {}
  local seen = {}

  local function add(pat)
    if type(pat) ~= "string" then
      return
    end
    if pat == "" then
      return
    end
    if pat == ".gitignore" then
      return
    end
    if seen[pat] then
      return
    end
    seen[pat] = true
    combined[#combined + 1] = pat
  end

  for _, pat in ipairs(M.required_ignore or {}) do
    add(pat)
  end
  for _, pat in ipairs(extra or {}) do
    add(pat)
  end

  M.ignore = combined
end

local function ensure_parent(local_file)
  local parent = vim.fn.fnamemodify(local_file, ":h")
  vim.fn.mkdir(parent, "p")
end

local function notify(msg, level)
  vim.notify("remote_mirror: " .. msg, level or vim.log.levels.INFO)
end

local function now_ms()
  if uv and uv.hrtime then
    return math.floor(uv.hrtime() / 1000000)
  end
  -- Fallback for older environments.
  return math.floor((vim.fn.reltimefloat(vim.fn.reltime()) or 0) * 1000)
end

local progress_timer = nil
local progress_frame = 1
local progress_spinner = { "|", "/", "-", "\\" }
local progress_ui_ops = {
  pull_file = true,
  pull_dir = true,
  pull_project = true,
  list_project = true,
}

local rsync_progress_ops = {
  pull_file = true,
  pull_dir = true,
  pull_project = true,
}

local progress_buf = ""
local progress_last_echo_ms = 0
local progress_seen = false

local function sanitize_progress_line(s)
  if s == nil then
    return ""
  end
  s = tostring(s)
  -- Strip common ANSI escape sequences and remaining control chars.
  s = s:gsub("\27%[[0-9;]*[A-Za-z]", "")
  s = s:gsub("[\0\1-\8\11\12\14-\31\127]", "")
  return s
end

local function echo_progress(line)
  if not M.current_op then
    return
  end
  local now = now_ms()
  if now - progress_last_echo_ms < 120 then
    return
  end
  progress_last_echo_ms = now

  local q = #M.queue
  local extra = q > 0 and (" (queue " .. tostring(q) .. ")") or ""
  pcall(vim.api.nvim_echo, { { "remote_mirror: " .. M.current_op .. extra .. " " .. line } }, false, {})
end

local function progress_on_stderr_chunk(chunk)
  if not M.current_op then
    return
  end
  if chunk == nil or chunk == "" then
    return
  end

  progress_buf = progress_buf .. chunk
  if #progress_buf > 8192 then
    progress_buf = progress_buf:sub(-4096)
  end

  -- rsync progress tends to update a single line via \r.
  local last = progress_buf
  if last:find("\r", 1, true) then
    local parts = vim.split(last, "\r", { plain = true })
    last = parts[#parts] or ""
  end
  if last:find("\n", 1, true) then
    local parts = vim.split(last, "\n", { plain = true })
    last = parts[#parts] or ""
  end

  last = sanitize_progress_line(last):gsub("^%s+", ""):gsub("%s+$", "")
  if last == "" then
    return
  end

  progress_seen = true
  echo_progress(last)
  progress_buf = last
end

local function add_rsync_progress_args(args, op)
  if not M.progress_ui then
    return
  end
  if not rsync_progress_ops[op] then
    return
  end

  -- Note: progress output goes to stderr.
  args[#args + 1] = "--info=progress2"
  args[#args + 1] = "--human-readable"
end

local function start_progress_ui(op)
  if not M.progress_ui then
    return
  end
  if not progress_ui_ops[op] then
    return
  end
  if not progress_timer then
    progress_timer = uv.new_timer()
  end
  progress_frame = 1
  progress_timer:stop()
  progress_timer:start(0, 150, vim.schedule_wrap(function()
    if not M.current_op then
      progress_timer:stop()
      return
    end

    if rsync_progress_ops[M.current_op] and progress_seen then
      progress_timer:stop()
      return
    end

    local spin = progress_spinner[progress_frame]
    progress_frame = (progress_frame % #progress_spinner) + 1
    local q = #M.queue
    local extra = q > 0 and (" (queue " .. tostring(q) .. ")") or ""
    pcall(vim.api.nvim_echo, { { "remote_mirror: " .. M.current_op .. extra .. " " .. spin } }, false, {})
  end))
end

local function stop_progress_ui()
  if progress_timer then
    progress_timer:stop()
  end
end

local function add_common_rsync_args(args)
  if M.rsync_compress then
    args[#args + 1] = "-z"
  end

  local bw = M.rsync_bwlimit
  if type(bw) == "number" then
    if bw > 0 then
      args[#args + 1] = "--bwlimit=" .. tostring(math.floor(bw))
    end
    return
  end
  if type(bw) == "string" then
    local s = bw:gsub("^%s+", ""):gsub("%s+$", "")
    local lower = s:lower()
    if s ~= "" and lower ~= "off" and lower ~= "0" and not s:find("%c") then
      args[#args + 1] = "--bwlimit=" .. s
    end
  end
end

local function add_pull_resume_args(args, session)
  if not M.rsync_resume then
    return
  end
  if not session or type(session.root) ~= "string" or session.root == "" then
    return
  end

  local partial_dir = session.root .. "/.rsync-partial"
  vim.fn.mkdir(partial_dir, "p")
  args[#args + 1] = "--partial"
  args[#args + 1] = "--partial-dir=" .. partial_dir
  args[#args + 1] = "--delay-updates"
end

local function run_next_task()
  if M.running then
    return
  end

  local task = table.remove(M.queue, 1)
  if not task then
    return
  end

  M.running = true
  task(function()
    M.running = false
    run_next_task()
  end)
end

local function enqueue_task(task)
  table.insert(M.queue, task)
  run_next_task()
end

local function run_rsync(args, op, runner_opts, cb)
  if type(runner_opts) == "function" and cb == nil then
    cb = runner_opts
    runner_opts = nil
  end
  runner_opts = runner_opts or {}
  runner_opts._use_rsync_progress = nil

  enqueue_task(function(done)
    M.current_op = op or "rsync"
    M.current_op_started_ms = now_ms()
    progress_buf = ""
    progress_last_echo_ms = 0
    progress_seen = false

    start_progress_ui(M.current_op)

    runner.run("rsync", args, runner_opts, function(result)
      stop_progress_ui()

      M.last_op = M.current_op
      M.last_op_code = result.code
      M.last_op_finished_ms = now_ms()
      M.current_op = nil
      M.current_op_started_ms = nil

      if cb then
        cb(result)
      end
      done(result)
    end)
  end)
end

function M.status()
  local pending = 0
  for _ in pairs(M.pending_push) do
    pending = pending + 1
  end
  local running_for_ms = nil
  if M.current_op_started_ms then
    running_for_ms = now_ms() - M.current_op_started_ms
  end
  return {
    running = M.running,
    queue_len = #M.queue,
    pending_push = pending,
    current_op = M.current_op,
    running_for_ms = running_for_ms,
    last_op = M.last_op,
    last_op_code = M.last_op_code,
    last_op_finished_ms = M.last_op_finished_ms,
  }
end

-- Forward declaration to allow helpers to reference it.
local build_project_sync_filters

local function add_max_size(args)
  local v = M.max_file_size_bytes
  if type(v) == "string" then
    local bytes = util.parse_human_size(v)
    v = bytes
  end
  if type(v) ~= "number" or v <= 0 then
    return
  end
  args[#args + 1] = "--max-size=" .. tostring(math.floor(v))
end

local function add_pull_filters(args, opts)
  local filters = build_project_sync_filters()
  for i = 1, #filters do
    args[#args + 1] = filters[i]
  end

  if opts and type(opts.exclude) == "table" then
    for _, pat in ipairs(opts.exclude) do
      if type(pat) == "string" and pat ~= "" then
        args[#args + 1] = "--exclude=" .. pat
      end
    end
  end
end

build_project_sync_filters = function()
  local args = {}

  -- Ensure .gitignore itself is always synced.
  args[#args + 1] = "--filter=+ .gitignore"

  -- Merge gitignore rules when present (rsync will look for .gitignore while scanning).
  if M.use_gitignore then
    args[#args + 1] = "--filter=:- .gitignore"
  end

  for _, pat in ipairs(M.ignore or {}) do
    if type(pat) == "string" and pat ~= "" and pat ~= ".gitignore" then
      args[#args + 1] = "--exclude=" .. pat
    end
  end

  return args
end

-- initialize ignore list with required patterns
M.ignore = list_copy(M.required_ignore)

local function flush_pushes(session)
  for local_file, _ in pairs(M.pending_push) do
    M.pending_push[local_file] = nil
    local remote_abs = path.local_to_remote(session.rootfs, local_file)
    if remote_abs then
      M.push_file(session, remote_abs, local_file, function(result)
        if result.code ~= 0 then
          M.pending_push[local_file] = true
          notify("push failed: " .. remote_abs .. "\n" .. (result.stderr or ""), vim.log.levels.ERROR)
        end
      end)
    end
  end
end

function M.pull_file(session, remote_abs, local_file, cb)
  ensure_parent(local_file)
  local args = {
    "--protect-args",
    "-a",
  }

  add_common_rsync_args(args)

  add_max_size(args)
  add_pull_resume_args(args, session)
  add_rsync_progress_args(args, "pull_file")

  args[#args + 1] = session.host .. ":" .. remote_abs
  args[#args + 1] = local_file

  local runner_opts = nil
  if M.progress_ui and rsync_progress_ops.pull_file then
    runner_opts = {
      stderr_buffered = false,
      on_stderr = progress_on_stderr_chunk,
      _use_rsync_progress = true,
    }
  end

  run_rsync(args, "pull_file", runner_opts, cb)
end

function M.pull_project(session, opts, cb)
  if type(opts) == "function" and cb == nil then
    cb = opts
    opts = nil
  end
  if not session or not session.remote_root or not session.project_root then
    if cb then
      cb({ code = 1, stdout = "", stderr = "missing session.remote_root/session.project_root" })
    end
    return
  end

  vim.fn.mkdir(session.project_root, "p")

  local args = {
    "--protect-args",
    "-a",
  }

  add_common_rsync_args(args)

  add_max_size(args)
  add_pull_resume_args(args, session)
  add_pull_filters(args, opts)
  add_rsync_progress_args(args, "pull_project")

  local src = session.host .. ":" .. session.remote_root .. "/"
  local dst = session.project_root .. "/"
  args[#args + 1] = src
  args[#args + 1] = dst

  local runner_opts = nil
  if M.progress_ui and rsync_progress_ops.pull_project then
    runner_opts = {
      stderr_buffered = false,
      on_stderr = progress_on_stderr_chunk,
      _use_rsync_progress = true,
    }
  end

  run_rsync(args, "pull_project", runner_opts, cb)
end

function M.pull_dir(session, remote_dir_abs, local_dir, opts, cb)
  if type(opts) == "function" and cb == nil then
    cb = opts
    opts = nil
  end
  if not session or not session.host or not remote_dir_abs or remote_dir_abs == "" or not local_dir or local_dir == "" then
    if cb then
      cb({ code = 1, stdout = "", stderr = "missing session/remote_dir_abs/local_dir" })
    end
    return
  end

  vim.fn.mkdir(local_dir, "p")

  local args = {
    "--protect-args",
    "-a",
  }

  add_common_rsync_args(args)

  add_max_size(args)
  add_pull_resume_args(args, session)
  add_pull_filters(args, opts)
  add_rsync_progress_args(args, "pull_dir")

  local src = session.host .. ":" .. remote_dir_abs .. "/"
  local dst = local_dir .. "/"
  args[#args + 1] = src
  args[#args + 1] = dst

  local runner_opts = nil
  if M.progress_ui and rsync_progress_ops.pull_dir then
    runner_opts = {
      stderr_buffered = false,
      on_stderr = progress_on_stderr_chunk,
      _use_rsync_progress = true,
    }
  end

  run_rsync(args, "pull_dir", runner_opts, cb)
end

function M.push_file(session, remote_abs, local_file, cb)
  local remote_dir = vim.fn.fnamemodify(remote_abs, ":h")
  local quoted_dir, err = path.posix_single_quote(remote_dir)
  if not quoted_dir then
    if cb then
      cb({ code = 1, stdout = "", stderr = err })
    end
    return
  end

  local args = {
    "--protect-args",
    "-a",
  }

  add_common_rsync_args(args)

  add_max_size(args)

  if M.rsync_resume then
    args[#args + 1] = "--partial"
    args[#args + 1] = "--partial-dir=.rsync-partial"
    args[#args + 1] = "--delay-updates"
  end

  if M.push_use_update then
    args[#args + 1] = "--update"
  end

  if M.rsync_resume then
    local quoted_partial_dir, partial_err = path.posix_single_quote(remote_dir .. "/.rsync-partial")
    if not quoted_partial_dir then
      if cb then
        cb({ code = 1, stdout = "", stderr = partial_err })
      end
      return
    end
    args[#args + 1] = "--rsync-path=mkdir -p " .. quoted_dir .. " " .. quoted_partial_dir .. " && rsync"
  else
    args[#args + 1] = "--rsync-path=mkdir -p " .. quoted_dir .. " && rsync"
  end
  args[#args + 1] = local_file
  args[#args + 1] = session.host .. ":" .. remote_abs

  run_rsync(args, "push_file", cb)
end

function M.enqueue_push(session, local_file)
  M.pending_push[local_file] = true

  if not M.timer then
    M.timer = uv.new_timer()
  end

  M.timer:stop()
  M.timer:start(M.debounce_ms, 0, vim.schedule_wrap(function()
    M.timer:stop()
    flush_pushes(session)
  end))
end

local function split_lines(s)
  local out = {}
  if not s or s == "" then
    return out
  end
  for line in s:gmatch("[^\r\n]+") do
    if line ~= "" then
      out[#out + 1] = line
    end
  end
  return out
end

-- List files/dirs that would be pulled by project sync without transferring.
-- Returns rsync stdout lines in `result.paths` (paths are relative to remote_root).
function M.list_project(session, opts, cb)
  if type(opts) == "function" and cb == nil then
    cb = opts
    opts = nil
  end
  if not session or not session.remote_root or not session.project_root then
    if cb then
      cb({ code = 1, stdout = "", stderr = "missing session.remote_root/session.project_root", paths = {} })
    end
    return
  end

  vim.fn.mkdir(session.project_root, "p")

  local args = {
    "--protect-args",
    "-a",
    "-n",
    "--no-motd",
    "--out-format=%n",
  }

  add_common_rsync_args(args)

  add_max_size(args)
  add_pull_filters(args, opts)

  args[#args + 1] = session.host .. ":" .. session.remote_root .. "/"
  args[#args + 1] = session.project_root .. "/"

  run_rsync(args, "list_project", function(result)
    result.paths = split_lines(result.stdout)
    if cb then
      cb(result)
    end
  end)
end

return M
