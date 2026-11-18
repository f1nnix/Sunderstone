# Larch for macOS (Swift)

Larch, the native rewrite of the Rust app in the repository root (called
Safire there): AppKit and TextKit, macOS 26 and later. It replaces that app
feature for feature, in its file formats; on the first launch it takes over
the old app's settings, keymap and Reminders links, and it still reads a
vault's `.safire/` plugins and `safire://` links.

- `docs/architecture.md` — how it is built and where it deliberately differs.
- `docs/spec-app.md`, `docs/spec-editor.md` — the Rust app's behaviour, the
  specification this port follows.

## Build

```sh
script/bundle.sh            # Release build → macos/build/Larch.app (signed)
```

or open `Larch.xcodeproj` in Xcode. The iOS app is the scheme "Larch iOS"
(run it on a simulator with ⌘R; `--open-sample` and `--open NOTE` as launch
arguments open the sample vault and a note):

```sh
xcodebuild -project Larch.xcodeproj -scheme "Larch iOS" -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -derivedDataPath build/ios-DerivedData build
xcrun simctl install booted build/ios-DerivedData/Build/Products/Debug-iphonesimulator/Larch.app
xcrun simctl launch booted md.larch.Larch --open-sample
``` All code is in the `LarchKit` package;
the Xcode project only wraps it into the app.

## Test

```sh
cd LarchKit && swift test          # unit tests of every module
# the same on iOS (LarchUI and the editor's AppKit view build empty there):
cd LarchKit && xcodebuild test -scheme LarchKit-Package -destination 'platform=iOS Simulator,name=iPhone 17,OS=latest'
```

Editor behaviour with real key presses (the app runs from the default
settings and shortcuts, saves nothing and never touches Reminders or
Calendar):

```sh
Larch.app/Contents/MacOS/Larch Tests/EditorVault --open Scratch.md --light --script @Tests/editor-scenarios.txt
```

The sidebar and the title, with real clicks (a fixture vault, a short window):

```sh
Larch.app/Contents/MacOS/Larch Tests/SidebarVault --open n01.md --size 900x420 --script @Tests/sidebar-scenarios.txt
```

`script/ios-scenarios.sh [simulator]` builds the iOS app and runs the editor
scenarios iOS can act out (typing, Return, Delete, Tab, arrows, Escape, link
completion) in it on a simulator; the rest are skipped (⌘ and ⌥ keys, clicks,
menus, layout checks, and scenarios marked `platform:mac`).

The iOS app opens with `--open-sample` (the sample vault), `--open NOTE`
(a note in it), `--edit` (the keyboard up) and `--sheet palette|quickOpen|customizeBar`,
for checks and screenshots.

`script/scenarios.sh [Larch.app]` runs both on copies of the fixture vaults
(scenarios edit notes) and fails if any scenario does; CI runs it
(`.github/workflows/ci.yml`, on a self-hosted runner on a Mac: the
scenarios need a GUI session).

Scripts (`--script "cmd;cmd"` or `@file`) also drive screenshots and sweeps:
`open:`, `caret:`, `keys:` (real key events), `run:<command id>`, `state`,
`png:<path>`, `quit`, and for scenarios `text:`/`expect:` (`|` caret,
`«…»` selection), `hidden:`/`shown:` (marks), `rowh:` (line heights),
`click:`/`clickbox:`/`clickchevron:`/`clickprop:` (mouse), `paste:`,
`mark:`/`unmark` (IME), `undo`/`redo`, and for the sidebar and title
`sbclick:`/`sbdouble:`/`sbfocus`/`sbscroll:`/`sbexpect:`/`sbresize:`/`sbwidth:`, `clicktitle` and
`titleexpect:`; for wide tables `swipe:` (a sideways trackpad scroll), `tablescroll:`,
`tableoffset` and `tableexpect:`; for attachments `pastefile:` and `fileexpect:`; for the planner `plannerselect:`/`plannerdump`, and
`setting:key=value` (one setting for the run). `LARCH_DEBUG_REMINDERS`
(debug builds) gives the planner stand-in "other reminders".

## Modules

| Module | What |
| --- | --- |
| LarchMarkdown | Obsidian Markdown model, Tasks format, properties |
| LarchHighlight | code highlighting, TeX → Unicode |
| LarchCore | vault, disk I/O, watcher, merge, settings, shortcuts |
| LarchEditor | the TextKit 1 editor with Live Preview |
| LarchSync | tasks ↔ Reminders, the task index |
| LarchPlugins | JavaScript plugins (JavaScriptCore), Daily Notes |
| LarchDataview | Dataview and DataviewJS |
| LarchUI | windows, sidebar, palette, planner, settings, menus |
