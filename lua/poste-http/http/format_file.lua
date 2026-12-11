local M = {}

-- json_pretty lives in format/util (mixed-key-safe sort, control-char
-- escaping); this module used to carry a drifted copy that emitted raw
-- control bytes and crashed on mixed-type keys.
local format_util = require("poste-http.http.format.util")
local block_boundary = require("poste-http.http.block_boundary")

local function fix_json_commas(text)
  -- Insert missing commas before newlines followed by a key (")
  -- but not after {, [, :, ,, or at the start of the file
  return (text:gsub('([^}{%[%]:,])%s*\n%s*"', function(before)
    return before .. ',\n"'
  end))
end

--- A placeholder prefix that does not occur in `body`. The fixed
--- "__POSTE_VAR_" spelling collided with a body that already contained a
--- marker-shaped literal: the restore then swapped the user's text and the
--- variable. Picking a fresh prefix is deterministic and needs no state.
local function marker_prefix(body)
  local prefix = "__POSTE_VAR_"
  while body:find(prefix, 1, true) do
    prefix = "_" .. prefix
  end
  return prefix
end

--- Format one JSON payload, preserving `{{var}}` placeholders.
local function format_json_body(body)
  if not body or body == "" then return body end
  local trimmed = vim.trim(body)
  if trimmed:sub(1, 1) ~= "{" and trimmed:sub(1, 1) ~= "[" then return body end

  local prefix = marker_prefix(body)
  -- Replace {{var}} references with JSON-valid placeholders.
  -- Quoted (inside string): "{{var}}" → '"<prefix>Q_N__"'
  -- Unquoted (as value): {{var}} → '"<prefix>U_N__"'
  local quoted_ph = {}
  local unquoted_ph = {}
  local q_idx = 0
  local u_idx = 0
  local stripped = body:gsub('"{{.-}}"', function(m)
    q_idx = q_idx + 1
    table.insert(quoted_ph, m)
    return '"' .. prefix .. 'Q_' .. q_idx .. '__"'
  end)
  stripped = stripped:gsub("{{.-}}", function(m)
    u_idx = u_idx + 1
    table.insert(unquoted_ph, m)
    return '"' .. prefix .. 'U_' .. u_idx .. '__"'
  end)

  local ok, decoded = pcall(vim.json.decode, stripped)
  if not ok then
    -- Try to fix common JSON issues: missing commas
    local fixed = fix_json_commas(stripped)
    if fixed ~= stripped then
      ok, decoded = pcall(vim.json.decode, fixed)
    end
  end
  if not ok then return body end
  local formatted = format_util.json_pretty(decoded)

  -- Restore unquoted {{var}} first.
  for i, ph in ipairs(unquoted_ph) do
    formatted = formatted:gsub('"' .. prefix .. 'U_' .. i .. '__"', function() return ph end, 1)
  end
  -- Restore quoted {{var}}.
  for i, ph in ipairs(quoted_ph) do
    formatted = formatted:gsub('"' .. prefix .. 'Q_' .. i .. '__"', function() return ph end, 1)
  end
  return formatted
end

--- Does a `###` line start a real request block rather than sit inside a
--- body payload? The body can legitimately contain `### literal`; only a
--- separator followed (after blanks/comments/vars) by a request line is a
--- new block.
--- @param lines string[]
--- @param index number
local function starts_request_block(lines, index)
  if not block_boundary.is_separator(lines[index]) then return false end
  for j = index + 1, #lines do
    local t = vim.trim(lines[j])
    if block_boundary.is_separator(lines[j]) then
      -- Another separator wins the lookahead: this one is body payload.
      return false
    elseif t ~= "" and not t:match("^#") and not t:match("^@") then
      if t:match("^%u[%u%d_%-]*%s+%S") or t:match("^[Ss][Cc][Rr][Ii][Pp][Tt]%s*$") then
        return true
      end
      return false
    end
  end
  return false
end

function M.format(content)
  if not content or content == "" then return content end

  local lines = vim.split(content, "\n", { plain = true })
  local result = {}
  local i = 1
  local in_body = false
  local request_seen = false
  -- `>>> ... <<<` values are payload, not layout: they are appended as one
  -- unit and their internal blank lines must not be collapsed later.
  local multiline_ranges = {}

  local function append_multiline_variable(start_line, start_index)
    local block = { start_line }
    local j = start_index + 1
    while j <= #lines do
      block[#block + 1] = lines[j]
      if vim.trim(lines[j]):match("^<<<%s*$") then
        break
      end
      j = j + 1
    end
    multiline_ranges[#multiline_ranges + 1] = { #result + 1, #result + #block }
    table.insert(result, table.concat(block, "\n"))
    return j
  end

  while i <= #lines do
    local line = lines[i]
    local trimmed = vim.trim(line)

    if not in_body and block_boundary.is_separator(line) then
      if #result > 0 and result[#result] ~= "" then
        table.insert(result, "")
      end
      local name = block_boundary.request_name(line)
      if name then
        table.insert(result, "### " .. name)
      else
        table.insert(result, "###")
      end
      request_seen = false
      i = i + 1
    elseif not in_body and trimmed:match("^@") then
      local name, value = trimmed:match("^@(%S+)%s*=%s*(.*)")
      if not name then
        name, value = trimmed:match("^@(%S+)%s+(.+)")
      end
      -- The grammar's multiline opener is the single token `=>>>`; older
      -- prose also spells it `>>>` after the `=`. Accept the value as it is
      -- parsed in both spellings.
      if name and value and value:match("^>>>%s*$") then
        local last = append_multiline_variable(line, i)
        i = last + 1
      elseif name and value then
        if value == "" then
          table.insert(result, "@" .. name .. " =")
        else
          table.insert(result, "@" .. name .. " = " .. value)
        end
      else
        table.insert(result, line)
      end
      i = i + 1
    elseif not in_body and trimmed:match("^[A-Z]+%s+%S") and not trimmed:match("^[%w%-]+%s*:") then
      local method = trimmed:match("^(%S+)")
      local rest = trimmed:match("^%S+%s+(.+)")
      if method and rest then
        table.insert(result, method .. " " .. rest)
      else
        table.insert(result, trimmed)
      end
      request_seen = true
      i = i + 1
    elseif not in_body and trimmed:match("^[%w%-]+%s*:") and not block_boundary.is_separator(line) then
      local key, value = trimmed:match("^([^:]+):%s*(.*)")
      if key then
        table.insert(result, vim.trim(key) .. ": " .. vim.trim(value))
      else
        table.insert(result, line)
      end
      i = i + 1
    elseif trimmed == "" then
      -- A blank line after the request line starts the body; inside it,
      -- blank lines are payload and must survive verbatim.
      if in_body then
        table.insert(result, line)
      elseif request_seen and #result > 0 and result[#result] ~= "" then
        table.insert(result, "")
        in_body = true
      elseif #result > 0 and result[#result] ~= "" then
        table.insert(result, "")
      end
      i = i + 1
    elseif not in_body and trimmed:match("^#") then
      table.insert(result, line)
      i = i + 1
    elseif not in_body and trimmed:match("^[<>]%s+{%%") then
      -- Ensure blank line before script block
      if #result > 0 and result[#result] ~= "" then
        table.insert(result, "")
      end
      -- Collect entire pre/post script block
      local script_lines = { line }
      i = i + 1
      while i <= #lines do
        local sl = lines[i]
        table.insert(script_lines, sl)
        i = i + 1
        if vim.trim(sl):match("^%%}") then break end
      end
      table.insert(result, table.concat(script_lines, "\n"))
    else
      local body_lines = {}
      while i <= #lines do
        local bl = lines[i]
        -- Body ends at a real block separator; everything before it is
        -- payload, even when a line starts with `#`, `@` or `###`.
        if starts_request_block(lines, i) then
          break
        end
        table.insert(body_lines, bl)
        i = i + 1
      end
      local body = table.concat(body_lines, "\n")
      body = body:gsub("^\n+", "")
      body = format_json_body(body)
      -- Block rows own the separation from the next `###`. Keeping trailing
      -- blanks in the body made a second format pass add another one.
      body = body:gsub("\n+$", "")
      if body ~= "" then
        if #result > 0 and result[#result] ~= "" then
          table.insert(result, "")
        end
        table.insert(result, body)
      end
      in_body = false
    end
  end

  -- Collapse runs of blank lines outside multiline variables only. A global
  -- gsub also rewrote the payload inside `>>> ... <<<`, changing the value.
  local protected = {}
  for _, r in ipairs(multiline_ranges) do
    for line = r[1], r[2] do protected[line] = true end
  end
  local compacted = {}
  local blanks = 0
  for idx, line in ipairs(result) do
    if protected[idx] then
      compacted[#compacted + 1] = line
      blanks = 0
    elseif line == "" then
      blanks = blanks + 1
      if blanks <= 1 then compacted[#compacted + 1] = "" end
    else
      blanks = 0
      compacted[#compacted + 1] = line
    end
  end
  local formatted = table.concat(compacted, "\n")
  formatted = formatted:gsub("^\n+", "")
  formatted = formatted:gsub("\n+$", "") .. "\n"

  return formatted
end

function M.format_buffer(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local content = table.concat(lines, "\n")
  local formatted = M.format(content)
  if formatted == content then
    return false
  end
  local new_lines = vim.split(formatted, "\n", { plain = true })
  if new_lines[#new_lines] == "" then
    table.remove(new_lines)
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, new_lines)
  return true
end

return M
