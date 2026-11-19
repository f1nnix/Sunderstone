// Konijn's built-in Daily Notes: this file is its source (edit it here).
// It began as the Rust app's plugin, compiled from TypeScript
// (plugins/daily-notes/src/main.ts in the repository root, which is now
// older than this and not built into Konijn).
"use strict";
// Daily Notes for Konijn: a note for every day.
//
//   Go ▸ Today's Note          ⇧⌘↩   open daily/2026-11-13/2026-11-13.md, creating it from the template
//   Go ▸ Previous Daily Note   ⌥⌘←   the nearest day before the open one
//   Go ▸ Next Daily Note       ⌥⌘→   …and after it
//   Go ▸ Daily Note…                 choose a day
//   konijn://plugin/daily-notes/today[?day=2026-11-20]
//
// Blocks: the day's other notes, one per topic, next to its day note.
//
//   File ▸ New Block           ⇧⌘M   daily/<today>/Untitled.md (Untitled 1, 2, …), caret in its body
//   Go ▸ Resume Last Block     ⇧⌘J   today's most recently changed block (a new one if none), caret at its end
//   Edit ▸ Extract to Block    ⌥⌘X   move the selection into a new block next to the open note
//   Go ▸ Previous Block / Next Block   the blocks of the open note's day, in the order they were created
//   Format ▸ Schedule Today / Push One Day   ⏳ on the caret's line (made a task if it isn't one)
//   konijn://plugin/daily-notes/new-block, …/resume-block (for Stream Deck, Shortcuts, Hammerspoon)
//
// The note name is a date pattern and may contain folders. By default every
// day has a folder, "daily/2026-11-13/", with the day's note of the same
// name in it ("2026-11-13.md") and any other notes of that day next to it
// (blocks). A block belongs to its folder's day: from it, Previous and Next
// step to the days around it. A day folder without its day note opens its
// most recently changed note. With a plain pattern such as "YYYY-MM-DD",
// daily notes are single files: daily/2026-11-13.md (and there are no blocks).
//
// The API it uses: macos/docs/plugins-guide.md.
Object.defineProperty(exports, "__esModule", { value: true });
const konijn_1 = require("konijn");
/** What a new block starts as: an empty `tags` property, a blank line, the body. */
const BLOCK_TEMPLATE = "---\ntags:\n---\n\n";
/** `⏳ 2026-11-14`, the Tasks plugin's scheduled date. */
const SCHEDULED = /⏳️?\s*(\d{4}-\d{2}-\d{2})/u;
/** Where a task's Tasks fields start (a new ⏳ goes in front of them). */
const TASK_FIELD = /\s*(?:[📅✅❌🔁🛫⏫🔼🔽⏬🔺➕🆔⛔🏁]|⏳)/u;
/** A block id at the end of a line (`^k3x9qa`), which has to stay last. */
const BLOCK_ID = /\s+\^[A-Za-z0-9-]+\s*$/;
class DailyNotes extends konijn_1.Plugin {
    options = this.settings({
        folder: {
            type: "folder",
            title: "Folder",
            description: "Where daily notes are kept.",
            default: "daily",
        },
        format: {
            type: "text",
            title: "Note name",
            description: "A date pattern for the name, which may include folders. YYYY-MM-DD/YYYY-MM-DD gives every day a folder with its note inside; YYYY-MM-DD keeps one file per day.",
            default: "YYYY-MM-DD/YYYY-MM-DD",
        },
        template: {
            type: "note",
            title: "Template",
            description: "A new daily note starts as a copy of this note, with {{date}}, {{date:FORMAT}}, {{time}} and {{title}} filled in.",
            default: "templates/Daily Note Template.md",
        },
    });
    onload() {
        const go = { menu: "Go", group: "daily" };
        this.addCommand({
            id: "today",
            name: "Today’s Note",
            icon: "calendar",
            hotkeys: ["cmd-shift-enter"],
            menu: go,
            when: "vault",
            run: () => this.openDay(this.app.date.today()),
        });
        this.addCommand({
            id: "previous",
            name: "Previous Daily Note",
            icon: "calendar.day.timeline.left",
            hotkeys: ["alt-cmd-left"],
            menu: go,
            when: "vault",
            run: () => this.step(-1),
        });
        this.addCommand({
            id: "next",
            name: "Next Daily Note",
            icon: "calendar.day.timeline.right",
            hotkeys: ["alt-cmd-right"],
            menu: go,
            when: "vault",
            run: () => this.step(+1),
        });
        this.addCommand({
            id: "pick",
            name: "Daily Note…",
            icon: "calendar.circle",
            menu: go,
            when: "vault",
            run: () => this.pick(),
        });
        this.registerUriHandler("today", (params) => this.openDay(params.day ?? this.app.date.today()));
        // -- Blocks --
        this.addCommand({
            id: "new-block",
            name: "New Block",
            icon: "note.text.badge.plus",
            hotkeys: ["cmd-shift-m"],
            menu: { menu: "File", group: "daily" },
            when: "vault",
            run: () => this.newBlock(),
        });
        this.addCommand({
            id: "resume-block",
            name: "Resume Last Block",
            icon: "text.append",
            hotkeys: ["cmd-shift-j"],
            menu: { menu: "Go", group: "blocks" },
            when: "vault",
            run: () => this.resumeBlock(),
        });
        this.addCommand({
            id: "previous-block",
            name: "Previous Block",
            icon: "arrow.up.doc",
            menu: { menu: "Go", group: "blocks" },
            when: "note",
            run: () => this.stepBlock(-1),
        });
        this.addCommand({
            id: "next-block",
            name: "Next Block",
            icon: "arrow.down.doc",
            menu: { menu: "Go", group: "blocks" },
            when: "note",
            run: () => this.stepBlock(+1),
        });
        this.addCommand({
            id: "extract-block",
            name: "Extract to Block",
            icon: "scissors",
            hotkeys: ["alt-cmd-x"],
            menu: { menu: "Edit", group: "daily" },
            when: "editor",
            run: () => this.extractBlock(),
        });
        this.addCommand({
            id: "schedule-today",
            name: "Schedule Today",
            icon: "hourglass",
            menu: { menu: "Format", group: "schedule" },
            when: "editor",
            run: () => this.schedule("today"),
        });
        this.addCommand({
            id: "push-day",
            name: "Push One Day",
            icon: "calendar.badge.plus",
            menu: { menu: "Format", group: "schedule" },
            when: "editor",
            run: () => this.schedule("push"),
        });
        this.registerUriHandler("new-block", () => this.newBlock());
        this.registerUriHandler("resume-block", () => this.resumeBlock());
    }
    folder() {
        return this.options.folder.replace(/^\/+|\/+$/g, "");
    }
    /** `daily/2026-11-13/2026-11-13.md` for a day. */
    pathFor(day) {
        const folder = this.folder();
        const name = this.app.date.format(day, this.options.format);
        return folder ? `${folder}/${name}.md` : `${name}.md`;
    }
    /**
     * The day a note belongs to: the day it is the daily note of, or, when
     * every day has a folder, the day of the folder it is in.
     */
    dayOf(path) {
        if (!path?.endsWith(".md"))
            return null;
        const folder = this.folder();
        const prefix = folder ? `${folder}/` : "";
        if (!path.startsWith(prefix))
            return null;
        const rel = path.slice(prefix.length, -".md".length);
        const day = this.app.date.parse(rel, this.options.format);
        if (day)
            return day;
        const parts = this.options.format.split("/");
        if (parts.length < 2)
            return null;
        const folderPattern = parts.slice(0, -1).join("/");
        const segments = rel.split("/");
        if (segments.length < parts.length)
            return null;
        return this.app.date.parse(segments.slice(0, parts.length - 1).join("/"), folderPattern);
    }
    /** Every day with notes, oldest first. */
    days() {
        const byDay = new Map();
        for (const f of this.app.vault.notes(this.folder() || undefined)) {
            const day = this.dayOf(f.path);
            if (!day)
                continue;
            let entry = byDay.get(day);
            if (!entry) {
                entry = { day, note: null, others: [] };
                byDay.set(day, entry);
            }
            if (f.path === this.pathFor(day))
                entry.note = f.path;
            else
                entry.others.push(f);
        }
        return [...byDay.values()].sort((a, b) => a.day.localeCompare(b.day));
    }
    /** What to open for a day: its note, else its most recently changed one. */
    target(entry) {
        if (entry.note)
            return entry.note;
        const latest = [...entry.others].sort((a, b) => b.modified - a.modified)[0];
        return latest ? latest.path : null;
    }
    async openDay(day) {
        const path = this.pathFor(day);
        if (!this.app.vault.exists(path)) {
            await this.app.vault.create(path, await this.render(day));
        }
        await this.app.workspace.open(path);
    }
    /** Step to the nearest day with notes before (-1) or after (+1) the open note's day (or today). */
    async step(direction) {
        const from = this.dayOf(this.app.workspace.activeNote?.path) ?? this.app.date.today();
        const days = this.days();
        const entry = direction < 0 ? days.filter((d) => d.day < from).at(-1) : days.find((d) => d.day > from);
        const path = entry ? this.target(entry) : null;
        if (path) {
            await this.app.workspace.open(path);
        }
        else {
            this.app.ui.notice(direction < 0 ? "No earlier daily note" : "No later daily note");
        }
    }
    async pick() {
        const today = this.app.date.today();
        const items = this.days()
            .reverse()
            .map((entry) => ({
            title: this.app.date.format(entry.day, "dddd, D MMMM YYYY"),
            detail: entry.day === today ? "Today" : this.describe(entry),
            value: entry.day,
        }));
        if (!items.some((i) => i.value === today)) {
            items.unshift({ title: this.app.date.format(today, "dddd, D MMMM YYYY"), detail: "Today, new", value: today });
        }
        const selected = Math.max(0, items.findIndex((i) => i.value === today));
        const day = await this.app.ui.pick(items, { placeholder: "Find a day…", selected });
        if (day === null)
            return;
        const entry = this.days().find((d) => d.day === day);
        const path = entry ? this.target(entry) : null;
        if (path && !entry?.note)
            await this.app.workspace.open(path);
        else
            await this.openDay(day);
    }
    // -- Blocks ----------------------------------------------------------------
    /** The folder of a day's notes, `daily/2026-11-13`; `null` when every day is a single file. */
    dayFolder(day) {
        if (!this.options.format.includes("/"))
            return null;
        const path = this.pathFor(day);
        return path.slice(0, Math.max(0, path.lastIndexOf("/")));
    }
    /** The day's blocks: its notes other than the day note, in the order they were created. */
    blocks(day) {
        const folder = this.dayFolder(day);
        if (folder === null)
            return [];
        const note = this.pathFor(day);
        return this.app.vault
            .files({ folder, ext: "md", recursive: false })
            .filter((f) => f.path !== note)
            .sort((a, b) => a.created - b.created || a.path.localeCompare(b.path));
    }
    /** The day note lists the day's blocks: make sure it is there before adding one. */
    async ensureDayNote(day) {
        const path = this.pathFor(day);
        if (!this.app.vault.exists(path)) {
            await this.app.vault.create(path, await this.render(day));
        }
    }
    /** `Untitled`, else `Untitled 1`, `Untitled 2`, …: the first name free in `folder`. */
    untitled(folder) {
        const pathOf = (name) => (folder ? `${folder}/${name}.md` : `${name}.md`);
        let name = "Untitled";
        for (let i = 1; this.app.vault.exists(pathOf(name)); i++)
            name = `Untitled ${i}`;
        return pathOf(name);
    }
    noBlocks() {
        this.app.ui.notice("Blocks need a folder for each day: set the note name to YYYY-MM-DD/YYYY-MM-DD in Settings ▸ Plugins ▸ Daily Notes");
    }
    /** Open a note for writing with the caret at `at`. */
    async openAt(path, at) {
        await this.app.workspace.open(path, { mode: "editing", select: { from: at, to: at } });
    }
    /** A new block for today, with the caret on its first body line. */
    async newBlock() {
        const day = this.app.date.today();
        const folder = this.dayFolder(day);
        if (folder === null)
            return this.noBlocks();
        await this.ensureDayNote(day);
        const path = await this.app.vault.create(this.untitled(folder), BLOCK_TEMPLATE);
        await this.openAt(path, endOf(BLOCK_TEMPLATE));
    }
    /** Today's most recently changed block, to write on at its end (a new block if there is none). */
    async resumeBlock() {
        const day = this.app.date.today();
        const folder = this.dayFolder(day);
        if (folder === null)
            return this.noBlocks();
        await this.ensureDayNote(day);
        const latest = [...this.blocks(day)].sort((a, b) => b.modified - a.modified)[0];
        if (!latest)
            return this.newBlock();
        await this.app.workspace.open(latest.path, { mode: "editing" });
        const editor = this.app.editor;
        if (editor.note?.path !== latest.path)
            return;
        const end = endOf(editor.text);
        if (editor.line(end.line).trim() !== "") {
            // Write on a line of its own below what is there.
            const below = { line: end.line + 1, ch: 0 };
            await editor.edit([{ range: { from: end, to: end }, text: "\n" }], { selection: { anchor: below, head: below }, reveal: true });
        }
        else {
            await editor.setSelection(end);
        }
    }
    /** Move the selection into a new block next to the open note (an empty block without one). */
    async extractBlock() {
        const editor = this.app.editor;
        const note = editor.note;
        if (!note)
            return;
        const folder = note.path.slice(0, Math.max(0, note.path.lastIndexOf("/")));
        const day = this.dayOf(note.path);
        if (day && this.dayFolder(day) === folder)
            await this.ensureDayNote(day);
        const { anchor, head } = editor.selection;
        const [from, to] = editor.offsetAt(anchor) <= editor.offsetAt(head) ? [anchor, head] : [head, anchor];
        const selected = editor.get({ from, to }).trim();
        const text = BLOCK_TEMPLATE + (selected ? `${selected}\n` : "");
        const path = await this.app.vault.create(this.untitled(folder), text);
        // Cut, not copied: the day note lists the new block anyway.
        if (selected)
            await editor.replaceSelection("");
        await this.openAt(path, endOf(text));
    }
    /** The block created before (-1) or after (+1) the open one; from the day note, the last or first. */
    async stepBlock(direction) {
        const path = this.app.workspace.activeNote?.path;
        const day = this.dayOf(path);
        const folder = day ? this.dayFolder(day) : null;
        const inFolder = !!path && folder !== null && path.startsWith(`${folder}/`) && !path.slice(folder.length + 1).includes("/");
        if (!day || !inFolder) {
            this.app.ui.notice("This note isn’t one of a day’s blocks");
            return;
        }
        const blocks = this.blocks(day);
        const i = blocks.findIndex((b) => b.path === path);
        const target = i < 0 ? (direction > 0 ? blocks[0] : blocks.at(-1)) : blocks[i + direction];
        if (target) {
            await this.app.workspace.open(target.path);
        }
        else {
            this.app.ui.notice(blocks.length === 0 ? "This day has no blocks" : direction > 0 ? "This is the day’s last block" : "This is the day’s first block");
        }
    }
    /**
     * ⏳ on the caret's line: today, or a day later than it was (tomorrow if it
     * had none). A line that isn't a task becomes one. The due date 📅 is left
     * alone.
     */
    async schedule(mode) {
        const editor = this.app.editor;
        if (!editor.note)
            return;
        const line = editor.selection.head.line;
        const text = editor.line(line);
        if (!text.trim())
            return;
        const [, indent, marker, status, body] = /^(\s*)(?:([-*+]|\d+[.)])\s+)?(?:\[(.)\]\s*)?(.*)$/su.exec(text) ?? [];
        const today = this.app.date.today();
        const day = mode === "push" ? this.app.date.addDays(SCHEDULED.exec(body ?? "")?.[1] ?? today, 1) : today;
        const next = `${indent ?? ""}${marker ?? "-"} [${status ?? " "}] ${withSchedule(body ?? "", day)}`;
        const end = { line, ch: next.length };
        await editor.edit([{ range: { from: { line, ch: 0 }, to: { line, ch: text.length } }, text: next }], {
            selection: { anchor: end, head: end },
        });
    }
    /** "3 notes" for a day with blocks; nothing for a day that is just its note. */
    describe(entry) {
        const n = entry.others.length;
        return n === 0 ? "" : n === 1 ? "1 note" : `${n} notes`;
    }
    /** The template with its placeholders filled in (empty text without a template). */
    async render(day) {
        const template = this.options.template;
        if (!template || !this.app.vault.exists(template))
            return "";
        const text = await this.app.vault.read(template);
        const title = this.app.date.format(day, this.options.format).split("/").at(-1) ?? day;
        const now = new Date();
        return text
            .replace(/\{\{date:([^}]+)\}\}/g, (_, pattern) => this.app.date.format(day, pattern.trim()))
            .replace(/\{\{time:([^}]+)\}\}/g, (_, pattern) => this.app.date.format(now, pattern.trim()))
            .replace(/\{\{date\}\}/g, day)
            .replace(/\{\{time\}\}/g, this.app.date.format(now, "HH:mm"))
            .replace(/\{\{title\}\}/g, title);
    }
}
exports.default = DailyNotes;
/** Where the caret goes at the end of `text`. */
function endOf(text) {
    const lines = text.split("\n");
    return { line: lines.length - 1, ch: lines[lines.length - 1].length };
}
/**
 * A task's description and fields with `⏳ day`: the scheduled date replaced,
 * or added in front of the other Tasks fields and a block id (which stays
 * last), else at the end.
 */
function withSchedule(body, day) {
    const field = `⏳ ${day}`;
    if (SCHEDULED.test(body))
        return body.replace(SCHEDULED, field);
    const at = Math.min(...[body.search(TASK_FIELD), BLOCK_ID.exec(body)?.index ?? -1].filter((i) => i >= 0), body.length);
    const description = body.slice(0, at).trimEnd();
    const rest = body.slice(at).trim();
    return [description, field, rest].filter(Boolean).join(" ");
}
