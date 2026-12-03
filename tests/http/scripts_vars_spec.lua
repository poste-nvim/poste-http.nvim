-- Tests for scripts.collect_script_variables:
-- file-level + block-level @var collection via the canonical vars.lua parser
-- (supports >>>/<<< multiline values and {{var}} reference resolution).

local scripts = require("poste-http.http.scripts")
local state = require("poste-http.state")

local function with_buf(name)
  local buf = vim.api.nvim_create_buf(true, true)
  vim.api.nvim_buf_set_name(buf, name)
  vim.api.nvim_set_current_buf(buf)
  return buf
end

describe("collect_script_variables", function()
  local buf
  local orig_env

  before_each(function()
    orig_env = state.current_env
    state.current_env = nil
  end)

  after_each(function()
    state.current_env = orig_env
    if buf then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
      buf = nil
    end
  end)

  it("collects file-level vars and resolves {{ref}} chains", function()
    buf = with_buf("/tmp/collect_vars.http")
    local content = table.concat({
      "@base = https://api.example.com",
      "@url = {{base}}/users",
      "",
      "### Get",
      "GET {{url}}",
    }, "\n")

    local result = scripts.collect_script_variables(content, 4, 5)
    assert.equals("https://api.example.com", result.variables.base)
    assert.equals("https://api.example.com/users", result.variables.url)
  end)

  it("resolves {{_underscore}} var names in collected variables", function()
    buf = with_buf("/tmp/underscore_vars.http")
    local content = table.concat({
      "@_base = https://api.example.com",
      "@_url = {{_base}}/users",
      "",
      "### Get",
      "GET {{_url}}",
    }, "\n")

    local result = scripts.collect_script_variables(content, 4, 5)
    -- The canonical {{var}} grammar accepts names that start with `_`
    -- (vars.lua matches {{([^}]+)}}); the script sandbox must agree.
    assert.equals("https://api.example.com/users", result.variables._url)
  end)

  it("degrades a non-table env section to {} instead of raising", function()
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    local fd = io.open(dir .. "/env.json", "w")
    fd:write('{"dev": 42}')
    fd:close()
    buf = with_buf(dir .. "/env_spec.http")
    local result = scripts.collect_script_variables("### Get\nGET /x", 1, 2, dir)
    assert.same({}, result.env)
    vim.fn.delete(dir, "rf")
  end)

  it("resolves spaced {{ base }} refs in var values (trim-before-lookup)", function()
    -- VarResolver:substitute trims the captured name; the script layer's
    -- private resolver used to look the SPACED name up verbatim, so
    -- `@url = {{ base }}/u` stayed raw here while the resolver substituted it.
    buf = with_buf("/tmp/collect_vars_spaced.http")
    local content = table.concat({
      "@base = https://api.example.com",
      "@url = {{ base }}/users",
      "",
      "### Get",
      "GET {{url}}",
    }, "\n")

    local result = scripts.collect_script_variables(content, 4, 5)
    assert.equals("https://api.example.com/users", result.variables.url)
  end)

  it("collects block-level vars overriding file-level", function()
    buf = with_buf("/tmp/collect_vars2.http")
    local content = table.concat({
      "@mode = file",
      "",
      "### One",
      "@mode = block",
      "GET /x",
    }, "\n")

    local result = scripts.collect_script_variables(content, 4, 5)
    assert.equals("block", result.variables.mode)
  end)

  it("supports >>>/<<< multiline block values", function()
    buf = with_buf("/tmp/collect_vars3.http")
    local content = table.concat({
      "### Payload",
      "@payload = >>>",
      "{\"a\": 1}",
      "<<<",
      "POST /x",
    }, "\n")

    local result = scripts.collect_script_variables(content, 2, 5)
    assert.equals('{"a": 1}', result.variables.payload)
  end)

  it("expands magic vars and keeps a chain on one draw", function()
    -- Regression: the script layer had its own one-pass expander that
    -- only consulted @var definitions, so `@now = {{$timestamp}}` reached
    -- the sandbox raw and `@img` embedded the literal placeholder.
    buf = with_buf("/tmp/collect_vars_magic.http")
    local content = table.concat({
      "@now = {{$timestamp}}",
      "@img = https://cdn.example.com/a.jpg?t={{now}}",
      "",
      "### Use",
      "GET {{img}}",
    }, "\n")

    local result = scripts.collect_script_variables(content, 4, 5)
    assert.truthy(result.variables.now:match("^%d+$"), "now must resolve to the magic timestamp")
    assert.equals("https://cdn.example.com/a.jpg?t=" .. result.variables.now, result.variables.img)
  end)

  it("resolves env refs in variable values (same layers as request substitution)", function()
    local env_dir = vim.fn.tempname()
    vim.fn.mkdir(env_dir, "p")
    local env_path = vim.fs.joinpath(env_dir, "env.json")
    local f = io.open(env_path, "w")
    f:write(vim.json.encode({ dev = { base = "https://env.example.com" } }))
    f:close()

    buf = with_buf("/tmp/other_dir/env_chain.http")
    state.current_env = "dev"

    local result = scripts.collect_script_variables(
      "@img = {{base}}/a.jpg", 1, 1, env_dir)
    assert.equals("https://env.example.com/a.jpg", result.variables.img)

    os.remove(env_path)
    vim.fn.delete(env_dir, "d")
  end)

  it("reads env vars from the target file dir, not the current buffer", function()
    local env_dir = vim.fn.tempname()
    vim.fn.mkdir(env_dir, "p")
    local env_path = vim.fs.joinpath(env_dir, "env.json")
    local f = io.open(env_path, "w")
    f:write(vim.json.encode({ dev = { token = "dev-token" } }))
    f:close()

    buf = with_buf("/tmp/other_dir/unrelated.http")
    state.current_env = "dev"

    local result = scripts.collect_script_variables("@token = {{token}}", 1, 1, env_dir)
    assert.equals("dev-token", result.env.token)

    os.remove(env_path)
    vim.fn.delete(env_dir, "d")
  end)
