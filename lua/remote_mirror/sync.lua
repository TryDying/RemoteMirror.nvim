local path = require("remote_mirror.path")
local runner = require("remote_mirror.runner")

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

local function build_project_sync_filters()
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
    session.host .. ":" .. remote_abs,
    local_file,
  }
  run_rsync(args, cb)
end

function M.pull_project(session, cb)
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

  local filters = build_project_sync_filters()
  for i = 1, #filters do
    args[#args + 1] = filters[i]
  end

  local src = session.host .. ":" .. session.remote_root .. "/"
  local dst = session.project_root .. "/"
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
    "--rsync-path=mkdir -p " .. quoted_dir .. " && rsync",
    local_file,
    session.host .. ":" .. remote_abs,
  }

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

return M
