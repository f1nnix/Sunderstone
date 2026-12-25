<p align="center">
  <img src="docs/icon.png" width="104" height="104" alt="">
</p>

<h1 align="center">Astrolith</h1>

<p align="center">Native Markdown notes for macOS and iOS.</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/featured-image-dark.png">
    <img src="docs/featured-image.png" alt="Astrolith on the Mac: folders, the list of notes, and a note with a picture, tasks, a callout and a table.">
  </picture>
</p>

## ✨ Features

- **Plain files** — a folder of `.md`. An Obsidian vault opens as it is.
- **Block editor** — no Markdown marks on screen; ⌘/ shows the source.
- **Everything linked** — `[[links]]` follow a renamed note.
- **Fast search** — ⌘O for a note, ⇧⌘F for text, ⇧⌘P for a command.
- **The rest of Markdown** — tasks, tables, callouts, code, images, daily notes, templates, bases.
- **Six languages** — English, Russian, Ukrainian, German, French and Dutch.

No plugins, no account, no sync of its own: put the folder in iCloud Drive.

<p align="center">
  <img src="docs/iphone.png" width="760" alt="Astrolith on the iPhone: folders, the list of notes, and a note.">
</p>

## 📦 Build

With Xcode 27 and rustup:

```bash
core/build-apple.sh --release   # the Rust core
macos/package.sh                # the app → macos/build/dist/Astrolith-<version>.dmg
```

The iPhone, tests and releases are in [macos/README.md](macos/README.md).
