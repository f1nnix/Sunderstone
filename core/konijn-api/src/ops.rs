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
        summary: "What the user is looking at in Konijn: the open vault, the active note, the selection, the panes, the windows and the agent runs",
        details: "The note: its path in the vault, absolute path, title, folder and whether it is unsaved. The selection: UTF-16 \
offsets, its first line (1-based) and its text, up to 4000 characters. The panes the active window shows, the open windows \
(tabs), the agent runs and how many of their questions wait.",
        read_only: true,
        plain: Some("note.abs_path"),
        ..OP
    },
    OpSpec {
        name: "app.notify",
        summary: "Sends the user a system notification from Konijn (and a notice in its window)",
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
        name: "sidebar.reveal",
        summary: "Shows a note or folder in Konijn's sidebar (its folders opened, selected, scrolled to); hidden files, or with finder, in the Finder",
        params: &[ParamSpec::arg("path", Path, "Vault-relative or absolute path."), ParamSpec::opt("finder", Bool, "Show it in the Finder instead.")],
        plain: Some("shown_in"),
        ..OP
    },
    OpSpec {
        name: "pane.list",
        summary: "Lists the vault's panes: the Markdown files in .konijn/panes folders that Konijn shows beside the notes",
        details: "Each with its path, name, folder, title, pinned, order, icon, and whether the active window shows it.",
        params: &[ParamSpec::opt("folder", Path, "Only this folder's panes (vault-relative or absolute; ./ and ../ from the working folder).")],
        read_only: true,
        ..OP
    },
    OpSpec {
        name: "pane.put",
        summary: "Writes a pane, <folder>/.konijn/panes/<name>.md, which Konijn shows beside the notes (made or replaced)",
        details: "The body is Markdown: a line that is only ![[note#^block-id]], ![[note#Heading]] or ![[note]] shows that part of the \
note live, and the user's edits there go into the note; [Label](konijn://open?path=<note>&line=<n>) links open notes. The \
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
        name: "pane.close",
        summary: "Closes a pane: its file goes to the Trash",
        details: "A pinned pane isn't closed (as in Konijn's window): unpin it first.",
        params: PANE_PARAMS,
        destructive: true,
        plain: Some("abs_path"),
        ..OP
    },
    OpSpec {
        name: "agent.approve",
        summary: "Claude Code's permission prompt (--permission-prompt-tool mcp__konijn__agent_approve): asks the user in Konijn whether a tool call may run; not for calling directly",
        details: "Answers {\"behavior\":\"allow\",\"updatedInput\":…} or {\"behavior\":\"deny\",\"message\":…}; a denial when Konijn \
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
];
