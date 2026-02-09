local M = {}

local function call_cb(cb, result)
  if not cb then
    return
  end
  vim.schedule(function()
    cb(result)
  end)
end

local function call_stream(cb, chunk)
  if not cb then
    return
  end
  if chunk == nil or chunk == "" then
    return
  end
  vim.schedule(function()
    cb(chunk)
  end)
end

function M.run(command, args, opts, cb)
  opts = opts or {}
  args = args or {}

  local wants_stream = (type(opts.on_stdout) == "function")
    or (type(opts.on_stderr) == "function")
    or (opts.stdout_buffered == false)
    or (opts.stderr_buffered == false)
    or (opts.force_jobstart == true)

  if vim.system and not wants_stream then
    local sys_opts = {
      cwd = opts.cwd,
      stdin = opts.stdin,
      text = true,
    }

    vim.system(vim.list_extend({ command }, args), sys_opts, vim.schedule_wrap(function(obj)
      call_cb(cb, {
        code = obj.code,
        stdout = obj.stdout or "",
        stderr = obj.stderr or "",
      })
    end))
    return
  end

  local stdout_chunks = {}
  local stderr_chunks = {}

  local function handle_stream(which, data)
    if type(data) ~= "table" then
      return
    end
    -- In unbuffered mode, Neovim signals EOF with {""}.
    if #data == 1 and data[1] == "" then
      return
    end

    local chunk = table.concat(data, "\n")
    if chunk == "" then
      return
    end

    if which == "stdout" then
      stdout_chunks[#stdout_chunks + 1] = chunk
      call_stream(opts.on_stdout, chunk)
      return
    end

    stderr_chunks[#stderr_chunks + 1] = chunk
    call_stream(opts.on_stderr, chunk)
  end

  local job_opts = {
    cwd = opts.cwd,
    stdout_buffered = opts.stdout_buffered ~= false,
    stderr_buffered = opts.stderr_buffered ~= false,
    on_stdout = function(_, data)
      handle_stream("stdout", data)
    end,
    on_stderr = function(_, data)
      handle_stream("stderr", data)
    end,
    on_exit = function(_, code)
      call_cb(cb, {
        code = code,
        stdout = table.concat(stdout_chunks, ""),
        stderr = table.concat(stderr_chunks, ""),
      })
    end,
  }

  local argv = vim.list_extend({ command }, args)
  local job_id = vim.fn.jobstart(argv, job_opts)
  if job_id <= 0 then
    call_cb(cb, {
      code = 1,
      stdout = "",
      stderr = "failed to spawn process: " .. command,
    })
  end
end

return M
