//! The operations, in the order help and `tools/list` show them.

use crate::Kind::{Bool, Int, Json, Num, Path, Str, Text};
use crate::{OpSpec, ParamSpec};

const PANE: ParamSpec =
    ParamSpec::arg("pane", Path, "The pane: its name (the file's name without .md) or the path of its file (vault-relative or absolute).");
const FOLDER: ParamSpec = ParamSpec::opt(
    "folder",
    Path,
    "The vault folder whose pane it is (vault-relative or absolute; ./ and ../ from the working folder). Default: the vault's own \
panes, shown in every window. A folder's panes show while a note in it (or below) is open.",
);
const PANE_PARAMS: &[ParamSpec] = &[PANE, FOLDER];
const WINDOW: ParamSpec =
    ParamSpec::opt("window", Int, "The window (tab) whose editor it is, by its id (sunderstone window list); default: the active one.");
const DAY: ParamSpec = ParamSpec::opt("day", Str, "The day, YYYY-MM-DD (default: today).");
const NOTE: ParamSpec =
    ParamSpec::arg("path", Path, "The note: vault-relative or absolute path (./ and ../ from the working folder), or its name as a [[link]] has it.");

/// What every operation is, unless it says otherwise.
const OP: OpSpec = OpSpec {
    name: "",
    summary: "",
    details: "",
    params: &[],
    read_only: false,
    destructive: false,
    remote: true,
    waits: false,
    plain: None,
};