end)

describe("pre-script variable logging", function()
  it("never writes the stored value to the log file", function()
    -- Regression: client.global.set / request.variables.set /
    -- client.global.header.set logged the stored VALUE verbatim. Script
    -- variables are where tokens land, and the log file is a sync /
    -- screenshot leak surface — only the name and the value's length go out.
    local secret = "super-secret-bearer-token"
    local log_file = vim.fn.tempname() .. "-poste.log"
    state.config.log_file = log_file
    vim.fn.delete(log_file)

    local result = scripts.run_pre_script([[
      request.variables.set('v', ']] .. secret .. [[')
      client.global.set('g', ']] .. secret .. [[')
      client.global.header.set('Authorization', 'Bearer ]] .. secret .. [[')
    ]], { variables = {}, env = {} })
    assert.is_nil(result.error)

    local f = io.open(log_file, "r")
    assert.truthy(f, "log file was written")
    local logged = f:read("*a")
    f:close()
    assert.falsy(logged:find(secret, 1, true), "the secret must not appear in the log")
    assert.truthy(logged:find("request%.variables%.set%('v', %[REDACTED len=25%]%)"))
    assert.truthy(logged:find("client%.global%.header%.set%('Authorization', %[REDACTED len=32%]%)"))

    os.remove(log_file)
    state.config.log_file = nil
  end)
end)

describe("post-script and orchestration variable logging", function()
  it("never writes the stored value to the log file (post-script runner)", function()
    -- Regression: the PRE-script runner redacted set() values, but the
    -- POST-script runner logged them verbatim — a post-script
    -- client.global.set('token', response.body.access_token) put the whole
    -- JWT into the log file.
    local secret = "post-script-secret-token"
    local log_file = vim.fn.tempname() .. "-poste-post.log"
    state.config.log_file = log_file
    vim.fn.delete(log_file)

    local assertions = require("poste-http.http.assertions")
    local response = { status = 200, body = "{}", headers = {} }
    local code = "client.global.set('token', '" .. secret .. "')\n"
      .. "request.variables.set('v', '" .. secret .. "')\n"
      .. "client.global.header.set('Authorization', 'Bearer " .. secret .. "')"
    assertions.run_assertions(response, code, { variables = {}, env = {} })

    local f = io.open(log_file, "r")
    assert.truthy(f, "log file was written")
    local logged = f:read("*a")
    f:close()
    assert.falsy(logged:find(secret, 1, true), "the secret must not appear in the log")
    assert.truthy(logged:find("client%.global%.set%('token', %[REDACTED len=24%]%)"))
    assert.truthy(logged:find("request%.variables%.set%('v', %[REDACTED len=24%]%)"))

    os.remove(log_file)
    state.config.log_file = nil
  end)

  it("never writes the stored value to the log file (orchestration runner)", function()
    local secret = "orchestration-secret-token"
    local log_file = vim.fn.tempname() .. "-poste-orch.log"
    state.config.log_file = log_file
    vim.fn.delete(log_file)

    local orchestration = require("poste-http.http.orchestration")
    local done = nil
    orchestration.run_script(
      "client.global.set('token', '" .. secret .. "')\n"
        .. "client.global.header.set('Authorization', 'Bearer " .. secret .. "')",
      { response = { status = 200, body = "{}" } },
      function(result) done = result end
    )
    vim.wait(200, function() return done ~= nil end)
    assert.is_nil(done and done.error, "script should run cleanly")

    local f = io.open(log_file, "r")
    assert.truthy(f, "log file was written")
    local logged = f:read("*a")
    f:close()
    assert.falsy(logged:find(secret, 1, true), "the secret must not appear in the log")
    assert.truthy(logged:find("client%.global%.set%('token', %[REDACTED len=26%]%)"))

    os.remove(log_file)
    state.config.log_file = nil
  end)
end)
