# Konijn for macOS and iOS

The Apple apps of Konijn: native shells over the Rust core in `../core`.
The Mac app is AppKit with TextKit 1 (macOS 26 and later), the iOS app
SwiftUI with a UIKit editor (iOS 26 and later). Every decision — the vault,
notes and their sync, windows, the sidebar, commands, settings, daily
notes, panes, agent runs, the agents' bridge — is the core's; the shells
draw its snapshot and send it what the user does.

- `docs/architecture.md` — how it is built: the core's crates, the effect
  contract, the runtime, the FFI, the shells, panes, agents, the bridge,
  Shortcuts, tests.
- `docs/spec-app.md`, `docs/spec-editor.md` — the behaviour: everything
  outside the editor, and the editor.
- `docs/agents-guide.md` — setting up agents for a folder, writing panes,
  the `konijn` command and `konijn mcp`, approvals, the Shortcuts actions.
- `docs/intents-plan.md` (Russian) — the plan for the Shortcuts actions;
  `docs/naming.md` (Russian) — the renames (Safire → Larch → Konijn).

The bundle id is `app.konijn.Konijn`, the URL scheme `konijn://`; links of
the older names (`larch://`, `safire://`) still open, and the first launch
takes over the support folder of the app under its older names.

## Build

Rust (rustup, with `aarch64-apple-darwin` and `x86_64-apple-darwin`, and
for the iOS app `aarch64-apple-ios` and `aarch64-apple-ios-sim`) and
Xcode 27.

```sh
../core/build-apple.sh [--release]   # the Rust core for the apps (below)
script/bundle.sh                     # Release build → macos/build/Konijn.app (signed)
```

`core/build-apple.sh` builds `konijn-ffi` for every Apple target whose Rust
standard library is installed into `KonijnKit/Frameworks/KonijnRustFFI.xcframework`,
writes its Swift bindings (module `KonijnRust`) to
`KonijnKit/Sources/KonijnRust/`, and builds the `konijn` helper into
`build/Helpers/konijn`, which the app target embeds as
`Contents/Helpers/konijn`. All three are generated and not in git: run it
after checking out and after changing Rust code (the scripts here run it
first). Without the iOS targets
(`rustup target add aarch64-apple-ios aarch64-apple-ios-sim`) the iOS app
and tests don't link.

`script/bundle.sh` runs it with `--release`, builds the Konijn scheme
(Release, `build/DerivedData`) and signs `build/Konijn.app` with the first
"Apple Development" identity (`KONIJN_SIGN` picks another, `-` forces
ad-hoc; `KONIJN_REQUIRE_SIGNATURE=1` makes ad-hoc an error). Or open
`Konijn.xcodeproj` in Xcode once the core is built: all code is in the
`KonijnKit` package; the project only wraps it into the two apps, schemes
"Konijn" and "Konijn iOS".

The iOS app on a simulator (`--open-sample` opens the sample vault):

```sh
xcodebuild -project Konijn.xcodeproj -scheme "Konijn iOS" -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -derivedDataPath build/ios-DerivedData build
xcrun simctl install booted build/ios-DerivedData/Build/Products/Debug-iphonesimulator/Konijn.app
xcrun simctl launch booted app.konijn.Konijn --open-sample
```

