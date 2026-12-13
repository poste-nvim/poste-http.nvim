local M = {}

local SENSITIVE_HEADERS = require("poste-http.util").SENSITIVE_HEADERS

--- Redact credential-bearing request headers from a curl `-v` transcript.
--- The transcript is persisted with history (`metadata.verbose`) and rendered
--- in the Verbose tab, so `> Authorization: Bearer …` and `> Cookie: …` would
--- otherwise be written to disk verbatim. Connection/TLS lines are untouched.
--- @param verbose string
--- @return string
local function redact_verbose_headers(verbose)
  if type(verbose) ~= "string" or verbose == "" then return verbose end
  local out = {}
  local pos = 1
  while pos <= #verbose do
    local nl = verbose:find("\n", pos, true)
    local line = nl and verbose:sub(pos, nl - 1) or verbose:sub(pos)
    pos = nl and (nl + 1) or (#verbose + 1)
    line = line:gsub("\r$", "")
    -- curl marks hop lines with "> " (request) or "< " (response); only
    -- those carry headers. "*" lines are connection diagnostics.
    local prefix, header = line:match("^(%s*[<>]%s*)(.*)$")
    local name = header and header:match("^([%w%-]+)%s*:")
    if name and SENSITIVE_HEADERS[name:lower()] then
      line = prefix .. name .. ": [REDACTED]"
    end
    out[#out + 1] = line
  end
  return table.concat(out, "\n")
end

local function http_reason(status)
  local reasons = {
    [100] = "Continue", [101] = "Switching Protocols", [102] = "Processing",
    [200] = "OK", [201] = "Created", [202] = "Accepted", [203] = "Non-Authoritative Information",
    [204] = "No Content", [205] = "Reset Content", [206] = "Partial Content",
    [300] = "Multiple Choices", [301] = "Moved Permanently", [302] = "Found",
    [303] = "See Other", [304] = "Not Modified", [307] = "Temporary Redirect",
    [308] = "Permanent Redirect",
    [400] = "Bad Request", [401] = "Unauthorized", [402] = "Payment Required",
    [403] = "Forbidden", [404] = "Not Found", [405] = "Method Not Allowed",
    [406] = "Not Acceptable", [407] = "Proxy Authentication Required",
    [408] = "Request Timeout", [409] = "Conflict", [410] = "Gone",
    [411] = "Length Required", [412] = "Precondition Failed",
    [413] = "Payload Too Large", [414] = "URI Too Long",
    [415] = "Unsupported Media Type", [416] = "Range Not Satisfiable",
    [417] = "Expectation Failed", [418] = "I'm a Teapot",
    [421] = "Misdirected Request", [422] = "Unprocessable Entity",
    [423] = "Locked", [424] = "Failed Dependency", [425] = "Too Early",
    [426] = "Upgrade Required", [428] = "Precondition Required",
    [429] = "Too Many Requests", [431] = "Request Header Fields Too Large",
    [451] = "Unavailable For Legal Reasons",
    [500] = "Internal Server Error", [501] = "Not Implemented",
    [502] = "Bad Gateway", [503] = "Service Unavailable",
    [504] = "Gateway Timeout", [505] = "HTTP Version Not Supported",
    [506] = "Variant Also Negotiates", [507] = "Insufficient Storage",
    [508] = "Loop Detected", [510] = "Not Extended", [511] = "Network Authentication Required",
  }
  return reasons[status] or ("Status " .. status)
end

local function parse_set_cookie(header_value)
  local cookie = {
    name = "", value = "", domain = "", path = "/", expires = nil,
    max_age = nil, http_only = false, secure = false,
  }
  -- Value may be empty ("sid=; Max-Age=0" clears a cookie), so match [^;]* not [^;]+.
  --
  -- A quoted value may legally contain `;`, so split attributes only after
  -- the closing quote. The old `[^;]*` truncated `token="a;b"` to `"a`.
  local name, value, attrs = header_value:match('^%s*([^=]+)=(".*")(.*)$')
  if not name then
    name, value, attrs = header_value:match("^%s*([^=]+)=([^;]*)(.*)$")
  end
  if not name then return nil end
  cookie.name = vim.trim(name)
  cookie.value = vim.trim(value)
  for attr in (attrs or ""):gmatch(";%s*([^;]+)") do
    local attr_name = vim.trim(attr)
    local attr_val = true
    local eq_pos = attr_name:find("=")
    if eq_pos then
      attr_val = vim.trim(attr_name:sub(eq_pos + 1))
      attr_name = vim.trim(attr_name:sub(1, eq_pos - 1))
    end
    local lower = attr_name:lower()
    if lower == "domain" then
      cookie.domain = attr_val
    elseif lower == "path" then
      cookie.path = attr_val
    elseif lower == "expires" then
      cookie.expires = attr_val
    elseif lower == "max-age" then
      cookie.max_age = tonumber(attr_val)
    elseif lower == "httponly" then
      cookie.http_only = true
    elseif lower == "secure" then
      cookie.secure = true
    end
  end
  return cookie
end

--- Deleted cookies are absent from the jar, not present with an empty value.
local function is_deleted_cookie(cookie)
  return cookie.max_age ~= nil and cookie.max_age <= 0
end

local function split_header_blocks(headers_text)
  local blocks = {}
  local text = (headers_text or "") .. "\n\n"
  for block in text:gmatch("(.-)\r?\n\r?\n") do
    local trimmed = vim.trim(block)
    if trimmed ~= "" then
      table.insert(blocks, trimmed)
    end
  end
  return blocks
end

local function parse_header_block(block)
  local lines = vim.split(block, "\n", { plain = true })
  local status_line = vim.trim(lines[1] or "")
  local status = 0
  local status_text = ""
  if status_line:match("^HTTP/") then
    local _, code, reason = status_line:match("^(%S+)%s+(%d+)%s*(.*)")
    if code then
      status = tonumber(code) or 0
      local reason_text = vim.trim(reason or "")
      if reason_text ~= "" then
        status_text = tostring(status) .. " " .. reason_text
      end
    end
    if status == 0 then
      status = tonumber(status_line:match("HTTP/%d%.?%d* (%d+)") or "0") or 0
    end
  end
  if status_text == "" and status > 0 then
    status_text = tostring(status) .. " " .. http_reason(status)
  end
  local headers = {}
  local content_type = ""
  for i = 2, #lines do
    local line = vim.trim(lines[i])
    if line ~= "" then
      local key, value = line:match("^([^:]+):%s*(.*)")
      if key then
        local k = vim.trim(key)
        local v = vim.trim(value)
        table.insert(headers, { k, v })
        if k:lower() == "content-type" then
          content_type = v
        end
      end
    end
  end
  return { status = status, status_text = status_text, headers = headers, content_type = content_type }
end

local function parse_headers_file(headers_text)
  if not headers_text or headers_text == "" then
    return { status = 0, status_text = "No Response", headers = {}, content_type = "" }
  end
  local blocks = split_header_blocks(headers_text)
  if #blocks == 0 then
    return { status = 0, status_text = "No Response", headers = {}, content_type = "" }
  end
  -- The final block is the response that reached the client.
  return parse_header_block(blocks[#blocks])
end

--- Join a job-output buffer without assuming its shape.
--- Executors publish lists of lines; tests and embedders may hand a raw
--- string (or any scalar) to these public parsers. `table.concat` on a
--- string raises, which used to take down the whole response path.
--- @param data any
--- @param sep string
--- @return string
local function join_output(data, sep)
  if type(data) == "table" then
    return table.concat(data, sep)
  end
  if data == nil then return "" end
  return tostring(data)
end

--- Read a whole file as text, or "" when it is missing/unreadable.
--- @param path string|nil
--- @return string
local function read_text_file(path)
  if not path then return "" end
  local fd = io.open(path, "r")
  if not fd then return "" end
  local text = fd:read("*a")
  fd:close()
  return text or ""
end

local function extract_cookies(headers)
  local cookies = {}
  for _, h in ipairs(headers) do
    if h[1]:lower() == "set-cookie" then
      local c = parse_set_cookie(h[2])
      if c then
        table.insert(cookies, c)
      end
    end
  end
  return cookies
end

--- Collect Set-Cookie headers from EVERY hop of a curl -D redirect dump.
--- A cookie set by an intermediate 3xx still applies (the cookie engine
--- carries it to the next hop), so cookies must not come from the final
--- block alone. A later Set-Cookie with the same name replaces the earlier
--- one, matching cookie-engine overwrite semantics.
local function extract_cookies_across_hops(blocks)
  local by_name = {}
  local order = {}
  for _, block in ipairs(blocks) do
    local parsed = parse_header_block(block)
    for _, c in ipairs(extract_cookies(parsed.headers)) do
      if is_deleted_cookie(c) then
        for i, name in ipairs(order) do
          if name == c.name then
            table.remove(order, i)
            break
          end
        end
        by_name[c.name] = nil
      else
        if not by_name[c.name] then
          table.insert(order, c.name)
        end
        by_name[c.name] = c
      end
    end
  end
  local cookies = {}
  for _, name in ipairs(order) do
    table.insert(cookies, by_name[name])
  end
  return cookies
end

--- @param redirect_count_file string|nil  File holding curl --write-out
---   %{num_redirects} output; falls back to grepping the verbose log.
function M.parse_response(headers_file, stdout_data, stderr_data, start_hires, method, request_url, body_file, redirect_count_file)
  local uv = vim.uv or vim.loop
  local latency_ms = 0
  if start_hires then
    latency_ms = math.floor((uv.hrtime() - start_hires) / 1e6)
  end

  local body = ""
  if body_file then
    local fd = io.open(body_file, "rb")
    if fd then
      body = fd:read("*a")
      fd:close()
    end
  end
  if body == "" and stdout_data ~= nil then
    body = join_output(stdout_data, "\n")
  end

  local verbose = join_output(stderr_data, "\n")
  local headers_text = read_text_file(headers_file)

  local parsed = parse_headers_file(headers_text)

  local cookies = extract_cookies_across_hops(split_header_blocks(headers_text))

  -- Preferred source: curl --write-out %{num_redirects} parked in a temp
  -- file by curl_exec (modern curl never prints "N redirects" to the
  -- verbose log, so the old grep below usually stayed at "0").
  local redirect_count
  if redirect_count_file then
    local fd = io.open(redirect_count_file, "r")
    if fd then
      local content = vim.trim(fd:read("*a") or "")
      fd:close()
      -- old curl prints an unknown write-out variable literally
      if content:match("^%d+$") then
        redirect_count = content
      end
    end
  end
  if not redirect_count then
    redirect_count = verbose:match("([%d]+) r[ea]direct") or "0"
  end

  local final_url = request_url or ""
  -- With -L the verbose log carries one Location line per hop; the last one
  -- is the request that produced the final response, i.e. the effective URL.
  -- Relative Location values (`Location: /new`) can't be resolved here
  -- without replaying every hop's base URL, so they don't replace the
  -- request URL (a bare path like `/new` is not a usable URL).
  local last_loc
  -- Anchored to the verbose response-header prefix ("< " in both the
  -- HTTP/1.1 and the lowercased-HTTP/2 spellings): the unanchored
  -- "Location:" pattern matched a Content-Location header's tail too, and
  -- HTTP/2 renders `location:` lowercase, which the old case-sensitive
  -- pattern missed entirely.
  for loc in verbose:gmatch("<%s*[Ll]ocation:%s*([^\r\n]+)") do
    if loc:match("^https?://") then
      last_loc = loc
    end
  end
  if last_loc then
    final_url = vim.trim(last_loc)
  end

  local response = {
    protocol = "http",
    status = parsed.status,
    status_text = parsed.status_text,
    latency_ms = latency_ms,
    url = final_url,
    content_type = parsed.content_type,
    headers = parsed.headers,
    body = body,
    cookies = cookies,
    -- status 0 is "No Response" (curl exited 0 without headers): never ok.
    ok = parsed.status > 0 and parsed.status < 400,
    metadata = {
      method = method or "",
      redirect_count = redirect_count,
      verbose = redact_verbose_headers(verbose),
    },
  }

  -- Fallback: detect content-type from body if headers didn't provide it
  if (not response.content_type or response.content_type == "") and body ~= "" then
    if body:match("^%s*[{%[]") then
      response.content_type = "application/json"
    elseif body:match("^%s*<[?a-zA-Z_%-]") then
      response.content_type = "text/xml"
    elseif body:match("^%s*<") then
      response.content_type = "text/html"
    end
  end

  return response
end

function M.parse_error(headers_file, stdout_data, stderr_data, start_hires, method, exit_code, body_file)
  local uv = vim.uv or vim.loop
  local latency_ms = 0
  if start_hires then
    latency_ms = math.floor((uv.hrtime() - start_hires) / 1e6)
  end

  local body = ""
  if body_file then
    local fd = io.open(body_file, "rb")
    if fd then
      body = fd:read("*a")
      fd:close()
    end
  end
  if body == "" and stdout_data ~= nil then
    body = join_output(stdout_data, "\n")
  end
  local stderr = join_output(stderr_data, "\n")
  local headers_text = read_text_file(headers_file)

  local parsed = parse_headers_file(headers_text)
  local safe_stderr = redact_verbose_headers(stderr)

  local display_body = body
  if display_body == "" then
    display_body = safe_stderr
  end

  return {
    protocol = "error",
    status = 0,
    status_text = "Failed (exit " .. tostring(exit_code) .. ")",
    latency_ms = latency_ms,
    url = "",
    -- parse_headers_file returns "" (not nil) when no headers arrived, so
    -- the plain `or` fallback never fired; keep the explicit fallback for
    -- the error shape.
    content_type = (parsed.content_type and parsed.content_type ~= "")
      and parsed.content_type or "text/plain",
    headers = parsed.headers,
    body = display_body,
    cookies = {},
    ok = false,
    metadata = {
      method = method or "",
      error = safe_stderr,
      exit_code = tostring(exit_code),
      verbose = safe_stderr,
    },
  }
end

--- Parse an HTTP response status line + header block text.
--- @param headers_text string
--- @return table  { status, status_text, headers }
function M.parse_headers_file(headers_text)
  return parse_headers_file(headers_text)
end

return M
