# CLAUDE.md

Astrolith is a native Markdown notes app for the Mac and the iPhone, over a plain folder of `.md` files (an Obsidian vault opens as it is). One UIKit app, on the Mac through Mac Catalyst, over a Rust core.

## Where things are

- `core/`: the Rust core, Crux pattern: files, merging with the disk, links, search, tabs, settings. Its rules are in [core/README.md](core/README.md).
- `macos/Astrolith/App/`: the app's windows and screens. The Xcode project takes every file in the folder by itself.
- `macos/Astrolith/Share/`: the iPhone's share extension; what it hands over is taken in by `App/Incoming.swift`.
- `macos/Astrolith/UITests/`: files inside notes, tried with real touches (simulator only).
- `macos/AstrolithKit/`: the Swift package: the block editor (`AstrolithBlockEditor`), its model and the interface's texts (`AstrolithBlocks`), files (`AstrolithFiles`, `AstrolithCore`), what is shared (`AstrolithShare`), Markdown.
- Generated, not in git, never edited: `macos/AstrolithKit/Frameworks/`, `macos/AstrolithKit/Sources/AstrolithRust/`.

## Building and checking

```sh
core/build-apple.sh --release                        # after a checkout and after any change in core/
(cd core && cargo test --workspace && cargo clippy --workspace --all-targets -- -D warnings)
(cd macos/AstrolithKit && swift test)
(cd macos/Astrolith && xcodebuild -project Astrolith.xcodeproj -scheme Astrolith -configuration Release -destination 'platform=macOS,variant=Mac Catalyst' -derivedDataPath ../build/mac build)
```

Use rustup's cargo; Homebrew's has no iOS targets. `swift test` doesn't compile UIKit code, so also build the app for the Mac and for an iPhone.

A change in the app or the editor isn't done until the app's own scenario says `ALL OK`, on the Mac and in the iOS simulator: `ASTROLITH_APP_REPORT` and the other variables are in [macos/README.md](macos/README.md). New behaviour gets a check there (`Reports.swift`, `ReportsFiles.swift`); what a finger does gets a UI test. For a change in how things look, take pictures with `ASTROLITH_SHOTS` and look at them, light and dark.

## Rules

- **Never test on the user's notes.** Give the app a copy of a folder in `ASTROLITH_VAULT` and a place of its own in `ASTROLITH_SUPPORT`: the scenario writes and deletes notes. Nothing from a real vault goes into the repository.
- `.obsidian` is never written to. A block that wasn't edited is written back byte for byte.
- Nothing scrolls by itself; changing modes moves no line.
- Every change on screen is animated, and very fast (`Kit.move`, `Kit.fade`, `Motion`).
- The same code and behaviour on the Mac and the iPhone. No web view, no plugins, no sync of its own.
- Every text the user sees is `tr("…")`: Russian in the code, with English, Ukrainian, German, French and Dutch in `Localizable.xcstrings`. A test fails if one is missing. Long texts must fit on an iPhone, German and French above all.
- State goes through `Keeps`, not `UserDefaults.standard`, so tests stay apart from the user's settings.
- Comments say why, in plain words; no comment repeats the code.

## Commits and releases

- One short subject line in plain English, saying what the app does now. No body and no trailers.
- Pushes to `main` are tested, built and signed by GitHub Actions; a tag `v<MARKETING_VERSION>` is also notarized and released (`macos/package.sh`, `.github/workflows/ci.yml`).
