// Built from src/main.ts by plugins/build.sh: edit that instead.
"use strict";
// Daily Notes for Safire: a note for every day.
//
//   Go ▸ Today's Note          ⇧⌘↩   open daily/2026-11-13/2026-11-13.md, creating it from the template
//   Go ▸ Previous Daily Note   ⇧⌘←   the nearest day before the open one
//   Go ▸ Next Daily Note       ⇧⌘→   …and after it
//   Go ▸ Daily Note…                 choose a day
//   safire://plugin/daily-notes/today[?day=2026-11-20]
//
// The note name is a date pattern and may contain folders. By default every
// day has a folder, "daily/2026-11-13/", with the day's note of the same
// name in it ("2026-11-13.md") and any other notes of that day next to it
// (blocks). A block belongs to its folder's day: from it, Previous and Next
// step to the days around it. A day folder without its day note opens its
// most recently changed note. With a plain pattern such as "YYYY-MM-DD",
// daily notes are single files: daily/2026-11-13.md.
//
// Build: plugins/build.sh (tsc to CommonJS, with the types in docs/plugins/safire.d.ts).
Object.defineProperty(exports, "__esModule", { value: true });
const safire_1 = require("safire");
class DailyNotes extends safire_1.Plugin {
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
            name: "Today's Note",
            hotkeys: ["cmd-shift-enter"],
            menu: go,
            when: "vault",
            run: () => this.openDay(this.app.date.today()),
        });
        this.addCommand({
            id: "previous",
            name: "Previous Daily Note",
            hotkeys: ["cmd-shift-left"],
            menu: go,
            when: "vault",
            run: () => this.step(-1),
        });
        this.addCommand({
            id: "next",
            name: "Next Daily Note",
            hotkeys: ["cmd-shift-right"],
            menu: go,
            when: "vault",
            run: () => this.step(+1),
        });
        this.addCommand({
            id: "pick",
            name: "Daily Note…",
            menu: go,
            when: "vault",
            run: () => this.pick(),
        });
        this.registerUriHandler("today", (params) => this.openDay(params.day ?? this.app.date.today()));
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
