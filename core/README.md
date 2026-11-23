# Konijn core

The Rust core every Konijn shell runs on: the macOS app, the iOS app, later a
GTK app, and the `konijn` command line. It follows the patterns of the
Translocator Crux rewrite (`~/Translocator/.claude/worktrees/crux-rewrite-worktree-e791bf`,
crates `tl-app`, `tl-runtime`, `tl-ffi`).

Konijn is the interface for viewing and editing a vault of Markdown notes.
Agents (Claude Code and others, run in vault folders with their own skills)
do the integrations; Konijn shows notes and the panes agents write
(`.konijn/panes/*.md`) and tells agents what the user is looking at. See the
plan in `docs/` for the product direction.

## Crates

| Crate | What | Depends on |
|---|---|---|
| `konijn-markdown` | Parser, Tasks lines, properties, code highlighting, TeX. Port of Swift `KonijnMarkdown` + `KonijnHighlight`. | — |
| `konijn-editor` | Editing rules as pure functions (text + selection → edit plan). Port of Swift `KonijnEditor/Core`. | markdown |
| `konijn-app` | The Crux core: all app state and behaviour. | markdown, crux_core |
| `konijn-runtime` | Carries out the core's effects: files, watching, timers, settings storage, agent runs (child processes). | app |
| `konijn-ffi` | UniFFI bridge for Swift: `Core`, `Host`, `Snapshot`, sync helpers for the editor (Markdown, highlighting, link queries on the core's index) (`build-apple.sh` makes the xcframework and bindings). | app, runtime, markdown |
| `konijn-cli` | `konijn …` and `konijn mcp`: the agents' bridge to the running app (its socket), panes on the files without it. Bundled as `Konijn.app/Contents/Helpers/konijn`. | app, runtime |

The Swift code in `macos/KonijnKit` is the specification: port its
behaviour and its tests. The old Rust/GPUI app (deleted on this branch, in
git history before it: `git show main:src/…`, `git show main:crates/markdown/…`)
is an older version of the same algorithms; use it only as a reference.

## The agents' bridge

Agents reach the running app through a local socket,
`<support folder>/konijn.sock` (mode 0600; `konijn_runtime::bridge`), in
JSON lines: `{"id":1,"method":"ui_state","params":{}}` →
`{"id":1,"result":…}` or `{"id":1,"error":{"code":…,"message":…}}`. The
methods (`konijn_app::bridge`) are the MCP tools of `konijn mcp` and the
commands of `konijn`: `ui_state`, `ui_open`, `ui_reveal`, `ui_notify`,
`panes_list`, `panes_put`, `panes_remove`, `panes_pin`, `approve` (Claude
Code's permission prompt). Agent runs get `KONIJN_SOCKET` and, through
`--mcp-config <support>/mcp.json`, the MCP server.

## Shortcuts (App Intents)

The app's Shortcuts actions write into the vault through the core, with no
window or editor needed (the app may have been launched in the background
for the shortcut), only an open vault: `Event::Capture { request, action }`
(FFI `Input.capture(request:action:)`) with New Block, Add to Today (a new
block, the last block, the day note), Save to Day Folder, Add Voice Note
(the transcript comes from the shell) and Open Daily Note
(`konijn_app::daily::capture` has the rules). Every capture is answered,
also when it fails: the last 16 answers are in `ViewModel::captures`
(FFI `Core.captureResult(request:)`, `Snapshot.captureVersion`). An
intent picks a `request` number unique while the app runs, sends the
capture and polls `captureResult(request:)` (it reads the core's state
now, so no snapshot is needed) every ~50 ms until it answers or ~10 s
pass; a capture sent at launch first waits for the vault to open, and
fails with "Open a vault in Konijn first." if none does. Ask Agent waits
the same way: `AgentInput.start(…, request:)`, then
`Core.agentRun(request:)` until its `state` is `done`, `failed` or
`cancelled`; its `result` is the agent's final text (a long run may
outlast the intent: return what it says by then).

## Rules

- **Offsets are UTF-16 code units** everywhere a position crosses a crate
  boundary (ranges, carets, selections, line starts), because the editors
  (`NSRange`, `UITextView`) and the Swift tests use them. Internally a module
  may work on `&[u16]` (as the Swift parser does) or convert at its edges.
- **The core does no I/O.** No `std::fs`, no clock, no threads, no
  randomness in `konijn-app`. It asks through effects; answers come back as
  events. Today's date, `now` and random seeds arrive in events.
- **Effects are typed operations** (`impl crux_core::capability::Operation`
  with an `Output`), derive `Clone, Debug, PartialEq, Serialize, Deserialize`.
  Request/response with `Command::request_from_shell(op).then_send(..)`,
  notifications with `Command::notify_shell(op)`, streams with
  `stream_from_shell` (watchers).
- **One funnel for answers:** `Event::Shell(Box<Reply>)`; a `Reply` carries
  the output plus the context needed to apply it (path, window id,
  generation). Stale answers are dropped by generation counters.
- **Area modules are free functions** `fn(model: &mut Model, …, out: &mut Out)`
  pushing commands into `Out` (see Translocator's `tl-app/src/lib.rs`).
  `update` always ends with `render()`.
- **The view model is cheap to build:** big data behind `Arc`, unchanged data
  keeps its `Arc` so the FFI can version by pointer identity.
- **No panics.** Sorting uses total orders (fall back to the path, then raw
  bytes); no `unwrap` on data from disk or from the shell. A panic in
  `update` poisons crux's model lock; the runtime then aborts with a report.
- **Ids** come from one counter in the model; anything random from a seed
  passed in `Event::Start`.
- **Text of open notes lives in the editor.** The core keeps the last text
  it synced with the disk (base) and stamps; the shell hands text over on
  save (the editor autosaves). Merging with the disk is the core's job.

## Tests

- `konijn-markdown`, `konijn-editor`: the Swift tests ported one for one
  (same names in snake_case, same UTF-16 expectations).
- `konijn-app`: module tests through `model::update` + `Out`, and journeys
  against an in-memory shell (a map of files) that answers effects, out of
  order where generations matter (see Translocator `tl-app/src/tests.rs`).
- `konijn-runtime`: integration tests on temp folders.

Build: `cargo test --offline` in `core/` (crates are cached; ask before
adding a dependency that is not). The Apple apps: `core/build-apple.sh
[--release]` builds `konijn-ffi` for macOS (and iOS when those Rust targets
are installed) into `macos/KonijnKit/Frameworks/KonijnRustFFI.xcframework`
and writes the Swift bindings (module `KonijnRust`) to
`macos/KonijnKit/Sources/KonijnRust/`; both are generated, not in git.
