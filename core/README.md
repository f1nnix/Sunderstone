# Konijn core

The Rust core every Konijn shell runs on: the macOS app, the iOS app, later a
GTK app, and the `konijn` command line. It follows the patterns of the
Translocator Crux rewrite (`~/Translocator/.claude/worktrees/crux-rewrite-worktree-e791bf`,
crates `tl-app`, `tl-runtime`, `tl-ffi`).

Konijn is the interface for viewing and editing a vault of Markdown notes.
Agents (Claude Code and others, run in vault folders with their own skills)
do the integrations; Konijn shows notes and the panes agents write
(`.konijn/panes/*.md`), and agents and scripts drive it through one API
(`konijn …`, MCP). See
`macos/docs/architecture.md` for the whole design and
`macos/docs/agents-guide.md` for what agents get.

## Crates

| Crate | What | Depends on |
|---|---|---|
| `konijn-markdown` | Parser, Tasks lines, properties, code highlighting, TeX. Port of Swift `KonijnMarkdown` + `KonijnHighlight`. | — |
| `konijn-editor` | Editing rules as pure functions (text + selection → edit plan). Port of Swift `KonijnEditor/Core`. | markdown |
| `konijn-api` | The API's registry: every operation agents and scripts can ask (`OPS`: name, parameters, read-only, destructive, remote), and what is built from it: the command line's parsing and help, the MCP protocol and tools, the agents' list of tools. Does no operation itself. | — |
| `konijn-app` | The Crux core: all app state and behaviour, the API's operations included (`bridge`). | api, markdown, crux_core |
| `konijn-runtime` | Carries out the core's effects: files, watching, timers, settings storage, agent runs and folder scripts (child processes), the bridge's socket and remote access (MCP over HTTP). | api, app |
| `konijn-ffi` | UniFFI bridge for Swift: `Core`, `Host`, `Snapshot`, sync helpers for the editor (Markdown, highlighting, link queries on the core's index), and the file system and watcher a shell can bring (`files.rs`: iOS) (`build-apple.sh` makes the xcframework and bindings). | app, runtime, markdown |
| `konijn-cli` | `konijn <group> <verb>` and `konijn mcp`: thin callers of the running app's socket (starting Konijn in the background when it isn't running). Bundled as `Konijn.app/Contents/Helpers/konijn`. | api, runtime |

The core was ported from the Swift app's own logic (`macos/KonijnKit` on
`main`: `git show main:macos/KonijnKit/…`), with its tests; the behaviour
it keeps is specified in `macos/docs/spec-app.md` and `spec-editor.md`. The
old Rust/GPUI app (in git history: `git show a2fac2e:src/…`)
is an older version of the same algorithms; use it only as a reference.

## Shells other than the Mac's (iOS)

The Mac's shell is the default. A shell that differs says so in
`StartOptions` (FFI), which the core gets right after `Start` as
`Event::Configure(ShellInfo)`:

- `agents: false` — no agent runs and no folder scripts (a phone can't
  start processes): Ask Agent…, the skills and the scripts aren't
  offered, and a `konijn://agent` link says
  "Agents run in Konijn on the Mac". Panes agents wrote elsewhere are
  shown and edited as on the Mac.
- `missing_commands` — the commands the shell can't carry out (the Mac's
  tabs, windows and app menu on iOS; `window.` stands for every `window.*`):
  never enabled, so neither in the palette nor run.
- `restore_vault: false` — the core doesn't open the settings' vault by
  itself; the shell sends `OpenVault` once it can reach the folder.

**Files.** The runtime carries out `FsOp`s through a `FileSystem`
(`LocalFs` on the Mac). A shell can bring its own (`StartOptions.file_system`,
the foreign trait `files::FileSystem`): it gets each operation as a
`FileOperation`, which says what it touches and how (`accesses()`: read,
metadata, write, create, move, delete — what to coordinate) and carries
itself out on the local disk (`run_locally()`: the same stable reads,
atomic writes, stamps and names as on the Mac), and answers with a
`FileResult`. iOS coordinates every operation with `NSFileCoordinator`
around `run_locally()` (a coordinated read downloads a file that is only in
iCloud; scans and stamps are metadata-only reads, so they download
nothing), and does the Trash itself: the system's where the volume has one,
else the vault's `.trash` (iOS has no Trash for such folders). The vault
folder is security-scoped there: the shell starts accessing it before it
sends `OpenVault`, and stops once another vault is open (and the one before
has had time to save).

