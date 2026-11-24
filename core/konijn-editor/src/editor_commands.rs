//! The editor's own commands, for every platform (Swift
//! `EditorCommands.swift`): their ids, names, default shortcuts and the edit
//! each one makes, plus [`Command`], one value for everything an editor can
//! ask of the rules (key presses included), to send over FFI.

use crate::commands::CaseChange;
use crate::text::{EditOptions, EditPlan, Selection, TextModel};

/// An editing command. [`TextModel::run`] turns it into a plan.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum Command {
    /// A key press or IME commit over the selection (single characters
    /// auto-pair).
    Type {
        text: String,
    },
    /// Return: continues lists, quotes and code, moves down a table.
    Newline,
    /// Shift-Return.
    SoftNewline,
    Backspace,
    DeleteForward,
    DeleteWordLeft,
    DeleteWordRight,
    /// ⌘⌫: `row_start` is where the caret's visual row starts (the layout's).
    DeleteToLineStart {
        row_start: usize,
    },
    DeleteToLineEnd,
    /// Tab: indents list items (with their children), moves through tables.
    Indent,
    /// Shift-Tab.
    Outdent,
    /// `plain` is Paste and Match Style (a URL never makes a link).
    Paste {
        text: String,
        plain: bool,
    },
    /// The edit of Cut (the text to copy is [`TextModel::copy_text`]).
    Cut,
    Bold,
    Italic,
    Strikethrough,
    Highlight,
    InlineCode,
    InsertLink,
    ToggleTask,
    ToggleList,
    InsertTable,
    /// Heading 1…6; 0 is body text.
    SetHeading {
        level: u8,
    },
    MoveLineUp,
    MoveLineDown,
    DuplicateLine,
    DeleteLine,
    MoveBlockUp,
    ConvertToOutline,
    MoveBlockDown,
    PreviousBlock,
    NextBlock,
    TableAddRow,
    TableDeleteRow,
    TableAddColumn,
    TableDeleteColumn,
    ChangeCase {
        change: CaseChange,
    },
    /// A click on a checkbox; `box_start` is its `[`.
    ClickCheckbox {
        box_start: usize,
    },
    /// Link completion took `name` for the query starting at `start`.
    AcceptLink {
        name: String,
        start: usize,
    },
    /// ⌥← (`extend`: ⌥⇧←): words with letters or digits, stopping at line
    /// edges.
    MoveWordLeft {
        extend: bool,
    },
    /// ⌥→ (`extend`: ⌥⇧→).
    MoveWordRight {
        extend: bool,
    },
}

/// The text system's commands, as the Mac's command registry names them.
static TEXT_IDS: [(&str, Command); 13] = [
    ("text.newline", Command::Newline),
    ("text.soft-newline", Command::SoftNewline),
    ("text.indent", Command::Indent),
    ("text.outdent", Command::Outdent),
    ("text.delete-backward", Command::Backspace),
    ("text.delete-forward", Command::DeleteForward),
    ("text.delete-word-left", Command::DeleteWordLeft),
    ("text.delete-word-right", Command::DeleteWordRight),
    ("text.delete-to-line-end", Command::DeleteToLineEnd),
    ("text.move-word-left", Command::MoveWordLeft { extend: false }),
    ("text.move-word-right", Command::MoveWordRight { extend: false }),
    ("text.select-word-left", Command::MoveWordLeft { extend: true }),
    ("text.select-word-right", Command::MoveWordRight { extend: true }),
];

impl Command {
    /// The command with this id: an [`EditorCommands`] id, or one of the
    /// text system's (`text.newline`, `text.indent`, `text.outdent`, …)
    /// that need no argument.
    pub fn from_id(id: &str) -> Option<Command> {
        if let Some(c) = EditorCommands::command(id) {
            return Some(c.command.clone());
        }
        TEXT_IDS.iter().find(|(i, _)| *i == id).map(|(_, c)| c.clone())
    }
}

