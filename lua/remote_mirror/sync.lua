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

local function run_rsync(args, cb)
  enqueue_task(function(done)
    runner.run("rsync", args, {}, function(result)
      if cb then
        cb(result)
      end
      done(result)
    end)
  end)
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

  add_max_size(args)

  args[#args + 1] = session.host .. ":" .. remote_abs
  args[#args + 1] = local_file
  run_rsync(args, cb)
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

  add_max_size(args)
  add_pull_filters(args, opts)

  local src = session.host .. ":" .. session.remote_root .. "/"
  local dst = session.project_root .. "/"
  args[#args + 1] = src
  args[#args + 1] = dst

  run_rsync(args, cb)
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

  add_max_size(args)
  add_pull_filters(args, opts)

  local src = session.host .. ":" .. remote_dir_abs .. "/"
  local dst = local_dir .. "/"
  args[#args + 1] = src
  args[#args + 1] = dst

  run_rsync(args, cb)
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

  add_max_size(args)

  if M.push_use_update then
    args[#args + 1] = "--update"
  end

  args[#args + 1] = "--rsync-path=mkdir -p " .. quoted_dir .. " && rsync"
  args[#args + 1] = local_file
  args[#args + 1] = session.host .. ":" .. remote_abs

  run_rsync(args, cb)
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

  add_max_size(args)
  add_pull_filters(args, opts)

  args[#args + 1] = session.host .. ":" .. session.remote_root .. "/"
  args[#args + 1] = session.project_root .. "/"

  run_rsync(args, function(result)
    result.paths = split_lines(result.stdout)
    if cb then
      cb(result)
    end
  end)
end

return M
