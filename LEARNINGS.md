# Learnings

Agent self-evolution log. When you fix a non-obvious bug or encounter a
pitfall, log it here. Check this file before starting any task.

The per-round review archives (`docs/dev/review-YYYY-MM-DD.md`,
`docs/dev/code-review-*.md`) were removed — the entries below carry the
lesson itself, so cite the source file that holds the fix, not the archive.

- 2026-11-22: flat-flag-vs-tool-truth — a wrapper that shells out to a CLI
  must be validated against that CLI, not against its own docs and tests. The
  gRPC executor and the proto index both emitted `-proto-set`, grpcurl's flag
  is `-protoset`; the spec asserted the wrong spelling, so the suite stayed
  green while every `# @grpc-proto-set` request died with "flag provided but
  not defined". Same round, same file: `parse_target` split the request line
  at the FIRST slash, which cut `dns:///host:50051/pkg.Svc/M` into host
  `dns:` and method `//host:50051/...`, and the tests only covered the
  schemeless form. Rule: for every argv builder, run the real binary once
  (`grpcurl -help`, `websocat --help`) before trusting a flag name, and test
  each documented address form. See `lua/poste-http/http/executors/grpc.lua`,
  `tests/http/executors_grpc_spec.lua`.

- 2026-11-22: unbuffered-means-unbuffered — `stdout_buffered = false` also
  applies to `stderr_buffered = false`, and a chunk boundary can land
  mid-line in BOTH streams. The WebSocket executor reassembled stdout through
  `util.line_splitter` but pushed stderr elements straight into a table, so a
  diagnostics line split across reads became two fragments and
  `status_text`'s "first stderr line" showed a half sentence. Same round: a
  deadline stop jobstops the process, which exits 143, so every NORMAL
  collection window logged `websocat exit code 143` as an ERROR. Rule: give
  every unbuffered stream its own splitter and flush it on exit, and gate
  exit-code logging on `not finished` (a stopped job is not a failure). See
  `lua/poste-http/http/executors/websocket.lua`,
  `lua/poste-http/http/ws_session.lua`.

- 2026-11-22: query-text-is-not-the-capture-list — reading capture ids out of
  the query STRING (`gmatch("@(%w+)")`) is wrong as soon as a capture appears
  twice or a predicate mentions one: the scan counts predicate occurrences,
  so ids shift and a `@name` match is reported under the previous capture's
  name. `query.captures` is the parser's own 1-based list and already
  deduplicates. The old code even had `captures[id] or captures[id + 1]`
  fallbacks that hid the drift. Reproduced in nvim (a query with `(#eq? @m
  "GET")` before `@nm` reported the second capture as `m`). See
  `lua/poste-http/http/ts_query.lua`, `tests/http/ts_query_spec.lua`.

- 2026-11-22: and-or-is-not-a-fallback — `x ~= "" and fnamemodify(x, ":h") or
  getcwd()` never reaches getcwd: `:h` of `""` is `"."`, which is truthy, and
  the whole expression returned a RELATIVE `"."` for anonymous buffers. 16
  call sites carried the same line, so file-relative lookups (env.json,
  `require("./x")`, `< body.json`) silently searched the process cwd. Rule: in
  Lua, `and ... or default` only falls back on a falsy (nil/false) middle
  value — use an explicit `if` when the sentinel is an empty string. See
  `util.buf_dir`.

- 2026-11-22: plain-find-vs-pattern — `line:find("[\n\r]")` compiles the
  pattern on every call; a `plain = true` probe for "\n" and "\r" is ~30x
  faster (100k clean lines: 30 ms → 0.9 ms) and is what the guard needs.
  Adopting it did expose a real semantic trap: replacing `vim.split` with
  `gmatch("[^\n]*")` adds an extra empty match after every separator and
  yields nothing for `""` — 10 specs caught it. Rule: optimize the PROBE with
  plain finds, keep the splitter's exact semantics. See
  `buffer.sanitize_lines`.

- 2026-10-28: test-mock-teardown — a mock that patches the REAL `vim.api`
  table in place cannot be undone by re-assigning the table reference:
  teardown's `vim.api = _originals.vim_api` restored the SAME (now-stubbed)
  table, so every stub survived into all later describes in the file (first
  hit: a real-buffer spec after a mocked describe got "Invalid buffer id").
  The obvious "fix" — swapping in a sandbox table that inherits from the real
  one — is WRONG in a subtler way: Neovim's own runtime Lua captured `vim.api`
  at startup, so internal option validation (real `vim.wo[winid]` writes) no
  longer saw the stubs and started raising under mocked windows. What works:
  patch in place AND record every patched key, then restore key-by-key in
  teardown. Rule: a guard that "restores" a table it never replaced restores
  nothing; a guard that hides patched tables from the runtime breaks the
  runtime. See `tests/helpers/mock_nvim.lua`,
  `tests/http/verbose_spec.lua` (the spec that caught the leak).

- 2026-10-28: run-pipeline/buffer-vs-content-coords — the request pipeline
  carries TWO line-number systems (the real buffer, which never changes, and
  the resolved content string, which injections stretch), and every consumer
  must be labeled with which one it reads. This round alone: pre-script
  injection shifted `line` (buffer-coord consumers lost the request name when
  the cursor sat on the block tail), `process_form_data` took bounds from the
  buffer but indexed content (a `{{$uuid}}` near the block tail fell through
  to the resolver and drew a SECOND, different value), and block bounds read
  before `resolve.resolve` were stale after a multi-line dep substitution
  spliced lines into the content. Fixes: `line` never shifts
  (`lua/poste-http/http/run.lua` execute_request), bounds are passed in
  content coordinates explicitly (`form_data.process_form_data`), and the
  block end is re-derived from the resolved content after resolution. The
  2026-06-24 `--line` entry was the same pit one layer down.

