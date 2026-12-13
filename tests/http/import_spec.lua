--- Tests for the import/run cross-file reference resolution module.
local import_mod = require("poste-http.http.import")
local state = require("poste-http.state")
local imp = import_mod

describe("parse_import_line", function()
  it("parses bare import", function()
    local r = imp.parse_import_line("import ./auth.http")
    assert.are_equal("bare", r.type)
    assert.are_equal("./auth.http", r.path)
  end)

  it("parses aliased import", function()
    local r = imp.parse_import_line("import ./orders.http as orders")
    assert.are_equal("aliased", r.type)
    assert.are_equal("./orders.http", r.path)
    assert.are_equal("orders", r.alias)
  end)

  it("rejects non-import lines", function()
    assert.is_nil(imp.parse_import_line("### Request"))
    assert.is_nil(imp.parse_import_line("@var = value"))
    assert.is_nil(imp.parse_import_line(""))
    assert.is_nil(imp.parse_import_line("run #Login"))
  end)

  it("handles leading whitespace", function()
    local r = imp.parse_import_line("  import ./auth.http")
    assert.are_equal("bare", r.type)
  end)

  it("accepts a tab separator between keyword and path", function()
    -- The guard used to require a literal space while the extractor matched
    -- %s+, so "import\t./auth.http" was silently not an import.
    local r = imp.parse_import_line("import\t./auth.http")
    assert.are_equal("bare", r.type)
    assert.are_equal("./auth.http", r.path)

    local run = imp.parse_run_line("run\t#Login")
    assert.are_equal("by_name", run.type)
    assert.are_equal("Login", run.name)
  end)
end)

describe("parse_run_line", function()
  it("parses run #Name", function()
    local r = imp.parse_run_line("run #Login")
    assert.are_equal("by_name", r.type)
    assert.are_equal("Login", r.name)
    assert.is_true(next(r.vars) == nil)
  end)

  it("parses run #alias.Name", function()
    local r = imp.parse_run_line("run #orders.ListOrders")
    assert.are_equal("by_alias", r.type)
    assert.are_equal("orders", r.alias)
    assert.are_equal("ListOrders", r.name)
  end)

  it("parses run ./path", function()
    local r = imp.parse_run_line("run ./batch.http")
    assert.are_equal("by_path", r.type)
    assert.are_equal("./batch.http", r.path)
  end)

  it("parses run with variable overrides", function()
    local r = imp.parse_run_line("run #Login (@token=xyz)")
    assert.are_equal("by_name", r.type)
    assert.are_equal("Login", r.name)
    assert.are_equal("xyz", r.vars.token)
  end)

  it("parses run with multiple variable overrides", function()
    local r = imp.parse_run_line("run #Login (@token=xyz, @env=staging)")
    assert.are_equal("by_name", r.type)
    assert.are_equal("xyz", r.vars.token)
    assert.are_equal("staging", r.vars.env)
  end)

  it("trims trailing spaces from inline variable values", function()
    local r = imp.parse_run_line("run #Login (@token=xyz, @env=staging   )")
    assert.are_equal("xyz", r.vars.token)
    assert.are_equal("staging", r.vars.env)
  end)

  it("rejects non-run lines", function()
    assert.is_nil(imp.parse_run_line("### Request"))
    assert.is_nil(imp.parse_run_line(""))
    assert.is_nil(imp.parse_run_line("import ./auth.http"))
  end)
end)

describe("resolve_path", function()
  it("keeps absolute paths", function()
    local r = imp.resolve_path("/absolute/path.http", "/dir")
    assert.are_equal("/absolute/path.http", r)
  end)

  it("resolves relative paths", function()
    local r = imp.resolve_path("./sub/file.http", "/base/dir")
    assert.are_equal("/base/dir/sub/file.http", r)
  end)
end)

describe("resolve_run_at_cursor honours the cursor line", function()
  local buf, imported

  before_each(function()
    imported = os.tmpname() .. ".http"
    local f = io.open(imported, "w")
    f:write(table.concat({
      "### One",
      "GET /one",
      "",
      "### Two",
      "GET /two",
    }, "\n"))
    f:close()
  end)

  after_each(function()
    if buf then pcall(vim.api.nvim_buf_delete, buf, { force = true }) end
    os.remove(imported)
  end)

  it("executes the directive under the cursor, not the block's first one", function()
    buf = vim.api.nvim_create_buf(true, true)
    vim.api.nvim_buf_set_name(buf, os.tmpname() .. ".http")
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
      "import " .. imported,
      "",
      "### Directives",
      "run #One",
      "run #Two",
    })

    local first = import_mod.resolve_run_at_cursor(buf, 4)
    local second = import_mod.resolve_run_at_cursor(buf, 5)
    assert.equals("One", first.request_name)
    assert.equals("Two", second.request_name)
  end)

  it("does nothing when the cursor is on an ordinary request line", function()
    buf = vim.api.nvim_create_buf(true, true)
    vim.api.nvim_buf_set_name(buf, os.tmpname() .. ".http")
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
      "import " .. imported,
      "",
      "### Regular",
      "GET /plain",
      "run #One",
    })

    local resolved = import_mod.resolve_run_at_cursor(buf, 4)
    assert.equals("none", resolved.action)
  end)
end)

