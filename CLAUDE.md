# CLAUDE.md

Astrolith is a native Markdown notes app for the Mac and the iPhone, over a plain folder of `.md` files (an Obsidian vault opens as it is). One UIKit app, on the Mac through Mac Catalyst, over a Rust core. What it is meant to be, and what is left out on purpose, is in [macos/docs/tz-v1.md](macos/docs/tz-v1.md) (Russian): read it before adding a feature.

## Where things are

- `core/`: the Rust core, Crux pattern: files, merging with the disk, links, search, tabs, settings. Its rules are in [core/README.md](core/README.md).
- `macos/Blocks/App/`: the app's windows and screens. The Xcode project takes every file in the folder by itself.
- `macos/KonijnKit/`: the Swift package: the block editor (`KonijnBlockEditor`), its model and the interface's texts (`KonijnBlocks`), files (`KonijnFiles`, `KonijnCore`), Markdown.
- Generated, not in git, never edited: `macos/KonijnKit/Frameworks/`, `macos/KonijnKit/Sources/KonijnRust/`.

`Konijn` in the names of packages, crates, variables and `.konijn/` is the app's first name. It stays.

## Building and checking

```sh
core/build-apple.sh --release                        # after a checkout and after any change in core/
(cd core && cargo test --workspace && cargo clippy --workspace --all-targets -- -D warnings)
(cd macos/KonijnKit && swift test)
(cd macos/Blocks && xcodebuild -project Blocks.xcodeproj -scheme Blocks -configuration Release -destination 'platform=macOS,variant=Mac Catalyst' -derivedDataPath ../build/blocks build)
```

Use rustup's cargo; Homebrew's has no iOS targets. `swift test` doesn't compile UIKit code, so also build the app for the Mac and for an iPhone.

A change in the app or the editor isn't done until the app's own scenario says `ALL OK`, on the Mac and in the iOS simulator: `KONIJN_APP_REPORT` and the other variables are in [macos/README.md](macos/README.md). New behaviour gets a check there (`Reports.swift`). For a change in how things look, take pictures with `KONIJN_SHOTS` and look at them, light and dark.

## Rules

- **Never test on the user's notes.** Give the app a copy of a folder in `KONIJN_VAULT` and a place of its own in `KONIJN_SUPPORT`: the scenario writes and deletes notes. Nothing from a real vault goes into the repository.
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
