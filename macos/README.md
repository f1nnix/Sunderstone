# Safire for macOS (Swift)

The native rewrite of Safire: AppKit and TextKit, macOS 26 and later. It
replaces the Rust app in the repository root feature for feature and reads
the same files (settings, keymap, the Reminders links, vault plugins).

- `docs/architecture.md` — how it is built and where it deliberately differs.
- `docs/spec-app.md`, `docs/spec-editor.md` — the Rust app's behaviour, the
  specification this port follows.

## Build

```sh
script/bundle.sh            # Release build → macos/build/Safire.app (signed)
```

or open `Safire.xcodeproj` in Xcode. All code is in the `SafireKit` package;
the Xcode project only wraps it into the app.

## Test

```sh
cd SafireKit && swift test          # unit tests of every module
```

Editor behaviour with real key presses (the app runs, ephemeral: it saves no
settings and never touches Reminders or Calendar):

```sh
Safire.app/Contents/MacOS/Safire <vault> --open <note> --script @Tests/editor-scenarios.txt
```

The sidebar and the title, with real clicks (a fixture vault, a short window):

```sh
Safire.app/Contents/MacOS/Safire Tests/SidebarVault --open n01.md --size 900x420 --script @Tests/sidebar-scenarios.txt
```

Scripts (`--script "cmd;cmd"` or `@file`) also drive screenshots and sweeps:
`open:`, `caret:`, `keys:` (real key events), `run:<command id>`, `state`,
`png:<path>`, `quit`, and for scenarios `text:`/`expect:` (`|` caret,
`«…»` selection), `hidden:`/`shown:` (marks), `rowh:` (line heights),
`click:`/`clickbox:`/`clickchevron:`/`clickprop:` (mouse), `paste:`,
`mark:`/`unmark` (IME), `undo`/`redo`, and for the sidebar and title
`sbclick:`/`sbdouble:`/`sbfocus`/`sbscroll:`/`sbexpect:`/`sbresize:`/`sbwidth:`, `clicktitle` and
`titleexpect:`; for the planner `plannerselect:`/`plannerdump`, and
`setting:key=value` (one setting for the run). `SAFIRE_DEBUG_REMINDERS`
(debug builds) gives the planner stand-in "other reminders".

## Modules

| Module | What |
| --- | --- |
| SafireMarkdown | Obsidian Markdown model, Tasks format, properties |
| SafireHighlight | code highlighting, TeX → Unicode |
| SafireCore | vault, disk I/O, watcher, merge, settings, shortcuts |
| SafireEditor | the TextKit 1 editor with Live Preview |
| SafireSync | tasks ↔ Reminders, the task index |
| SafirePlugins | JavaScript plugins (JavaScriptCore), Daily Notes |
| SafireDataview | Dataview and DataviewJS |
| SafireUI | windows, sidebar, palette, planner, settings, menus |
