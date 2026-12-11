--- Multipart/form-data body parsing and display.
---
--- Extracted from the former format.lua god module.
local data = require("poste-http.http.data")
local text = require("poste-http.ui.text")
local fmt_util = require("poste-http.http.format.util")

local M = {}

--- Method tokens as a set. `http/data.lua` mirrors the `method_*` tokens in
--- `tree-sitter-poste-http/grammar.js` and tests/http/methods_spec.lua fails
--- if the two drift, so reusing it here keeps a third copy from appearing.
local REQUEST_METHODS = {}
for _, m in ipairs(data.http_methods) do
  REQUEST_METHODS[m] = true
end

--- Parse multipart/form-data boundary from Content-Type header.
function M.extract_boundary(content_type)
  if not content_type then return nil end
  local b = content_type:match('boundary="([^"]+)"') or content_type:match("boundary=([^;%s]+)")
  return b
end

--- Split multipart body into parts. Each part is a table:
---   { headers = {"Key: Value", ...}, body = "raw content" }
function M.parse_multipart_parts(body, boundary)
  if not body or not boundary then return nil end
  body = body:gsub("\r\n", "\n")
  local parts = {}
  local delim = "--" .. boundary
  local start = body:find(delim, 1, true)
  while start do
    local part_end = body:find("\n" .. delim, start + #delim, true)
    if not part_end then break end
    local raw = body:sub(start + #delim + 1, part_end - 1)
    raw = raw:gsub("^\n+", "")
    if raw == "--" then break end

    local header_end = raw:find("\n\n")
    if header_end then
      local hdr_str = raw:sub(1, header_end - 1)
      local body_str = raw:sub(header_end + 2)
      local hdrs = {}
      for h in hdr_str:gmatch("[^\n]+") do
        table.insert(hdrs, h)
      end
      table.insert(parts, { headers = hdrs, body = body_str })
    end
    start = body:find(delim, part_end, true)
  end
  return #parts > 0 and parts or nil
end

--- Condense a raw multipart body for verbose display.
--- Replaces file content with `[file: filename, N bytes]`.
function M.condense_multipart_body(body, content_type)
  if not body or not content_type then return body end
  if not content_type:find("multipart/form%-data") then return body end
  local boundary = M.extract_boundary(content_type)
  if not boundary then return body end

  local delim = "--" .. boundary
  -- Boundary chars are arbitrary per RFC 2046 (may contain '.', '+', '(' …),
  -- so every delimiter search must be literal, not a pattern.
  local result = {}
  local pos = 1
  while pos <= #body do
    local dstart = body:find(delim, pos, true)
    if not dstart then
      table.insert(result, body:sub(pos))
      break
    end
    if dstart > pos then
      table.insert(result, body:sub(pos, dstart - 1))
    end
    local dend = body:find("\n", dstart)
    if not dend then
      table.insert(result, body:sub(dstart))
      break
    end
    local boundary_line = body:sub(dstart, dend - 1):gsub("\r$", "")
    table.insert(result, boundary_line)

    local next_boundary = body:find(delim, dend, true)
    if not next_boundary then
      table.insert(result, (body:sub(dend + 1):gsub("^\r?\n", "")))
      break
    end
    local raw = body:sub(dend + 1, next_boundary - 1):gsub("^\r?\n", "")

    -- Plain finds with an explicit separator length: the old
    -- `raw:find("\r?\n\r?\n")` returned the index of the first \r, then
    -- `sub(hdr_end + 1)` skipped only one byte of the CRLFCRLF separator,
    -- leaving a stray leading \r\n inside every part body (file sizes read
    -- two bytes high).
    local hdr_end, body_start = raw:find("\r\n\r\n", 1, true)
    if hdr_end then
      body_start = body_start + 1
    else
      hdr_end, body_start = raw:find("\n\n", 1, true)
      if hdr_end then body_start = body_start + 1 end
    end
    if hdr_end then
      local hdr_str = raw:sub(1, hdr_end - 1)
      local body_str = raw:sub(body_start)

      for h in hdr_str:gmatch("[^\r\n]+") do
        table.insert(result, h)
      end
      table.insert(result, "")

      if hdr_str:find('filename="') and hdr_str:find("Content%-Disposition") then
        local fn = hdr_str:match('filename="([^"]*)"') or "unknown"
        -- The part text still carries the CRLF that precedes the next
        -- delimiter; counting it reported an 11-byte upload as 12–15 bytes.
        local size = #(body_str:gsub("\r\n$", ""):gsub("\n$", ""))
        table.insert(result, string.format("[file: %s, %d bytes]", fn, size))
      elseif #body_str > 500 then
        table.insert(result, text.truncate(body_str, 500, { ellipsis = "…" })
          .. "\n... [truncated, " .. #body_str .. " bytes]")
      else
        table.insert(result, (body_str:gsub("\r\n", "\n"):gsub("^\n", "")))
      end
    else
      table.insert(result, raw)
    end
    pos = next_boundary
  end
  return table.concat(result, "\n")
end

--- Strip the HTTP request line and headers from a raw request body.
--- Used to extract body-only content from a full HTTP request string.
---
--- Only text that actually opens with an HTTP request line is stripped.
--- Scanning for the first blank line alone was wrong for body-only input —
--- the very shape both callers pass (`pending_request.body` /
--- `metadata.request_body`): a multipart part and a pretty-printed JSON body
--- both contain a blank line, so the scan ate every line above it.
local function starts_with_request_line(line)
  -- `METHOD SP target [SP HTTP/x.y]`. The method must be one of the grammar's
  -- method tokens, which is what makes "request or body?" decidable — a body
  -- that merely opens with an uppercase word (`QUERY {`) is not a request.
  local method, target = line:match("^%s*(%u[%u%d_%-]*)%s+(%S+)")
  if not method or not REQUEST_METHODS[method] then return false end
  -- A bare brace is a JSON/GraphQL body opener, never a request target.
  return target ~= "{" and target ~= "["
end

function M.strip_request_preamble(raw_body, _raw_headers)
  if not raw_body or raw_body == "" then return raw_body end
  local all_lines = fmt_util.split_lines(raw_body)

  local first_content = nil
  for i, line in ipairs(all_lines) do
    if line:match("%S") then
      first_content = i
      break
    end
  end
  if not first_content or not starts_with_request_line(all_lines[first_content]) then
    return raw_body
  end

  local body_start = nil
  for i = first_content, #all_lines do
    -- The header/body separator is a blank line; tolerate CRLF remnants
    -- ("...\r") so a \r\n request is not treated as all-headers.
    if all_lines[i]:match("^%s*$") then
      body_start = i + 1
      while body_start <= #all_lines and all_lines[body_start]:match("^%s*$") do
        body_start = body_start + 1
      end
      break
    end
  end

  if body_start and body_start <= #all_lines then
    return table.concat(all_lines, "\n", body_start)
  end
  return raw_body
end

return M