impl TextModel {
    /// What `command` does here.
    pub fn run(&self, command: &Command, options: &EditOptions) -> EditPlan {
        match command {
            Command::Type { text } => self.type_text(text, options),
            Command::Newline => self.newline(options),
            Command::SoftNewline => self.soft_newline_in(options),
            Command::Backspace => self.backspace(options),
            Command::DeleteForward => self.delete_forward(options),
            Command::DeleteWordLeft => self.delete_word_left(),
            Command::DeleteWordRight => self.delete_word_right(),
            Command::DeleteToLineStart { row_start } => self.delete_to_line_start(*row_start),
            Command::DeleteToLineEnd => self.delete_to_line_end(),
            Command::Indent => self.tab(options),
            Command::Outdent => self.shift_tab(options),
            Command::Paste { text, plain } => self.paste_in(text, *plain, options),
            Command::Cut => self.cut().1,
            Command::Bold => self.bold(),
            Command::Italic => self.italic(),
            Command::Strikethrough => self.strikethrough(),
            Command::Highlight => self.highlight(),
            Command::InlineCode => self.inline_code(),
            Command::InsertLink => self.insert_link(),
            Command::ToggleTask => self.toggle_task(options),
            Command::ToggleList => self.toggle_list(),
            Command::InsertTable => self.insert_table(),
            Command::SetHeading { level } => self.set_heading(*level as usize),
            Command::MoveLineUp => self.move_line_up(),
            Command::MoveLineDown => self.move_line_down(),
            Command::DuplicateLine => self.duplicate_line(),
            Command::DeleteLine => self.delete_line(),
            Command::MoveBlockUp => self.move_block(-1),
            Command::ConvertToOutline => self.convert_to_outline(),
            Command::MoveBlockDown => self.move_block(1),
            Command::PreviousBlock => self.step_block(-1),
            Command::NextBlock => self.step_block(1),
            Command::TableAddRow => self.table_add_row(),
            Command::TableDeleteRow => self.table_delete_row(),
            Command::TableAddColumn => self.table_add_column(),
            Command::TableDeleteColumn => self.table_delete_column(),
            Command::ChangeCase { change } => self.change_case(*change),
            Command::ClickCheckbox { box_start } => self.click_checkbox(*box_start, options),
            Command::AcceptLink { name, start } => self.accept_link(name, *start),
            Command::MoveWordLeft { extend } => {
                let s = self.sel();
                let head = self.word_left(if *extend { s.head } else { s.range().start });
                EditPlan::Select { selection: Selection::new(if *extend { s.anchor } else { head }, head) }
            }
            Command::MoveWordRight { extend } => {
                let s = self.sel();
                let head = self.word_right(if *extend { s.head } else { s.range().end });
                EditPlan::Select { selection: Selection::new(if *extend { s.anchor } else { head }, head) }
            }
        }
    }

    /// Run a command by id ([`Command::from_id`]); `None` if there is no such
    /// command or it is a table command and the caret isn't in a table.
    pub fn run_id(&self, id: &str, options: &EditOptions) -> Option<EditPlan> {
        if let Some(c) = EditorCommands::command(id) {
            if c.in_table && !self.in_table() {
                return None;
            }
            return Some(self.run(&c.command, options));
        }
        Command::from_id(id).map(|c| self.run(&c, options))
    }
}

/// One of the editor's commands: what menus, the palette and key bindings
/// show for it.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct EditorCommand {
    pub id: &'static str,
    pub name: &'static str,
    /// "Format", "Edit" or "Table": the palette prefix and the menu.
    pub category: &'static str,
    /// The text view's action on the Mac (`toggleBold:`).
    pub action: &'static str,
    pub defaults: &'static [&'static str],
    /// Only in a table (the Mac's context menu, iOS's edit menu).
    pub in_table: bool,
    pub command: Command,
}

impl EditorCommand {
    /// The edit the command makes.
    pub fn make(&self, model: &TextModel, options: &EditOptions) -> EditPlan {
        model.run(&self.command, options)
    }
}

const fn cmd(
    id: &'static str,
    name: &'static str,
    category: &'static str,
    action: &'static str,
    defaults: &'static [&'static str],
    command: Command,
) -> EditorCommand {
    EditorCommand { id, name, category, action, defaults, in_table: false, command }
}

/// A command offered in a table only.
const fn table_cmd(id: &'static str, name: &'static str, action: &'static str, command: Command) -> EditorCommand {
    EditorCommand { id, name, category: "Table", action, defaults: &[], in_table: true, command }
}

