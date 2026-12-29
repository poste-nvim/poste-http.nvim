--- `# @depends Name` block operator: a request declares that another
--- request must finish first, without referencing its response values.
---
--- The `{{Name.response...}}` ref path already runs dependencies before a
--- block, but it requires the block to consume the response. `# @depends`
--- covers the "run A first, then B, but B never reads A's response" case.

local request_deps = require("poste-http.http.request_deps")
local executors = require("poste-http.http.executors")
local state = require("poste-http.state")

local function resolve_impl(content, block_line)
  local result
  request_deps._resolve_content_dependencies_impl(0, "/tmp/test.http", "dev", content, block_line, function(resolved)
    result = resolved
  end)
  vim.wait(300, function() return result ~= nil end)
  return result
end

local function fake_response(body)
  return { status = 200, body = body or "{}", headers = {}, ok = true }
end

local function a_then_b_content()
  return table.concat({
    "### req_a",
    "GET http://a.example/login",
    "",
    "### req_b",
    "# @depends req_a",
    "GET http://b.example/profile",
  }, "\n")
end

describe("# @depends declared dependencies", function()
  local orig_execute
  local orig_rerun

  before_each(function()
    orig_execute = executors.run
    orig_rerun = state.config.rerun_depends
    state.config.rerun_depends = true
  end)

  after_each(function()
    executors.run = orig_execute
    state.config.rerun_depends = orig_rerun
    request_deps.cache_response("req_a", nil)
    request_deps.cache_response("req_c", nil)
    request_deps._dep_chain = nil
  end)

  it("re-runs a cached declared dep by default", function()
    request_deps.cache_response("req_a", fake_response())
    local executed = {}
    executors.run = function(req, cb)
      table.insert(executed, req.url)
      cb(fake_response())
    end
    local result = resolve_impl(a_then_b_content(), 4)
    assert.truthy(result)
    assert.equals(1, #executed, "a cached declared dep must re-run by default (rerun_depends on)")
    assert.equals("http://a.example/login", executed[1])
  end)

  it("keeps response-ref deps cached even when rerun_depends is on", function()
    -- The switch is declared-deps only: a `{{Name.response.*}}` ref still
    -- hits the cache, so the default must not force-re-run referenced deps.
    request_deps.cache_response("req_a", fake_response('{"token":"abc"}'))
    state.config.rerun_depends = true
    local executed = {}
    executors.run = function(req, cb)
      table.insert(executed, req.url)
      cb(fake_response('{"token":"abc"}'))
    end
    local content = table.concat({
      "### req_a",
      "GET http://a.example/login",
      "",
      "### req_b",
      "GET http://b.example/profile",
      "X-Token: {{req_a.response.body.token}}",
    }, "\n")
    local result = resolve_impl(content, 4)
    assert.truthy(result)
    assert.equals(0, #executed, "response-ref deps must stay cached even with the switch on")
    assert.truthy(result:match("X%-Token: abc"))
  end)

  it("runs the declared dependency first, leaving the target block unchanged", function()
    local executed = {}
    executors.run = function(req, cb)
      table.insert(executed, req.url)
      cb(fake_response('{"token":"abc"}'))
    end

    local result = resolve_impl(a_then_b_content(), 4)
    assert.truthy(result)
    assert.equals(1, #executed, "the declared dep should run exactly once")
    assert.equals("http://a.example/login", executed[1], "the declared dep should run first")
    assert.truthy(result:match("GET http://b%.example/profile"),
      "target block should be untouched")
    assert.truthy(result:match("# @depends req_a"),
      "the declaration line stays in the block as a comment")
    assert.is_true(request_deps.is_response_cached("req_a"))
  end)

  it("records the declared dep in _dep_chain for the multi-response view", function()
    executors.run = function(_, cb) cb(fake_response()) end
    resolve_impl(a_then_b_content(), 4)
    assert.equals(1, #(request_deps._dep_chain or {}))
    assert.equals("req_a", request_deps._dep_chain[1].name)
  end)

  it("skips a cached declared dep when rerun_depends is off", function()
    request_deps.cache_response("req_a", fake_response())
    state.config.rerun_depends = false
    local executed = {}
    executors.run = function(req, cb)
      table.insert(executed, req.url)
      cb(fake_response())
    end
    resolve_impl(a_then_b_content(), 4)
    assert.equals(0, #executed, "a cached declared dep must not re-run when the switch is off")
    assert.equals(0, #(request_deps._dep_chain or {}),
      "a fully cached dep does not enter the chain, same as response-ref deps")
  end)

  it("runs a declared dep and a response ref to the same request once", function()
    local executed = {}
    executors.run = function(req, cb)
      table.insert(executed, req.url)
      cb(fake_response('{"token":"abc"}'))
    end
    local content = table.concat({
      "### req_a",
      "GET http://a.example/login",
      "",
      "### req_b",
      "# @depends req_a",
      "GET http://b.example/profile",
      "X-Token: {{req_a.response.body.token}}",
    }, "\n")
    local result = resolve_impl(content, 4)
    assert.equals(1, #executed, "declared + referenced dep must run once")
    assert.truthy(result:match("X%-Token: abc"), "response refs still substitute")
  end)

  it("runs declared deps transitively (A before B, B before C)", function()
    local executed = {}
    executors.run = function(req, cb)
      table.insert(executed, req.url)
      cb(fake_response())
    end
    local content = table.concat({
      "### req_a",
      "GET http://a.example/login",
      "",
      "### req_b",
      "# @depends req_a",
      "GET http://b.example/profile",
      "",
      "### req_c",
      "# @depends req_b",
      "GET http://c.example/orders",
    }, "\n")
    -- Resolve req_c (its `###` is on line 8): req_c's declared dep req_b
    -- must first finish, which recursively runs req_b's declared dep req_a.
    resolve_impl(content, 8)
    assert.equals(2, #executed, "req_b's resolution should run req_a, then req_b")
    assert.equals("http://a.example/login", executed[1])
    assert.equals("http://b.example/profile", executed[2])
    assert.is_true(request_deps.is_response_cached("req_a"))
    assert.is_true(request_deps.is_response_cached("req_b"))
  end)

  it("runs the declared dep's post-scripts so client.global.set populates globals", function()
    state.global_vars = {}
    executors.run = function(_, cb)
      cb(fake_response('{"token":"abc"}'))
    end
    local content = table.concat({
      "### req_a",
      "GET http://a.example/login",
      '> {% client.global.set("session_token", response.body.token) %}',
      "",
      "### req_b",
      "# @depends req_a",
      "GET http://b.example/profile",
    }, "\n")
    -- req_b's `###` is on line 5 (req_a occupies lines 1-3, blank line 4).
    resolve_impl(content, 5)
    assert.equals("abc", state.global_vars.session_token)
    state.global_vars = {}
  end)

  it("warns and skips a declared dep that matches no request", function()
    local warnings = {}
    local orig_log = state.log
    state.log = function(_, msg) table.insert(warnings, msg) end
    executors.run = function(_, cb) cb(fake_response()) end
    local content = table.concat({
      "### req_b",
      "# @depends nope",
      "GET http://b.example/profile",
    }, "\n")
    local result = resolve_impl(content, 1)
    state.log = orig_log
    assert.truthy(result, "resolution still completes")
    assert.truthy(result:match("GET http://b%.example/profile"))
    local found = false
    for _, w in ipairs(warnings) do
      if w:match("Declared dependency 'nope' not found") then found = true end
    end
    assert.is_true(found, "expected a WARN for the unmatched declaration")
  end)

  it("accepts multiple @depends declarations", function()
    local executed = {}
    executors.run = function(req, cb)
      table.insert(executed, req.url)
      cb(fake_response())
    end
    local content = table.concat({
      "### req_a",
      "GET http://a.example/login",
      "",
      "### req_x",
      "GET http://x.example/setup",
      "",
      "### req_b",
      "# @depends req_a",
      "# @depends req_x",
      "GET http://b.example/profile",
    }, "\n")
    -- req_b's `###` is on line 7 (req_a at 1, req_x at 4).
    resolve_impl(content, 7)
    assert.equals(2, #executed, "both declared deps should run")
    assert.is_true(request_deps.is_response_cached("req_a"))
    assert.is_true(request_deps.is_response_cached("req_x"))
  end)
end)

describe("find_declared_dep_refs", function()
  it("extracts a single declared dep name", function()
    local refs = request_deps.find_declared_dep_refs("# @depends req_a\nGET /x")
    assert.equals(1, #refs)
    assert.equals("req_a", refs[1].request_name)
    assert.is_true(refs[1].declared)
  end)

  it("extracts repeated declarations", function()
    local refs = request_deps.find_declared_dep_refs(table.concat({
      "# @depends req_a",
      "# @depends req_b",
      "GET /x",
    }, "\n"))
    assert.equals(2, #refs)
    assert.equals("req_a", refs[1].request_name)
    assert.equals("req_b", refs[2].request_name)
  end)

  it("ignores plain comments and unrelated operators", function()
    local refs = request_deps.find_declared_dep_refs(table.concat({
      "# just a comment",
      "# @grpc-proto echo.proto",
      "GET /x",
    }, "\n"))
    assert.equals(0, #refs)
  end)

  it("treats a declaration with no name as absent", function()
    local refs = request_deps.find_declared_dep_refs("# @depends\nGET /x")
    assert.equals(0, #refs)
  end)
end)
