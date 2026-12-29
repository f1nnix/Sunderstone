<p align="center">
  <img src="docs/icon.png" width="104" height="104" alt="">
</p>

<h1 align="center">Sunderstone</h1>

<p align="center">Native Markdown notes for macOS and iOS.</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/featured-image-dark.png">
    <img src="docs/featured-image.png" alt="Sunderstone on the Mac: folders, the list of notes, and a note with a picture, tasks, a callout and a table.">
  </picture>
</p>

## ✨ Features

- **Plain files** — a folder of `.md`, opened as it is.
- **Block editor** — no Markdown marks on screen; ⌘/ shows the source.
- **Everything linked** — `[[links]]` follow a renamed note.
- **Extended Markdown** — tasks, tables, callouts, code, images, templates, Obsidian bases.
- **Folding** — headings, lists and callouts, by levels; notes can open folded.
- **Private notes** — the text is encrypted with Touch ID or a password, in the open [age](https://age-encryption.org) format; the name and tags stay searchable.
- **Files in place** — PDFs, films, sound, tables, code and canvases open inside a note.

<p align="center">
  <img src="docs/iphone.png" width="760" alt="Sunderstone on the iPhone: folders, the list of notes, and a note.">
</p>

## 📦 Build

With Xcode 27 and rustup:

```bash
core/build-apple.sh --release   # the Rust core
macos/package.sh                # the app → macos/build/dist/Sunderstone-<version>.dmg
```

The iPhone, tests and releases are in [macos/README.md](macos/README.md).
