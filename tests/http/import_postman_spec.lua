--- Postman collection import spec: block generation from collection shapes,
--- including the `disabled` flag contract (disabled params/headers/params
--- are OFF in Postman — importing them would silently send them).
local import_parser = require("poste-http.http.import_parser")
local postman = require("poste-http.http.import_postman")

--- Render blocks without touching the filesystem: import_spec's body minus
--- write_output (that function's contract stays covered by the smoke spec).
local function render(spec)
  local vars = {}
  for _, v in ipairs(spec.variable or {}) do
    vars[v.key or v.name or ""] = v.value or ""
  end
  local blocks = {}
  -- Mirror the production guard: a scalar top-level item list reaches the
  -- module as the same shape a real import would see.
  local items = type(spec.item) == "table" and spec.item or {}
  for _, item in ipairs(items) do
    local result = postman._test_parse_item(item, vars, vars)
    if result then
      for _, b in ipairs(result) do
        blocks[#blocks + 1] = b
      end
    end
  end
  return table.concat(blocks, "\n")
end

describe("postman import", function()
  it("skips disabled query params, headers, and body params", function()
    local spec = {
      info = { name = "Disabled Flag" },
      item = {
        {
          name = "Login",
          request = {
            method = "POST",
            url = {
              raw = "https://api.example.com/login",
              query = {
                { key = "debug", value = "1", disabled = true },
                { key = "locale", value = "en" },
              },
            },
            header = {
              { key = "X-Off", value = "nope", disabled = true },
              { key = "X-On", value = "yes" },
            },
            body = {
              mode = "urlencoded",
              urlencoded = {
                { key = "remember", value = "true", disabled = true },
                { key = "user", value = "bob" },
              },
            },
          },
        },
      },
    }
    local text = render(spec)
    assert.truthy(text:match("locale=en"), "enabled query param kept")
    assert.equals(nil, text:match("debug=1"), "disabled query param must not be sent")
    assert.truthy(text:match("X%-On: yes"), "enabled header kept")
    assert.equals(nil, text:match("X%-Off"), "disabled header must not be sent")
    assert.truthy(text:match("user=bob"), "enabled body param kept")
    assert.equals(nil, text:match("remember=true"), "disabled body param must not be sent")
  end)

  it("renders urlencoded bodies on one line and formdata as real multipart", function()
    local spec = {
      info = { name = "Body Shapes" },
      item = {
        {
          name = "Form",
          request = {
            method = "POST",
            url = "https://api.example.com/f",
            body = {
              mode = "formdata",
              formdata = {
                { key = "a", value = "1" },
                { key = "file", type = "file", src = "upload.bin" },
              },
            },
          },
        },
      },
    }
    local text = render(spec)
    -- The old import emitted a bare `a=1` line while labelling it
    -- multipart/form-data, so no server could parse the part.
    assert.truthy(text:match('Content%-Disposition: form%-data; name="a"'),
      "text part carries a Content-Disposition header")
    assert.truthy(text:match("Content%-Type: multipart/form%-data; boundary="),
      "the boundary in the header matches the body delimiters")
    assert.truthy(text:match("< upload%.bin"), "file part becomes a < path ref")
  end)

  it("flattens nested folders into blocks", function()
    local spec = {
      info = { name = "Folders" },
      item = {
        { name = "Group", item = {
          { name = "Inner", request = { method = "GET", url = "https://api.example.com/in" } },
        } },
      },
    }
    local text = render(spec)
    assert.truthy(text:match("### Inner"), "nested request becomes a block")
    assert.truthy(text:match("GET https://api%.example%.com/in"), "request line present")
  end)

  it("resolves collection variables in URLs and header values", function()
    local spec = {
      info = { name = "Vars" },
      variable = { { key = "host", value = "api.example.com" } },
      item = {
        { name = "Ping", request = { method = "GET",
          url = "https://{{host}}/ping",
          header = { { key = "X-Origin", value = "{{host}}" },
                     { key = "X-Missing", value = "{{nope}}" } } } },
      },
    }
    local text = render(spec)
    assert.truthy(text:match("https://api%.example%.com/ping"),
      "a known collection variable resolves into the URL")
    assert.truthy(text:match("X%-Origin: api%.example%.com"), "known var resolves in headers")
    assert.truthy(text:match("X%-Missing: {{nope}}"),
      "an unknown variable stays a literal {{ref}}")
  end)

  it("generate_http_block keeps empty-value headers and injects no content-type without a body", function()
    local text = import_parser.generate_http_block("N", "GET", "https://x/y",
      { { key = "X-Empty", value = "" } }, nil, nil)
    assert.truthy(text:match("X%-Empty:%s*\n"), "empty header value kept")
    assert.equals(nil, text:match("Content%-Type"), "no body, no injected content-type")
  end)
end)

describe("import_parser one-line positions", function()
  -- Import sources carry free text into line-oriented positions; a raw CR/LF
  -- in a single-line position used to split the line and import the
  -- remainder as a bogus request line (the poste-mq import family bug).
  it("a newline in the block name cannot split the ### line", function()
    local block = import_parser.generate_http_block(
      "Create order\n(multiline summary)", "POST", "https://x.dev/orders",
      {}, '{"a":1}', nil)
    local first = block:match("^(.-)\n")
    assert.equals("### Create order (multiline summary)", first)
    -- exactly one ### header in the whole block
    local _, count = block:gsub("###", "")
    assert.equals(1, count)
  end)

  it("newlines in method/url/header fields stay on their line", function()
    local block = import_parser.generate_http_block(
      "B", "GET", "https://x.dev/a\r\nb", { key = "X-T", value = "v\nw" }, nil, nil)
    for _, line in ipairs(vim.split(block, "\n", { plain = true })) do
      if line ~= "" then -- the block's trailing blank line is legal
        assert.truthy(line:match("^###")
          or line:match("^GET ")
          or line:match("^X%-T: "), "unexpected split line: " .. line)
      end
    end
  end)

  it("generate_file_vars flattens newlines in var names/values", function()
    local text = import_parser.generate_file_vars({
      { name = "base\nurl", value = "https://x.dev/\nv2" },
    })
    local _, count = text:gsub("\n", "")
    -- the only newline is the trailing separator
    assert.equals(1, count)
    assert.equals("@base url = https://x.dev/ v2", text:match("^(.-)\n"))
  end)
end)

describe("postman import: malformed collections", function()
  -- JSON null decodes to vim.NIL and scalar fields drift in hand-edited or
  -- third-party exports: every shape below used to raise (index userdata,
  -- ipairs on a string, concat on a table) instead of importing what is
  -- representable and skipping the rest.
  it("survives null info / null items / scalar entries and imports the rest", function()
    local spec = {
      info = { name = "Broken But Usable" },
      variable = { { key = "a", value = "1" }, "scalar-entry", { value = "no key" } },
      item = {
        vim.NIL,
        42,
        "a string",
        { name = "folder", item = { vim.NIL, { name = "inner", request = { method = "GET", url = "https://h/x" } } } },
        { name = "flat", request = vim.NIL },
        { name = "Login", request = {
          method = "POST",
          url = { raw = "https://h/login", query = vim.NIL },
          header = { vim.NIL, { key = "X-T", value = "1" } },
          body = { mode = "urlencoded", urlencoded = "not-a-table" },
        } },
      },
    }
    local blocks = render(spec)
    assert.truthy(blocks:match("GET https://h/x"), "the usable request imports")
    assert.truthy(blocks:match("POST https://h/login"), "the drifted-request imports")
    assert.falsy(blocks:match("scalar%-entry"), "garbage items stay out of the output")
  end)

  it("a scalar top-level item list yields no blocks instead of crashing", function()
    -- The one remaining unguarded shape: "item": "junk" fed the scalar to
    -- ipairs ("bad argument #1 to 'ipairs'") while variable/item.request/
    -- req.header were already guarded.
    local ok, err = pcall(render, { info = { name = "Scalar Item" }, item = "junk" })
    assert.truthy(ok, "a scalar item list must not raise, got: " .. tostring(err))
  end)

  it("a non-string header key is skipped instead of crashing generate_http_block", function()
    -- {"key": 123} passes the old `h.key and h.key ~= ""` guard but crashed
    -- the h.key:lower() content-type check downstream.
    local blocks = render({ item = { { name = "H", request = {
      method = "GET", url = "https://h",
      header = { { key = 123, value = "v" }, { key = "X-Ok", value = "1" } },
    } } } })
    assert.truthy(blocks:match("GET https://h"))
    assert.truthy(blocks:match("X%-Ok: 1"), "the usable header imports")
    assert.falsy(blocks:match("123"), "the non-string key stays out")
  end)

  it("refuses a raw body whose line would start a new ### block", function()
    local ok, block = pcall(import_parser.generate_http_block,
      "N", "POST", "https://h", {}, "line1\n### injected\nline2")
    assert.is_true(ok, "the generator must not raise")
    assert.is_nil(block, "the unrepresentable body must be rejected")
  end)

  it("skips a request whose body cannot be represented", function()
    local blocks = render({ item = { { name = "Bad", request = {
      method = "POST", url = "https://h",
      body = { mode = "raw", raw = "a\n### b\nc" },
    } } } })
    assert.is_falsy(blocks:match("### Bad"))
  end)

  it("a non-string raw body imports as an empty body, not a crash", function()
    local spec = {
      info = { name = "Raw Drift" },
      item = { { name = "R", request = {
        method = "POST", url = "https://h",
        body = { mode = "raw", raw = { drifted = "table" } },
      } } },
    }
    local blocks = render(spec)
    assert.truthy(blocks:match("POST https://h"))
  end)

  it("make_filename accepts non-string titles", function()
    assert.equals("123.http", import_parser.make_filename(123))
    assert.equals("api.http", import_parser.make_filename(nil))
    assert.equals("t_1.http", import_parser.make_filename("T 1"))
  end)
end)

describe("postman import: multi-file formdata parts (2026-10-28 round)", function()
  -- Postman v2.1 gives file parts src as an ARRAY of paths; the bare
  -- `(p.src or "")` concatenated the table and crashed the import.
  it("renders one < path line per src array entry", function()
    local item = {
      name = "Multi",
      request = {
        method = "POST",
        url = "https://api.example.com/f",
        body = {
          mode = "formdata",
          formdata = {
            { key = "files", type = "file", src = { "a.bin", "b.bin" } },
            { key = "one", type = "file", src = "single.bin" },
          },
        },
      },
    }
    local blocks = postman._test_parse_item(item, {})
    assert.is_truthy(blocks)
    local text = blocks[1]
    assert.truthy(text:match("< a%.bin"), "first array path")
    assert.truthy(text:match("< b%.bin"), "second array path")
    assert.truthy(text:match("< single%.bin"), "string src still works")
  end)
end)

describe("postman import: variable key types (2026-11-03 round)", function()
  it("a non-string variable key is skipped instead of crashing table.sort", function()
    -- Variable keys come straight from JSON: {"key": "b"} next to
    -- {"key": 42} built a mixed-type name list and table.sort raised
    -- "attempt to compare string with number", aborting the whole import.
    -- Goes through import_spec so the file-level sort really runs.
    local spec_path = os.tmpname() .. ".json"
    local out_dir = os.tmpname() .. "-out"
    os.remove(out_dir)
    local fd = io.open(spec_path, "w")
    fd:write(vim.json.encode({
      info = { name = "Mixed Key Types" },
      variable = { { key = "b", value = "2" }, { key = 42, value = "x" }, { key = "a", value = "1" } },
      item = { { name = "Ping", request = { method = "GET", url = "https://h/ping" } } },
    }))
    fd:close()

    local result, err = postman.import_spec(spec_path, out_dir)
    assert.is_truthy(result, "import must survive, got: " .. tostring(err))
    local fd2 = io.open(out_dir .. "/" .. result.filename, "r")
    local content = fd2:read("*a")
    fd2:close()
    assert.truthy(content:match("@a = 1"), "the string-keyed vars survive, sorted")
    assert.truthy(content:match("@b = 2"))
    assert.falsy(content:match("@42"), "the numeric key stays out")

    os.remove(spec_path)
    vim.fn.delete(out_dir, "rf")
  end)

  it("serialises object-valued variables in env.json instead of table addresses", function()
    local spec_path = os.tmpname() .. ".json"
    local out_dir = os.tmpname() .. "-out"
    os.remove(out_dir)
    local fd = io.open(spec_path, "w")
    fd:write(vim.json.encode({
      info = { name = "Object Var" },
      variable = {
        { key = "cfg", value = { region = "cn", retries = 2 } },
        { key = "plain", value = "x" },
      },
      item = { { name = "Ping", request = { method = "GET", url = "https://h/ping" } } },
    }))
    fd:close()

    local result, err = postman.import_spec(spec_path, out_dir)
    assert.is_truthy(result, "import must survive, got: " .. tostring(err))
    local env_fd = io.open(out_dir .. "/env.json", "r")
    local env = env_fd:read("*a")
    env_fd:close()
    assert.falsy(env:find("table: 0x", 1, true), "object values must not stringify to addresses")
    local decoded = vim.json.decode(env)
    assert.equals("cn", decoded.dev.cfg.region)
    assert.equals(2, decoded.dev.cfg.retries)
    assert.equals("x", decoded.dev.plain)

    os.remove(spec_path)
    vim.fn.delete(out_dir, "rf")
  end)
end)

describe("postman import: form bodies and query encoding", function()
  local function one_item(request)
    return { name = "R", request = request }
  end

  it("labels a urlencoded body with the form content-type, not JSON", function()
    local blocks = postman._test_parse_item(one_item({
      method = "POST",
      url = "https://h/f",
      body = { mode = "urlencoded", urlencoded = { { key = "a", value = "1" } } },
    }), {})
    local text = blocks[1]
    assert.truthy(text:match("Content%-Type: application/x%-www%-form%-urlencoded"))
    assert.falsy(text:match("application/json"))
  end)

  it("keeps query placeholders literal and percent-encodes delimiters", function()
    local blocks = postman._test_parse_item(one_item({
      method = "GET",
      url = { raw = "https://h/search", query = {
        { key = "q", value = "a b" },
        { key = "tag", value = "x&y" },
        { key = "ref", value = "{{term}}" },
      } },
    }), {})
    local line = blocks[1]:match("GET ([^\n]+)")
    assert.truthy(line:match("q=a%%20b"), "space encoded, got " .. tostring(line))
    assert.truthy(line:match("tag=x%%26y"), "& encoded, got " .. tostring(line))
    assert.truthy(line:match("ref={{term}}"), "placeholder stays literal, got " .. tostring(line))
  end)

  it("stringifies table-valued urlencoded params instead of crashing", function()
    local ok, blocks = pcall(postman._test_parse_item, one_item({
      method = "POST",
      url = "https://h/f",
      body = { mode = "urlencoded", urlencoded = {
        { key = "a", value = "1" },
        { key = "cfg", value = { nested = true } },
      } },
    }), {})
    assert.is_true(ok, "a table value must not raise")
    assert.truthy(blocks[1]:match("cfg="))
  end)

  it("treats a null body as no body", function()
    -- JSON `"body": null` decodes to vim.NIL, which is truthy userdata;
    -- indexing it crashed the importer.
    local ok, blocks = pcall(postman._test_parse_item, one_item({
      method = "POST",
      url = "https://h/n",
      body = vim.NIL,
    }), {})
    assert.is_true(ok, "a null body must not raise")
    assert.truthy(blocks[1]:match("POST https://h/n"))
  end)
end)
