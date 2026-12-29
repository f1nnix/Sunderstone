# Sunderstone core

The Rust core the app (`macos/`, one code for the Mac and the iPhone) runs on: the vault, notes and their merging with the disk, the index of links, search, tabs and history, settings, daily notes, and the Markdown parser. It follows the [Crux](https://github.com/redbadger/crux) pattern: the core decides, does no I/O, and asks the runtime for effects.

It can do more than the app uses: agent runs, folder scripts, panes and the API for them (`sunderstone-api`, the bridge's socket, MCP). The app starts it with `agents: false` and no bridge. The specs that comments here cite (`spec-app.md`, `spec-editor.md`, `architecture.md`) are not in the repository.

## Crates

| Crate | What | Depends on |
|---|---|---|
| `sunderstone-markdown` | Parser, Tasks lines, properties, code highlighting, TeX. Port of Swift `SunderstoneMarkdown` + `SunderstoneHighlight`. | — |
| `sunderstone-api` | The API's registry: every operation agents and scripts can ask (`OPS`: name, parameters, read-only, destructive, remote), and what is built from it: the command line's parsing and help, the MCP protocol and tools, the agents' list of tools. Does no operation itself. | — |
| `sunderstone-lock` | Private notes: a file's open front matter and its text as an [age](https://age-encryption.org/v1) file in a code block; encrypting and decrypting with a password or keys. | age |
| `sunderstone-app` | The Crux core: all app state and behaviour, the API's operations included (`bridge`). | api, lock, markdown, crux_core |
| `sunderstone-runtime` | Carries out the core's effects: files, watching, timers, settings storage, agent runs and folder scripts (child processes), the bridge's socket and remote access (MCP over HTTP). | api, app |
| `sunderstone-ffi` | UniFFI bridge for Swift: `Core`, `Host`, `Snapshot`, sync helpers for the editor (Markdown, highlighting, link queries on the core's index), and the file system and watcher a shell can bring (`files.rs`: iOS) (`build-apple.sh` makes the xcframework and bindings). | app, runtime, markdown |

## What a shell can bring

A shell says what differs from the core's defaults in `StartOptions` (FFI), which the core gets right after `Start` as `Event::Configure(ShellInfo)`:

- `agents: false` — no agent runs and no folder scripts (a phone can't start processes): Ask Agent…, the skills and the scripts aren't offered, and an `sunderstone://agent` link says "Agents run in Sunderstone on the Mac". Panes agents wrote elsewhere are shown and edited as on the Mac.
- `missing_commands` — the commands the shell can't carry out (the Mac's tabs, windows and app menu on iOS; `window.` stands for every `window.*`): never enabled, so neither in the palette nor run.
- `new_note`, `new_folder` — what New Note and New Folder call what they make; `Names` changes them while the core runs (another language).
- `restore_vault: false` — the core doesn't open the settings' vault by itself; the shell sends `OpenVault` once it can reach the folder.

**Files.** The runtime carries out `FsOp`s through a `FileSystem` (`LocalFs` on the Mac). A shell can bring its own (`StartOptions.file_system`, the foreign trait `files::FileSystem`): it gets each operation as a `FileOperation`, which says what it touches and how (`accesses()`: read, metadata, write, create, move, delete — what to coordinate) and carries itself out on the local disk (`run_locally()`: the same stable reads, atomic writes, stamps and names as on the Mac), and answers with a `FileResult`. iOS coordinates every operation with `NSFileCoordinator` around `run_locally()` (a coordinated read downloads a file that is only in iCloud; scans and stamps are metadata-only reads, so they download nothing), and does the Trash itself: the system's where the volume has one, else the vault's `.trash` (iOS has no Trash for such folders). The vault folder is security-scoped there: the shell starts accessing it before it sends `OpenVault`, and stops once another vault is open (and the one before has had time to save).

**Watching.** The runtime watches with `notify` unless the shell brings a watcher (`StartOptions.watcher`, the foreign trait `files::FolderWatcher`; runtime `Watcher`). For each `WatchOp::Start` the runtime hands the shell a `WatchSink` tagged with the watch, and `stop`s it when the core stops or replaces the watch; what the shell reports (`changed(structure, paths)`, `resync()`) goes through the same rules as `notify`'s batches (hidden paths dropped but panes, scripts and skills, paths under the root as the core named it, too many a resync) and reaches the core as a `WatchEvent` for that watch's generation, so a stale watch is never heard. iOS watches with a file presenter (`NSFilePresenter`), which hears iCloud Drive's, File Providers' and the Files app's coordinated writes; the app's own writes are coordinated with that presenter, so they aren't echoed. A suspended app isn't told anything: the shell sends `Activated` when it comes back (the core checks the open notes and rescans), and the core's own poll (the open notes every second, a rescan every ten) covers the rest.

## Rules

- **Offsets are UTF-16 code units** everywhere a position crosses a crate boundary (ranges, carets, selections, line starts), because the editors (`NSRange`, `UITextView`) and the Swift tests use them. Internally a module may work on `&[u16]` (as the Swift parser does) or convert at its edges.
- **The core does no I/O.** No `std::fs`, no clock, no threads, no randomness in `sunderstone-app`. It asks through effects; answers come back as events. Today's date, `now` and random seeds arrive in events.
- **Effects are typed operations** (`impl crux_core::capability::Operation` with an `Output`), derive `Clone, Debug, PartialEq, Serialize, Deserialize`. Request/response with `Command::request_from_shell(op).then_send(..)`, notifications with `Command::notify_shell(op)`, streams with `stream_from_shell` (watchers).
- **One funnel for answers:** `Event::Shell(Box<Reply>)`; a `Reply` carries the output plus the context needed to apply it (path, window id, generation). Stale answers are dropped by generation counters.
- **Area modules are free functions** `fn(model: &mut Model, …, out: &mut Out)` pushing commands into `Out`. `update` always ends with `render()`.
- **The view model is cheap to build:** big data behind `Arc`, unchanged data keeps its `Arc` so the FFI can version by pointer identity.
- **No panics.** Sorting uses total orders (fall back to the path, then raw bytes); no `unwrap` on data from disk or from the shell. A panic in `update` poisons crux's model lock; the runtime then aborts with a report.
- **Ids** come from one counter in the model; anything random from a seed passed in `Event::Start`.
- **Text of open notes lives in the editor.** The core keeps the last text it synced with the disk (base) and stamps; the shell hands text over on save (the editor autosaves). Merging with the disk is the core's job.

## Tests

- `sunderstone-markdown`: the Swift tests ported one for one (same names in snake_case, same UTF-16 expectations).
- `sunderstone-app`: module tests through `model::update` + `Out`, and journeys against an in-memory shell (a map of files) that answers effects, out of order where generations matter.
- `sunderstone-runtime`: integration tests on temp folders.

Build: `cargo test --offline` in `core/` (crates are cached; ask before adding a dependency that is not). The Apple apps: `core/build-apple.sh [--release]` builds `sunderstone-ffi` for macOS (and iOS when those Rust targets are installed, and Mac Catalyst) into `macos/SunderstoneKit/Frameworks/SunderstoneRustFFI.xcframework` and writes the Swift bindings (module `SunderstoneRust`) to `macos/SunderstoneKit/Sources/SunderstoneRust/`; both are generated, not in git.