static ALL: [EditorCommand; 29] = [
    // Edit ▸ the line commands.
    cmd("edit.move-line-up", "Move Line Up", "Edit", "moveLineUp:", &["alt-up"], Command::MoveLineUp),
    cmd("edit.move-line-down", "Move Line Down", "Edit", "moveLineDown:", &["alt-down"], Command::MoveLineDown),
    cmd("edit.duplicate-line", "Duplicate Line", "Edit", "duplicateLine:", &["cmd-shift-d"], Command::DuplicateLine),
    cmd("edit.delete-line", "Delete Line", "Edit", "deleteLine:", &["cmd-shift-k"], Command::DeleteLine),
    cmd("outline.move-up", "Move Block Up", "Edit", "moveBlockUp:", &["alt-cmd-up"], Command::MoveBlockUp),
    cmd("outline.move-down", "Move Block Down", "Edit", "moveBlockDown:", &["alt-cmd-down"], Command::MoveBlockDown),
    cmd("outline.previous-block", "Previous Block", "Outline", "selectPreviousBlock:", &[], Command::PreviousBlock),
    cmd("outline.next-block", "Next Block", "Outline", "selectNextBlock:", &[], Command::NextBlock),
    // The Format menu.
    cmd("format.bold", "Bold", "Format", "toggleBold:", &["cmd-b"], Command::Bold),
    cmd("format.italic", "Italic", "Format", "toggleItalic:", &["cmd-i"], Command::Italic),
    cmd(
        "format.strikethrough",
        "Strikethrough",
        "Format",
        "toggleStrikethrough:",
        &["cmd-shift-x"],
        Command::Strikethrough,
    ),
    cmd("format.highlight", "Highlight", "Format", "toggleHighlight:", &["cmd-shift-h"], Command::Highlight),
    cmd("format.code", "Inline Code", "Format", "toggleInlineCode:", &["cmd-shift-c"], Command::InlineCode),
    cmd("format.link", "Link", "Format", "insertMarkdownLink:", &["cmd-k"], Command::InsertLink),
    cmd(
        "format.toggle-task",
        "Toggle Checklist",
        "Format",
        "toggleChecklist:",
        &["cmd-l", "cmd-enter"],
        Command::ToggleTask,
    ),
    cmd("format.list", "Bulleted List", "Format", "toggleBulletList:", &[], Command::ToggleList),
    cmd("format.insert-table", "Insert Table", "Format", "insertMarkdownTable:", &[], Command::InsertTable),
    cmd("outline.convert", "Convert to Outline", "Format", "convertToOutline:", &[], Command::ConvertToOutline),
    cmd("format.body", "Body Text", "Format", "setBodyText:", &[], Command::SetHeading { level: 0 }),
    cmd("format.heading-1", "Heading 1", "Format", "setHeading1:", &["cmd-1"], Command::SetHeading { level: 1 }),
    cmd("format.heading-2", "Heading 2", "Format", "setHeading2:", &["cmd-2"], Command::SetHeading { level: 2 }),
    cmd("format.heading-3", "Heading 3", "Format", "setHeading3:", &["cmd-3"], Command::SetHeading { level: 3 }),
    cmd("format.heading-4", "Heading 4", "Format", "setHeading4:", &["cmd-4"], Command::SetHeading { level: 4 }),
    cmd("format.heading-5", "Heading 5", "Format", "setHeading5:", &["cmd-5"], Command::SetHeading { level: 5 }),
    cmd("format.heading-6", "Heading 6", "Format", "setHeading6:", &["cmd-6"], Command::SetHeading { level: 6 }),
    // Table editing, offered in a table.
    table_cmd("table.add-row", "Add Row Below", "tableAddRow:", Command::TableAddRow),
    table_cmd("table.delete-row", "Delete Row", "tableDeleteRow:", Command::TableDeleteRow),
    table_cmd("table.add-column", "Add Column After", "tableAddColumn:", Command::TableAddColumn),
    table_cmd("table.delete-column", "Delete Column", "tableDeleteColumn:", Command::TableDeleteColumn),
];

/// The command table (Swift `EditorCommands`).
pub struct EditorCommands;

impl EditorCommands {
    /// Edit ▸ the line commands.
    pub fn edit() -> &'static [EditorCommand] {
        &ALL[..8]
    }

    /// The Format menu.
    pub fn format() -> &'static [EditorCommand] {
        &ALL[8..25]
    }

    /// Table editing, offered in a table.
    pub fn table() -> &'static [EditorCommand] {
        &ALL[25..]
    }

    /// Edit, Format and Table, in that order.
    pub fn all() -> &'static [EditorCommand] {
        &ALL
    }

    pub fn command(id: &str) -> Option<&'static EditorCommand> {
        ALL.iter().find(|c| c.id == id)
    }
}