Its launch arguments, for checks and screenshots: `--vault FOLDER` (a
folder as it is), `--open-sample`, `--open NOTE`, `--edit` (the keyboard
up), `--panes`, `--sheet palette|quickOpen|settings`, `--script FILE`
(the editor scenarios) and `--checks FOLDER` (the app's checks). A
simulator has no iCloud account; `KONIJN_ICLOUD_ROOT` stands in a folder
for iCloud Drive ▸ Konijn:

```sh
SIMCTL_CHILD_KONIJN_ICLOUD_ROOT=/tmp/konijn-icloud xcrun simctl launch booted app.konijn.Konijn
```

### A notarized release

```sh
script/release-mac.sh             # → build/release/Konijn.app, Konijn-<version>-<build>.zip and .dmg
script/release-mac.sh --install   # …and into /Applications (Konijn restarts), the DMG into ~/Documents
```

It builds the core (`--release`), archives with the "Developer ID
Application" certificate, sends the app to Apple's notary service through
the Apple ID signed in to Xcode (Xcode ▸ Settings ▸ Accounts), staples the
ticket and checks it with Gatekeeper. The DMG is signed with Developer ID,
and notarized too when notarytool has a keychain profile (`konijn-notary`
or `KONIJN_NOTARY_PROFILE`; the script's header says how to make one). The
version is the project's `MARKETING_VERSION`, the build number the commit
count. If signing fails with "timestamps differ", run it again.

## Test

```sh
(cd ../core && cargo test --workspace && cargo clippy --workspace --all-targets -- -D warnings)
../core/build-apple.sh
(cd KonijnKit && swift test)
(cd KonijnKit && xcodebuild test -scheme KonijnKit-Package -destination 'platform=iOS Simulator,name=iPhone 17,OS=latest')
script/bundle.sh && script/scenarios.sh build/Konijn.app
script/ios-scenarios.sh "iPhone 17 Pro"
```

- `swift test` runs every module's unit tests (Swift Testing); on iOS,
  KonijnUI and the editor's AppKit view build empty.
- `script/scenarios.sh [Konijn.app]` runs the Mac app's GUI suites on
  copies of the fixture vaults in `Tests/` (scenarios edit notes), with
  real key presses and clicks, from the default settings and an ephemeral
  support folder: editor, sidebar, shell, panes, bridge, and the Shortcuts
  actions (intents, intents-single, intents-novault, and three background
  launches: wake, reopen, headless). It prints each suite's `SUMMARY` and
  fails if any scenario does. The scenarios open Konijn windows while they
  run.
- `script/ios-scenarios.sh [simulator name or UDID]` builds the iOS app,
  runs the editor scenarios iOS can act out on the newest runtime's
  simulator of that name (typing, Return, Delete, Tab, arrows, Escape, link
  completion; ⌘ and ⌥ keys, clicks, menus, layout checks and `platform:mac`
  scenarios are skipped), then the app's checks on the core on a copy of
  `Tests/PanesVault`.

CI (`../.github/workflows/ci.yml`) runs all of it on a self-hosted runner on
a Mac (the scenarios need a GUI session).

### Scripted runs

A run with `--script "cmd;cmd"` or `--script @FILE` drives the app for
tests and screenshots, never saving settings, state or shortcuts:

```sh
build/Konijn.app/Contents/MacOS/Konijn Tests/EditorVault --open Scratch.md --light --script @Tests/editor-scenarios.txt
```

`Konijn [VAULT] [--open NOTE] [--size WxH] [--light|--dark] [--script CMDS|@FILE] [--background-launch]`;
`--background-launch` starts Konijn as macOS does for a Shortcuts action in
the background (no window; it quits by itself once idle). The commands
(`KonijnUI/ScriptRunner.swift` has them all) include `open:`, `opentab:`,
`caret:`, `select:`, `type:`, `keys:` (real key events), `run:<command
id>`, `state`, `png:<path>`, `shot:`, `setting:key=value`, `quit`; for
scenarios `name:`, `text:`/`expect:` (`|` caret, `«…»` selection),
`hidden:`/`shown:`, `rowh:`, `click:`/`clickbox:`/`clickchevron:`/`clickprop:`,
`paste:`, `pastefile:`, `dropfile:`, `mark:`/`unmark`, `undo`/`redo`,
`swipe:`, `tablescroll:`, `tableexpect:`; the sidebar and windows
(`sbclick:`, `sbdouble:`, `sbexpect:`, `sbmenu:`, `clicktitle`,
`titleexpect:`, `tab:`, `tabmove:`, `windowsexpect:`), Settings
(`settings:PAGE`, `settingsfield:`, `settingstype:`, `settingsclick:`…), the disk behind the
app's back (`diskwrite:`, `diskdelete:`, `diskexpect:`), notices and
banners (`noticeexpect:`, `bannerexpect:`, `bannerclick:`), panes
(`paneexpect:`, `panetext:`, `paneclickbox:`, `panetype:`, `panemenu:`,
`inspector:`…), agents and the bridge (`agent:`, `approvalexpect:`,
`approvalclick:`, `notifyexpect:`, `background:`), and the Shortcuts
actions, performed in-process (`intent:NAME key=value|…`, `intentexpect:`,
`windowsvisible:`, `headlessexpect:`, `reopen`). `{today}` and
`{yesterday}` stand for those dates.

## Layout

| Path | What |
| --- | --- |
| `Konijn.xcodeproj` | the Konijn (macOS) and Konijn iOS app targets |
| `Konijn/`, `KonijnMobile/` | their entry points |
| `Intents/` | App Intents and App Shortcuts, compiled into both apps |
| `Config/` | Info.plists and entitlements |
| `Icon/AppIcon.icon` | the app icon |
| `KonijnKit/` | the Swift package with all the code and its tests |
| `Tests/` | fixture vaults and the scenario scripts |
| `script/` | `bundle.sh`, `release-mac.sh`, `scenarios.sh`, `ios-scenarios.sh` |
| `docs/` | architecture, specs, the agents guide, plans |

| Module | What |
| --- | --- |
| KonijnRust | the Rust core's bindings (generated) |
| KonijnMarkdown | the Markdown model the editor styles from (the core's parse), Tasks lines, properties |
| KonijnHighlight | code highlighting and TeX → Unicode (the core's) |
| KonijnCore | vault locations and folders (iOS), the file presenter, disk helpers, text edits, the editors' settings, key strokes |
| KonijnPlatform | AppKit's drawing and text names on iOS |
| KonijnDesign | spacing, radii, opacities, motion |
| KonijnEditor | the TextKit 1 editor with Live Preview (AppKit and UIKit) |
| KonijnIntents | the App Intents' host protocol, voice transcription |
| KonijnMobileUI | the iOS app over the core: vault picker, list, note, panes, switcher, settings |
| KonijnUI | the Mac app over the core: windows and tabs, sidebar, inspector with panes, switcher, approvals, settings, menus |