- 2026-10-28: import-conflict-direction — "X overrides Y" needs the lookup
  DIRECTION pinned by a test, because the three declarations of one rule
  (warning text, user doc, code) can disagree: the build warned "request 'X'
  in NEW overrides same name in OLD" and the docs promised later-wins, while
  `resolve_reference`'s forward ipairs scan silently returned the FIRST
  match — the user was told the wrong request ran. Fixes: reverse scan
  (`lua/poste-http/http/import.lua` resolve_reference) plus a regression spec
  in `tests/http/import_spec.lua`. Any "either order" / "overrides" claim
  needs both orders in the spec (09-27's -X/-I lesson, one layer up).

- 2026-10-24: test-portability — a test script that hard-depends on a
  non-portable binary fails on the platform CI never runs. GNU coreutils
  `timeout` in `tests/injection_spec.sh` made the ENTIRE suite exit 1 on
  macOS (run.sh's `set -e` aborts after the injection section, so none of
  the Lua specs even ran) while ubuntu-only CI stayed green for weeks. Worse,
  the `|| true` guarding the grep also swallowed the shell's "command not
  found", so the failure presented as "body injection not working" with
  EMPTY diagnostics — the injection itself was fine. Fix: a `with_timeout`
  wrapper (GNU `timeout`, Homebrew `gtimeout`, else run unwrapped) plus a
  `macos-latest` leg in the CI matrix. When wrapping a pipeline in
  `|| true` for an expected exit code, a completely empty output means the
  command never ran — treat that as its own failure. See
  `tests/injection_spec.sh`, `.github/workflows/ci.yml`.

- 2026-10-24: stale-generated-code — a generated artifact whose generator
  is gone rots invisibly and outlives its own truth. `http/_methods.lua`
  carried a "AUTO-GENERATED ... Source of truth: grammar.js" header, but the
  generator (tools/extract-methods.js, `npm run generate-data`) no longer
  existed anywhere and the list had drifted to 10 methods vs the real 15
  (GRAPHQL/GRPC/WEBSOCKET/WS/WSS missing) — anyone "wiring data.lua to the
  generated file" would have silently broken completion for five methods.
  The live drift guard is `tests/http/methods_spec.lua`, which parses
  grammar.js at TEST time (no generation step to forget). Fix: deleted
  `_methods.lua` outright. A stale "source of truth" file is more dangerous
  than hand-maintained copies guarded by a spec. See
  `tests/http/methods_spec.lua`, `lua/poste-http/http/data.lua`.

- 2026-10-23: grammar/form-body-trailing-nl — a token that consumes its own
  line terminator ships it when the token text is used AS the payload.
  `form_body` ended with `optional(NL)`, so `describe` handed curl
  `token=…&user_token=<value>\n` whenever the block was followed by anything
  (next block, blank line). Server-side urlencoded parsers fold the trailing
  newline into the LAST field — the backend logged `user_token` with a stray
  `&#10;`, while the value shown in the editor was clean. Fixed in the grammar
  (`optional(NL)` removed; the newline is an ordinary `_blank_line`
  statement), parser.c regenerated at ABI 14, regression tests in
  `tests/http/describe_spec.lua` (single-line and multi-line form bodies).
  Look for this shape in any body token whose text is sent verbatim. See
  `tree-sitter-poste-http/grammar.js`, `lua/poste-http/http/describe.lua`.

- 2026-09-23: http/script-set-nil-clobber — a failed request destroyed the
  session variables a previous success had set. `tostring(nil)` is the string
  `"nil"`, so `client.global.set('token', response.body.token)` on a 5xx (whose
  body has no `token`) overwrote a good token with `"nil"`, and the next request
  went out as `Authorization: Bearer nil` — worse than empty, because nothing
  looks broken. Transport failures (`response.error` / status 0) already skipped
  post-scripts via `handle_curl_response`'s early return, so the two failure
  shapes behaved oppositely; HTTP 4xx/5xx still runs post-scripts ON PURPOSE
  (`client.test` asserts on error responses) — so the fix is at the write, not
  the runner: `script_sandbox.coerce_set_value` returns nil for a nil value and
  every set site skips the write with a WARN. `false`/`0` must survive, hence
  `value == nil` and never `if not value`. 8 sites across 3 runners; deps and
  imported blocks inherit through `assertions.run_assertions`.
  See `lua/poste-http/http/script_sandbox.lua:26`, `tests/http/script_set_nil_spec.lua`.

- 2026-09-23: http/json-body-region — a grammar TOKEN is not a boundary.
  `json_body: token(seq(/[\[{][^\n]*/, /(?:\n[^\n]+)*/))` ends at the first
  blank line, so `{"a":1,\n\n"b":2}` silently sent `{"a": 1,` (array bodies the
  same), while a `> {%` written directly after `}` had the OPPOSITE problem —
  the continuation swallowed the assertion block into the body and shipped it.
  A whole-body `< ./payload.json` include vanished too: the grammar types it
  `external_script`/`file_upload`, describe marks those lines non-body, and
  `file_include` never saw them. describe.lua now derives the region line-wise
  from `block_boundary.last_content_line`, stopping at script delimiters
  (`[<>] {%`, `%}`, `[<>] ….lua`) and keeping `< path` includes; the node text
  is only the hint that a JSON body starts here. Fixing bodies in the send path
  (curl_exec) rather than in display code also meant `Copy as cURL` had to be
  wired to the same `json_body.normalize` — copy.lua is a SECOND, independent
  body assembly (it splits headers/body on the first blank line), so any
  body-shape rule has to be applied twice until that is ever unified.
  See `lua/poste-http/http/describe.lua`, `lua/poste-http/http/json_body.lua`,
  `tests/http/describe_spec.lua`, `tests/http/json_body_spec.lua`.

- 2026-09-23: indicators BufDelete-vs-BufWipeout — `nvim_buf_delete` on an
  UNLOADED SCRATCH buffer (the normal .http nofile case) fires only
  `BufWipeout`; `BufDelete` stayed at 0 in a headless probe, so a cleanup
  autocmd hung on BufDelete never ran and spinner timers leaked per wiped
  buffer. When a scratch buffer's teardown matters, hook BufWipeout
  (folding.lua and indicators.lua now share the _evict shape). See
  `lua/poste-http/indicators.lua`, `tests/http/indicators_eviction_spec.lua`.

- 2026-09-19: curl-import-fidelity — verify importer claims against the real
  binary's wire behavior, not from memory: three bugs this round (multi `-d`
  last-wins instead of `&`-joined, quoted `boundary="x"` leaking quotes into
  delimiter lines, `-G` ignored) were only provable by capturing actual curl
  8.7.1 requests through a netcat listener. The same probes also killed a
  plausible "fix" (reuse the user's multipart boundary) — modern curl appends
  its OWN boundary as a second `boundary=` param and never uses the header's.
  Probe recipe: `(nc -l 127.0.0.1 PORT > cap.txt &) ; sleep 0.5; curl -s ... ;
  cat cap.txt`. See `lua/poste-http/http/curl.lua`, `tests/http/curl_spec.lua`.

- 2026-09-07: lua-patterns/SDL-parsing — two traps hit while writing the
  graphql_schema SDL slicer: (1) greedy backtracking splits identifier tails —
  `^%s*%a+%s+[_%w]*([%a][%w_]*)` on "type Query" yields name "y" (the `[_%w]*`
  class gives back chars one at a time until the next class matches); capture
  the whole identifier in one class instead (`^%s*%a+%s+([%w_]+)`). (2) A
  definition-keyword scanner over free text must track `(`/`{` depth and only
  accept keywords at depth 0 — otherwise a legal argument named `type`/`input`
  (`createUser(input: ...)`) splits the type's slice mid-field. See
  `lua/poste-http/http/graphql_schema.lua` parse_sdl,
  `tests/http/graphql_schema_spec.lua`.

- 2026-09-07: treesitter/injection-testing — nvim 0.12 no longer exposes
  injected LanguageTree children: `parser:children()` returns `{}` even after
  `vim.treesitter.start` + `:parse()`, and `for_each_child` is gone, so a
  "did my injection produce a tree" assertion cannot be written directly.
  Injection specs must split in two halves: (1) wiring — iterate the
  `injections` query matches and assert the capture node type +
  `metadata["injection.language"]`; (2) language — parse the injected range's
  text with the injected parser directly (`vim.treesitter.get_parser(buf,
  lang)`) and run its highlights query. Also: `pcall(vim.treesitter.language.add, lang)`
  succeeds even when the parser .so is missing — guard availability with
  `pcall(vim.treesitter.get_parser, ...)` instead. See
  `tests/http/graphql_highlights_spec.lua`.

- 2026-09-02: http/history-ghost-cursor — `gg`/`G` (native buffer motions) in the history list window moved the visible cursor but not the module-local `current_index`, so the next `j`/`k` moved from a stale "ghost baseline" (jumped-to line + 1; `G` then `k` wrapped to the top) and the detail pane kept showing the old entry. Fix: map `gg`/`G` in `setup_list_keymaps` to a `jump_to(index)` that syncs `current_index` + buffer cursor + detail pane (`G` honors `v:count`), and resync `navigate_list` from `nvim_win_get_cursor(list_win)` first so any unmapped motion (mouse, `<C-d>`) can't desync it either. See `lua/poste-http/http/history.lua`, `tests/http/history_spec.lua`.

- 2026-08-30: read `docs/dev/agent-guardrails.md` before UI or test work —
  it distills this log into MUST rules (ui/ primitives only, format/ layer
  purity, require-shadowing/pcall traps, headless test recipes) with
  machine-checkable greps. Repeat-offense pitfalls get promoted there.

- 2026-08-30: ui/picker headless testing — the picker queues `vim.cmd("startinsert!")`
  on open; under headless `nvim_feedkeys` that deferred mode switch races with
  multi-key blobs (`feedkeys("jj<CR>", "mx")` ran one normal-mapped `j`, then the
  queued startinsert swallowed the second). Rules: feed one key per feedkeys call
  with a wait between; headless never actually enters insert mode, so drive the
  TextChangedI search path by editing the search line + `doautocmd TextChangedI`.
  Also: `PlenaryBustedFile` does NOT pass `minimal_init`, so specs needing
  `package.path` extras (`helpers.*`) only run under `PlenaryBustedDirectory`
  (i.e. `tests/run.sh`) — single-file runs fail with "module 'helpers.mock_nvim'
  not found" for unrelated-looking reasons.

- 2026-08-30: ui/ primitives — consolidated the hand-rolled UI boilerplate into
  `lua/poste-http/ui/`: `float.lua` (centered float with failure cleanup,
  q/Esc close keys, `WinClosed`→`on_close`; callers with their own keymaps pass
  `close_keys = {}`), `render.lua` (`set_lines` = modifiable toggle + set-lines
  + optional filetype), `text.lua` (display-width `truncate`/`middle`), 
  `semantics.lua` (`method_hl`/`status_hl` single mapping source),
  `winbar.lua` (`render_tabs`/`cycle`). Pitfalls hit during the extraction:
  (1) outline.lua has a local function named `render` — alias the module
  require (`ui_render`) or the local shadows it and `render.set_lines`
  explodes with "attempt to index upvalue"; (2) `float.open` returns
  `(buf, win)` — wrapping it in `pcall(function() return float.open(...) end)`
  truncates to the first value, so you close the buf id as a "window";
  (3) in `nvim_buf_get_keymap`, `<Esc>` is reported as lhs `"<Esc>"`, not
  `"\27"`; (4) `nvim_win_get_config().title` is a chunk table `{{text}}`, and
  `row`/`col` are numbers for `relative="editor"` floats. See
  `tests/ui_*_spec.lua`.

- 2026-08-12: http/history-empty-list — `render_list` only wrote buffer lines in the non-empty branch; after deleting the last entry the list window kept showing stale rows (and a fresh window showed a blank float instead of "(no history)"). Fix: the "(no history)" line now goes through the same modifiable/set-lines path in `render_list`. See `lua/poste-http/http/history.lua`.
- 2026-08-13: http/dual-cache-consistency — `get_semantic_blocks` (tree-sitter via `describe.lua`) and `get_buffer_cache` (plain-text scan) both cached `blocks` independently, keyed by `changedtick`. When tree-sitter was unavailable, `get_semantic_blocks` cached `[]` while `get_buffer_cache` held populated blocks — divergent state. `boundary_indicator.find_block` then fell through to the text-scan path every call, and any caller reading `get_semantic_blocks` got empty data while others saw real blocks. Fix: when `describe.describe_content` returns `[]`, `get_semantic_blocks` falls back to `get_buffer_cache().blocks` re-keyed via `normalize_to_semantic` (`start_line` → `line`) so `describe.block_at_line` works. Both caches now always agree. See `lua/poste-http/http/cache.lua:528-590`, `tests/http/cache_spec.lua` (4 new regression tests).
- 2026-08-12: tests/run.sh — `PlenaryBustedDirectory` was undefined ("Not an editor command"): adding plenary to rtp via `-c "set rtp+=..."` happens after startup, so `plugin/plenary.vim` is never auto-sourced. Fix: source it explicitly (`-c "runtime plugin/plenary.vim"`) before the busted command. See `tests/run.sh`.
- 2026-08-12: http/history-timestamp — `vim.uv.gettimeofday()` (nvim 0.12) returns a `sec, usec` VALUE PAIR, not a table; capturing `local t = vim.uv.gettimeofday()` silently grabs only the seconds number ("attempt to index a number"). History timestamps now render `HH:MM:SS.mmm` from `{time, time_usec}` stored at `add_entry`; list window widened 46 → 53 so the 12-char timestamp doesn't squeeze the flex name column. See `lua/poste-http/http/history.lua`.

- 2026-08-12: ui/columns — new reusable column layout component (`lua/poste-http/ui/columns.lua`, `render(rows, cols, opts)`). Column spec: align (left/right), width (fixed), max (natural capped), flex (stretch, needs opts.width), lead (per-column gap), ellipsis (default true). Returns lines + per-cell byte `col`/`end_col` for extmarks. Width/truncation math is display-width based (`strdisplaywidth`/`strcharpart`), so CJK cells align and are never split mid-character. history.lua list rendering now uses it: `format_list_line(entry, width)` where width is the total list width. See `lua/poste-http/ui/columns.lua`, `tests/ui_columns_spec.lua`.

- 2026-08-07: http/orchestration — SCRIPT blocks (`> {% %}` body) now run as
  orchestration scripts via a coroutine scheduler (`orchestration.run_script`):
  `client.run(target, args)` resolves `#Name`/`#alias.Name` through
  `import.execute_request_reference` and yields until the curl callback resumes
  it, so scripts read sequentially. Pitfalls: (1) the `calls` chain stores raw
  curl responses for the multi-response view, while the script receives the
  typed wrapper — don't mix them; (2) synthesized assertion results for script
  errors must include `tests = {}` and `logs = {}` or
  `assertions.format_assertions` crashes. See `lua/poste-http/http/orchestration.lua`,
  `lua/poste-http/http/run.lua` (handle_orchestration_result).
- 2026-08-07: http/script-grammar — Bare `SCRIPT` request lines (no URL) were
  invalid in the tree-sitter grammar (`request_line` required `method WS url`),
  so describe produced a block with empty `method`/`request_line` and the
  SCRIPT orchestration path silently fell through to the normal request path
  ("Could not determine request URL"). Fix: `request_line` is now a choice that
  also accepts bare `method_script` + NL (reuses the `request_line` node, so
  describe/queries unchanged); added corpus test "Script request line (no URL)".
  See `tree-sitter-poste-http/grammar.js`.
- 2026-08-07: http/orchestration-render — `render_orchestration_result` called
  `state.set_script_logs(logs)` then `state.set_assertion_results(results)` with
  the same `logs` table; `set_assertion_results` appends its `logs` into
  `last_script_logs`, so it inserted into the table it was iterating → LuaJIT
  "table overflow" in the scheduled callback → `state._busy` stayed true forever.
  Fix: set assertion results BEFORE script logs; split the renderer out of the
  `vim.schedule` wrapper and unit-test it directly. See `lua/poste-http/http/run.lua`.
- 2026-08-07: http/import-response-meta — Responses from
  `execute_import_via_curl` (import/run directives AND orchestration client.run
  calls) never carried request metadata, so the verbose view showed empty
  request name/headers/body: `prepare_multi_responses` renders each response
  standalone (no `pending_request` fallback), and only `handle_curl_response`
  enriched `metadata` from `state.pending_request`. Fix: attach resolved
  method/headers/body/timestamp/env + `request_name` onto the response in
  `execute_import_via_curl` before the callback. See `lua/poste-http/http/import.lua`.

- 2026-08-04: http/dep-post-scripts — Auto-executed dependencies ran through `curl_exec` directly, so their post-scripts (`> {% client.global.set(...) %}`) never ran; a target that referenced `{{recolor.response...}}` stayed literal for globals the dep was supposed to set until the user manually re-ran the dep. Fix: `request_deps.execute_dependent_request_async` now calls `run_dep_post_scripts` (extract + `assertions.run_assertions`) after caching the dep response. See `lua/poste-http/http/request_deps.lua`.
- 2026-08-04: http/busy-wedge — `prepare_request` early-returned on `find_request_line == nil` (cursor on a separator/blank/file-head line) WITHOUT resetting `state._busy`, permanently wedging the plugin: every later `run_request` silently no-oped ("Request already in progress"), looking like "only one request takes effect" + stale buffers. Same leak in `start_curl_exec` when URL resolves empty. Fix: reset `_busy = false` in both early-returns. See `lua/poste-http/http/run.lua`.
- 2026-08-04: http/file-level-@var-refs — File-level `@var = {{req.response...}}` (before first `###`) never resolved: `execute_deps_for_block` only scanned block text, so the refs never triggered dep execution or inline substitution, and the Lua `VarResolver` can't resolve `{{req.response...}}`. Fix: `execute_deps_for_block` now also scans the file-level region (lines before first `###`), merges those refs into the dep set, and substitutes them inline in the file-level lines — so deps referenced only by file-level vars execute and the @var value resolves via the normal resolver. See `lua/poste-http/http/request_deps.lua`.

- 2026-07-20: tests — headless Neovim test runs try to write loader cache, ShaDa, and LSP logs under `~/.cache` / `~/.local/state`, which trips sandbox EPERM. Fix: set `XDG_CACHE_HOME` and `XDG_STATE_HOME` to `/private/tmp` for focused `nvim --headless` validation commands. See `tests/run.sh:1`.
- 2026-07-08: infra — Added `tools/relation-check.sh` for pre-flight code relation scanning. Run before modifying HTTP Lua code. Covers: `nvim_buf_set_lines` + `sanitize_lines` coverage, state field lifecycle (SET/READ/CLEAR), format function callers, pre-render consistency, session lifecycle. See `tools/relation-check.sh`.
- 2026-07-21: protocol-split Phase 1 — Decoupled 8 cross-coupling points. Key moves: `extract_request_block`/`find_request_line`/`find_request_block_bounds` moved from `indicators.lua` to `http/cache.lua`; HTTP state fully isolated from SQL modules; SQL delegation removed from `http/run.lua` and `buffer_setup.lua`; `.sql`/`.sqlite` removed from `ftdetect/`. SQL modules now only load when user opens a `.sql` file.
- 2026-07-21: protocol-split — This plugin is now standalone `poste-http.nvim`; no runtime dependency on `poste.nvim`, `poste-sql.nvim`, or `poste-core.nvim`.

- 2026-07-05: HTTP Verbose tab shows `{{base_url}}/users/42` instead of resolved URL. Fix: `build_pending_request` in `run.lua:212` only resolved `@var` definitions but not `{{var}}` from env.json. Added env.json var resolution with iterative chaining. See `lua/poste-http/http/run.lua:212`.
- 2026-07-05: Picker forced to snacks.nvim. Removed auto-detection (telescope/fzf/mini/snacks chain). `select.lua` now requires snacks as hard dependency, with built-in float + vim.ui.select fallbacks. Normalizes items to `{key, name, description}` format. See `lua/poste-http/select.lua`.
- 2026-07-06: `run` directive bypassed pre/post script processing — raw content sent to Rust binary without Lua sandbox. Fix: `import.lua` now runs target block's pre-script before sending; injects both `request.variables.set()` AND `client.global.set()` vars as `@var` lines into the content sent to the Rust binary. Post-script runs after response to persist `client.global.set()` from target block. See `lua/poste-http/http/import.lua:374-424`.

- 2026-07-08: http/rqst-verbose-body-preamble — `r.metadata.request_body` contained full HTTP request (method + headers + body), not just body. Both Rqst tab and Verbose tab's "Request Body" section displayed the preamble. Fix: extracted `strip_request_preamble()` helper to strip method line + header lines before formatting; applied in both `format_verbose` and `format_request_payload`. See `lua/poste-http/http/format.lua:1132-1146`.
- 2026-07-08: http/pending-body-truncated — `strip_request_preamble` was called on pending body content that had no HTTP preamble, causing the first N body lines to be skipped. Fix: detect whether the body starts with an HTTP method line; skip stripping when it's already body-only. See `lua/poste-http/http/format/multipart.lua` (`starts_with_request_line`).

## Format

```
- YYYY-MM-DD: <scope> — <one-line problem>. Fix: <one-line fix>. See <file>:<line>.
```

- 2026-09-22: curl-import/shell-escape — shell quoting and curl flag
  parsing are DIFFERENT layers, and only the shell layer is fixable by an
  escape function. Netcat probe (curl 8.7.1): `--data-binary -foo` sends
  `-foo` as the body — getopt consumes the next argv as the optarg even
  when it starts with `-`, short or long form, quoted or not. So
  "leading-dash value could parse as a flag" is only real in FREE
  positions (curl's trailing URL); the fix there is an explicit `--`
  separator, not quotes. See `lua/poste-http/http/curl_exec.lua`,
  `lua/poste-http/http/curl.lua` (combined `-sSo out.txt` blob walk).

- 2026-07-07: http/dep-resolution — Rust parser (parser.rs:318-325) treats `<<var` as request line (not `@`, `#`, `>`). Before CLI execution, `<<var` MUST be converted to `@var = value` via Lua `handle_prompt_variables`. Fix: removed depth-1 limit and prompt skip from `resolve_request_variables` and `resolve_content_dependencies`; added recursive sub-dep resolution with depth tracking; added prompt handling for same-file deps via `handle_prompt_variables`; added `handle_import_prompts` with scratch buffer for imported file prompts. See `lua/poste-http/http/request_vars.lua:871-977,1027-1142` and `lua/poste-http/http/import.lua:347-383,530-619`.
- 2026-07-07: http/dep-execution — `execute_dependent_request_async` (line 298) used `dep_req.start_line` as `--line` but sent only the dep's block text via stdin. Rust parser's `parse_at_line` counts lines from stdin, finds `--line` > stdin line count, bails with "No request found". Dep silently fails, ref stays unresolved. Fix: use `--line 1` since stdin always has only the block (starting at `###`). This bug existed before the recursive change — old code also passed block text with wrong line. See `lua/poste-http/http/request_vars.lua:323`.
- 2026-07-07: http/dep-file-vars — `execute_dependent_request_async` sends only dep's block text via stdin, so Rust parser's `extract_file_variables` sees NO file-level `@var` lines (they're above `###` in the original file). `{{base_url}}` (from `@base_url = https://...`) stays unresolved → CLI builds request to `{{base_url}}/path` → HTTP fails with status 0 + empty body → `resolve_request_variable` returns nil at `if not body or body == "" then return nil end` → ref stays as `{{...}}`. Fix: `read_file_vars_from_path` helper reads `@var` lines (before first `###`) from the source file on disk; `execute_dependent_request_async` prepends them to stdin content and adjusts `--line` to point at the dep's `###` within the combined content. See `lua/poste-http/http/request_vars.lua:290-321`.

- 2026-07-08: http/multi-response-lag — `[`/`]` felt laggy even though Lua code ran <10ms. Root cause: missing `nowait = true` in keymap opts. If any global mapping uses `[` as prefix (e.g. `[c` from vim-unimpaired), Neovim waits up to `timeoutlen` before firing, creating perceived delay. Fix: add `nowait = true` to all response buffer keymaps. See `lua/poste-http/http/buffer.lua:257`.

- 2026-07-08: http/pre-render-extmarks — Pre-rendered buffers for multi-response only ran treesitter, skipping view-specific extmarks (`apply_verbose_highlights`, `apply_request_highlights`, file link highlight, JSON buffer setup). Body tab "works" because JSON treesitter handles it; other tabs lost all custom highlighting. Fix: apply all view-specific extmarks during `prepare_multi_responses`. See `lua/poste-http/http/buffer.lua:157-183`.

- 2026-07-23: tree-sitter — Implemented tree-sitter grammar for `.http` files under `tree-sitter-poste-http/`. Key learnings: (1) tree-sitter's regex engine (Oniguruma) does NOT support lookahead/lookbehind, so negative lookahead can't be used to exclude catch-all patterns. (2) A flat `choice()` + catch-all `body_text` regex causes the lexer to prefer the longest match (entire line) over multi-token sequences (e.g. `method` + `url`). (3) Solution: remove `body_text` from the grammar; unrecognized lines become `ERROR` nodes, which is acceptable for highlighting. (4) WASM (`tree-sitter build --wasm`) doesn't work with Neovim 0.12 — use C shared library instead: `gcc -shared -fPIC -O2 src/parser.c -o parser/poste_http.so`. (5) `extras: $ => [/\s/]` includes newlines, making blank lines invisible to the grammar. (6) `prec()` in `choice()` does NOT affect lexer token selection — use for reduce/shift only. (7) Queries go in `queries/poste_http/highlights.scm` (runtime path). (8) Neovim's treesitter highlighter looks for `@CaptureName.LanguageName` highlight groups (e.g. `@PosteVarDef.poste_http`), NOT bare `PosteVarDef`. Must define all three variants: `PosteXxx`, `@PosteXxx`, `@PosteXxx.poste_http`. (9) `[\s\S]*?` (lazy quantifier) inside `token()` doesn't work correctly — matches to the LAST `%}` instead of the FIRST. Use `repeat(choice(/[^%]+/, /%[^}]/))` instead. See `tree-sitter-poste-http/grammar.js`.

- 2026-07-08: http/stale-response-index — `state.response_index` persisted across requests. After running a multi-response chain, a subsequent single request triggered `view.show_view` fast path (because `response_index` was still set) and swapped to a stale pre-rendered buffer. Fix: reset `state.last_responses`/`state.response_index` + delete pre-rendered buffers before every new request, in both chain and non-chain branches. See `lua/poste-http/http/buffer.lua:105-116` and `lua/poste-http/http/run.lua:138-163`.

- 2026-07-08: http/embedded-newlines — `format.format_request_payload`, `format.format_verbose` and `format.format_body` may return line strings containing embedded `\n` (e.g. URL-decoded form values, multipart parts). `nvim_buf_set_lines` rejects these with "replacement string item contains newlines". Fix: `sanitize_lines()` splits any line containing `\n` into separate entries. Must sanitize BEFORE both `nvim_buf_set_lines` AND highlight functions that use `#line` as `end_col` — using unsanitized lines for highlights causes "Invalid end_col: out of range". See `lua/poste-http/http/buffer.lua:454-468`.

## Entries

- 2026-10-30: nav/mirrored-test — a regression spec that MIRRORS the
  implementation (`local function locate(line, alias) ... "mirrors
  find_alias_col"`) pins the pattern, not the wiring: nav/text and nav/ts
  called `nav_util.find_alias_col` (nil — the helper was file-local) and gd
  on an import alias crashed in production while the mirrored spec stayed
  green. Rule: a spec guarding a shared helper dispatches through the
  module, exactly like the production call sites. See
  `lua/poste-http/http/nav/util.lua`, `tests/http/nav_regression_spec.lua`.

- 2026-10-30: deps/failure-caching — a dependency's network failure arrives
  as parse_error's canonical response (protocol "error", status 0, NO
  `.error` field), so a callback that checks only `.error` caches the
  failure as a success and the cache-hit short-circuit then serves it for
  the rest of the session. Any "did the request fail" gate must test
  `status == 0 and protocol == "error"` too, and caches fed from network
  results need an invalidation story (here: simply never caching failures).
  See `lua/poste-http/http/request_deps.lua` (execute_dependent_request_async).

- 2026-10-30: curl/method-inference — `-X` applies to EVERY hop of a `-L`
  chain, so `-X POST` replays the POST (payload included) onto redirect
  targets; and `-X HEAD` waits for a body HTTP/1.1 servers never send, so
  the request dies at --max-time with exit 28 despite clean 200 headers.
  Pass `-X` only for methods curl cannot infer from the argument list
  (--data-binary implies POST; GET is the default; HEAD goes through -I).
  See `lua/poste-http/http/curl_exec.lua`.

- 2026-10-30: buffer/mount-time-window-setup — window-dependent buffer
  setup (fold options via bufwinid) silently bails on a buffer that is not
  yet in any window, and multi-response pre-rendering creates exactly such
  buffers. Anything window-scoped must run at mount time (the
  nvim_win_set_buf site), not at buffer-creation time. See
  `lua/poste-http/http/buffer.lua` (navigate_response),
  `lua/poste-http/http/json.lua` (setup_buffer).

- 2026-09-12: http/dep-resolution — the `.res.` shorthand was normalized to `.response.` for ref DETECTION but substitution gsub'd the normalized `{{...}}` against the UN-normalized block text: the dependency executed while the literal ref stayed in the request (detection and substitution used different spellings of the same ref). Fix: refs carry the raw spelling for substitution plus a normalized form for lookup — normalize once per ref, never mutate the scanned copy of the text. See `lua/poste-http/http/request_deps.lua` (`make_ref`).

- 2026-09-12: http/ts_query — `.luacheckrc` sets `allow_defined = true`, which silences "setting global variable" warnings: `ok, parent = pcall(...)` silently wrote `_G.parent` and worked by accident. When a multi-assignment pcall reuses a local from a previous line, check whether the second name is actually declared. See `lua/poste-http/http/ts_query.lua` (`parent_of_type`).

- 2026-09-04: http/executors — async executor tests (grpcurl/websocat) need three stubs working together: stub `vim.fn.jobstart` to capture opts and return a fake id, invoke `captured_opts.on_stdout/on_exit` manually, then `vim.wait` to pump `vim.schedule` callbacks; also stub `vim.fn.chansend/chanclose/jobstop` — real `chansend` on a fake id throws. A uv-timer deadline fires only inside `vim.wait`, so a spec that never pumps hangs silently. Session-style modules with a singleton (`ws_session.active`) leak state across tests — close the session in `after_each`. See `tests/http/executors_grpc_spec.lua`, `tests/http/ws_session_spec.lua`.

- 2026-06-26: agent — `lua local function f()` defined after its first caller causes "nil value" at runtime. Lua requires local functions to be declared before use, or forward-declared via `local f`. Fix: always order helper functions top-down, or add `local f` forward decl at module top. See `lua/poste-http/http/request_vars.lua:155-160`.
- 2026-06-26: keymaps — renamed `source_buffer` → `http_source` for consistency. Breaking change for users with custom configs using old names. See `lua/poste-http/state.lua:25-133`.
- 2026-06-30: openapi/http — `string.gsub` returns 2 values (modified + count). Using it directly inside `table.insert()` spills the count as 3rd arg, causing "number expected, got string". Fix: wrap gsub in extra parens to discard count. See `lua/poste-http/http/format.lua:469`.
- 2026-06-30: openapi/http — `string.gsub` returns 2 values (modified + count). Using it directly inside `table.insert()` spills the count as 3rd arg, causing "number expected, got string". Fix: wrap gsub in extra parens to discard count. See `lua/poste-http/http/format.lua:469`.
- 2026-06-24: http — pre-script/global var injection adds lines to buf_content but `--line` not adjusted, causing wrong block selection in Rust parser. Fix: add `line = line + injected_count` after each injection. See `lua/poste-http/http/run.lua:133,154`.
- 2026-06-24: http — jq filter state (`_json.query`, `original_lines`, `is_filtered`) persists across requests, showing stale filter in winbar. Fix: clear `state._json` before setting `state.last_response`. See `lua/poste-http/http/run.lua:199-201`.
- 2026-06-24: docs — `docs/dev/http/impl-guide.md` was a specific Phase 0-4 feature plan, not a general TDD guide. Fix: archive it, create `docs/dev/http/tdd-guide.md` as general TDD reference. See `docs/dev/http/tdd-guide.md`.
- 2026-06-27: indicators — sign group name collision: `"poste_indicator"` conflicts with other plugins' cleanup. Signs confirmed by `sign_getplaced` at t+0, removed by t+50ms. Fix: use unique group name (`"poste_sg_4a7f"`). See `lua/poste-http/indicators.lua:6`.
- 2026-06-27: indicators — spinner race: `update_spinner` callback `vim.schedule_wrap`'d before `set_indicator("success")` could still redefine spinner sign after success sign placed, if `spinner_gen` not incremented inside `stop_timer()`. Fix: `spinner_gen = spinner_gen + 1` in `stop_timer()`. See `lua/poste-http/indicators.lua:197-203`.
- 2026-06-27: indicators — stale sign accumulation: executing a new request left previous requests' ✓/✘ signs visible. Fix: `clear_other_requests(buf, line_0)` removes all signs except the current line before starting spinner. See `lua/poste-http/indicators.lua:219-230`.
- 2026-06-29: indicators — spinner animation in sign column still broken after initial unplace+re-place fix. Root cause: `spinner_gen` was incremented TWICE per `set_indicator` call — once at function entry (line 263) and once inside `stop_timer()` (line 198). The closure's `my_gen` captured the value AFTER the first increment but BEFORE the second, so `my_gen ~= spinner_gen` was always true inside `update_spinner`, silently dropping every timer callback. Fix: call `stop_timer()` BEFORE setting `my_gen`, not after. See `lua/poste-http/indicators.lua:264-268`.
- 2026-07-01: http/executor — URL extracted from HTTP request line includes ` HTTP/1.1` suffix (`request_line.trim_start()` keeps trailing tokens). curl gets `https://host/path HTTP/1.1` (embedded space), fails silently on some platforms/curl versions. Fix: strip whitespace-delimited suffix via `split_whitespace().next()`. See `crates/poste-exec/src/executor.rs:41`.
- 2026-07-01: http/format — `parse_multipart_parts` boundary detection fails when `< path` file inclusion brings in `\r\n` line endings. `\n + delim` search misses boundaries after CRLF content. Fix: normalize `body:gsub("\r\n", "\n")` before parsing, simplify header split. See `lua/poste-http/http/format.lua:415`.
- 2026-07-02: http/post-script — `inject_global_vars` adds lines at `block_start` but `block_end` not updated, causing `extract_assertion_blocks` to use stale end bound. Post-script silently skipped when `state.global_vars` non-empty from prior request. Fix: capture `global_count` return from `inject_global_vars` and add to `block_end`. See `lua/poste-http/http/run.lua:363-366`.
- 2026-07-02: http/block-index — block head line classification priority must be applied carefully: pre-script (`< {%`) must be checked before header (`Key:`), otherwise `< {% code %}` would match header pattern on the `%}` line. `run` must be checked before body fallback. Single-line pre/post scripts (`< {% code %}`) must match before multi-line start (`< {%`). See `lua/poste-http/http/cache.lua:80-191`.
- 2026-07-02: http/block-index — inter-block separator lines (after last content line of a block, before next `###`) must NOT be associated with any block. `find_request_block_bounds` returns nil for cursor on these lines. Fix: track `last_content_line` per block during scan, set `block.end_line = last_content_line`, exclude trailing empties/comments from block range. See `lua/poste-http/http/cache.lua:150-165`.
- 2026-07-02: http/block-index — `detect_script_context` via line_type fails on buffers without `###` blocks because file-level area only classifies lines as `var` or `file`. Completion tests call `detect_script_context` on bare buffers (no `###`). Fix: add pre/post-script detection to file-level area in cache scanner. See `lua/poste-http/http/cache.lua:101-128`.
- 2026-07-02: http/build_pending_request — `build_pending_request` used `buf_content:find("\n###", ...)` to find block end, which picks up inter-block comments and wrong content after var injection. Fix: pass `block_end` through callback chain from `execute_request` → `start_curl_job` → `build_pending_request`; replace `\n###` scan with block_line extraction using numeric line bounds. See `lua/poste-http/http/run.lua:166-242`.
- 2026-07-04: http/file-include — `< file` expansion in `process_form_data` embeds raw file content into buffer content before Rust parser splits blocks on `###`. File content containing `###` at line start creates false block boundaries, truncating the request body. Fix: move `< file` expansion out of Lua `process_form_data` (now only does magic vars), into Rust `run.rs:resolve_file_includes` after `parse_at_line` so Rust parser never sees file content `###`. See `lua/poste-http/http/request_vars.lua:37-88` and `crates/poste-cli/src/run.rs:104-106`.
- 2026-07-04: http/image-preview — Kitty graphics protocol (`\033_Ga=T,f=100,m=0;BASE64\033\\`) doesn't work through Neovim's Lua `io.write()`. ESC (0x1b) bytes are stripped or mangled by Neovim's output pipeline (libvterm's stdout processing), causing raw base64 to appear as literal terminal text. `os.execute('printf ... > /dev/tty')` would bypass the pipeline, but it blocks the UI. `jobstart({stdout = 1})` inherit doesn't exist — Neovim always captures child stdout through a pipe. Fix: use system viewer (`open`/`xdg-open` via `jobstart`) which works everywhere. Kitty inline kept as best-effort commented attempt. See `lua/poste-http/http/format.lua:156-195`.
- 2026-07-04: http/image-preview — terminal preview buffers created with fake/test buffers can break if code writes `vim.bo[buf]` directly after `nvim_open_term()`. Fix: use `nvim_set_option_value(..., { buf = buf })` for preview buffer options so the path works with both real buffers and mocked test buffers. See `lua/poste-http/http/format.lua:208-240`.
- 2026-07-04: http/image-preview — `nvim_open_term()` is still an internal libvterm terminal, so kitty graphics output renders blank inside Neovim even in Kitty/WezTerm. Fix: render image previews as a small colored-cell buffer using ImageMagick sampling + extmark background highlights instead of trying to pass graphics escape codes through Neovim. See `lua/poste-http/http/format.lua:184-340`.
- 2026-07-04: http/image-preview — colored-cell fallback is not a usable image preview. Fix: remove the built-in preview path, prefer `image.nvim` when installed, and otherwise fall back to opening the file externally. See `lua/poste-http/http/format.lua:232-305` and `lua/poste-http/http/buffer.lua:267-275`.
- 2026-07-04: http/binary-upload — `< file.png` inline expanded via `String::from_utf8_lossy` corrupts binary data, and null bytes in `--data-binary <inline>` arg fail with "nul byte found in provided data" (OS rejects NUL in argv). Fix: `Request.body` changed from `String` to `Vec<u8>`, `resolve_file_includes` preserves raw bytes, executor writes body to tempfile and uses `--data-binary @path`. See `crates/poste-cli/src/run.rs:203-231`, `crates/poste-exec/src/executor.rs:117-122`.
- 2026-07-06: http/file-include-error — `resolve_file_includes` silently kept original `< path` line when file couldn't be read, causing literal path string to be uploaded as file content in multipart uploads. Fix: changed to `anyhow::bail!()` with clear error message instead of silent fallback. See `crates/poste-cli/src/run.rs:203-227`.
- 2026-07-04: http/image-preview — `image.nvim` can render against the existing response buffer/window; a separate preview popup is unnecessary. Fix: body view now auto-renders inline when `image.nvim` is installed, and `K` only falls back to external open when inline render is unavailable. See `lua/poste-http/http/format.lua:195-300` and `lua/poste-http/http/view.lua:94-151`.
- 2026-07-04: http/image-preview — `image.nvim` inline render follows the current cursor/anchor, so rendering at line 1 overlays metadata text. Fix: reserve real blank lines after the binary metadata block and move the cursor to the first blank line before calling `image.from_file(...):render()`. See `lua/poste-http/http/format.lua:155-236` and `lua/poste-http/http/view.lua:159-170`.
- 2026-07-05: http/image-preview — `snacks.nvim` image plugin can render inline via `Snacks.image.placement.new(buf, path, {inline=true})`, snacks supports SVG via imagemagick while image.nvim doesn't. Fix: try snacks first in `render_image_preview`, fall back to image.nvim. SVG exclusion moved to after snacks attempt. See `lua/poste-http/http/format.lua:166-195`, `lua/poste-http/http/view.lua:163-169`, `lua/poste-http/http/buffer.lua:316-319`.
- 2026-09-21: testing — a `grep -v "Failed : 0" | head -30` filter over run.sh output hid a real spec failure (the exit code said FAIL, the truncated greps said green). The failure was self-inflicted: a luacheck "unused variable" cleanup collapsed a 5-value destructure (`headers, qs, vars, _, prompts` → `headers, qs, _, prompts`), so `prompts` silently captured `has_body`. Multi-return destructures shift positionally — never rename a hole to `_` when `_` already exists; count the returns. And read run.sh's exit verdict before the greps, never after. See `tests/http/zero_coverage_smoke_spec.lua` (collect_parameters enum-header case).
- 2026-09-24: ui/text — one NUL byte in the input turned the Lua string into a Blob the moment it crossed into `vim.fn.strdisplaywidth` (Vim E976), killing the winbar/outline/history render that called `truncate()`. A literal `\u0000` from a JSON variable value or a binary-derived response preview is all it takes. Fix: `strip_nul()` at the door of `truncate`/`middle` — NUL carries no displayable content. Family rule: any string that ever touched response bodies or decoded JSON must not cross into a `vim.fn` string function un-sanitized. See `lua/poste-http/ui/text.lua` and `tests/ui_text_spec.lua`.
- 2026-09-24: curl import tokenizer — three paste shapes, three silent mis-parses: a bare newline (hard-wrapped paste, no backslash) glued two URLs into ONE url argument; an empty quoted argument (`-d ''`) vanished so `-d` ate the URL; the bare `curl` imported the literal URL `curl`. Fix: newlines separate argvs outside quotes (inside quotes they stay literal, shell rules); an argument that contained quotes always produces an argv; strip the bare `curl` before the URL scan. Rule: tokenizer whitespace classes must match shell word-splitting exactly, and "arg was quoted" and "arg is non-empty" are independent facts. See `lua/poste-http/http/curl.lua` and `tests/http/curl_spec.lua`.
- 2026-09-25: curl import blob — the combined short-flag walk (`-sS`, `-sSo out.txt`) treated every value letter as consume-and-drop, so semantic letters inside a blob vanished: `-sd '{"a":1}'` imported as a bodyless GET, `-sH 'Accept: …'` lost the header, `-sXGET -d a=1` became POST. curl reads `-sd v` as `-s -d v`; letters H/X/d/F/u found in a blob must dispatch through the SAME handlers as their dedicated branches (attached rest-of-blob value, else the next argv). Related: the `-d`→POST promotion compared only `method == "GET"` and clobbered an explicit `-X GET`; "method was forced" must gate every automatic method rewrite (and the flag local must be declared ABOVE the closure that reads it — a forward local reads a global nil). See `lua/poste-http/http/curl.lua` and `tests/http/curl_spec.lua`.
- 2026-09-25: import_postman — Postman's `disabled: true` on query/header/body params means "not sent", but the importer copied them into the .http block, so a run fired what the collection author switched off. Importers inherit the SOURCE format's semantics, not just its syntax: every field that changes what the source would send needs an explicit contract decision. See `lua/poste-http/http/import_postman.lua` and `tests/http/import_postman_spec.lua` (the importer's first real spec — it had only the zero-coverage smoke probe).
- 2026-09-26: lua-patterns — `%r`/`%n` are STRING escapes, not pattern escapes: inside `[]` a class like `[%r%n]` does not raise but silently matches the wrong things (it stripped literal `r`s and let LF through). Control bytes in a class are `%c`; otherwise embed literal `\r\n` string escapes in the pattern. Caught by the import one-line regression spec's very first run. See `lua/poste-http/http/import_parser.lua` (`one_line`), `tests/http/import_postman_spec.lua`.
- 2026-09-26: importers — OpenAPI/Postman summaries are free text; any field pasted into a single-line .http position must flatten CR/LF first or the remainder imports as a bogus request line (family precedent: poste-mq import.generate 09-25, spaces). `one_line` in `import_parser.lua` is the single choke point for all three importers.
- 2026-09-26: curl importer — engine-set flags (`-u`, `-A`, `-e`, `-b`, `--oauth2-bearer`) REPLACE on the wire, `-H` appends; `--json` implies both application/json headers; `-u user` sends `user:` (curl appends the colon for the empty password); `-I` is a forced HEAD the data-flag POST promotion may not clobber. Guarded by tests/http/curl_spec.lua's 2026-09-26 blocks.

- 2026-09-27: curl-import -X/-I order — an importer claim verified against
  one argument order is not verified. "-X still wins in either order" was
  the 09-26 intent, but only `-I -X POST` was exercised; `-X POST -I`
  clobbered the method back to HEAD while the captured wire (nc listener,
  curl 8.7.1) sends POST both ways. Fix: track `method_from_x` separately
  from `method_forced` so `-I` forces HEAD only when no `-X` ran. Any
  "either order" statement needs both orders in the spec, and wire capture
  needs exactly two lines of shell.
- 2026-09-27: probe the API shape before probing the behavior — three
  invalidated probes this round came from remembered-not-read shapes
  (`collect_var_defs` is name-keyed, `parse_headers_file` takes a
  headers-only dump, `parse_curl` returns `(parsed, err)`). Read the
  export list / return contract first.

- 2026-09-28: image download — transport success is not protocol success:
  curl without `--fail` exits 0 on a 404/500 and leaves the error page on
  disk, which `download_image_url` then renamed into the cache as the
  "image" (TTL + stale fallback served garbage for an hour+). `-f` is now
  part of the argv. Rule: a subprocess that speaks a protocol needs its
  protocol-level outcome checked, not just its exit path — and stub-based
  specs never catch this class because every stub models the happy path;
  pin the argv itself. See `lua/poste-http/http/image_cache.lua`,
  `tests/http/image_cache_spec.lua`.

- 2026-09-29: loader guards — one corrupt entry must cost one entry, never
  the file: `history.load()` guarded on truthiness so a hand-edited
  `"id": "abc"` threw on `e.id > max_id` and the setup pcall silently
  dropped every persisted entry. Third instance of the class in the family
  (mq toml sections, mq env keys). Same round: the nil-input guard contract
  copied from poste-mq's vars.expand closed two more crash-on-weird-type
  holes (`substitute(nil)`, `get_nested_value(obj, 5)`). Rule: public
  helpers that take user/scripted values type-guard at the entry; loaders
  validate per entry and skip. See `lua/poste-http/http/history.lua`,
  `lua/poste-http/http/vars.lua`, `lua/poste-http/http/nested_access.lua`.

- 2026-10-02: three small contracts, one round. (1) `return s:gsub(...)`
  ships the substitution count with the string — a helper whose contract is
  "returns a string" must parenthesize the tail call; the extra value is
  invisible until a varargs/table-constructor caller eats it
  (`format/util.url_decode`). (2) A build command must distinguish
  built / up-to-date / failed: `force_build` collapsed "nothing to do" into
  the failure path and told the user a healthy install was broken. Same
  tri-state rule as network responses (empty-is-legal vs no-answer), applied
  to tooling (`install.lua`). (3) Buffer-local keys owned by an ephemeral
  session need teardown when the session dies, not when the buffer dies —
  the response buffer outlives the WS session that registered `s`/`c`
  (`ws_session.lua`, 09-28's WinClosed lesson one layer up).

- 2026-10-03: vim.NIL is not nil at decode boundaries — all three spec
  importers crashed on `{"info": null}` because `vim.json.decode` returns
  the vim.NIL userdata, which `== nil` guards and `or {}` fallbacks let
  straight through (14 crash shapes from 27 probe inputs). One recursive
  `util.clean_nil` in `read_spec` replaced them all. Same round: history
  replay rendered entries straight from disk JSON — `format_assertions`
  raised on a drifted `passed` field, so anything rendered from persisted
  JSON now gets shape-checked at load AND guarded at render. And both
  json_pretty implementations emitted bare `inf` for decoded `1e999`:
  a Lua-side JSON writer needs the non-finite → null branch. See
  `lua/poste-http/http/import_parser.lua`, `lua/poste-http/http/history.lua`,
  `lua/poste-http/http/assertions.lua`, `lua/poste-http/http/format/util.lua`.

- 2026-10-04: user guidance is part of a command's contract — health.lua
  and install.lua pointed users at `:PosteHttpBuildParsers`, which was
  never registered (now dispatches install.force_build), and the help/README
  command tables listed two commands that exist nowhere (`:PosteHttpInfo`,
  `:PosteHttpTSStatus`) while omitting `:PosteHttpHistoryClear`. Message
  paths, registrations, and doc tables must ship in the same change set;
  commands_spec's registry enumeration is the drift guard. Same round:
  a jq-mapping path that lands on an object was tostring()ed into a
  "table: 0x…" option label — a walk result is only a display string when
  the path grammar guarantees a scalar; encode at the formatting boundary
  (poste-mq made the same fix for env-table vars on the same day). And
  `<CR>` with no request at the cursor now notifies instead of dying
  silently. See `lua/poste-http/http/buffer.lua` (`<CR>` notify path).

- 2026-10-05: three contracts from the 10-05 round. (1) The resolver's
  env layer returns RAW decoded JSON — `load_env_vars` stores env.json
  values as-is, so `{{cfg}}` over an object resolved to a table and
  `resolved:find` crashed in the K preview ("attempt to call a nil
  value"); a JSON null resolved to truthy vim.NIL and crashed the same
  line (poste-mq fixed the substitution twin on 10-04 — the inspector
  was the http sibling). Decode boundaries hand out tables/NIL; any
  method call on a resolved value goes through
  `vars.value_to_string` (now exported). (2) Docs-vs-config drift runs
  both ways — last round the docs listed commands the code lacked;
  this round the code had live keys (view_messages/ws_send/ws_close)
  the config defaults lacked, and eight configured actions the help
  table lacked, so g? showed blank descriptions. Two tables claiming
  to describe one surface need a drift-guard spec, in either
  direction. (3) The nav import-keypath dance existed SIX times across
  nav.ts/nav.text; a replace-all cleanup missed the second copy purely
  by indentation. Unify duplicated blocks in the same round they are
  found — copies only drift further apart. See
  `lua/poste-http/http/nav/ts.lua`, `lua/poste-http/http/nav/text.lua`.

- 2026-10-07: two contracts from the 10-07 round. (1) A guard's comment
  can outlive its guard's scope — history.load promised "drifted fields
  are dropped here … instead of raising mid-render" but sanitized only
  the three top-level keys; `{"response": {"headers": 42}}` crashed the
  detail views. When a comment claims a boundary drops drifted fields,
  the spec must enumerate the fields it claims to cover, not just one
  witness. (2) The chansend death-race guard (throws "invalid channel
  id" between process death and on_exit) now exists in THREE copies —
  amqp transport, poste-mq session_conn, ws_session. The 09-23 redaction
  lesson generalizes: a cross-cutting guard found in two places means
  grep the third sibling in the same round. Also verified this round:
  import cycles are structurally impossible (build_import_index is
  flat), and describe.lua / response_parser stayed total against 19 +
  8 hostile shapes.

- 2026-10-08: three contracts from the 10-08 round. (1) A probe note that
  asserts platform behavior must be verified in the platform — poste-mq's
  10-07 notes recorded "nvim_buf_set_lines splits embedded newlines for
  you"; the API REJECTS them, and the wrong conclusion postponed a real
  crash fix (multi-line history payloads) by a round. (2) Two modules
  extracting the same header field is a drift pair — copy.lua's
  `boundary=([^;]+)` kept the quotes of `boundary="BOUND"` while
  format/multipart.extract_boundary read the quoted form first; the copy
  path silently emptied every -F flag. Reuse the one correct copy instead
  of re-matching. (3) `PlenaryBustedFile` skips minimal_init, so a single
  spec's exit code is only meaningful under the directory run's exact
  child args (`--noplugin -u tests/minimal_init.lua` + rtp) — bisecting a
  red suite per-file with the wrong harness reports load failures, not
  test failures.

- 2026-10-09: four contracts from the 10-09 round. (1) A value that
  round-trips through TEXT must be serialized, not string.format-ed —
  inject_pre_script_vars/inject_global_vars wrote any value into one
  `@name = value` line, so an embedded newline tore the request open and
  every caller's line accounting under-counted; the fix reuses the
  grammar's own >>>/<<< heredoc form and returns PHYSICAL lines (a
  heredoc value line carries the newlines), never pairs() counts.
  (2) Reading a module's callers before believing a function is dead:
  textobj.lua had no mapping since the tree-sitter migration, and its
  selects could never have worked — parent_of_type(request_block) from a
  request-line node, while the grammar's request_block node is ONLY the
  `### Name` line. "Dead for months" + "would have crashed if called"
  is the same smell: the wiring, not the module, was the missing half.
  (3) A grammar token is greedy across `###` (json_body/graphql_body
  swallowed the next block when no blank line separated them —
  highlight/fold bleed; regex execution unaffected). Tree-sitter's regex
  dialect has NO lookahead: exclusion is spelled as alternation over the
  first character classes. (4) An operator-pending mapping's Lua rhs
  cannot be a multi-motion range — vim operators consume exactly ONE
  motion, so fed `dG d| dG d|` completes the operator on the first line.
  Visual-only text objects (end → `o` swap → start) are the expressible
  shape.

- 2026-10-16: four contracts from the 10-16 round. (1) A LEARNINGS entry
  can claim a guard the code never grew — 07-08's "pending-body-truncated"
  recorded "detect whether the body starts with an HTTP method line" while
  `strip_request_preamble` only scanned for the first blank line, so every
  body-only input containing a blank line (multipart parts, pretty-printed
  JSON) had its head chopped in the Verbose/Rqst tabs, and the entry's own
  file reference pointed into the pre-split monolith. Verify the claim
  against the source, not the log. (2) A winbar/statusline highlight group
  is invisible until it is DEFINED — `%#PosteSqlMeta#` (SQL-era name, from
  the protocol split) survived in `ui/winbar.lua` with no `nvim_set_hl`
  anywhere, so the env bar and the live-session hint rendered unstyled and
  could not be themed; a `%#Group#` string has no compile-time check, so
  grep the group names the UI emits against the groups the plugin defines.
  (3) A pre-flight tool that points at deleted paths reports SUCCESS: the
  `[SKIP] <dir> not found` branches in `tools/relation-check.sh` kept
  printing a clean run for years after `lua/poste/http/` was renamed, so a
  guard whose failure mode is silence must fail loudly instead.
  (4) A width budget is per LINE, not per message —
  `vim.fn.strdisplaywidth` SUMS a multi-line string's lines (and charges 2
  per `\n`), so `ui/notify`'s 200-column cap cut `:PosteHttpTSInspect`'s
  parse-tree dump off after a few nodes and would have eaten the tail of
  every `:PosteHttpInfo` panel. Same round: that guardrail's grep only
  scanned `lua/`, which is why `plugin/poste.lua` kept two direct
  `vim.notify` calls through the 09-30 consolidation — a grep-based guard
  must enumerate every directory that ships code.

- 2026-10-16: http/history-header-entries — "the field is a table" is not
  the same claim as "the field's entries are well-formed". history.load
  promised to drop drifted fields before they reach format_view but only
  checked that `response.headers` was a table, so a hand-edited or
  older-format `"headers": [[42, "x"]]` reached THREE consumers that index
  both halves as strings — has_attachment_disposition and
  extract_disposition_filename (`h[1]:lower()`) and verbose's
  format_response_size (`#h[1]`) — and every history detail view died with
  "attempt to index/length of a number value". Probe the consumers before
  trusting a boundary: the two helpers were the obvious pair, the third
  (`#h[1]` in a size calculation) only showed up when the whole view was
  rendered. See `lua/poste-http/http/history.lua`,
  `lua/poste-http/http/format/util.lua`, `tests/http/history_persistence_spec.lua`.

- 2026-10-16: a documented pitfall recurred — `treesitter.lua`'s inspect
  still had `ok, trees = pcall(parser.parse, parser)` with `ok` declared on
  the line above and `trees` not declared at all, so the parse result lived
  in `_G.trees`. Exactly the 09-12 `ts_query.parent_of_type` shape, and
  `.luacheckrc`'s `allow_defined = true` hides it in both. When a
  multi-assignment `pcall` reuses a name from a nearby line, check EVERY
  name on the left is actually declared — a rule in this file only helps if
  the read-before-write habit that it describes is applied to the next
  occurrence. Same round, same function: `:PosteHttpTSInspect` now renders
  into a scrollable float (`ui/float`) instead of a notification, because a
  parse tree does not fit a notification's budget.

- 2026-10-16: a load boundary must enumerate the fields the CONSUMERS read,
  not the ones the writer happens to produce. The earlier 10-16 round taught
  history.load that "the field is a table" is weaker than "its entries are
  well-formed" and then fixed exactly that — while the scalars sitting next
  to those containers stayed unchecked. Rendering every view against 19
  drifted response shapes found 13 crashes: `"time": "not-a-number"` →
  `os.date` raised inside format_list_line (the first row took the whole
  window down), `"latency_ms": "slow"` → `ms >= 1000`, `"url": {}` → a
  concatenation, `"file_size": "big"` → `math.abs`, `"request_body": {}` →
  `:gmatch`/`:sub`, `"request_headers": 42` → indexing. Two rules fall out:
  (1) probe the RENDER layer through the boundary, then separately probe it
  directly — the direct probe over-reports (13 crashes) but the boundary
  alone is not sufficient either, because in-memory and stubbed responses
  never pass through it, so both ends need the guard (the 10-03
  "shape-checked at load AND guarded at render" precedent, applied to
  scalars); (2) a "returns a string/number" helper must be total — the
  cheapest fix for four of the thirteen was `human_size` refusing to do
  arithmetic on a string. See `lua/poste-http/http/history.lua`
  (`sanitize_response` / `sanitize_metadata`), `lua/poste-http/http/format/verbose.lua`
  (`as_text` / `as_number` / `as_header_pair`), `lua/poste-http/http/format/util.lua`
  (`human_size`), `tests/http/history_persistence_spec.lua`,
  `tests/http/verbose_spec.lua`, `tests/http/format_util_spec.lua`.

- 2026-10-16: `table.remove(t)` means "remove the LAST element", never
  "remove mine". `image_cache`'s temp-download registry was an array and
  every completion called `table.remove(temp_files)` — with two downloads in
  flight (the entire reason `download_image_url_async` exists) each
  completion unregistered the OTHER download's path, so
  `cleanup_url_preview` (called on every response re-render) could delete a
  live download target. Key an identity registry by the identity, and make
  both register and unregister ignore non-string input: `t[nil] = nil`
  raises "table index is nil", which the new spec caught in the fix I had
  just written. See `lua/poste-http/http/image_cache.lua`,
  `tests/http/image_cache_spec.lua`.

- 2026-10-16: a repaint memo must key on `changedtick`, and the win is not
  marginal. `:PosteHttpBoundary` repaints from CursorMoved/CursorMovedI and
  cleared the namespace + re-placed one extmark per row on every event:
  0.196 ms per refresh on a 301-line block, paid on every keystroke and
  every `j`. Nothing changes while the cursor stays in the same block with
  the text untouched, so memoising (buf, style, first, last, changedtick)
  and returning early took the same benchmark to 0.0007 ms (~290x). The
  tick is what makes it safe: any edit invalidates, and `clear()` must drop
  the memo explicitly. Measured, not estimated — the extmark call count is
  the assertion. See `lua/poste-http/http/boundary_indicator.lua`,
  `tests/http/boundary_indicator_style_spec.lua`.

- 2026-10-16: seven call sites still shipped gsub's substitution count
  despite the 10-02 rule (recorded in the 10-02 entry above). All were safe (every caller concatenated or
  assigned, both of which adjust to one value) — which is exactly the
  argument for closing them: the extra value is invisible until a varargs
  or table-constructor caller eats it, so "it works today" is not evidence
  the contract is right. See `vars.lua`, `form_data.lua`, `copy.lua`,
  `import_postman.lua`, `format_file.lua`, `format/util.lua`.

- 2026-11-03: a blacklist of value-taking curl flags must be regenerated
  from the INSTALLED curl, not curated by hand — five real flags
  (`--netrc-file`, `--proxy-header`, `--connect-to`, `--output-dir`,
  `--parallel-max`) were missing and their values won the first-bare-arg
  URL scan (`curl --netrc-file /tmp/netrc …` imported url="/tmp/netrc").
  The authoritative source is `curl --help all`: every long flag printed
  with a `<placeholder>` (or `[...]`) takes a value. The regeneration
  command now lives next to the table in `curl.lua`; cross-check it with:
  `curl --help all | grep -oE -- '--[a-z0-9.-]+ [<[]' | sort -u`. Note the
  inverse heuristic ("unknown `--flag` consumes its value") is NOT safer:
  `curl --verbose localhost:3000` would eat the scheme-less URL.
  See `lua/poste-http/http/curl.lua` (`ignored_value_long`),
  `tests/http/curl_spec.lua`.

- 2026-11-03: a "skip the preamble" line scan must treat the NEXT block's
  `###` separator as a boundary. `import.apply_variable_overrides` matched
  comments with `^[%#%-]`, which `### Login` also satisfies — a vars-only
  block (no request line, a real `.http` idiom) scanned past the marker and
  injected its overrides into the FOLLOWING request, hijacking its own
  variables. Same scan stopped at the first heredoc BODY line (`{`), so a
  `@payload = >>> … <<<` variable got the override injected mid-value.
  Boundaries are structural (`^###`), skippable is content (`#`, `##`,
  `-`, `@`, `>>>` bodies). See `lua/poste-http/http/import_exec.lua`,
  `tests/http/import_spec.lua` ("apply_variable_overrides block
  boundaries").

- 2026-11-03: one global generation counter invalidates the WRONG spinners.
  `indicators.lua` bumped a single `spinner_gen` in `stop_timer`, so
  stopping spinner A froze the animation of unrelated spinner B (its
  scheduled callback compared against the global and returned early). The
  liveness rule a scheduled repaint callback needs is "am I still the
  registered entry for this line": an identity check
  (`spinners[buf][line_0] == entry`) kills exactly the stopped/replaced
  spinner's frames and nothing else — no counter to bump at all.
  See `lua/poste-http/indicators.lua`.

- 2026-11-03: splitting a module re-levels the test mock seam. Tests stub
  `describe`/`curl_exec` by writing `package.loaded[...] = mock` BEFORE
  re-requiring `import` — after the import→import_exec split, a stale
  `package.loaded["poste-http.http.import_exec"]` (loaded once, never
  nil'd) kept the REAL describe bound, and the mock silently stopped
  applying (two specs failed). Whenever a test nils `import` to reload it,
  it must nil every module in the import* family that binds mocked leaves.
  See `tests/http/import_spec.lua`, `tests/http/orchestration_integration_spec.lua`.

- 2026-11-03: recorded, not fixed — `execute_all_requests` re-parses per
  request. Measured 2026-11-03 (macOS arm64): `apply_variable_overrides`
  alone re-splits the full file per request — R=200 × 5800 lines ≈ 43 ms,
  and the batch path pays 2–3 more full splits per request
  (`find_block_end` on the resolved copy, `describe_content`,
  pre-script extraction), so ~0.1–0.2 s of parse overhead spread across a
  200-request batch, amortized between real network round trips. The
  original-content `find_block_end` now reuses one precomputed split
  (`import_exec.find_block_end_in_lines`); the rest stays until a real
  batch feels slow — splitting the remaining sites costs clarity for
  sub-100 ms.

- 2026-11-19: a grammar that splits `@var` values at `{{` must only lex the
  opening braces when the reference can close. With a structured
  `variable: seq('{{', identifier, '}}')`, typing an unclosed `{{` inside a
  value committed the lexer to a `variable`; error recovery then swallowed
  the rest of the file (the name regex `[^}]` was greedy across newlines)
  and even reparsed the next `###` line as the value. Making `{{name}}` a
  single closed-only token — and excluding `\r\n` from the name — degrades
  unclosed refs to literal braces, so the rest of the buffer keeps parsing.
  Consequence: a reference has no identifier child; read the inner name
  from the token text (`ts_query.variable_name`) in nav/completion.
  See `tree-sitter-poste-http/grammar.js`, `lua/poste-http/http/ts_query.lua`,
  `lua/poste-http/http/context_detector.lua`, `lua/poste-http/http/nav/ts.lua`.

- 2026-11-19: script `variables.*` had a private one-pass expander that only
  consulted @var definitions, so `@now = {{$timestamp}}` reached the sandbox
  raw and `@img = ...?now={{now}}` embedded the literal placeholder — while
  the request path resolved the same chain fine. Any second expander drifts
  from `VarResolver`. `resolve_deep(name, memo)` now walks the same priority
  layers (env + magic included) and memoizes per collection pass, so chains
  share one magic draw regardless of definition order and cycles stay
  literal. See `lua/poste-http/http/vars.lua`,
  `lua/poste-http/http/scripts.lua`, `tests/http/scripts_vars_spec.lua`.

- 2026-12-08: `#### heading` is a request block, not a markdown heading. The
  grammar token is exactly `###`; the rest of the line is `request_name`
  (`# heading`). Tightening `block_boundary.is_separator` to require a
  space/end made Lua disagree with the parser, and the formatter's
  `^###%s*(.*)` read `## heading` before trimming, dropping one hash. Keep
  one `request_name` helper and test against the actual tree-sitter parse.
  See `lua/poste-http/http/block_boundary.lua`,
  `lua/poste-http/http/format_file.lua`, `tests/http/test_semantic_boundary_spec.lua`.

- 2026-12-08: data from persisted history reaches "single-line" renderers
  (`ui/columns` rows, winbar labels) and `nvim_buf_set_lines` rejects any
  item containing a newline. Sanitize control characters to spaces at the
  render boundary (`ui/columns.cell_text`, `ui/winbar.escape`), not only NUL:
  tabs also desynchronize `strdisplaywidth` padding from byte-based extmark
  columns. See `tests/ui_columns_spec.lua`, `tests/ui_winbar_spec.lua`.

- 2026-12-10: title-filename sanitization is not path containment. Replacing
  `/` and `\` with `_` still leaves `"."`, `".."` and `""`, and
  `cache_dir .. "/" .. name` then resolves to the cache directory itself or
  its parent (`io.open` on a directory fails, on `..` writes outside).
  Normalize those to a generated name in the extractor.
  See `lua/poste-http/http/format/util.lua`,
  `tests/http/disposition_download_spec.lua`.

- 2026-12-10: `file:write` has two failure shapes — Lua 5.1 raises on quota
  but returns `nil, err` on a full disk. `local ok = pcall(f, ...)` only
  catches the first, so history persistence and body dumps reported success
  while writing nothing. Check `result == nil` too, and remove the partial
  file before it becomes `metadata.file_path`. See
  `lua/poste-http/http/history.lua`,
  `lua/poste-http/http/format/util.lua`,
  `tests/http/history_persistence_spec.lua`,
  `tests/http/format_util_spec.lua`.
