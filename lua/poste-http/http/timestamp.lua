local M = {}

-- Plausible epoch window (2000-01-01 .. 2100-01-01). Bare numeric tokens are
-- common as ids in JSON bodies, so anything outside this range is left alone.
local MIN_SECONDS = 946684800
local MAX_SECONDS = 4102444800
local TOKEN_BOUNDARY = "[%w_.%-]"

local function to_seconds(raw)
  local seconds
  if #raw == 10 then
    seconds = tonumber(raw)
  elseif #raw == 13 then
    seconds = math.floor(tonumber(raw) / 1000)
  else
    return nil
  end
  if not seconds or seconds < MIN_SECONDS or seconds > MAX_SECONDS then
    return nil
  end
  return seconds
end

--- Find an epoch timestamp token under a 0-based byte column.
--- @param line string
--- @param col integer
--- @return table|nil { raw, seconds, unit = "s"|"ms" }
function M.find_at(line, col)
  if type(line) ~= "string" or type(col) ~= "number" then return nil end

  local init = 1
  while true do
    local s, e = line:find("%d+", init)
    if not s then return nil end

    if col >= s - 1 and col < e then
      local before = s > 1 and line:sub(s - 1, s - 1) or ""
      local after = e < #line and line:sub(e + 1, e + 1) or ""
      if before:match(TOKEN_BOUNDARY) or after:match(TOKEN_BOUNDARY) then
        return nil
      end

      local raw = line:sub(s, e)
      local seconds = to_seconds(raw)
      if not seconds then return nil end
      return { raw = raw, seconds = seconds, unit = #raw == 13 and "ms" or "s" }
    end

    init = e + 1
  end
end

function M.format(seconds)
  return os.date("%Y-%m-%d %H:%M:%S", seconds)
end

function M.describe(ts)
  local unit = ts.unit == "ms" and "milliseconds" or "seconds"
  return {
    string.format("`%s` (%s since epoch)", ts.raw, unit),
    "",
    string.format("Local: `%s`", M.format(ts.seconds)),
  }
end

return M