pub static OPS: &[OpSpec] = &[
    OpSpec {
        name: "app.state",
        summary: "What the user is looking at in Sunderstone: the open vault, the active note, the selection, the panes, the windows and the agent runs",
        details: "The note: its path in the vault, absolute path, title, folder and whether it is unsaved. The selection: UTF-16 \
offsets, its first line (1-based) and its text, up to 4000 characters. The panes the active window shows, the open windows \
(tabs), the agent runs and how many of their questions wait.",
        read_only: true,
        plain: Some("note.abs_path"),
        ..OP
    },
    OpSpec {
        name: "app.commands",
        summary: "Lists the commands Sunderstone can run (the palette's) and the skills of the active note's folder, each with its id, title, category, whether it can run now and its shortcuts",
        details: "A skill's command is agent.skill:<name>. Run one with app.run. Whether a command can run depends on what the user \
is doing: those of the editor (Format, Edit) need the keyboard in a note's text.",
        read_only: true,
        ..OP
    },
    OpSpec {
        name: "app.run",
        summary: "Runs one of Sunderstone's commands by its id (app.commands lists them), as the command palette does",
        details: "Sunderstone's own commands run in the app; the window's (text editing, formatting, folding…) in the active window's \
editor, and the answer comes once it has run them. An unknown id or a command that can't run now is an error that says why.",
        params: &[ParamSpec::arg("command", Str, "The command's id: file.new-note, format.bold, daily.today, agent.skill:<name>…")],
        ..OP
    },
    OpSpec {
        name: "app.notify",
        summary: "Sends the user a system notification from Sunderstone (and a notice in its window)",
        details: "For news they should see even when they look elsewhere, such as a long task being done. Keep it short.",
        params: &[ParamSpec::arg("text", Str, "What to say (a sentence or two)."), ParamSpec::opt("title", Str, "A bold first line.")],
        ..OP
    },
    OpSpec {
        name: "note.open",
        summary: "Opens a note for the user (its tab if it has one), optionally at a line or in a new tab",
        details: "Use it to show the user a note you wrote or changed.",
        params: &[
            ParamSpec::arg("path", Path, "The note: vault-relative or absolute path, or its name as a [[link]] has it."),
            ParamSpec::opt("line", Int, "Put the caret at the start of this line (1-based)."),
            ParamSpec::opt("new_tab", Bool, "Open it in a new tab."),
        ],
        plain: Some("abs_path"),
        ..OP
    },
    OpSpec {
        name: "note.read",
        summary: "A note's text: the active note's, or the one named; for a note open in Sunderstone, the text in its editor, unsaved edits included",
        details: "Answers its path, absolute path, text, and whether Sunderstone has text the file hasn't yet (unsaved).",
        params: &[ParamSpec::arg("path", Path, "The note: vault-relative or absolute path, or its name as a [[link]] has it (default: the active note).").optional()],
        read_only: true,
        plain: Some("text"),
        ..OP
    },
    OpSpec {
        name: "note.write",
        summary: "Replaces a note's whole text (making the note if it is missing)",
        details: "A note open in Sunderstone gets the change in its editor (the user's undo has it), and the answer comes once it is saved; \
a closed one is written whole, only if nobody changed it meanwhile. Answers its path and whether it was created.",
        params: &[
            ParamSpec::arg("path", Path, "The note: vault-relative or absolute path (./ and ../ from the working folder), or a note's name as a [[link]] has it; .md may be left out."),
            ParamSpec::opt("text", Text, "The note's new text (Markdown).").required(),
        ],
        destructive: true,
        plain: Some("abs_path"),
        ..OP
    },
    OpSpec {
        name: "note.append",
        summary: "Adds text at the end of a note, as a paragraph of its own (a blank line before it)",
        details: "As the Add to Daily Note action adds: the text as it is, blank lines at its ends dropped. A note open in Sunderstone gets \
it in its editor; the answer comes once it is saved.",
        params: &[NOTE, ParamSpec::arg("text", Text, "What to add (Markdown).")],
        plain: Some("abs_path"),
        ..OP
    },
    OpSpec {
        name: "note.create",
        summary: "Makes a new note (its folders too); an error if it exists",
        params: &[
            ParamSpec::arg("path", Path, "Where: vault-relative or absolute path (./ and ../ from the working folder); .md may be left out."),
            ParamSpec::opt("text", Text, "Its text (default: empty)."),
        ],
        plain: Some("abs_path"),
        ..OP
    },
    OpSpec {
        name: "note.rename",
        summary: "Renames a note in its folder, as Sunderstone's Rename does: the links to it in every note follow",
        details: "Answers the new path once it is renamed and the links are rewritten.",
        params: &[NOTE, ParamSpec::arg("name", Str, "The new name, without .md.")],
        plain: Some("abs_path"),
        ..OP
    },
    OpSpec {
        name: "note.trash",
        summary: "Moves a note to the Trash, as Sunderstone's Move to Trash does (its tab closes)",
        params: &[NOTE],
        destructive: true,
        plain: Some("abs_path"),
        ..OP
    },
    OpSpec {
        name: "note.search",
        summary: "Searches the vault's notes as Search Notes does: the words in their text, or with titles, their names (fuzzy)",
        details: "Up to 30 notes, best first, each with its path, title, folder, and for a text search the line (1-based) and \
that line's text (snippet). complete is false while Sunderstone is still reading the notes' text.",
        params: &[
            ParamSpec::arg("query", Str, "The words to look for."),
            ParamSpec::opt("folder", Path, "Only notes in this folder (vault-relative or absolute; ./ and ../ from the working folder)."),
            ParamSpec::opt("titles", Bool, "Search the notes' names instead of their text."),
        ],
        read_only: true,
        ..OP
    },
    OpSpec {
        name: "editor.selection",
        summary: "The selection in the editor of the active window (or --window): the note, UTF-16 offsets, its first line and its text",
        details: "Asked of the editor itself, so it is what the user sees now. Sunderstone on the Mac only; not in Reading view.",
        params: &[WINDOW],
        read_only: true,
        plain: Some("text"),
        ..OP
    },
    OpSpec {
        name: "editor.select",
        summary: "Selects text in the editor: a line, a range of UTF-16 offsets, or the next match of a text after the caret",
        details: "Exactly one of --line, --range, --find. A line is selected without its line break; --find goes around to the top \
and is an error when the text isn't there. Answers the selection, as editor.selection does.",
        params: &[
            ParamSpec::opt("line", Int, "Select this line (1-based)."),
            ParamSpec::opt("range", Str, "Select START:END, UTF-16 offsets of the note's text (as editor.selection gives them)."),
            ParamSpec::opt("find", Str, "Select the next place this text is, after the caret (case aside)."),
            WINDOW,
        ],
        plain: Some("text"),
        ..OP
    },
    OpSpec {
        name: "editor.insert",
        summary: "Types text into the editor: it replaces the selection, the caret after it, one step the user can undo",
        details: "Answers the selection after it (the caret), as editor.selection does.",
        params: &[ParamSpec::arg("text", Text, "What to insert."), WINDOW],
        ..OP
    },
    OpSpec {
        name: "editor.focus",
        summary: "Shows the list item at a line alone with what is under it, as Focus In (⌃⌘↓) does; line 0 shows the whole note again",
        params: &[ParamSpec::arg("line", Int, "The item's line (1-based); 0: focus out, the whole note."), WINDOW],
        ..OP
    },
    OpSpec {
        name: "sidebar.show",
        summary: "Shows Sunderstone's sidebar (the vault's folders and notes)",
        ..OP
    },
    OpSpec {
        name: "sidebar.hide",
        summary: "Hides Sunderstone's sidebar",
        ..OP
    },
    OpSpec {
        name: "sidebar.reveal",
        summary: "Shows a note or folder in Sunderstone's sidebar (its folders opened, selected, scrolled to); hidden files, or with finder, in the Finder",
        params: &[ParamSpec::arg("path", Path, "Vault-relative or absolute path."), ParamSpec::opt("finder", Bool, "Show it in the Finder instead.")],
        plain: Some("shown_in"),
        ..OP
    },
    OpSpec {
        name: "inspector.show",
        summary: "Shows the inspector, the panes beside the note (the vault's choice, as View ▸ Show Inspector)",
        ..OP
    },
    OpSpec {
        name: "inspector.hide",
        summary: "Hides the inspector",
        ..OP
    },
    OpSpec {
        name: "window.list",
        summary: "Lists Sunderstone's windows (tabs) in tab order: each one's id, title, note, native window (group) and whether it is the active one",
        read_only: true,
        ..OP
    },
    OpSpec {
        name: "window.focus",
        summary: "Brings a window (tab) forward and makes it the active one",
        params: &[ParamSpec::arg("window", Int, "Its id (sunderstone window list).")],
        ..OP
    },
    OpSpec {
        name: "tab.new",
        summary: "Opens a new tab after the active one, as File ▸ New Tab does; with a note, shows it there (its own tab if it has one)",
        params: &[ParamSpec::arg("path", Path, "A note to show in it (vault-relative or absolute path, or its name).").optional()],
        ..OP
    },
    OpSpec {
        name: "tab.close",
        summary: "Closes a tab (the active one by default), as File ▸ Close Tab does; not the last one, which would quit Sunderstone",
        params: &[ParamSpec::arg("window", Int, "The tab's id (sunderstone window list).").optional()],
        ..OP
    },
    OpSpec {
        name: "pane.list",
        summary: "Lists the vault's panes: the Markdown files in .sunderstone/panes folders that Sunderstone shows beside the notes",
        details: "Each with its path, name, folder, title, pinned, order, icon, and whether the active window shows it.",
        params: &[ParamSpec::opt("folder", Path, "Only this folder's panes (vault-relative or absolute; ./ and ../ from the working folder).")],
        read_only: true,
        ..OP
    },
    OpSpec {
        name: "pane.put",
        summary: "Writes a pane, <folder>/.sunderstone/panes/<name>.md, which Sunderstone shows beside the notes (made or replaced)",
        details: "The body is Markdown: a line that is only ![[note#^block-id]], ![[note#Heading]] or ![[note]] shows that part of the \
note live, and the user's edits there go into the note; [Label](sunderstone://open?path=<note>&line=<n>) links open notes. The \
frontmatter the file has (the user may have pinned it) is kept unless the body brings its own; title, pinned, order and icon \
set those properties. Answers its path, and whether it was created or changed.",
        params: &[
            ParamSpec::arg("name", Str, "The pane's file name without .md (one name, not starting with '.')."),
            ParamSpec::opt("body", Text, "The pane's Markdown.").required(),
            ParamSpec::opt("title", Str, "Its title (default: the name)."),
            ParamSpec::opt("pinned", Bool, "Pinned panes come first, by order (--unpinned: not pinned).").off("unpinned"),
            ParamSpec::opt("order", Num, "Its place among the pinned panes."),
            ParamSpec::opt("icon", Str, "An SF Symbol name (sun.max, tray, checklist…)."),
            FOLDER,
        ],
        plain: Some("abs_path"),
        ..OP
    },
    OpSpec {
        name: "pane.add",
        summary: "Shows a note beside every note, as File ▸ Add to Panes does: a pane of the vault that shows the whole note, chosen in the inspector",
        details: "A pane that shows the note already is chosen instead. Answers the pane once the window shows it.",
        params: &[ParamSpec::arg("note", Path, "The note: vault-relative or absolute path, or its name as a [[link]] has it.")],
        plain: Some("abs_path"),
        ..OP
    },
    OpSpec {
        name: "pane.pin",
        summary: "Pins a pane: before the unpinned ones in the inspector, after the other pinned ones",
        params: PANE_PARAMS,
        plain: Some("abs_path"),
        ..OP
    },
    OpSpec {
        name: "pane.unpin",
        summary: "Unpins a pane",
        params: PANE_PARAMS,
        plain: Some("abs_path"),
        ..OP
    },
    OpSpec {
        name: "pane.move",
        summary: "Moves a pane one place left or right among the panes of the active window's inspector, as dragging its tab does",
        details: "Pinned panes keep their order (moving next to a pinned pane pins it); unpinned ones come in the order they were made.",
        params: &[PANE, ParamSpec::arg("direction", Str, "Which way: left or right.").values(&["left", "right"]), FOLDER],
        plain: Some("abs_path"),
        ..OP
    },
    OpSpec {
        name: "pane.show",
        summary: "Chooses a pane in the active window's inspector and shows the inspector",
        params: PANE_PARAMS,
        plain: Some("abs_path"),
        ..OP
    },
    OpSpec {
        name: "pane.close",
        summary: "Closes a pane: its file goes to the Trash",
        details: "A pinned pane isn't closed (as in Sunderstone's window): unpin it first.",
        params: PANE_PARAMS,
        destructive: true,
        plain: Some("abs_path"),
        ..OP
    },
    OpSpec {
        name: "daily.path",
        summary: "Where a day's note is, by the Daily Notes settings (today's by default), and whether it exists",
        params: &[DAY],
        read_only: true,
        plain: Some("abs_path"),
        ..OP
    },
    OpSpec {
        name: "daily.open",
        summary: "Opens a day's note (today's by default), made from the template if missing, as Today's Note does",
        params: &[DAY],
        plain: Some("abs_path"),
        ..OP
    },
    OpSpec {
        name: "daily.add",
        summary: "Adds text at the end of a day's note (today's by default), as the Add to Daily Note action does",
        details: "The text as it is, a paragraph of its own; the note is made from the template if missing. Answers once it is saved.",
        params: &[
            ParamSpec::arg("text", Text, "What to add (Markdown)."),
            DAY,
            ParamSpec::opt("title", Str, "A line of its own before the text."),
        ],
        plain: Some("abs_path"),
        ..OP
    },
    OpSpec {
        name: "agent.ask",
        summary: "Starts an agent run in Sunderstone's background: a prompt, a skill or both, in a folder; with wait, answers when it ends",
        details: "Nothing shows while it works; when it ends, a notification says how (a click opens its session in the Claude \
app). Answers the run (its id, state…); with wait, once it ended, with its result. A wait longer than timeout is an error (the \
run goes on: agent.runs, agent.cancel). To ask in the Claude app instead, as Ask Agent… does: app.run agent.ask.",
        params: &[
            ParamSpec::arg("prompt", Str, "What to ask.").optional(),
            ParamSpec::opt("skill", Str, "A skill of the folder (or a folder above) to run."),
            ParamSpec::opt("folder", Path, "The folder it works in (vault-relative or absolute; ./ and ../ from the working folder); default: the active note's."),
            ParamSpec::opt("wait", Bool, "Answer when the run ends, with its result."),
            ParamSpec::opt("timeout", Int, "With wait: give up waiting after this many seconds (default 600, at most 3600)."),
        ],
        remote: false,
        waits: true,
        plain: Some("result"),
        ..OP
    },
    OpSpec {
        name: "agent.runs",
        summary: "Lists Sunderstone's agent runs in the background: running ones and the last that ended, newest first",
        read_only: true,
        ..OP
    },
    OpSpec {
        name: "agent.cancel",
        summary: "Stops an agent run under way",
        params: &[ParamSpec::arg("run", Int, "The run's id (agent.runs).")],
        ..OP
    },
    OpSpec {
        name: "agent.approve",
        summary: "Claude Code's permission prompt (--permission-prompt-tool mcp__sunderstone__agent_approve): asks the user in Sunderstone whether a tool call may run; not for calling directly",
        details: "Answers {\"behavior\":\"allow\",\"updatedInput\":…} or {\"behavior\":\"deny\",\"message\":…}; a denial when Sunderstone \
can't ask.",
        params: &[
            ParamSpec::arg("tool_name", Str, "The tool that wants to run."),
            ParamSpec::arg("input", Json, "Its input (a JSON object; default: none).").optional(),
            ParamSpec::opt("tool_use_id", Str, "The tool call's id."),
        ],
        remote: false,
        waits: true,
        plain: Some("behavior"),
        ..OP
    },
    OpSpec {
        name: "script.list",
        summary: "Lists the scripts a folder can run (its .sunderstone/scripts and those of the folders above it, the nearest of a name winning), as its Run Script menu does",
        details: "Each with its name (the file's name without the extension), path, absolute path, the folder that has it, its \
description (a \"# description: …\" comment in its first lines) and whether it is running for the folder.",
        params: &[ParamSpec::opt(
            "folder",
            Path,
            "The folder (vault-relative or absolute; ./ and ../ from the working folder); default: the active note's.",
        )],
        read_only: true,
        ..OP
    },
    OpSpec {
        name: "script.run",
        summary: "Runs a folder's script, as its Run Script menu does: in that folder, with the interpreter its #! line names (else /bin/sh); with wait, answers when it ends",
        details: "It gets SUNDERSTONE_VAULT, SUNDERSTONE_FOLDER, SUNDERSTONE_NOTE (the active note), SUNDERSTONE_SOCKET, and sunderstone first on its PATH. \
Nothing shows while it runs; when it fails the user sees a notice with its last line of standard error. A script already \
running for the folder isn't started again (an error). With wait, answers its exit_code and the last 64 KiB of its stdout \
and stderr; a wait longer than timeout is an error (it goes on: script.cancel stops it).",
        params: &[
            ParamSpec::arg("name", Str, "The script's name (its file's name without the extension; script.list lists them)."),
            ParamSpec::opt("folder", Path, "The folder it runs for and in (vault-relative or absolute; ./ and ../ from the working folder); default: the active note's."),
            ParamSpec::opt("wait", Bool, "Answer when it ends, with its exit code and output."),
            ParamSpec::opt("timeout", Int, "With wait: give up waiting after this many seconds (default 600, at most 3600)."),
        ],
        remote: false,
        waits: true,
        plain: Some("stdout"),
        ..OP
    },
    OpSpec {
        name: "script.cancel",
        summary: "Stops a folder's script under way (SIGTERM to its processes, SIGKILL 3 s later)",
        params: &[
            ParamSpec::arg("name", Str, "The script's name."),
            ParamSpec::opt("folder", Path, "The folder it runs for (vault-relative or absolute; ./ and ../ from the working folder); default: the active note's."),
        ],
        ..OP
    },
];
