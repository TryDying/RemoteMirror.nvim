local M = {}

local function call_cb(cb, result)
  if not cb then
    return
  end
  vim.schedule(function()
    cb(result)
  end)
end

function M.run(command, args, opts, cb)
  opts = opts or {}
  args = args or {}

  if vim.system then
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

  local job_opts = {
    cwd = opts.cwd,
    stdout_buffered = true,
    stderr_buffered = true,
    on_stdout = function(_, data)
      if data then
        stdout_chunks[#stdout_chunks + 1] = table.concat(data, "\n")
      end
    end,
    on_stderr = function(_, data)
      if data then
        stderr_chunks[#stderr_chunks + 1] = table.concat(data, "\n")
      end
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
