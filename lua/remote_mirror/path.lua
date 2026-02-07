local M = {}

local function ensure_no_nul_or_newline(value)
  if value:find("\0", 1, true) then
    return nil, "NUL bytes are not supported"
  end
  if value:find("\n", 1, true) then
    return nil, "newline is not supported in remote paths"
  end
  return true
end

local function trim_trailing_slash(p)
  if p == "/" then
    return p
  end
  return (p:gsub("/*$", ""))
end

local function has_parent_traversal(rel)
  for seg in rel:gmatch("[^/]+") do
    if seg == ".." then
      return true
    end
  end
  return false
end

function M.posix_single_quote(value)
  local ok, err = ensure_no_nul_or_newline(value)
  if not ok then
    return nil, err
  end

  return "'" .. value:gsub("'", "'\\''") .. "'"
end

function M.normalize_remote_root(remote_root)
  if type(remote_root) ~= "string" or remote_root == "" then
    return nil, "remote_root is required"
  end
  local ok, err = ensure_no_nul_or_newline(remote_root)
  if not ok then
    return nil, err
  end
  if remote_root:sub(1, 1) ~= "/" then
    return nil, "remote_root must be an absolute path"
  end
  return trim_trailing_slash(remote_root)
end

function M.join_remote(remote_root, rel)
  if type(rel) ~= "string" or rel == "" then
    return nil, "relative path is required"
  end
  local ok, err = ensure_no_nul_or_newline(rel)
  if not ok then
    return nil, err
  end
  if rel:sub(1, 1) == "/" then
    return rel
  end

  if has_parent_traversal(rel) then
    return nil, "relative paths containing '..' are not supported"
  end

  remote_root = trim_trailing_slash(remote_root)
  return remote_root .. "/" .. rel
end

function M.sanitize_target_id(host)
  local id = host:gsub("[^%w%._-]", "_")
  if id == "" then
    id = "default"
  end
  return id
end

function M.is_abs_remote_path(path)
  return type(path) == "string" and path:sub(1, 1) == "/"
end

function M.parse_remote_input(input)
  if input:sub(1, 8) == "rssh://" then
    local host, remote_abs = input:match("^rssh://([^/]+)//(.+)$")
    if not host or not remote_abs then
      return nil, "invalid URI, expected rssh://host//abs/path"
    end
    remote_abs = "/" .. remote_abs
    if not M.is_abs_remote_path(remote_abs) then
      return nil, "remote path must be absolute"
    end
    return {
      host = host,
      remote_abs = remote_abs,
      input_type = "uri",
    }
  end

  local ok, err = ensure_no_nul_or_newline(input)
  if not ok then
    return nil, err
  end

  if M.is_abs_remote_path(input) then
    return { remote_abs = input, input_type = "abs" }
  end

  return { remote_rel = input, input_type = "rel" }
end

function M.remote_to_local(rootfs, remote_abs)
  return rootfs .. remote_abs
end

function M.local_to_remote(rootfs, local_path)
  if type(local_path) ~= "string" or local_path == "" then
    return nil
  end

  local uv = vim.uv or vim.loop
  local real_rootfs = uv and uv.fs_realpath and uv.fs_realpath(rootfs) or rootfs
  local real_local = uv and uv.fs_realpath and uv.fs_realpath(local_path) or local_path
  if not real_rootfs or not real_local then
    return nil
  end

  if real_local == real_rootfs then
    return "/"
  end

  local prefix = real_rootfs
  if prefix:sub(-1) ~= "/" then
    prefix = prefix .. "/"
  end
  if real_local:sub(1, #prefix) ~= prefix then
    return nil
  end

  return "/" .. real_local:sub(#prefix + 1)
end

return M
