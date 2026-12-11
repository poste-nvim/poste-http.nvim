-- Tests for format_file: .http buffer formatting (JSON body pretty-print).
local format_file = require("poste-http.http.format_file")

describe("format_file JSON key escaping", function()
  it("re-emits keys containing quotes/backslashes as valid JSON", function()
    -- key holds a decoded `a"b\c` (escaped in source); the formatted output
    -- must escape it again instead of emitting broken JSON
    local formatted = format_file.format(
      '### t\nPOST https://x\nContent-Type: application/json\n\n{"a\\"b\\\\c": 1}'
    )
    local body = formatted:match("%b{}")
    assert.truthy(body, "formatted block should still carry the JSON body")
    local ok, decoded = pcall(vim.json.decode, body)
    assert.is_true(ok, "formatted body must be valid JSON, got: " .. body)
    assert.equals(1, decoded['a"b\\c'])
  end)

  it("leaves plain bodies unchanged in structure", function()
    local formatted = format_file.format(
      '### t\nPOST https://x\n\n{"b": 2, "a": [1, 2]}'
    )
    local body = formatted:match("%b{}")
    local ok, decoded = pcall(vim.json.decode, body)
    assert.is_true(ok)
    assert.equals(2, decoded.b)
    assert.same({ 1, 2 }, decoded.a)
  end)
end)

describe("format_file: non-finite numbers", function()
  it("encodes huge/tiny decoded numbers as null instead of bare inf", function()
    -- vim.json.decode accepts 1e999 and hands back math.huge; tostring
    -- emitted a bare "inf", invalid JSON that broke every later parse of
    -- the formatted body (jq, treesitter, filters).
    local out = require("poste-http.http.format_file").format('{\n"a":1e999\n}')
    assert.truthy(out:match('"a": null'), out)
    assert.falsy(out:match("inf"), out)
  end)
end)

describe("format_file: separator names", function()
  it("keeps extra hashes in the request name", function()
    -- The grammar takes exactly ### as the separator and the rest as the
    -- name; dropping the fourth hash renamed the request and broke refs.
    local out = format_file.format("#### heading\nGET /x\n")
    assert.equals("### # heading\nGET /x\n", out)
  end)
end)

describe("format_file: multiline variables", function()
  it("preserves the grammar's =>>> spelling", function()
    local out = format_file.format("@x =>>>\nline1\n\nline2\n<<<\n\n### t\nGET /x\n")
    local vars = require("poste-http.http.vars")
    local parsed = vars.collect_var_defs(vim.split(out, "\n", { plain = true }))
    assert.equals("line1\n\nline2", parsed.x)
  end)

  it("preserves the value byte for byte", function()
    local out = format_file.format("@x = >>>\nline1\n\nline2\n<<<\n\n### t\nGET /x\n")
    local vars = require("poste-http.http.vars")
    local parsed = vars.collect_var_defs(vim.split(out, "\n", { plain = true }))
    assert.equals("line1\n\nline2", parsed.x)
  end)

  it("does not split a >>> body on a ### literal line", function()
    local out = format_file.format("@x = >>>\n### literal\nline2\n<<<\n\n### t\nGET /x\n")
    local vars = require("poste-http.http.vars")
    local parsed = vars.collect_var_defs(vim.split(out, "\n", { plain = true }))
    assert.equals("### literal\nline2", parsed.x)
  end)
end)

describe("format_file: body separator lookahead", function()
  it("still starts a new block after a body line that looks like ###", function()
    local out = format_file.format("### A\nPOST /x\n\nhello\n### not-a-block\n\n### B\nGET /y\n")
    assert.truthy(out:find("### B\nGET /y", 1, true))
    assert.truthy(out:find("hello\n### not%-a%-block"))
    assert.equals(out, format_file.format(out), "formatting must stay idempotent")
  end)
end)

describe("format_file: body boundaries", function()
  it("does not treat a blank line before the request as the body separator", function()
    local out = format_file.format("### A\n\nGET /x\n")
    assert.equals("### A\n\nGET /x\n", out)
  end)

  it("keeps body lines that look like comments or separators intact", function()
    local src = table.concat({
      "### A",
      "POST /x",
      "Content-Type: text/plain",
      "",
      "hello",
      "### not-a-block",
      "# not-a-comment",
      "@not-a-var = x",
      "world",
      "",
      "### B",
      "GET /y",
    }, "\n")
    local out = format_file.format(src)
    local body = out:match("\n\n(hello.-)\n\n### B")
    assert.truthy(body, out)
    for _, line in ipairs({
      "hello", "### not-a-block", "# not-a-comment", "@not-a-var = x", "world",
    }) do
      assert.truthy(body:find(line, 1, true), "body line lost: " .. line)
    end
    assert.equals(out, format_file.format(out), "formatting must be idempotent")
  end)
end)

describe("format_file: placeholder collisions", function()
  it("keeps a literal marker-shaped string distinct from a real {{var}}", function()
    -- The fixed marker spelling collided with user text: the gsub(..., 1)
    -- restore then replaced the literal with the VARIABLE (and vice versa).
    local src = table.concat({
      "### T",
      "POST https://h",
      "Content-Type: application/json",
      "",
      '{"b": "__POSTE_VAR_U_1__", "c": {{v}}}',
      "",
    }, "\n")
    local out = format_file.format(src)
    assert.truthy(out:find('"b": "__POSTE_VAR_U_1__"', 1, true), out)
    assert.truthy(out:find('"c": {{v}}', 1, true), out)
  end)
end)
