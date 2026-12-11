-- Regression coverage for format/util.lua JSON re-encoding and form decoding.

local fmt_util = require("poste-http.http.format.util")

describe("json_pretty string/key escaping", function()
  it("escapes double quotes inside object keys", function()
    -- The key a"b is legal JSON; re-encoding it unescaped produced
    -- invalid JSON ("a"b": 1) that broke the json treesitter parse.
    local out = fmt_util.json_pretty({ ['a"b'] = 1 })
    assert.equals('{\n  "a\\"b": 1\n}', out)
  end)

  it("escapes backslashes and control chars in keys and values", function()
    local out = fmt_util.json_pretty({ ["k\\x"] = "line1\nline2\x01" })
    assert.is_truthy(out:find('k\\\\x', 1, true), "key backslash must be escaped")
    assert.is_truthy(out:find('line1\\nline2', 1, true), "value newline must be escaped")
    assert.is_truthy(out:find('\\u0001', 1, true), "control char must become \\u0001")
  end)

  it("round-trips through vim.json.decode", function()
    local original = { ['we"ird'] = { nested = "a\1b" } }
    local out = fmt_util.json_pretty(original)
    local decoded = vim.json.decode(out)
    assert.equals("a\1b", decoded['we"ird'].nested)
  end)
end)

describe("format_urlencoded_body key decoding", function()
  it("decodes percent-escapes and plus signs in keys, not just values", function()
    local lines = fmt_util.format_urlencoded_body("user%20name=john+doe&keep%2Bid=1")
    assert.same({ "  user name: john doe", "  keep+id: 1" }, lines)
  end)
end)

describe("url_decode contract", function()
  it("returns exactly one value (no gsub substitution count)", function()
    -- A bare `return s:gsub(...)` shipped two values; harmless to the
    -- current single-assignment callers but corrupts any future caller
    -- that consumes varargs or table-constructor positions.
    assert.equals(1, select("#", fmt_util.url_decode("a%2Bb")))
  end)

  it("decodes an encoded literal plus before treating + as space", function()
    assert.equals("a+b c", fmt_util.url_decode("a%2Bb+c"))
  end)

  it("leaves malformed escapes as literal text", function()
    assert.equals("100%", fmt_util.url_decode("100%"))
    assert.equals("%ZZ", fmt_util.url_decode("%ZZ"))
  end)
end)

describe("json_pretty mixed-type keys", function()
  it("sorts mixed number/string keys without raising", function()
    -- Lua-built tables (sparse arrays, e.g. from filters) can carry number
    -- and string keys at once; a bare table.sort raised
    -- "attempt to compare number with string".
    local out = fmt_util.json_pretty({ ["b"] = 1, [1] = "x" })
    local decoded = vim.json.decode(out)
    assert.equals("x", decoded["1"])
    assert.equals(1, decoded["b"])
  end)

  it("renders a sparse array as an object without raising", function()
    local t = {}
    t[1] = "a"
    t[3] = "c"
    local out = fmt_util.json_pretty(t)
    assert.equals("a", vim.json.decode(out)["1"])
  end)
end)

describe("json_pretty non-finite numbers", function()
  it("encodes inf/nan as null instead of bare inf/nan", function()
    -- vim.json.decode hands back math.huge for 1e999; a bare "inf"/"nan"
    -- token is invalid JSON and broke every later parse of the output.
    local out = fmt_util.json_pretty({ a = math.huge, b = 0 / 0, c = -math.huge, d = 1 })
    assert.truthy(out:match('"a": null'), out)
    assert.truthy(out:match('"b": null'), out)
    assert.truthy(out:match('"c": null'), out)
    assert.truthy(out:match('"d": 1'), out)
    -- the output must survive a decode round-trip
    local ok, decoded = pcall(vim.json.decode, out)
    assert.truthy(ok, out)
    -- null decodes back to the vim.NIL sentinel, not Lua nil
    assert.equals(vim.NIL, decoded.a)
  end)
end)

-- Regression: `human_size` reaches here from response metadata, which is
-- re-rendered from persisted history — a hand-edited `"file_size": "big"`
-- raised "bad argument #1 to 'abs' (number expected, got string)" and took
-- the whole Verbose / Body tab with it. The contract is now total.
describe("human_size totality", function()
  it("formats the ordinary magnitudes", function()
    assert.equals("0 B", fmt_util.human_size(0))
    assert.equals("512 B", fmt_util.human_size(512))
    assert.equals("1.0 KB", fmt_util.human_size(1024))
    assert.equals("1.5 MB", fmt_util.human_size(1572864))
  end)

  it("returns a string for every non-number instead of raising", function()
    for _, v in ipairs({ "big", "", true, {}, function() end }) do
      local out = fmt_util.human_size(v)
      assert.equals("0 B", out)
    end
    assert.equals("0 B", fmt_util.human_size(nil))
    assert.equals("0 B", fmt_util.human_size(vim.NIL))
  end)

  it("returns a string for non-finite numbers", function()
    -- 1e999 decodes to math.huge; log(inf) is inf, so the unit lookup used
    -- to miss and `%.1f` printed "inf".
    assert.equals("0 B", fmt_util.human_size(1 / 0))
    assert.equals("0 B", fmt_util.human_size(-1 / 0))
    assert.equals("0 B", fmt_util.human_size(0 / 0))
    assert.equals("0 B", fmt_util.human_size(-2048))
  end)
end)

-- Regression: these helpers are reached with fields from persisted history.
describe("non-string input tolerance", function()
  it("mime_of / is_text_content_type / content_type_extension never raise", function()
    for _, v in ipairs({ 42, {}, true }) do
      assert.equals("", fmt_util.mime_of(v))
      assert.is_true(fmt_util.is_text_content_type(v))
      assert.equals(".bin", fmt_util.content_type_extension(v))
    end
    assert.equals("", fmt_util.mime_of(nil))
  end)

  it("url_decode / split_lines / format_urlencoded_body tolerate non-strings", function()
    assert.equals("", fmt_util.url_decode(nil))
    assert.equals("", fmt_util.url_decode(42))
    assert.same({}, fmt_util.split_lines(nil))
    assert.same({}, fmt_util.split_lines(42))
    assert.is_nil(fmt_util.format_urlencoded_body(nil))
    assert.is_nil(fmt_util.format_urlencoded_body(42))
    assert.equals("", fmt_util.pretty_body(42, "application/json"))
    assert.is_false(fmt_util.is_large_body(42))
  end)

  it("url_decode does not ship gsub's substitution count", function()
    -- `return s:gsub(...)` would hand two values to a varargs caller.
    local n = select("#", fmt_util.url_decode("a%20b"))
    assert.equals(1, n)
  end)
end)

describe("format.util bounded line splitting", function()
  it("counts lines using split_lines' empty-input and trailing-newline rules", function()
    assert.equals(0, fmt_util.count_lines(""))
    assert.equals(1, fmt_util.count_lines("one"))
    assert.equals(2, fmt_util.count_lines("a\nb\n"))
    assert.same({ "a", "b" }, fmt_util.split_lines("a\nb\n"))
  end)

  it("stops splitting after the requested preview window", function()
    local body = table.concat({ "1", "2", "3", "4" }, "\n")
    assert.same({ "1", "2" }, fmt_util.split_lines(body, 2))
    assert.same({ "1", "2", "3", "4" }, fmt_util.split_lines(body, 0),
      "zero means unlimited; preview callers floor the budget at one")
  end)
end)

describe("format.util.generated_filename", function()
  -- One builder for the three save paths (body view, verbose view,
  -- attachment fallback); the monotonic clock gives sub-second precision so
  -- two responses rendered in the same second cannot collide.
  it("builds prefix_timestamp_mmm.ext", function()
    local fn = fmt_util.generated_filename("res", ".png")
    assert.matches("^res_%d%d%d%d%d%d%d%d_%d%d%d%d%d%d_%d%d%d%.png$", fn)
  end)

  it("honours the prefix and an empty extension", function()
    local fn = fmt_util.generated_filename("download", "")
    assert.matches("^download_%d%d%d%d%d%d%d%d_%d%d%d%d%d%d_%d%d%d$", fn)
  end)

  it("defaults to the res prefix", function()
    local fn = fmt_util.generated_filename(nil, ".bin")
    assert.matches("^res_", fn)
    assert.matches("%.bin$", fn)
  end)

  it("is unique across rapid calls (millisecond component)", function()
    local seen = {}
    local dupes = 0
    for _ = 1, 200 do
      local fn = fmt_util.generated_filename("res", ".bin")
      if seen[fn] then dupes = dupes + 1 end
      seen[fn] = true
    end
    -- A pure second-resolution stamp would collide constantly here.
    assert.is_true(dupes < 200, "names must not all be identical")
  end)
end)

describe("format.util.save_body_to_file", function()
  local state = require("poste-http.state")
  local saved_cache_dir, saved_preview

  before_each(function()
    saved_cache_dir = state.config.response_cache_dir
    saved_preview = state.config.body_preview_lines
    state.config.response_cache_dir = "/tmp/poste-save-body-test"
  end)

  after_each(function()
    vim.fn.delete("/tmp/poste-save-body-test", "rf")
    state.config.response_cache_dir = saved_cache_dir
    state.config.body_preview_lines = saved_preview
  end)

  it("treats a non-positive preview budget as one line", function()
    state.config.body_preview_lines = 0
    local lines = fmt_util.save_body_to_file("a\nb\nc", "text/plain", {})
    assert.equals("a", lines[1])
    assert.matches("2 more lines", table.concat(lines, "\n"))
  end)

  it("reports trailing-newline counts without rendering a phantom line", function()
    state.config.body_preview_lines = 1
    local lines = fmt_util.save_body_to_file("a\nb\n", "text/plain", {})
    assert.equals("a", lines[1])
    assert.matches("1 more lines", table.concat(lines, "\n"))
  end)

  it("reports a failed write instead of claiming a dump path", function()
    local orig_open = io.open
    io.open = function(path, mode)
      local fd = orig_open(path, mode)
      if not fd or mode ~= "wb" then return fd end
      return {
        write = function() return nil, "No space left on device" end,
        close = function() fd:close() end,
      }
    end
    local r = {}
    local lines = fmt_util.save_body_to_file("x", "text/plain", r)
    io.open = orig_open
    assert.is_nil(r.metadata and r.metadata.file_path)
    assert.truthy(lines[1]:match("^%(failed to write body dump"))
  end)
end)

describe("format.util.attachment_filename", function()
  it("prefers the Content-Disposition filename", function()
    local fn = fmt_util.attachment_filename({
      headers = { { "Content-Disposition", 'attachment; filename="report.pdf"' } },
      content_type = "application/pdf",
    })
    assert.equals("report.pdf", fn)
  end)

  it("falls back to a generated download_ name with the mime extension", function()
    local fn = fmt_util.attachment_filename({
      headers = {},
      content_type = "image/png",
    })
    assert.matches("^download_%d+_%d+_%d+%.png$", fn)
  end)
end)

-- Regression round: empty-object fidelity, sub-byte sizes, trailing-newline
-- JSON, all reached from ordinary server responses.
describe("format.util response-shape edge cases", function()
  it("keeps an empty JSON object distinct from an empty array", function()
    assert.equals("{}", fmt_util.json_pretty(vim.json.decode("{}")))
    assert.equals("[]", fmt_util.json_pretty(vim.json.decode("[]")))
    assert.equals('{\n  "a": {},\n  "b": []\n}',
      fmt_util.json_pretty(vim.json.decode('{"a":{},"b":[]}')))
  end)

  it("renders sub-byte sizes as 0 B, not a wrapped TB value", function()
    for _, v in ipairs({ 0.25, 0.5, 0.9, 0.999 }) do
      assert.equals("0 B", fmt_util.human_size(v))
    end
  end)

  it("pretty-prints compact JSON that ends with a newline", function()
    assert.equals('{\n  "a": 1\n}', fmt_util.pretty_body('{"a":1}\n'))
    assert.equals('{\n  "a": 1\n}', fmt_util.pretty_body('{"a":1}\r\n'))
  end)
end)
