# Konijn

A quiet, native Markdown notes app for macOS and iOS. Konijn works on a
plain folder of `.md` files — a *vault* — and understands Obsidian's
syntax, so an Obsidian vault opens as it is.

Konijn is the interface for viewing and editing your notes. Everything
else — your mail, calendar, the news, a project's issues, a summary of the
week — is the work of **agents**: Claude Code (or another program) running
in a folder of your vault with that folder's rules and skills. They change
notes in place and show what they found in **panes** beside your note,
with live parts of your notes in them.

## Using Konijn

### The window

A window is the system's split view: the vault's folders and notes in the
sidebar, the note, and — when there are panes — the inspector on the
right, with its toggle at the end of the toolbar (View ▸ Show Sidebar,
`⌘\`; View ▸ Show Inspector, ⌥⌘I). The window's title is the note's
name, the subtitle its folder. Tabs are the system's window tabs
(File ▸ New Tab, ⌘T); drag a tab out to make a window.

In the sidebar a click selects a note or a folder; a double click, Return
or ⌘↓ opens a note or opens and closes a folder; its context menu makes,
renames, reveals and trashes. File ▸ Reveal in Sidebar (⌥⌘J) shows the open
note there. Renaming a note (File ▸ Rename…, F2) rewrites the `[[links]]`
to it across the vault.

### Notes and the editor

Live Preview as in Obsidian: Markdown marks are hidden and show where the
caret is; the file stays plain Markdown. View ▸ Reading View (⇧⌘E) shows
the note fully rendered. Konijn saves by itself as you type, and keeps up
with changes made on disk: a change from elsewhere merges with yours;
when both changed the same lines, yours is kept, theirs goes into a copy
next to the note, and a bar under the toolbar offers it.

- **Text**: headings, **bold**, *italic*, ~~strikethrough~~, ==highlight==,
  `code`, comments `%%…%%`, footnotes, tags, block ids `^id`.
- **Links**: `[[note]]`, `[[note#heading|alias]]`, `[text](url)`, bare
  URLs. A click on a link opens it (⌘-click always); a link to a note that
  doesn't exist makes it. `[[` completes note names.
- **Outlines**: lists are outlines, as in Logseq — a block is an item with
  what is nested under it. Tab and ⇧Tab nest, ⌥⌘↑ / ⌥⌘↓ move a block with
  its children, ⌃⌘← / ⌃⌘→ (or the chevron left of a bullet) fold and
  unfold, ⌃⌘↓ (or a click on a bullet) shows one block alone with its path
  above, ⌃⌘↑ and ⌘[ go back out. ⌥⌘C copies a link to the block
  (`[[note#^id]]`, which opens it focused). Return under an item with
  children starts its first child. **Escape** selects the caret's block:
  ↑ / ↓ step from block to block, ⇧↑ / ⇧↓ select several, and Tab, ⇧Tab,
  ⌥⌘↑ / ⌥⌘↓, ← / → (fold), Delete and ⌘X / ⌘C / ⌘V act on all of them;
  Return edits the block. On the Mac a note you haven't opened since
  Konijn started opens this way, its first block selected (an empty one
  opens for typing); one you come back to is as you left it.
- **Lists and tasks**: Return continues a list, checkboxes toggle with a
  click or ⌘L. Tasks in the
  [Tasks](https://publish.obsidian.md/tasks/) format (`📅 2026-11-20`,
  `⏳`, `🔁 every week`, priorities) show their fields quietly; a recurring
  task checked off gets its next one.
- **Tables** you edit in place (Tab between cells, Return for the next
  row); wide ones scroll sideways.
- **Blocks**: code with syntax highlighting, quotes, callouts `> [!note]`,
  math `$…$` and `$$…$$`, horizontal rules, frontmatter as properties,
  images and embeds `![[image.png|300]]`.
- **Files**: paste or drop images and files: they are copied into the vault
  (Settings ▸ General ▸ New attachments) and linked.
- **Find**: ⌘F, ⌥⌘F (replace), ⌘G / ⇧⌘G, ⌘E (use the selection).

### Finding and commands

- **Quick Open** (⌘O): any note by fuzzy name; ⌘↩ opens it in a new tab.
- **Command Palette** (⌘P or ⇧⌘P): every command that can run where you
  are, with its shortcut; recent ones first. Each of the agents' skills is
  there as "Skill: <name>".
- **Back / Forward** (⌘[ / ⌘]) through the window's history.

### Daily notes and blocks

A page for every day — by default `daily/2026-11-23/2026-11-23.md` — whose
items are the day's *blocks*: whatever you write down, in order, nested as
you like. Pages made from a day's blocks live in its folder.

- Go ▸ Today's Note (⇧⌘↩) opens today's note, made from the template if it
  doesn't exist yet (`{{date}}`, `{{date:dddd, D MMMM}}`, `{{time}}`,
  `{{time:HH:mm}}`, `{{title}}`).
- Go ▸ Previous / Next Daily Note (⌥⌘← / ⌥⌘→): the nearest day with notes;
  Go ▸ Daily Note…: pick a day.
- File ▸ New Block (⇧⌘M): a new item at the end of today's page; Go ▸
  Resume Last Block (⇧⌘J): the caret at the end of today's last block; Go ▸
  Previous / Next Block: between sibling blocks.
- Edit ▸ Extract to Page (⌥⌘X): the caret's block (or the selection) into a
  page of its own named for its first line, a link in its place.
- The right sidebar's **References** shows the blocks of other notes that
  link to the open one, live and editable; for a day's page also the tasks
  done, scheduled or due that day.
- Format ▸ Schedule Today / Push One Day: ⏳ on the caret's line (a line
  that isn't a task becomes one).
- Settings ▸ Daily Notes: the folder, the name format (moment.js tokens; a
  `/` makes folders) and the template.
- Links: `konijn://daily/today` (`?day=YYYY-MM-DD`), `konijn://daily/new-block`,
  `konijn://daily/resume-block`.

### Panes and agents

Panes are Markdown files agents write into `.konijn/panes` folders: the
vault's show in every window, a folder's while a note in it is open. Each
pane is a tab of the inspector (with the window's agent runs and its
References). A line
that is only `![[note#^id]]`, `![[note#Heading]]` or `![[note]]` shows that
part of the note live, and what you change there — ticking a task, typing —
goes into the note. Pin a pane, move it left or right among the tabs, open
it as a note; closing an unpinned pane moves its file to the Trash.

To keep a note beside you yourself: **Add to Panes** (File menu, or a
note's context menu in the sidebar; on iPhone the note's title menu). It
writes a pane that is the whole note, live, and shows it; Close Pane takes
it away again (the note stays).

To start an agent: **Ask Agent…** (⌘J) and type what it should do, or
**Run Skill…** (or "Skill: <name>" in the palette), or a
`konijn://agent?skill=…` link in a pane, or a folder's context menu in the
sidebar (Ask Agent Here…, Run Skill ▸; the empty area's for the whole
vault). It runs in the active note's folder, or the folder you chose
(Claude Code by default, which must be installed), and shows as a tab of
the inspector: its steps, the files it changed and its answer; once it
ended, the field under it answers it and the same session goes on.
**New Skill…** (Go menu, or a folder's menu) makes
`<folder>/.claude/skills/<name>/SKILL.md` and opens it; a folder's skills
are its own and those of the folders above it. When it wants to run a command or another tool that isn't a
file edit, Konijn asks you (Allow ↩, Deny ⎋). Agents reach Konijn with
`konijn mcp` (`Konijn.app/Contents/Helpers/konijn`): what you are looking
at (and the block at the caret), opening notes, writing panes,
notifications, and the blocks of notes: `blocks_get`, `blocks_add`,
`blocks_convert`, `refs` (also as `konijn blocks`, `konijn add`,
`konijn convert`, `konijn refs`).

How to set up a folder's rules (`AGENTS.md`, `CLAUDE.md`) and skills
(`.claude/skills/<name>/SKILL.md`), write panes, and use Konijn's tools from
Claude Code outside the app: [macos/docs/agents-guide.md](macos/docs/agents-guide.md).

### Shortcuts

Konijn's actions in Shortcuts, Spotlight and Siri, also when Konijn isn't
running: Open Daily Note, New Block for Today, Add to Daily Note (any day,
as a block or under the last one), Get Daily Note, Save to Day Folder,
Resume Last Block, Run Command (any palette command), Get Current Vault,
and on the Mac Add Voice Note (transcribed on the device) and Ask Agent
(a prompt or a skill; gives the agent's answer). The ones that only write
into the vault run in the background without showing a window.

### Settings and files

Konijn ▸ Settings… (⌘,): General (the vault, where new notes and
attachments go), Appearance (theme, text size, readable line length, serif
headings), Editor (the view notes open in, auto-pairing, indentation),
Daily Notes, Agents (the program agents run as, and a copy of the setup
that gives Claude Code in a terminal Konijn's tools), Keyboard (every
command's shortcuts; changes go to `keymap.json`). View ▸ Zoom In / Out /
Actual Size (⌘+ / ⌘− / ⌘0) change the text size.

Konijn keeps its own files in `~/Library/Application Support/Konijn/`:
`settings.json`, `state.json` (open tabs, window frames), `keymap.json`,
and `mcp.json` (how its agent runs reach it). Nothing of Konijn's own goes
into a vault: only notes, attachments, conflict copies and panes (and on
iOS a `.trash` folder where the volume has no Trash).

### iOS

The iOS app opens a vault from Files (an Obsidian vault in iCloud Drive, a
File Provider) or one of its own (On My iPhone ▸ Konijn, iCloud Drive ▸
Konijn), with the same editor, Quick Open, palette, daily notes, panes
(tabs beside the note on iPad, in a sheet on iPhone; Add to Panes too) and
Shortcuts actions. Agents don't run on iOS; the panes they wrote on the Mac
show and edit there.

## Building

```sh
core/build-apple.sh                  # the Rust core for the apps (xcframework, Swift bindings, the konijn helper)
macos/script/bundle.sh               # Release build → macos/build/Konijn.app (signed)
macos/script/release-mac.sh          # a notarized Konijn.app, ZIP and DMG in macos/build/release/
macos/script/release-mac.sh --install   # …and into /Applications, the DMG into ~/Documents
```

Needs rustup (targets `aarch64-apple-darwin`, `x86_64-apple-darwin`, and for
iOS `aarch64-apple-ios`, `aarch64-apple-ios-sim`) and Xcode 27. Or open
`macos/Konijn.xcodeproj` once the core is built: schemes "Konijn" and
"Konijn iOS". [macos/README.md](macos/README.md) has the details.

## Testing

```sh
(cd core && cargo test --workspace && cargo clippy --workspace --all-targets -- -D warnings)
(cd macos/KonijnKit && swift test)                     # after core/build-apple.sh
macos/script/bundle.sh && macos/script/scenarios.sh    # the Mac app's GUI scenarios
macos/script/ios-scenarios.sh "iPhone 17 Pro"          # the iOS app on a simulator
```

CI (`.github/workflows/ci.yml`) runs all of it on a self-hosted runner on a
Mac for every push and pull request that touches `core/`, `macos/` or
`SampleVault/`.

## Layout

| Path | What |
| --- | --- |
| `core/` | the Rust core: `konijn-markdown`, `konijn-editor`, `konijn-app` (the Crux app), `konijn-runtime`, `konijn-ffi` (UniFFI for Swift), `konijn-cli` (`konijn`, `konijn mcp`); [core/README.md](core/README.md) |
| `macos/` | the Mac and iOS apps: the Xcode project, `KonijnKit` (all the Swift code), App Intents, test vaults and scenarios, scripts |
| `macos/docs/` | [architecture](macos/docs/architecture.md), the [app](macos/docs/spec-app.md) and [editor](macos/docs/spec-editor.md) specs, the [agents guide](macos/docs/agents-guide.md) |
| `SampleVault/` | sample notes the tests parse |
| `.github/workflows/` | CI |
