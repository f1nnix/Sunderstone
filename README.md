# Astrolith

A native, quiet Markdown notes app for the Mac and the iPhone. It works on a plain folder of `.md` files and understands Obsidian's syntax, so an Obsidian vault opens as it is, and `.obsidian` is never written to. The look and the two-mode block editor follow Craft, the window's layout Apple Notes. The interface speaks English, Russian, Ukrainian, German, French and Dutch.

What it is meant to be, and what is left out on purpose, is in the spec: [macos/docs/tz-v1.md](macos/docs/tz-v1.md) (Russian).

## Using it

- **The window**: folders, the list of notes, the note; on the iPhone the same three as screens. Folders (⌘\\), the list (⇧⌘\\) and the right panel (⌥⌘I: contents, links here, properties) can be hidden. Tabs show when there is more than one (⌘T).
- **The editor**: a note is blocks. Escape selects the block, the arrows walk from block to block, Return edits. Markdown's marks are never shown; ⌘/ shows the file's own text. Changing modes moves no line, and nothing scrolls by itself.
- **The name** is the first line of the text, larger than any heading: change it there and the file is renamed, with the links to it. The window is dragged by any free place of its bars. Properties are in the panel on the right, and over the text if the settings say so.
- **Finding**: notes by name (⌘O or ⌘P), text in all notes (⇧⌘F), in the note (⌘F, ⌥⌘F to replace), every command (⇧⌘P).
- **Daily notes** (⇧⌘↩, ⌃⌘← and ⌃⌘→), templates, `[[links]]` that follow a renamed note, tasks, tables, callouts, code, images.
- **Bases** (`.base`) are shown, not edited.
- **Settings** (⌘,): the folder, the look and the language, notes, keys. The folder's theme is `.konijn/theme.json` in it; Pine is the one it starts with. The language is the system's unless another is chosen, and changes at once.

There is no sync of its own (put the folder in iCloud Drive), and no plugins.

## Building

```sh
core/build-apple.sh --release
cd macos/Blocks
xcodebuild -project Blocks.xcodeproj -scheme Blocks -configuration Release -destination 'platform=macOS,variant=Mac Catalyst' -derivedDataPath ../build/blocks build
```

The first builds the Rust core for the apps (an xcframework and its Swift bindings, both generated, not in git): run it after checking out and after changing Rust code. It needs rustup with the targets `aarch64-apple-darwin`, `x86_64-apple-darwin`, `aarch64-apple-ios` and `aarch64-apple-ios-sim`, and Xcode 27. The app is then `macos/build/blocks/Build/Products/Release-maccatalyst/Astrolith.app`. [macos/README.md](macos/README.md) has the iPhone, the checks and releases.

## Layout

| Path | What |
| --- | --- |
| `core/` | the Rust core: [core/README.md](core/README.md) |
| `macos/Blocks/` | the app: its Xcode project, windows and screens |
| `macos/KonijnKit/` | the Swift package: the block editor, its model, files |
| `macos/docs/` | the spec and its mock-up |
| `SampleVault/` | sample notes the tests parse |

The app was called Konijn at first, and its insides still are: the packages, the crates, the `KONIJN_…` variables and `.konijn` in the notes' folder. Its identifier is `md.astrolith.app`; on the Mac, what it kept as `app.konijn.Blocks` comes along at the first start. The earlier Konijn (AppKit and SwiftUI, with agents and panes) is in git history up to `8a9e559`.
