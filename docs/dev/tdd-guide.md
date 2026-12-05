# HTTP TDD Guide

> General TDD workflow for HTTP features in Poste.
> Every HTTP change must start with a test.

## Principle

1. Write the test before the implementation.
2. Test fails → implement → test passes → refactor.
3. No coverage, no change.

## Test Locations

| Layer | Tool | Location |
|-------|------|----------|
| Lua unit | busted (`tests/run.sh`) | `tests/http/<name>_spec.lua` |
| Lua integration | busted (`tests/run.sh`) | `tests/` |

## Workflow

### Lua (parser / execution)

```lua
describe("module_name", function()
  it("behaves correctly when ...", function()
    -- Arrange: set up state, mock buffer content
    -- Act: call the function
    -- Assert: verify output / state mutations
  end)
end)
```

Add to `tests/http/<name>_spec.lua` or create a new `tests/` file. Run:

```bash
tests/run.sh
```

## Testing Patterns

### Testing Lua parsing

Request blocks are parsed by tree-sitter through `describe_content`; assert
on the block fields it returns:

```lua
local describe = require("poste-http.http.describe")
local blocks = describe.describe_content(content, "t.http")
local block = describe.block_at_line(blocks, line_num)
assert.is.truthy(block.body:match("expected"))
assert.is.falsy(block.body:match("should be stripped"))
```

### Testing Lua script execution

Mock `state` fields, call the function, check side effects:

```lua
it("injects variables after ### header", function()
  local result = scripts.inject_pre_script_vars(content, block_start, { token = "abc" })
  assert.is.truthy(result:match("@token = abc"))
end)
```

### Testing result rendering

Set `state.last_response` with a known shape, call format function, check output lines:

```lua
it("shows request body in Body tab", function()
  state.last_response = { metadata = { request_body = "hello" } }
  local lines = format.format_view("request", state.last_response) -- returns lines, filetype
  assert.is.truthy(vim.tbl_contains(lines, "hello"))
end)
```

## Common Rules

- **Lua tests** go under `tests/http/`, named `<module>_spec.lua` (UI
  primitives stay at `tests/ui_<primitive>_spec.lua`)
- **Do not add SQL tests** when changing HTTP code — CI separates the two
- **Test both success and error paths** — parse errors, curl failures, JSON decode failures
- **New `state` fields** need tests that verify they're set/cleared at the right time
