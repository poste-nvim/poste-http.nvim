-- Regression coverage for format/multipart.lua boundary handling.

local multipart = require("poste-http.http.format.multipart")

describe("multipart boundaries and parts", function()
  it("extracts a quoted boundary", function()
    assert.equals("abc123", multipart.extract_boundary('multipart/form-data; boundary="abc123"'))
  end)

  it("parses multipart parts", function()
    local body = "--BOUND\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nvalue1\r\n--BOUND--\r\n"
    local parts = multipart.parse_multipart_parts(body, "BOUND")
    assert.is_not_nil(parts)
    assert.equals(1, #parts)
    assert.equals("value1", parts[1].body)
  end)

  it("condenses file parts to a placeholder", function()
    local body = '--B\r\nContent-Disposition: form-data; name="f"; filename="x.txt"\r\nContent-Type: text/plain\r\n\r\n' .. string.rep("data", 200) .. "\r\n--B--\r\n"
    local condensed = multipart.condense_multipart_body(body, 'multipart/form-data; boundary="B"')
    assert.matches("%[file: x.txt, %d+ bytes%]", condensed)
  end)

  it("reports the file part's exact byte count for CRLF and LF bodies", function()
    -- The header/body separator find used a pattern capture index; the
    -- body then started mid-CRLF and every file size read 2 bytes high.
    for _, nl in ipairs({ "\r\n", "\n" }) do
      local body = table.concat({
        "--B",
        'Content-Disposition: form-data; name="f"; filename="x.bin"',
        "",
        "hello world",
        "--B--",
      }, nl)
      local out = multipart.condense_multipart_body(
        body, "multipart/form-data; boundary=B")
      assert.truthy(out:match("%[file: x%.bin, 11 bytes%]"), nl == "\r\n" and "CRLF" or "LF")
    end
  end)

  it("removes the request line and headers from a full request", function()
    local raw = "POST /x HTTP/1.1\nHost: e\n\n{\"a\":1}"
    assert.equals('{"a":1}', multipart.strip_request_preamble(raw))
  end)
end)

describe("condense_multipart_body with pattern-magic boundary chars", function()
  -- '(' is a legal quoted-boundary char (RFC 2046 bchars) and a Lua pattern
  -- control char: the old pattern-based find() crashed on it with
  -- "malformed pattern", breaking the whole verbose view.
  local ct = 'multipart/form-data; boundary="a(b"'

  local function make_body()
    return table.concat({
      "--a(b",
      'Content-Disposition: form-data; name="field"',
      "",
      "value",
      "--a(b--",
    }, "\r\n")
  end

  it("treats the boundary as a literal, not a Lua pattern", function()
    local out = multipart.condense_multipart_body(make_body(), ct)
    assert.matches("Content%-Disposition: form%-data; name=\"field\"", out)
    assert.is_truthy(out:find("\nvalue\n", 1, true), "part value must survive condensing")
  end)
end)

describe("condense_multipart_body long text parts", function()
  it("truncates on character boundaries, never mid UTF-8", function()
    local ct = "multipart/form-data; boundary=B"
    local long = string.rep("中", 300)
    local body = table.concat({
      "--B",
      'Content-Disposition: form-data; name="text"',
      "",
      long,
      "--B--",
    }, "\r\n")

    local out = multipart.condense_multipart_body(body, ct)
    -- A byte slice could end in the middle of a 3-byte CJK glyph; every
    -- codepoint must still decode after the truncation.
    assert.matches("中…\n%.%.%. %[truncated, %d+ bytes%]", out)
  end)

  it("preserves blank lines inside a text part", function()
    local ct = "multipart/form-data; boundary=B"
    local body = table.concat({
      "--B",
      'Content-Disposition: form-data; name="text"',
      "",
      "line1",
      "",
      "line3",
      "--B--",
    }, "\r\n")

    local out = multipart.condense_multipart_body(body, ct)
    assert.is_truthy(out:find("\nline1\n\nline3\n", 1, true),
      "blank line in the part body must survive condensing")
  end)
end)

describe("strip_request_preamble with CRLF content", function()
  it("finds the blank separator when lines carry trailing \\r", function()
    local raw = "POST https://api.example.com\r\nContent-Type: application/json\r\n\r\n{\"a\":1}\r\n"
    -- Body ends at the last non-blank line; the CRLF remnant stays.
    assert.equals('{"a":1}\r', multipart.strip_request_preamble(raw))
  end)

  it("still handles LF-only content", function()
    local raw = "POST https://api.example.com\nContent-Type: application/json\n\n{\"a\":1}"
    assert.equals('{"a":1}', multipart.strip_request_preamble(raw))
  end)
end)

describe("strip_request_preamble leaves body-only content alone", function()
  -- pending_request.body / response.metadata.request_body hold the BODY, not
  -- a full HTTP request. Scanning for the first blank line alone treated the
  -- blank line inside a multipart part (or inside a JSON body) as the
  -- header/body separator and ate everything above it.
  it("returns a multipart body unchanged", function()
    local body = table.concat({
      "------BOUND",
      'Content-Disposition: form-data; name="username"',
      "",
      "admin",
      "------BOUND",
      'Content-Disposition: form-data; name="email"',
      "",
      "a@b.c",
      "------BOUND--",
    }, "\n")
    assert.equals(body, multipart.strip_request_preamble(body, 'Content-Type: multipart/form-data; boundary=----BOUND'))
  end)

  it("returns a JSON body containing a blank line unchanged", function()
    local body = '{\n  "a": 1,\n\n  "b": 2\n}'
    assert.equals(body, multipart.strip_request_preamble(body, "Content-Type: application/json"))
  end)

  it("returns a form body unchanged", function()
    local body = "name=John&age=30"
    assert.equals(body, multipart.strip_request_preamble(body, "Content-Type: application/x-www-form-urlencoded"))
  end)

  it("strips a request that carries no headers at all", function()
    assert.equals('{"a":1}', multipart.strip_request_preamble('GET https://x.y/z\n\n{"a":1}'))
  end)

  it("recognizes an unresolved {{var}} target as a request line", function()
    local raw = "POST {{base_url}}/users\nAccept: application/json\n\n{\"a\":1}"
    assert.equals('{"a":1}', multipart.strip_request_preamble(raw))
  end)

  it("does not treat a body that merely starts with an uppercase word as a request", function()
    local body = "QUERY {\n\n  id\n}"
    assert.equals(body, multipart.strip_request_preamble(body))
  end)
end)
