local path = require("remote_mirror.path")

local M = {
  current = nil,
}

local function state_dir()
  return vim.fn.stdpath("data") .. "/remote-mirror"
end

local function cache_base()
  return vim.fn.stdpath("cache") .. "/remote-mirror"
end

local function state_file()
  return state_dir() .. "/current.json"
end

local function mkdir_p(dir)
  vim.fn.mkdir(dir, "p")
end

function M.build_session(host, target_id)
  target_id = target_id or path.sanitize_target_id(host)
  return {
    host = host,
    target_id = target_id,
    remote_root = nil,
    root = cache_base() .. "/" .. target_id,
    rootfs = cache_base() .. "/" .. target_id .. "/rootfs",
  }
end

local function normalize_session(decoded)
  if type(decoded.remote_root) == "string" and decoded.remote_root ~= "" then
    decoded.remote_root = path.normalize_remote_root(decoded.remote_root)
  else
    decoded.remote_root = nil
  end
  return decoded
end

function M.set_current(session)
  M.current = session
  mkdir_p(session.rootfs)
  mkdir_p(state_dir())
  local ok, encoded = pcall(vim.json.encode, session)
  if ok and encoded then
    vim.fn.writefile({ encoded }, state_file())
  end
end

function M.get_current()
  return M.current
end

function M.load_current()
  if M.current then
    return M.current
  end

  local file = state_file()
  if vim.fn.filereadable(file) == 0 then
    return nil
  end

  local lines = vim.fn.readfile(file)
  local raw = table.concat(lines, "\n")
  if raw == "" then
    return nil
  end

  local ok, decoded = pcall(vim.json.decode, raw)
  if not ok or type(decoded) ~= "table" then
    return nil
  end

  decoded = normalize_session(decoded)

  if not decoded.host or not decoded.target_id then
    return nil
  end

  local session = M.build_session(decoded.host, decoded.target_id)
  session.remote_root = decoded.remote_root
  if session.remote_root then
    session.project_root = session.rootfs .. session.remote_root
  end
  M.current = session
  return M.current
end

function M.ensure_session()
  return M.get_current() or M.load_current()
end

function M.state_dir()
  return state_dir()
end

return M
