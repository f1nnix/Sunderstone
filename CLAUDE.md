# CLAUDE.md

Sunderstone is a native Markdown notes app for the Mac and the iPhone, over a plain folder of `.md` files, opened as it is. One UIKit app, on the Mac through Mac Catalyst, over a Rust core.

## Where things are

- `core/`: the Rust core, Crux pattern: files, merging with the disk, links, search, tabs, settings. Its rules are in [core/README.md](core/README.md).
- `macos/Sunderstone/App/`: the app's windows and screens. The Xcode project takes every file in the folder by itself.
- `macos/Sunderstone/Share/`: the iPhone's share extension; what it hands over is taken in by `App/Incoming.swift`.
- `macos/Sunderstone/UITests/`: files inside notes, tried with real touches (simulator only).
- `macos/SunderstoneKit/`: the Swift package: the block editor (`SunderstoneBlockEditor`), its model and the interface's texts (`SunderstoneBlocks`), files (`SunderstoneFiles`, `SunderstoneCore`), what is shared (`SunderstoneShare`), Markdown.
- Generated, not in git, never edited: `macos/SunderstoneKit/Frameworks/`, `macos/SunderstoneKit/Sources/SunderstoneRust/`.

## Building and checking

```sh
core/build-apple.sh --release                        # after a checkout and after any change in core/
(cd core && cargo test --workspace && cargo clippy --workspace --all-targets -- -D warnings)
(cd macos/SunderstoneKit && swift test)
(cd macos/Sunderstone && xcodebuild -project Sunderstone.xcodeproj -scheme Sunderstone -configuration Release -destination 'platform=macOS,variant=Mac Catalyst' -derivedDataPath ../build/mac build)
```

Use rustup's cargo; Homebrew's has no iOS targets. `swift test` doesn't compile UIKit code, so also build the app for the Mac and for an iPhone.

A change in the app or the editor isn't done until the app's own scenario says `ALL OK`, on the Mac and in the iOS simulator: `SUNDERSTONE_APP_REPORT` and the other variables are in [macos/README.md](macos/README.md). New behaviour gets a check there (`Reports.swift`, `ReportsFiles.swift`); what a finger does gets a UI test. For a change in how things look, take pictures with `SUNDERSTONE_SHOTS` and look at them, light and dark.

## Rules

- **Never test on the user's notes.** Give the app a copy of a folder in `SUNDERSTONE_VAULT` and a place of its own in `SUNDERSTONE_SUPPORT`: the scenario writes and deletes notes. Nothing from a real vault goes into the repository.
- Hidden folders of other programs are never written to. A block that wasn't edited is written back byte for byte.
- Nothing scrolls by itself; changing modes moves no line.
- Every change on screen is animated, and very fast (`Kit.move`, `Kit.fade`, `Motion`).
- Sizes on screen go through `Kit.sized`, `Kit.font`, `Kit.label` and `EditorStyle.scaled`: on iOS all of them can follow the size of the text.
- The same code and behaviour on the Mac and the iPhone. No web view, no plugins, no sync of its own.
- Every text the user sees is `tr("…")`: Russian in the code, with English, Ukrainian, German, French and Dutch in `Localizable.xcstrings`. A test fails if one is missing. Long texts must fit on an iPhone, German and French above all.
- State goes through `Keeps`, not `UserDefaults.standard`, so tests stay apart from the user's settings.
- Comments say why, in plain words; no comment repeats the code.
- No product that served as a reference is named in the code, the comments, the texts or the commits. Claude may be; so may Obsidian, but only where its files are read (bases, canvases, tasks, templates).

## Commits and releases

- One short subject line in plain English, saying what the app does now. No body; a commit made with Claude Code ends with its `Co-Authored-By` line.
- Pushes to `main` are tested, built and signed by GitHub Actions; a tag `v<MARKETING_VERSION>` is also notarized and released (`macos/package.sh`, `.github/workflows/ci.yml`).
