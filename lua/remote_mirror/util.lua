local M = {}

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

function M.to_bool(v)
  if v == nil then
    return nil
  end
  if type(v) == "boolean" then
    return v
  end
  if type(v) == "number" then
    return v ~= 0
  end
  if type(v) == "string" then
    local s = trim(v):lower()
    if s == "1" or s == "true" or s == "yes" or s == "on" then
      return true
    end
    if s == "0" or s == "false" or s == "no" or s == "off" then
      return false
    end
  end
  return nil
end

-- Parse human readable size like: 50m, 2k, 10g (case-insensitive).
-- Returns bytes as a number, or nil, err.
-- Special values: "off" / "0" => 0 bytes (caller can treat as disabled).
function M.parse_human_size(v)
  if v == nil then
    return nil, "missing"
  end
  if type(v) == "number" then
    if v < 0 then
      return nil, "size must be >= 0"
    end
    return math.floor(v)
  end
  if type(v) ~= "string" then
    return nil, "size must be a string or number"
  end

  local s = trim(v):lower()
  if s == "off" or s == "disable" or s == "disabled" then
    return 0
  end

  local num, unit = s:match("^(%d+)%s*([kmgt]?)%s*b?$")
  if not num then
    return nil, "invalid size (expected like 50m, 2k, 10g)"
  end
  local n = tonumber(num)
  if not n or n < 0 then
    return nil, "invalid number"
  end

  local mul = 1
  if unit == "k" then
    mul = 1024
  elseif unit == "m" then
    mul = 1024 * 1024
  elseif unit == "g" then
    mul = 1024 * 1024 * 1024
  elseif unit == "t" then
    mul = 1024 * 1024 * 1024 * 1024
  end

  return n * mul
end

return M
