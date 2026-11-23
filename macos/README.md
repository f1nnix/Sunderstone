# Konijn for macOS (Swift)

Konijn, the native rewrite of the Rust app in the repository root (called
Safire there): AppKit and TextKit, macOS 26 and later. It replaces that app
feature for feature, in its file formats; on the first launch it takes over
the settings, keymap and Reminders links of the app under its older names
(Larch, then Safire), and it still reads a vault's `.larch/` or `.safire/`
plugins and `larch://` and `safire://` links.

- `docs/architecture.md` — how it is built and where it deliberately differs.
- `docs/spec-app.md`, `docs/spec-editor.md` — the Rust app's behaviour, the
  specification this port follows.

## Build

```sh
script/bundle.sh            # Release build → macos/build/Konijn.app (signed)
```

or open `Konijn.xcodeproj` in Xcode after `../core/build-apple.sh` (which
`bundle.sh` runs first). KonijnKit links the Rust core (`core/`) as the
binary target `KonijnRustFFI` (`KonijnKit/Frameworks/KonijnRustFFI.xcframework`)
with its generated Swift bindings (`KonijnKit/Sources/KonijnRust`); both are
generated and not in git, so run the script after checking out and after
changing Rust code. It builds the iOS slices only when the Rust iOS targets
are installed (`rustup target add aarch64-apple-ios aarch64-apple-ios-sim`);
without them the iOS app and tests don't link. The iOS app is the scheme "Konijn iOS"
(run it on a simulator with ⌘R; `--open-sample` and `--open NOTE` as launch
arguments open the sample vault and a note):

```sh
xcodebuild -project Konijn.xcodeproj -scheme "Konijn iOS" -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -derivedDataPath build/ios-DerivedData build
xcrun simctl install booted build/ios-DerivedData/Build/Products/Debug-iphonesimulator/Konijn.app
xcrun simctl launch booted app.konijn.Konijn --open-sample
```

All code is in the `KonijnKit` package; the Xcode project only wraps it
into the app.

A notarized Mac app to hand out, built here:

```sh
script/release-mac.sh             # → macos/build/release/Konijn.app, Konijn-<version>-<build>.zip and .dmg
script/release-mac.sh --install   # …and into /Applications (Konijn restarts), the DMG into ~/Documents
```

It archives with the "Developer ID Application" certificate, sends the app
to Apple's notary service through the Apple ID signed in to Xcode (Xcode ▸
Settings ▸ Accounts; no notarytool credentials needed), staples the ticket
and checks it with Gatekeeper (`source=Notarized Developer ID`). The DMG
(the app and an Applications link) is signed with Developer ID; it is
notarized as well when notarytool has a keychain profile, `konijn-notary`
or the one named in `KONIJN_NOTARY_PROFILE` (the script's header says how
to make one). The build number is the commit count. If signing fails with
"timestamps differ", it was Apple's timestamp service: run it again.

## Test

```sh
../core/build-apple.sh              # the Rust core and its bindings, first
cd KonijnKit && swift test          # unit tests of every module
# the same on iOS (KonijnUI and the editor's AppKit view build empty there):
cd KonijnKit && xcodebuild test -scheme KonijnKit-Package -destination 'platform=iOS Simulator,name=iPhone 17,OS=latest'
```

Editor behaviour with real key presses (the app runs from the default
settings and shortcuts, saves nothing and never touches Reminders or
Calendar):

```sh
Konijn.app/Contents/MacOS/Konijn Tests/EditorVault --open Scratch.md --light --script @Tests/editor-scenarios.txt
```

The sidebar and the title, with real clicks (a fixture vault, a short window):

```sh
Konijn.app/Contents/MacOS/Konijn Tests/SidebarVault --open n01.md --size 900x420 --script @Tests/sidebar-scenarios.txt
```

`script/ios-scenarios.sh [simulator name or UDID]` builds the iOS app and
runs the editor scenarios iOS can act out (typing, Return, Delete, Tab,
arrows, Escape, link completion) in it on a simulator; the rest are skipped
(⌘ and ⌥ keys, clicks, menus, layout checks, and scenarios marked
`platform:mac`). Then the app's checks on the Rust core, on a copy of
Tests/PanesVault (`--checks`): the list, a note opened, edited and saved, a
change on disk reaching it, the panes and a tick in one, Quick Open, Today's
Note, a Shortcuts capture and the Trash.

The iOS app opens with `--vault FOLDER` (a folder as it is), `--open-sample`
(the sample vault), `--open NOTE` (a note in it), `--edit` (the keyboard
up), `--panes` (the panes) and `--sheet palette|quickOpen|settings`, for
checks and screenshots.

A simulator has no iCloud account, so it has no iCloud Drive ▸ Konijn.
`KONIJN_ICLOUD_ROOT` stands in a folder of your choice for it; the folders in
it are the vaults there:

```sh
SIMCTL_CHILD_KONIJN_ICLOUD_ROOT=/tmp/konijn-icloud xcrun simctl launch booted app.konijn.Konijn
```

`script/scenarios.sh [Konijn.app]` runs both on copies of the fixture vaults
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
`setting:key=value` (one setting for the run); for the Shortcuts actions
`intent:NAME key=value|…` (performed in-process) and `intentexpect:`, and
`--background-launch` starts Konijn as macOS does for an action in the
background (no window; it quits by itself once idle). `KONIJN_DEBUG_REMINDERS`
(debug builds) gives the planner stand-in "other reminders".

## Modules

| Module | What |
| --- | --- |
| KonijnMarkdown | Obsidian Markdown model, Tasks format, properties |
| KonijnHighlight | code highlighting, TeX → Unicode |
| KonijnRust | the Rust core's bindings (generated) |
| KonijnCore | vault locations and folders (iOS), the file presenter, disk helpers, merge, settings, shortcuts |
| KonijnEditor | the TextKit 1 editor with Live Preview (AppKit and UIKit) |
| KonijnIntents | App Intents: Shortcuts, Spotlight, Siri |
| KonijnMobileUI | the iOS app over the core: picker, list, note, panes, switcher, settings |
| KonijnUI | the Mac app over the core: windows, sidebar, panes, switcher, settings, menus |
