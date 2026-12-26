---
tags:
  - sunderstone
  - getting-started
aliases:
  - Start here
created: 2026-11-11
status: draft
rating: 5
---
# Welcome to Sunderstone

Sunderstone is a **native macOS** knowledge base that reads plain *Markdown* files. Everything you see here is ==live preview==: the markup hides itself when the caret leaves the element.

## Links and tags

- Internal link: [[Formatting]] and with an alias: [[Tables|table showcase]]
- Link to a heading: [[Formatting#Inline code]]
- Unresolved link to a note that doesn't exist yet: [[Ideas backlog]]
- External link: [Obsidian help](https://help.obsidian.md) and a bare URL https://www.apple.com
- Tags: #sunderstone #project/active #2026plan

## Tasks

- [x] Install Xcode
- [ ] Write the editor
	- [ ] asdfasdfasdaasdfasf
	- [ ] Tables
	- [x] Callouts
- [ ] Ship it
- [/] In progress item
- [-] Cancelled item

## Callouts

> [!tip] Live preview
> Callouts support **Markdown**, [[Formatting|links]] and nesting.
> > [!note]
> > A nested note callout.

> [!warning]- Folded by default
> This content is hidden until you click the title.

> A regular blockquote with *emphasis*.
> It spans two lines.

| Column 1 | Column 2 |
| -------- | -------- |
| фыафыва         | фывафывафы         |
|   | фвафывафыв  |
|   | фывафыва  |
|   |   |

---

## Embedded image

![[sunderstone-logo.png|160]]

## Code

```swift
struct Note: Identifiable {
    let id = UUID()
    var title: String // the file name
    func render() -> String { "# \(title)" }
}
```

Inline `code` and math $e^{i\pi} + 1 = 0$ work too.[^1]

[^1]: Footnotes are styled as well.