describe("extract_request_names", function()
  it("extracts named blocks", function()
    local content = "### Login\nGET /api/login\n\n### Logout\nGET /api/logout\n"
    local names = imp.extract_request_names(content)
    assert.are_equal(2, #names)
    assert.are_equal("Login", names[1].name)
    assert.are_equal(1, names[1].line)
    assert.are_equal("Logout", names[2].name)
    assert.are_equal(4, names[2].line)
  end)

  it("returns empty for no blocks", function()
    local content = "@var = value\n"
    local names = imp.extract_request_names(content)
    assert.are_equal(0, #names)
  end)

  it("ignores nameless ###", function()
    local content = "###\nGET /api\n"
    local names = imp.extract_request_names(content)
    assert.are_equal(0, #names)
  end)
end)

describe("resolve_reference", function()
  local index = {
    bare = {
      {
        path = "/dir/auth.http",
        requests = { { name = "Login", line = 1 }, { name = "Logout", line = 4 } },
      },
    },
    aliased = {
      orders = {
        path = "/dir/orders.http",
        requests = { { name = "ListOrders", line = 1 }, { name = "GetOrder", line = 5 } },
      },
    },
    errors = {},
    warnings = {},
  }

  it("resolves bare reference", function()
    local r = imp.resolve_reference("Login", index)
    assert.are_equal("/dir/auth.http", r.path)
    assert.are_equal(1, r.line)
  end)

  it("resolves aliased reference", function()
    local r = imp.resolve_reference("orders.ListOrders", index)
    assert.are_equal("/dir/orders.http", r.path)
    assert.are_equal(1, r.line)
  end)

  it("falls back to the bare scan when a dotted name is a literal request name", function()
    -- Regression: any dotted reference was parsed as alias.Name and returned
    -- nil when the alias was unknown, making a bare import's request named
    -- "Get User.v2" unresolvable. Alias form still wins on a real match.
    local dotted_index = {
      bare = {
        {
          path = "/dir/users.http",
          requests = { { name = "Get User.v2", line = 3 } },
        },
      },
      aliased = {},
      errors = {},
      warnings = {},
    }
    local r = imp.resolve_reference("Get User.v2", dotted_index)
    assert.are_equal("/dir/users.http", r.path)
    assert.are_equal(3, r.line)
  end)

  it("returns nil for unknown reference", function()
    assert.is_nil(imp.resolve_reference("Unknown", index))
  end)

  it("returns nil for unknown alias", function()
    assert.is_nil(imp.resolve_reference("bad.Name", index))
  end)
end)

describe("Lua import support", function()
  describe("parse_import_line with .lua", function()
    it("parses import ./variables.lua as m", function()
      local r = imp.parse_import_line("import ./variables.lua as m")
      assert.are_equal("aliased", r.type)
      assert.are_equal("./variables.lua", r.path)
      assert.are_equal("m", r.alias)
    end)

    it("parses import ./vars.lua (bare)", function()
      local r = imp.parse_import_line("import ./vars.lua")
      assert.are_equal("bare", r.type)
      assert.are_equal("./vars.lua", r.path)
    end)
  end)

  describe("build_import_index with .lua", function()
    it("loads Lua module exports", function()
      local tmpfile = os.tmpname() .. ".lua"
      local f = io.open(tmpfile, "w")
      f:write("return { an_int_value = 100, name = 'lex', tags = { 'rust', 'lua' } }")
      f:close()

      local imports = {
        { type = "aliased", path = tmpfile, alias = "m" },
      }
      local index = import_mod.build_import_index(imports, "/tmp")

      assert.are_equal(0, #index.errors)
      assert.is_not_nil(index.aliased.m)
      assert.is_true(index.aliased.m.is_lua)
      assert.are_equal(100, index.aliased.m.exports.an_int_value)
      assert.are_equal("lex", index.aliased.m.exports.name)
      assert.are_equal("rust", index.aliased.m.exports.tags[1])

      os.remove(tmpfile)
    end)

    it("reports Lua load errors", function()
      local tmpfile = os.tmpname() .. ".lua"
      local f = io.open(tmpfile, "w")
      f:write("this is not valid lua {{{")
      f:close()

      local imports = {
        { type = "aliased", path = tmpfile, alias = "bad" },
      }
      local index = import_mod.build_import_index(imports, "/tmp")

      assert.are_equal(1, #index.errors)
      assert.matches("Cannot load Lua import", index.errors[1])

      os.remove(tmpfile)
    end)

    it("reports Lua runtime errors", function()
      local tmpfile = os.tmpname() .. ".lua"
      local f = io.open(tmpfile, "w")
      f:write("error('boom')")
      f:close()

      local imports = {
        { type = "aliased", path = tmpfile, alias = "bad" },
      }
      local index = import_mod.build_import_index(imports, "/tmp")

      assert.are_equal(1, #index.errors)
      assert.matches("Cannot execute Lua import", index.errors[1])

      os.remove(tmpfile)
    end)

    it("loads bare Lua import", function()
      local tmpfile = os.tmpname() .. ".lua"
      local f = io.open(tmpfile, "w")
      f:write("return { key = 'value' }")
      f:close()

      local imports = {
        { type = "bare", path = tmpfile },
      }
      local index = import_mod.build_import_index(imports, "/tmp")

      assert.are_equal(0, #index.errors)
      assert.are_equal(1, #index.bare)
      assert.is_true(index.bare[1].is_lua)
      assert.are_equal("value", index.bare[1].exports.key)

      os.remove(tmpfile)
    end)

    it("executes a Lua import file once per mtime, not once per re-index", function()
      -- build_import_index runs on every `#` completion (cache
      -- collect_import_index path). Bare-loading here re-EXECUTED the file
      -- each time — side effects stacked per keystroke.
      local tmpfile = os.tmpname() .. ".lua"
      local f = io.open(tmpfile, "w")
      f:write("_G.__POSTE_IMPORT_EXEC_COUNT = (_G.__POSTE_IMPORT_EXEC_COUNT or 0) + 1\nreturn { v = 1 }")
      f:close()

      _G.__POSTE_IMPORT_EXEC_COUNT = nil
      local imports = { { type = "aliased", path = tmpfile, alias = "m" } }
      import_mod.build_import_index(imports, "/tmp")
      import_mod.build_import_index(imports, "/tmp")
      import_mod.build_import_index(imports, "/tmp")
      assert.equals(1, _G.__POSTE_IMPORT_EXEC_COUNT,
        "three re-indexes of the same file must execute it once")

      -- Editing the file bumps the mtime and must re-execute.
      f = io.open(tmpfile, "w")
      f:write("_G.__POSTE_IMPORT_EXEC_COUNT = (_G.__POSTE_IMPORT_EXEC_COUNT or 0) + 1\nreturn { v = 2 }")
      f:close()
      local index = import_mod.build_import_index(imports, "/tmp")
      assert.equals(2, _G.__POSTE_IMPORT_EXEC_COUNT, "an edited file re-executes")
      assert.equals(2, index.aliased.m.exports.v)

      _G.__POSTE_IMPORT_EXEC_COUNT = nil
      os.remove(tmpfile)
    end)

    it("reports a failed Lua import into index.errors", function()
      -- build_import_index used to own its own bare load; now the failure
      -- message must still land in index.errors (via the cached loader).
      local tmpfile = os.tmpname() .. ".lua"
      local f = io.open(tmpfile, "w")
      f:write("error('boom from loader')")
      f:close()

      local index = import_mod.build_import_index(
        { { type = "aliased", path = tmpfile, alias = "bad" } }, "/tmp")
      assert.are_equal(1, #index.errors)
      assert.matches("Cannot execute Lua import", index.errors[1])

      os.remove(tmpfile)
    end)
  end)

  describe("resolve_path_for_export", function()
    it("resolves top-level key", function()
      local exports = { name = "lex", age = 23 }
      assert.are_equal("lex", imp.resolve_path_for_export(exports, "name"))
      assert.are_equal(23, imp.resolve_path_for_export(exports, "age"))
    end)

    it("resolves nested key", function()
      local exports = { person = { name = "lex", age = 23 } }
      assert.are_equal("lex", imp.resolve_path_for_export(exports, "person.name"))
      assert.are_equal(23, imp.resolve_path_for_export(exports, "person.age"))
    end)

    it("resolves array index", function()
      local exports = { tags = { "rust", "lua", "neovim" } }
      assert.are_equal("rust", imp.resolve_path_for_export(exports, "tags[1]"))
      assert.are_equal("lua", imp.resolve_path_for_export(exports, "tags[2]"))
      assert.are_equal("neovim", imp.resolve_path_for_export(exports, "tags[3]"))
    end)

    it("resolves deeply nested path", function()
      local exports = { data = { items = { { id = 1, name = "alice" } } } }
      assert.are_equal(1, imp.resolve_path_for_export(exports, "data.items[1].id"))
      assert.are_equal("alice", imp.resolve_path_for_export(exports, "data.items[1].name"))
    end)

    it("returns nil for unknown key", function()
      local exports = { name = "lex" }
      assert.is_nil(imp.resolve_path_for_export(exports, "unknown"))
      assert.is_nil(imp.resolve_path_for_export(exports, "name.unknown"))
    end)
  end)

  describe("value_to_http_string", function()
    it("converts number to string", function()
      assert.are_equal("100", imp.value_to_http_string(100))
    end)

    it("keeps string as-is", function()
      assert.are_equal("hello", imp.value_to_http_string("hello"))
    end)

    it("encodes table as JSON", function()
      local result = imp.value_to_http_string({ name = "lex", age = 23 })
      -- vim.json.encode may order keys differently; check structure
      local ok, decoded = pcall(vim.json.decode, result)
      assert.is_true(ok)
      assert.are_equal("lex", decoded.name)
      assert.are_equal(23, decoded.age)
    end)

    it("converts boolean to string", function()
      assert.are_equal("true", imp.value_to_http_string(true))
    end)

    it("returns empty for nil", function()
      assert.are_equal("", imp.value_to_http_string(nil))
    end)
  end)

  describe("resolve_lua_imports", function()
    it("replaces {{alias.key}} in content", function()
      local tmpfile = os.tmpname() .. ".lua"
      local f = io.open(tmpfile, "w")
      f:write("return { an_int_value = 100, name = 'lex' }")
      f:close()

      local content = ("import %s as m\n\n### Test\nPOST /post/{{m.an_int_value}}\nContent-Type: application/json\n\n{\"name\": \"{{m.name}}\"}"):format(tmpfile)
      local result = import_mod.resolve_lua_imports(content, "/tmp")
      assert.matches("POST /post/100", result)
      assert.matches('"name": "lex"', result)

      os.remove(tmpfile)
    end)

    it("replaces @var = alias.key lines", function()
      local tmpfile = os.tmpname() .. ".lua"
      local f = io.open(tmpfile, "w")
      f:write("return { person = { name = 'lex', age = 23 } }")
      f:close()

      local content = ("import %s as m\n\n@my_person = m.person\n\n### Test\nPOST /test\n\n{{my_person}}"):format(tmpfile)
      local result = import_mod.resolve_lua_imports(content, "/tmp")
      assert.matches('@my_person = ', result)
      assert.matches('"name":"lex"', result)
      assert.matches('"age":23', result)

      os.remove(tmpfile)
    end)

    it("{{tmp_var}} in body expands via @var = alias.key", function()
      local tmpfile = os.tmpname() .. ".lua"
      local f = io.open(tmpfile, "w")
      f:write("return { person = { name = 'lex', age = 23 } }")
      f:close()

      local content = ("import %s as m\n@my_data = m.person\n\n### Test\nPOST /test\n\n{{my_data}}"):format(tmpfile)
      local result = import_mod.resolve_lua_imports(content, "/tmp")
      -- @my_data should be resolved to JSON value
      assert.matches('@my_data = ', result)
      -- {{my_data}} stays as-is (Rust parser handles substitution)
      assert.matches('{{my_data}}', result)

      os.remove(tmpfile)
    end)

    it("preserves content when no Lua imports", function()
      local content = [[
### Test
POST /test

{"key": "value"}
]]
      local result = import_mod.resolve_lua_imports(content, "/tmp")
      assert.are_equal(content, result)
    end)

    it("strips import lines from content", function()
      local tmpfile = os.tmpname() .. ".lua"
      local f = io.open(tmpfile, "w")
      f:write("return { val = 42 }")
      f:close()

      local content = ("import %s as m\n\n### Test\nPOST /test\n"):format(tmpfile)
      local result = import_mod.resolve_lua_imports(content, "/tmp")
      -- Import line becomes blank line (preserves line count)
      local lines = vim.split(result, "\n", { plain = true })
      assert.are_equal("", vim.trim(lines[1]))
      assert.are_equal("### Test", lines[3])

      os.remove(tmpfile)
    end)
  end)

  describe("resolve_lua_keypath", function()
    local tmpfile
    local content

    before_each(function()
      tmpfile = os.tmpname() .. ".lua"
      local f = io.open(tmpfile, "w")
      f:write("return { a_string = 'hello', person = { name = 'lex', age = 23 }, tags = { 'red', 'green' } }")
      f:close()
      content = ("import %s as m\n\n@my_name = m.a_string\n@person_name = m.person.name\n"):format(tmpfile)
    end)

    after_each(function()
      os.remove(tmpfile)
    end)

    it("resolves a top-level keypath", function()
      assert.are_equal("hello", import_mod.resolve_lua_keypath("m.a_string", content, "/tmp"))
    end)

    it("resolves a nested keypath", function()
      assert.are_equal("23", import_mod.resolve_lua_keypath("m.person.age", content, "/tmp"))
      assert.are_equal("lex", import_mod.resolve_lua_keypath("m.person.name", content, "/tmp"))
    end)

    it("resolves an array-indexed keypath", function()
      assert.are_equal("red", import_mod.resolve_lua_keypath("m.tags[1]", content, "/tmp"))
    end)

    it("returns nil for an unknown alias", function()
      assert.is_nil(import_mod.resolve_lua_keypath("x.nope", content, "/tmp"))
    end)

    it("returns nil for an unknown keypath", function()
      assert.is_nil(import_mod.resolve_lua_keypath("m.nope", content, "/tmp"))
    end)
  end)
end)

describe("execute_import_via_curl", function()
  local orig_execute
  local orig_describe

  before_each(function()
    package.loaded["poste-http.http.import"] = nil
    package.loaded["poste-http.http.import_exec"] = nil
    package.loaded["poste-http.http.curl_exec"] = nil
    package.loaded["poste-http.http.describe"] = nil
    state.pending_request = nil
    orig_execute = nil
    orig_describe = nil
  end)

  after_each(function()
    state.pending_request = nil
    if orig_execute then
      package.loaded["poste-http.http.curl_exec"] = nil
    end
    if orig_describe then
      package.loaded["poste-http.http.describe"] = nil
    end
    package.loaded["poste-http.http.import"] = nil
    package.loaded["poste-http.http.import_exec"] = nil
  end)

  it("sets state.pending_request with Authorization header before curl execution", function()
    -- Mock describe to return a valid block, avoiding tree-sitter dependency
    local mock_describe = {
      describe_content = function()
        return {
          {
            name = "GetUser",
            line = 1,
            end_line = 3,
            method = "GET",
            path = "/api/users/42",
            headers = { { "Authorization", "Bearer token123" } },
            body = "",
            request_line = "GET /api/users/42",
          },
        }, nil
      end,
      block_at_line = function(blocks, line)
        return blocks[1]
      end,
      to_req_block = function(meta)
        return {
          request_line = meta.request_line or "",
          headers = meta.headers or {},
          name = meta.name or "",
          method = meta.method or "",
          path = meta.path or "",
          body = meta.body or "",
        }
      end,
      headers_str = function(meta)
        local parts = {}
        for _, h in ipairs(meta.headers or {}) do
          table.insert(parts, h[1] .. ": " .. (h[2] or ""))
        end
        return table.concat(parts, "\n")
      end,
    }
    package.loaded["poste-http.http.describe"] = mock_describe

    -- Mock curl_exec.execute to avoid real curl execution
    local curl_exec = require("poste-http.http.curl_exec")
    orig_execute = curl_exec.execute
    curl_exec.execute = function(opts, callback)
      callback({ status = 200, body = "ok", headers = {}, metadata = {} })
    end

    import_mod = require("poste-http.http.import")
    local content = [[
### GetUser
GET /api/users/42
Authorization: Bearer token123
]]
    import_mod.execute_import_via_curl(content, "/tmp/test.http", 1, "default", function(response) end)

    assert.is_not_nil(state.pending_request)
    assert.is_not_nil(state.pending_request.headers_str)
    assert.matches("Authorization: Bearer token123", state.pending_request.headers_str)
  end)

  it("enriches the response with request metadata and name", function()
    local mock_describe = {
      describe_content = function()
        return {
          {
            name = "Login",
            line = 1,
            end_line = 4,
            method = "POST",
            path = "/api/login",
            headers = {
              { "Content-Type", "application/json" },
              { "Authorization", "Bearer token123" },
            },
            body = '{"username": "alice"}',
            request_line = "POST /api/login",
          },
        }, nil
      end,
      block_at_line = function(blocks, _)
        return blocks[1]
      end,
      to_req_block = function(meta)
        return {
          request_line = meta.request_line or "",
          headers = meta.headers or {},
          name = meta.name or "",
          method = meta.method or "",
          path = meta.path or "",
          body = meta.body or "",
        }
      end,
      headers_str = function(meta)
        local parts = {}
        for _, h in ipairs(meta.headers or {}) do
          table.insert(parts, h[1] .. ": " .. (h[2] or ""))
        end
        return table.concat(parts, "\n")
      end,
    }
    package.loaded["poste-http.http.describe"] = mock_describe

    local curl_exec = require("poste-http.http.curl_exec")
    orig_execute = curl_exec.execute
    curl_exec.execute = function(_, callback)
      callback({ status = 200, body = '{"token":"abc"}', headers = {}, metadata = {} })
    end

    import_mod = require("poste-http.http.import")
    local got
    import_mod.execute_import_via_curl([[
### Login
POST /api/login
Content-Type: application/json

{"username": "alice"}
]], "/tmp/test.http", 1, "default", function(response)
      got = response
    end)

    assert.is_not_nil(got)
    assert.are_equal("POST", got.metadata.method)
    assert.matches("Content%-Type: application/json", got.metadata.request_headers)
    assert.matches("Authorization: Bearer token123", got.metadata.request_headers)
    assert.are_equal('{"username": "alice"}', got.metadata.request_body)
    assert.are_equal("Login", got.request_name)
    assert.are_equal("default", got.metadata.env)
    assert.is_not_nil(got.metadata.timestamp)
  end)
end)

describe("resolve_request_reference", function()
  local req_file
  local buf

  before_each(function()
    package.loaded["poste-http.http.import"] = nil
    package.loaded["poste-http.http.import_exec"] = nil
    req_file = os.tmpname() .. ".http"
    local f = io.open(req_file, "w")
    f:write("### login\nPOST /login\n\n### get_profile\nGET /profile\n")
    f:close()
    buf = vim.api.nvim_create_buf(true, true)
  end)

  after_each(function()
    os.remove(req_file)
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    package.loaded["poste-http.http.import"] = nil
    package.loaded["poste-http.http.import_exec"] = nil
  end)

  local function set_buffer_content(lines)
    vim.api.nvim_buf_set_name(buf, os.tmpname() .. ".http")
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  end

  it("resolves an aliased reference from the buffer's imports", function()
    set_buffer_content({ "import " .. req_file .. " as alias" })
    import_mod = require("poste-http.http.import")
    local r = import_mod.resolve_request_reference("#alias.login", buf)
    assert.are_equal("execute", r.action)
    assert.are_equal(req_file, r.path)
    assert.are_equal("login", r.request_name)
  end)

  it("resolves a bare reference", function()
    set_buffer_content({ "import " .. req_file })
    import_mod = require("poste-http.http.import")
    local r = import_mod.resolve_request_reference("#get_profile", buf)
    assert.are_equal(req_file, r.path)
    assert.are_equal("get_profile", r.request_name)
  end)

  it("returns nil and an error for an unknown reference", function()
    set_buffer_content({ "import " .. req_file .. " as alias" })
    import_mod = require("poste-http.http.import")
    local r, err = import_mod.resolve_request_reference("#nope", buf)
    assert.is_nil(r)
    assert.matches("not found", err)
  end)
end)

describe("execute_request_reference", function()
  local orig_resolve
  local orig_execute

  before_each(function()
    package.loaded["poste-http.http.import"] = nil
    package.loaded["poste-http.http.import_exec"] = nil
    import_mod = require("poste-http.http.import")
    orig_resolve = import_mod.resolve_request_reference
    orig_execute = import_mod.execute_run_directive
  end)

  after_each(function()
    import_mod.resolve_request_reference = orig_resolve
    import_mod.execute_run_directive = orig_execute
    package.loaded["poste-http.http.import"] = nil
    package.loaded["poste-http.http.import_exec"] = nil
  end)

  it("stringifies Lua arg values into run variable overrides", function()
    import_mod.resolve_request_reference = function()
      return { action = "execute", path = "/tmp/a.http", line = 1, request_name = "login", vars = {} }
    end
    local captured
    import_mod.execute_run_directive = function(opts, callback)
      captured = opts
      callback(true, { status = 200, body = "{}" })
    end

    local ok, response, name = false
    import_mod.execute_request_reference("#alias.login", { token = 42, flag = true, obj = { a = 1 } }, nil, function(a, b, c)
      ok, response, name = a, b, c
    end)

    assert.is_true(ok)
    assert.are_equal(200, response.status)
    assert.are_equal("login", name)
    assert.are_equal("42", captured.vars.token)
    assert.are_equal("true", captured.vars.flag)
    assert.are_equal(vim.json.encode({ a = 1 }), captured.vars.obj)
  end)

  it("reports an unresolvable reference without executing", function()
    import_mod.resolve_request_reference = function()
      return nil, "Request 'nope' not found in imports"
    end
    local executed = false
    import_mod.execute_run_directive = function()
      executed = true
    end

    local ok, response, name, err
    import_mod.execute_request_reference("#nope", {}, nil, function(a, b, c, d)
      ok, response, name, err = a, b, c, d
    end)

    assert.is_false(ok)
    assert.is_nil(response)
    assert.is_nil(name)
    assert.matches("not found", err)
    assert.is_false(executed)
  end)
end)

describe("execute_run_directive post-script positioning", function()
  local req_file
  local buf
  local orig_curl_execute
  local mock_describe

  before_each(function()
    package.loaded["poste-http.http.import"] = nil
    package.loaded["poste-http.http.import_exec"] = nil
    package.loaded["poste-http.http.curl_exec"] = nil
    package.loaded["poste-http.http.describe"] = nil
    state.last_script_logs = nil
    state.global_vars = {}

    req_file = os.tmpname() .. ".http"
    local f = io.open(req_file, "w")
    -- the trailing space after "{%" is the point: the parser must tolerate it
    f:write(table.concat({
      "### login",
      "> {% ",
      '  client.log("post-script-ran")',
      "%}",
      "",
      "< {% ",
      '  request.variables.set("a", "1")',
      '  request.variables.set("b", "2")',
      "%}",
      "GET /login",
    }, "\n"))
    f:close()

    buf = vim.api.nvim_create_buf(true, true)
    vim.api.nvim_buf_set_name(buf, os.tmpname() .. ".http")
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
      "### Run login",
      "run #login (@foo=bar)",
    })

    mock_describe = {
      describe_content = function()
        return {
          {
            name = "login",
            line = 1,
            end_line = 12,
            method = "GET",
            path = "/login",
            headers = {},
            body = "",
            request_line = "GET /login",
          },
        }, nil
      end,
      block_at_line = function(blocks, _)
        return blocks[1]
      end,
      to_req_block = function(meta)
        return {
          request_line = meta.request_line or "",
          headers = meta.headers or {},
          name = meta.name or "",
          method = meta.method or "",
          path = meta.path or "",
          body = meta.body or "",
        }
      end,
      headers_str = function(meta)
        local parts = {}
        for _, h in ipairs(meta.headers or {}) do
          table.insert(parts, h[1] .. ": " .. (h[2] or ""))
        end
        return table.concat(parts, "\n")
      end,
    }
    package.loaded["poste-http.http.describe"] = mock_describe

    local curl_exec = require("poste-http.http.curl_exec")
    orig_curl_execute = curl_exec.execute
    curl_exec.execute = function(_, callback)
      callback({ status = 200, status_text = "OK", body = "{}", headers = {}, metadata = {} })
    end
  end)

  after_each(function()
    state.last_script_logs = nil
    state.global_vars = {}
    if orig_curl_execute then
      package.loaded["poste-http.http.curl_exec"] = nil
    end
    package.loaded["poste-http.http.describe"] = nil
    package.loaded["poste-http.http.import"] = nil
    package.loaded["poste-http.http.import_exec"] = nil
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    os.remove(req_file)
  end)

  it("runs the target post-script when pre-script injection shifts block lines", function()
    import_mod = require("poste-http.http.import")

    import_mod.execute_run_directive({
      action = "execute",
      path = req_file,
      line = 1,
      request_name = "login",
      vars = { foo = "bar" },
    }, function() end)

    assert.is_not_nil(state.last_script_logs, "post-script never ran")
    local found = false
    for _, msg in ipairs(state.last_script_logs or {}) do
      if msg == "post-script-ran" then
        found = true
      end
    end
    assert.is_true(found, "assertion block was skipped after pre-script injection")
  end)
end)

describe("resolve_reference with Lua import entries", function()
  -- Bare/aliased Lua imports are indexed without a `requests` field;
  -- resolving any name past such an entry must skip it, not crash.
  local index = {
    bare = {
      { path = "/dir/helpers.lua", exports = { sig = function() end }, is_lua = true },
      { path = "/dir/auth.http", requests = { { name = "Login", line = 1 } } },
    },
    aliased = {
      m = { path = "/dir/vars.lua", exports = { key = "value" }, is_lua = true },
    },
    errors = {},
    warnings = {},
  }

  it("skips bare Lua entries instead of erroring on nil requests", function()
    assert.is_nil(imp.resolve_reference("Missing", index))
  end)

  it("still resolves past a bare Lua entry", function()
    local r = imp.resolve_reference("Login", index)
    assert.are_equal("/dir/auth.http", r.path)
  end)

  it("returns nil for aliased Lua entry instead of erroring", function()
    assert.is_nil(imp.resolve_reference("m.Anything", index))
  end)
end)

describe("import status with Lua imports", function()
  it("renders bare Lua imports as Lua modules without erroring", function()
    local tmpfile = os.tmpname() .. ".lua"
    local f = io.open(tmpfile, "w")
    f:write("return { key = 'value' }")
    f:close()

    local buf = vim.api.nvim_create_buf(true, true)
    vim.api.nvim_buf_set_name(buf, "/tmp/status_demo.http")
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
      "import " .. tmpfile,
      "run #Later",
    })
    vim.api.nvim_set_current_buf(buf)

    local ok, out = pcall(require("poste-http.http.import").status)
    os.remove(tmpfile)
    vim.api.nvim_buf_delete(buf, { force = true })

    assert.is_true(ok, "status() must not error on bare Lua imports")
    local joined = table.concat(out or {}, "\n")
    assert.matches("Lua module", joined)
  end)
end)

describe("execute_all_requests prompt cancellation", function()
  local resolve_mod
  local orig_resolve

  before_each(function()
    resolve_mod = require("poste-http.http.resolve")
    orig_resolve = resolve_mod.resolve
  end)

  after_each(function()
    resolve_mod.resolve = orig_resolve
  end)

  it("keeps the batch going when the user cancels a prompt", function()
    -- Before the fix a cancelled prompt handed nil to find_block_end,
    -- which raised and halted the whole batch (execute_next never ran).
    resolve_mod.resolve = function(_content, _opts, cb) cb(nil) end

    local batch_file = os.tmpname() .. ".http"
    local f = io.open(batch_file, "w")
    f:write("### one\nGET /one\n\n### two\nGET /two\n")
    f:close()

    local done = false
    local ok, results
    import_mod.execute_all_requests(batch_file, "### one\nGET /one\n\n### two\nGET /two\n", nil,
      function(success, res)
        done = true
        ok = success
        results = res
      end)
    os.remove(batch_file)

    vim.wait(1000, function() return done end)
    assert.is_true(done, "batch callback never fired after a cancelled prompt")
    assert.is_true(ok)
    assert.are_equal(2, #results)
    assert.are_equal("Cancelled", results[1].response.status_text)
    assert.are_equal("Cancelled", results[2].response.status_text)
  end)

  it("progress notifications show the right ordinal for each request", function()
    -- idx is an upvalue shared across execute_next recursions; reading it
    -- inside vim.schedule evaluated the CURRENT value at fire time, so the
    -- first request's notification could show the second request's ordinal
    -- ("[2/2] one — cancelled") whenever the loop advanced first.
    -- Pump the loop first: the previous test's vim.schedules fire here, and
    -- without a drain they would land in this test's capture table.
    vim.wait(50, function() return false end)
    resolve_mod.resolve = function(_content, _opts, cb) cb(nil) end

    local notified = {}
    local orig_vim_notify = vim.notify
    vim.notify = function(msg) table.insert(notified, msg) end

    local batch_file = os.tmpname() .. ".http"
    local f = io.open(batch_file, "w")
    f:write("### one\nGET /one\n\n### two\nGET /two\n")
    f:close()

    local done = false
    import_mod.execute_all_requests(batch_file, "### one\nGET /one\n\n### two\nGET /two\n", nil,
      function() done = true end)
    os.remove(batch_file)

    vim.wait(1000, function() return done end)
    vim.wait(1000, function() return #notified >= 2 end)
    vim.notify = orig_vim_notify

    assert.are_equal(2, #notified, "both cancellations must notify: " .. table.concat(notified, " | "))
    assert.matches("%[1/2%] one — cancelled", notified[1])
    assert.matches("%[2/2%] two — cancelled", notified[2])
  end)
end)

describe("Lua import module cache invalidation", function()
  it("re-reads a Lua import after the file changes on disk", function()
    -- The cache used to live forever: editing the imported data file never
    -- showed up until nvim restarted. Cache entries are now keyed by mtime.
    local tmpfile = os.tmpname() .. ".lua"
    local f = io.open(tmpfile, "w")
    f:write("return { version = 1 }")
    f:close()

    local content = "import " .. tmpfile .. " as m\n### t\nGET /{{m.version}}\n"
    local buf_dir = vim.fn.getcwd()
    local out = imp.resolve_lua_imports(content, buf_dir)
    assert.truthy(out:match("GET /1"), "first read resolves to version 1")

    -- rewrite + bump mtime (os.time granularity is fine: nsec differs)
    f = io.open(tmpfile, "w")
    f:write("return { version = 2 }")
    f:close()

    out = imp.resolve_lua_imports(content, buf_dir)
    os.remove(tmpfile)
    assert.truthy(out:match("GET /2"), "edited import file must invalidate the cache")
  end)
end)

describe("execute_run_directive", function()
  it("notifies the user when the import prompt is cancelled (no silent ✘)", function()
    -- Regression: the cancel path only wrote a state.log WARN, so the run
    -- directive's error sign appeared with no message anywhere (REVIEW
    -- 2026-09-30: silent-failure branch in the run-directive chain).
    local resolve_mod = require("poste-http.http.resolve")
    local orig_resolve = resolve_mod.resolve
    resolve_mod.resolve = function(_content, _opts, on_complete) on_complete(nil) end

    local target = os.tmpname() .. ".http"
    local f = io.open(target, "w")
    f:write("### GetUser\nGET https://example.com/users\n")
    f:close()

    local notified = {}
    local orig_notify = vim.notify
    vim.notify = function(msg, level) table.insert(notified, { msg = msg, level = level }) end

    local done
    import_mod.execute_run_directive({
      action = "execute",
      path = target,
      line = 1,
      request_name = "GetUser",
    }, function(ok, response)
      done = { ok = ok, response = response }
    end)

    vim.notify = orig_notify
    resolve_mod.resolve = orig_resolve
    os.remove(target)

    assert.equals(false, done.ok)
    assert.is_nil(done.response)
    assert.equals(1, #notified, "cancel must be user-visible, not log-only")
    assert.equals(vim.log.levels.WARN, notified[1].level)
    assert.truthy(notified[1].msg:match("cancelled"))
  end)
end)

describe("import_parser hostile spec shapes (2026-10-06 round)", function()
  local parser = require("poste-http.http.import_parser")
  local spec = { info = { version = 42, title = "API", enabled = true } }

  it("a $ref resolving to a scalar is its own example, not a crash", function()
    -- resolve_ref("#/info/version") → 42 used to crash on `.example`
    assert.equals(42, parser.schema_to_example({ ["$ref"] = "#/info/version" }, spec))
    assert.equals(true, parser.schema_to_example({ ["$ref"] = "#/info/enabled" }, spec))
  end)

  it("a scalar schema passes through resolve_schema", function()
    assert.equals(42, parser.resolve_schema(42, spec))
    assert.equals(nil, parser.resolve_schema(nil, spec))
  end)

  it("junk-typed properties / enum degrade instead of crashing", function()
    assert.are_same({}, parser.schema_to_example({ type = "object", properties = "junk" }, spec))
    assert.equals("string", parser.schema_to_example({ type = "string", enum = "abc" }, spec))
  end)

  it("a cyclic $ref terminates at the depth cap", function()
    local cyclic = {
      components = { schemas = { node = { type = "object",
        properties = { child = { ["$ref"] = "#/components/schemas/node" } } } } },
    }
    assert.is_true(pcall(parser.schema_to_example,
      { ["$ref"] = "#/components/schemas/node" }, cyclic))
  end)

  it("collect_parameters skips scalar entries and string-typed enums", function()
    local headers, query_parts, url_vars, _, prompts = parser.collect_parameters({
      42, "junk",
      { name = "level", ["in"] = "query", schema = { type = "string", enum = "abc" } },
      { name = "q", ["in"] = "query", schema = { type = "string" } },
    }, {}, spec)
    assert.equals(0, #headers)
    -- both params land as plain query vars: the healthy one, plus the
    -- string-typed "enum" degraded to a plain string param (it is not a
    -- valid options list)
    assert.equals(2, #query_parts)
    assert.equals(0, #prompts)
    assert.equals(2, #url_vars)
    assert.equals("q", url_vars[2].name)
    assert.equals("level", url_vars[1].name)
  end)
end)

describe("bare import name conflicts (2026-10-28 round)", function()
  it("resolves to the LATEST declaring import, matching the override warning", function()
    -- The build warns "request 'X' in NEW overrides same name in OLD" and
    -- docs/user/syntax.md promises the later import wins; the forward scan
    -- returned the FIRST match and silently ran the older file's request.
    local index = {
      bare = {
        { path = "/dir/old.http", requests = { { name = "Ping", line = 1 } } },
        { path = "/dir/new.http", requests = { { name = "Ping", line = 7 } } },
      },
      aliased = {},
      errors = {},
      warnings = {},
    }
    local r = imp.resolve_reference("Ping", index)
    assert.are_equal("/dir/new.http", r.path)
    assert.are_equal(7, r.line)
  end)
end)

describe("apply_variable_overrides block boundaries (2026-11-03 round)", function()
  it("stops at the next ### marker so vars-only blocks do not leak overrides", function()
    -- A vars-only block ("### Shared vars" + @var defs, no request line)
    -- made the preamble scan run past the NEXT block's ### separator: the
    -- overrides landed inside "Login" and hijacked its own variables.
    local content = table.concat({
      "### Shared vars",
      "@shared = base",
      "",
      "### Login",
      "@token = original",
      "POST https://h/login",
      "Authorization: Bearer {{token}}",
      "",
    }, "\n")
    local out = imp.apply_variable_overrides(content, 1, { token = "override" })
    local lines = vim.split(out, "\n", { plain = true })
    local marker_at, override_at
    for i, line in ipairs(lines) do
      if line == "### Login" then marker_at = i end
      if line == "@token = override" then override_at = i end
    end
    assert.is_truthy(override_at, "the override @var line must exist")
    assert.is_truthy(marker_at, "the ### Login marker must survive")
    assert.is_true(override_at < marker_at,
      "override must not leak past the ### boundary (override at "
      .. tostring(override_at) .. ", marker at " .. tostring(marker_at) .. ")")
  end)

  it("still skips hash comment lines inside the block preamble", function()
    local content = table.concat({
      "### With comments",
      "# a comment",
      "@page = 1",
      "GET https://h/{{page}}",
      "",
    }, "\n")
    local out = imp.apply_variable_overrides(content, 1, { page = "2" })
    local lines = vim.split(out, "\n", { plain = true })
    local request_at, override_at
    for i, line in ipairs(lines) do
      if line:match("^GET ") then request_at = i end
      if line == "@page = 2" then override_at = i end
    end
    assert.is_truthy(override_at)
    assert.is_true(override_at < request_at, "override must sit before the request line")
  end)

  it("skips a >>> heredoc variable body instead of injecting mid-value", function()
    -- The preamble scan stopped at the first non-@ line: the heredoc BODY
    -- (`{`, `"a": 1`) is data, so the override landed between the opener
    -- and the body, shredding the multi-line variable.
    local content = table.concat({
      "### With heredoc",
      "@payload = >>>",
      "{",
      '  "a": 1',
      "}",
      "<<<",
      "POST https://h/submit",
      "",
    }, "\n")
    local out = imp.apply_variable_overrides(content, 1, { token = "t" })
    local lines = vim.split(out, "\n", { plain = true })
    local closer_at, override_at, request_at
    for i, line in ipairs(lines) do
      if line == "<<<" then closer_at = i end
      if line == "@token = t" then override_at = i end
      if line:match("^POST ") then request_at = i end
    end
    assert.is_truthy(closer_at, "the heredoc closer must survive intact")
    assert.is_truthy(override_at)
    assert.is_true(override_at > closer_at, "override must come after the heredoc body")
    assert.is_true(override_at < request_at, "override must come before the request line")
    -- The heredoc body lines stay contiguous.
    assert.are_equal("{", lines[3])
    assert.are_equal('  "a": 1', lines[4])
    assert.are_equal("}", lines[5])
  end)

  it("does not end a pre-script at a % } inside a string literal", function()
    local content = table.concat({
      "### With script",
      "< {%",
      'local s = "%}"',
      "local x = 1",
      "%}",
      "@token = original",
      "GET https://h/{{token}}",
      "",
    }, "\n")
    local out = imp.apply_variable_overrides(content, 1, { token = "override" })
    local lines = vim.split(out, "\n", { plain = true })
    local closer_at, override_at, request_at
    for i, line in ipairs(lines) do
      if line == "%}" then closer_at = i end
      if line == "@token = override" then override_at = i end
      if line:match("^GET ") then request_at = i end
    end
    assert.is_truthy(closer_at)
    assert.is_truthy(override_at)
    assert.is_true(override_at > closer_at, "override must stay outside the script")
    assert.is_true(override_at < request_at, "override must precede the request line")
  end)
end)

describe("import_parser hostile spec shapes (2026-11-03 round)", function()
  local parser = require("poste-http.http.import_parser")
  local spec = { info = { version = 42, title = "API" } }

  it("collect_parameters skips non-string parameter names", function()
    -- "name": 42 became header key 42 and generate_http_block crashed on
    -- h.key:lower(); a table name crashed the string concatenations.
    local headers, query_parts, url_vars, _, prompts = parser.collect_parameters({
      { ["in"] = "header", name = 42 },
      { ["in"] = "query", name = { a = 1 } },
      { ["in"] = "query", name = "q", type = "string" },
    }, {}, spec)
    assert.equals(0, #headers)
    assert.equals(0, #prompts)
    assert.equals(1, #query_parts)
    assert.equals("q=string", query_parts[1])
    assert.equals(1, #url_vars)
    assert.equals("q", url_vars[1].name)
  end)

  it("collect_parameters degrades a drifted enum entry to a plain parameter", function()
    -- table.concat(enum_values) raises on a table entry ("invalid value
    -- (at index 1)"); the prompt degrades to the plain path, and the
    -- example skips the unusable table entry to the first scalar value.
    local headers, query_parts, _, _, prompts = parser.collect_parameters({
      { name = "opt", ["in"] = "query", schema = { type = "string", enum = { { bad = 1 }, "good" } } },
    }, {}, spec)
    assert.equals(0, #headers)
    assert.equals(0, #prompts)
    assert.equals(1, #query_parts)
    assert.equals("opt=good", query_parts[1])
  end)

  it("collect_parameters ignores nil holes in a drifted enum list", function()
    local _, query_parts, _, _, prompts = parser.collect_parameters({
      { name = "mode", ["in"] = "query", schema = { type = "string", enum = { "fast", nil, "slow" } } },
    }, {}, spec)
    assert.equals(1, #prompts, "the usable enum values still become a prompt")
    assert.equals(1, #query_parts)
    assert.equals("mode={{mode}}", query_parts[1])
  end)

  it("collect_parameters emits JSON literals and nested objects as literal examples", function()
    local _, query_parts, url_vars = parser.collect_parameters({
      { name = "enabled", ["in"] = "query", schema = { type = "boolean", example = true } },
      { name = "disabled", ["in"] = "query", schema = { type = "boolean", example = false } },
      { name = "count", ["in"] = "query", schema = { type = "integer", example = 3 } },
      { name = "label", ["in"] = "query", schema = { type = "string", example = "hello" } },
      { name = "flags", ["in"] = "query", schema = { type = "array", example = { true, false } } },
      { name = "payload", ["in"] = "query", schema = { type = "object", example = { ok = true, nested = { count = 2 } } } },
    }, {}, spec)
    -- Query values are percent-encoded so a `&`/`=` inside a JSON literal
    -- cannot split the parameter (the decoded value still round-trips).
    assert.are_same({
      "enabled=true",
      "disabled=false",
      "count=3",
      "label=hello",
      "flags=%5Btrue%2Cfalse%5D",
    }, { unpack(query_parts, 1, 5) })
    local payload_prefix, payload_json = query_parts[6]:match("^(payload=)(.*)$")
    assert.are_equal("payload=", payload_prefix)
    assert.are_same({ ok = true, nested = { count = 2 } },
      vim.json.decode((payload_json:gsub("%%(%x%x)", function(h)
        return string.char(tonumber(h, 16))
      end))))
    assert.are_equal("[true,false]", url_vars[5].value)
    assert.are_same({ ok = true, nested = { count = 2 } }, vim.json.decode(url_vars[6].value))
  end)
end)

describe("Lua import cache error persistence (2026-11-03 round)", function()
  it("build_import_index re-reports a cached Lua load error", function()
    -- The mtime cache stored only exports: the FIRST build reported
    -- "Cannot load Lua import", every later rebuild (each `#` completion)
    -- reported success with zero exports.
    local tmpfile = os.tmpname() .. ".lua"
    local f = io.open(tmpfile, "w")
    f:write("this is not valid lua {{{")
    f:close()

    local imports = { { type = "aliased", path = tmpfile, alias = "bad" } }
    local first = import_mod.build_import_index(imports, "/tmp")
    assert.are_equal(1, #first.errors)

    local second = import_mod.build_import_index(imports, "/tmp")
    assert.are_equal(1, #second.errors, "the cached error must be re-reported on rebuilds")
    assert.matches("Cannot load Lua import", second.errors[1])
    os.remove(tmpfile)
  end)
end)

describe("execute_run_directive error threading (2026-11-03 round)", function()
  it("passes the failure reason as the callback's third argument", function()
    -- The doc promised callback(ok, response, request_name, error), but the
    -- error only ever arrived on the resolve-failure branch; a SCRIPT's
    -- client.run failure collapsed to the generic "Request 'x' failed".
    local resolve_mod = require("poste-http.http.resolve")
    local orig_resolve = resolve_mod.resolve
    local orig_notify = vim.notify
    resolve_mod.resolve = function(_content, _opts, on_complete) on_complete(nil) end
    vim.notify = function() end -- silence the cancel-path WARN

    local target = os.tmpname() .. ".http"
    local f = io.open(target, "w")
    f:write("### GetUser\nGET https://example.com/users\n")
    f:close()

    local done
    import_mod.execute_run_directive({
      action = "execute",
      path = target,
      line = 1,
      request_name = "GetUser",
    }, function(ok, response, err)
      done = { ok = ok, response = response, err = err }
    end)

    vim.notify = orig_notify
    resolve_mod.resolve = orig_resolve
    os.remove(target)

    assert.is_false(done.ok)
    assert.matches("cancelled", tostring(done.err), nil, true)
  end)

  it("threads a read failure through the callback", function()
    local done
    import_mod.execute_run_directive({
      action = "execute",
      path = "/nonexistent/poste-http-test/missing.http",
      line = 1,
      request_name = "X",
    }, function(ok, response, err)
      done = { ok = ok, response = response, err = err }
    end)
    assert.is_false(done.ok)
    assert.matches("Cannot read file", tostring(done.err))
  end)
end)

describe("import_parser.resolve_schema ref chains (2026-12-11 round)", function()
  local parser = require("poste-http.http.import_parser")

  it("follows a multi-hop $ref chain to the concrete schema", function()
    local spec = {
      components = { schemas = {
        Pet = { ["$ref"] = "#/components/schemas/Animal" },
        Animal = { type = "string", default = "Rex" },
      } },
    }
    local resolved = parser.resolve_schema({ ["$ref"] = "#/components/schemas/Pet" }, spec)
    assert.equals("string", resolved and resolved.type)
    assert.equals("Rex", parser.schema_to_example({ ["$ref"] = "#/components/schemas/Pet" }, spec))
  end)

  it("does not loop forever on a cyclic $ref chain", function()
    local spec = { components = { schemas = {
      A = { ["$ref"] = "#/components/schemas/B" },
      B = { ["$ref"] = "#/components/schemas/A" },
    } } }
    local ok, resolved = pcall(parser.resolve_schema, { ["$ref"] = "#/components/schemas/A" }, spec)
    assert.is_true(ok)
    assert.is_table(resolved)
  end)
end)