**Watching.** The runtime watches with `notify` unless the shell brings a
watcher (`StartOptions.watcher`, the foreign trait `files::FolderWatcher`;
runtime `Watcher`). For each `WatchOp::Start` the runtime hands the shell a
`WatchSink` tagged with the watch, and `stop`s it when the core stops or
replaces the watch; what the shell reports (`changed(structure, paths)`,
`resync()`) goes through the same rules as `notify`'s batches (hidden paths
dropped but panes, scripts and skills, paths under the root as the core named it,
too many a resync) and reaches the core as a `WatchEvent` for that watch's
generation, so a stale watch is never heard. iOS watches with a file
presenter (`NSFilePresenter`), which hears iCloud Drive's, File Providers'
and the Files app's coordinated writes; the app's own writes are
coordinated with that presenter, so they aren't echoed. A suspended app
isn't told anything: the shell sends `Activated` when it comes back (the
core checks the open notes and rescans), and the core's own poll (the open
notes every second, a rescan every ten) covers the rest.

## The agents' bridge: one API

Every operation agents and scripts can ask the running app for is
described once, in `konijn_api::OPS` (`group.verb`: `pane.pin`, its
parameters, whether it is read-only, destructive, offered remotely), and
reached three ways, all ending in the same handler of the core
(`konijn_app::bridge::HANDLERS`, a test checks there is one per operation
and no other):

- **the command line**: `konijn pane pin <pane> [--folder F]`, parsed by
  `konijn_api::cli` from the parameters (its help too), sent by
  `konijn-cli` over the socket; the answer printed as JSON (`--plain`: its
  main field), a failure as `{"error":{"code":…,"message":…}}` with exit
  code 1;
- **MCP over stdio**: `konijn mcp` (`konijn_api::mcp`), a tool per
  operation (`pane_pin`), its schema from the parameters, each call over
  the socket as above; Konijn's agent runs get it through `--mcp-config
  <support>/mcp.json` with `KONIJN_SOCKET` and `KONIJN_VAULT`;
- **MCP over HTTP** (remote access, off by default): the runtime's
  listener (`konijn_runtime::remote`, `POST /mcp`, a Bearer token),
  offering only the operations marked remote.

The socket is `<support folder>/konijn.sock` (mode 0600;
`konijn_runtime::bridge`), JSON lines:
`{"id":1,"method":"pane.pin","params":{"pane":"Inbox"}}` →
`{"id":1,"result":…}` or `{"id":1,"error":{"code":…,"message":…}}`; the
method is the operation's name. Each request (and each remote call) is an
`Event::Bridge` for the core; what only the shell knows or does is asked
of it — the editors' text, the editor's selection and edits, the
inspector (`ViewModel::shell_request`), the shell's own commands (as the
palette's: `run_request`) — and the shell answers with
`Event::ShellAnswered`. Folder scripts (`.konijn/scripts`) run as agent
runs do and call `konijn` on their `PATH`. `macos/docs/agents-guide.md` has
the operations in full.

## Shortcuts (App Intents)

The app's Shortcuts actions write into the vault through the core, with no
window or editor needed (the app may have been launched in the background
for the shortcut), only an open vault: `Event::Capture { request, action }`
(FFI `Input.capture(request:action:)`) with New Block for Today, Add to
Daily Note (any day), Add Voice Note (the transcript comes from the
shell), Open Daily Note and Get Daily Note (its text), the Daily Notes
plugin's. What they add goes at the end of the day's note as it is, a
paragraph of its own; files go where its attachments go;
`konijn_app::plugins::daily::capture` has the rules. Every capture is answered,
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
