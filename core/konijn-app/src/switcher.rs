//! The floating search panel: Quick Open (⌘O) and the Command Palette (⌘P)
//! (Swift `SwitcherView`; spec-app.md §2.7).
//!
//! * Quick Open: the top 12 matches of the vault index; ⌘↩ (or ⌘-click)
//!   opens in a new window; Return with no match and a query opens or
//!   creates the note through the link rules (folders allowed with `/`).
//! * Palette: the commands that can run where the keyboard was when it
//!   opened, recently run ones first; it doesn't list itself.
//! * Daily Note… (Days): the days with notes, newest first, today selected
//!   (rows from [`crate::daily`]); typing filters them by title (+10) or
//!   detail, best first.
//! * Ask Agent… (Prompt): free text; one row says what Return does (the
//!   query, in the folder the run starts in); Return starts a run with it
//!   in the active note's folder. The palette lists the skills of that
//!   folder too, as "Skill: <name>" ([`crate::agents`]), and its scripts,
//!   as "Script: <name>" ([`crate::scripts`]), where they run.
//! * Run Skill… (Skills): the skills an agent in the folder gets (its own
//!   and those above it), filtered by name and description; Return runs
//!   one there, ⌘↩ opens its `SKILL.md`. The last row makes a new skill:
//!   named as typed, or New Skill… with nothing typed.
//! * New Skill… (NewSkill): a name; Return makes
//!   `<folder>/.claude/skills/<name>/SKILL.md` and opens it.
//! * Ask Agent…, Run Skill… and New Skill… work in a folder given when they
//!   open (the sidebar's menu), else in the active note's.
//! * Opening the kind that is open closes it; typing selects the first row.

use std::sync::Arc;

use crate::commands::{self, CommandSpec, Focus, Owner, Source};
use crate::ids::WindowId;
use crate::index::fuzzy_score;
use crate::keys;
use crate::model::Model;
use crate::windows::OpenHow;
use crate::{Out, agents, daily, files, notices, scripts, search, windows};

/// How many notes Search Notes lists.
pub const NOTE_LIMIT: usize = 30;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum SwitcherKind {
    Notes,
    Commands,
    /// Daily Note…: a day to open (rows' ids are `YYYY-MM-DD`).
    Days,
    /// Ask Agent…: what an agent should do (the query); Return starts it.
    Prompt,
    /// Run Skill…: a skill to run (rows' ids: the skills' `SKILL.md`, or
    /// [`NEW_SKILL_ROW`]).
    Skills,
    /// New Skill…: its name (the query); Return makes it.
    NewSkill,
}

/// The id of Run Skill…'s last row: a new skill.
pub const NEW_SKILL_ROW: &str = "agent.new-skill";

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SwitcherRow {
    /// A note's path, or a command's id.
    pub id: String,
    pub title: String,
    /// Quiet text right after the title (a command's category); a note's
    /// line that has the words (Search Notes' full text).
    pub subtitle: Option<String>,
    /// Quiet text at the trailing edge, or under the title for notes (a
    /// note's folder, a command's shortcut).
    pub detail: Option<String>,
    /// What matched in `title`, and in `subtitle`: (start, length) in
    /// UTF-16 units, to show in bold.
    pub title_marks: Vec<(u32, u32)>,
    pub subtitle_marks: Vec<(u32, u32)>,
    /// A note's line (1-based) the caret goes to (full text).
    pub line: Option<u32>,
}

#[derive(Debug)]
pub struct Switcher {
    pub kind: SwitcherKind,
    pub query: String,
    pub selected: usize,
    pub rows: Arc<Vec<SwitcherRow>>,
    /// Shown instead of rows when there are none to show ("No Notes").
    pub empty: Option<&'static str>,
    /// What a list given when it opened (Days) chooses from.
    pub items: Arc<Vec<SwitcherRow>>,
    /// Where the keyboard was when it opened (the palette's commands).
    pub origin: Focus,
    /// The window it opened over.
    pub window: Option<WindowId>,
    /// The folder agents' kinds work in (vault-relative, `""`: the vault);
    /// `None`: the window's note's.
    pub folder: Option<String>,
    /// Search Notes: in the notes' text, not only their names.
    pub full_text: bool,
    /// Search Notes: the folder it can be limited to (the one it was
    /// opened for, else the window's note's; `None` at the top).
    pub scope: Option<String>,
    /// Search Notes: only the notes under `scope`.
    pub in_folder: bool,
    /// The corpus version the rows were found in.
    pub corpus_seen: u64,
}

impl Switcher {
    /// The folder Ask Agent…, Run Skill… and New Skill… work in.
    pub fn agent_folder(&self, model: &Model) -> String {
        self.folder.clone().unwrap_or_else(|| agents::folder_of(model, self.window))
    }
}

impl SwitcherKind {
    pub fn placeholder(self) -> &'static str {
        match self {
            SwitcherKind::Notes => "Search Notes",
            SwitcherKind::Commands => "Search Commands",
            SwitcherKind::Days => "Find a day…",
            SwitcherKind::Prompt => "What should the agent do?",
            SwitcherKind::Skills => "Run a skill…",
            SwitcherKind::NewSkill => "Name the new skill",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SwitcherInput {
    Open(SwitcherKind),
    /// One of the agents' kinds (Prompt, Skills, NewSkill) for `folder`
    /// (vault-relative or absolute; `""`: the vault), not the note's.
    OpenIn { kind: SwitcherKind, folder: String },
    /// Search Notes, for `folder` (vault-relative or absolute) or the
    /// whole vault, in the notes' text or only their names.
    OpenSearch { folder: Option<String>, full_text: bool },
    Query(String),
    /// Search Notes: in the text (Full Text) or by name (Titles).
    FullText(bool),
    /// Search Notes: only in the scope's folder, or in every note.
    InFolder(bool),
    /// ↑ (-1) / ↓ (1).
    Move(i32),
    /// Return (⌘↩: `new_window`).
    Confirm { new_window: bool },
    /// A click on a row.
    Choose { index: usize, new_window: bool },
    /// Escape, a click outside.
    Close,
}

pub fn input(model: &mut Model, input: SwitcherInput, out: &mut Out) {
    match input {
        SwitcherInput::Open(kind) => toggle(model, kind),
        SwitcherInput::OpenIn { kind, folder } => open_in(model, kind, &folder, out),
        SwitcherInput::OpenSearch { folder, full_text } => open_search(model, folder.as_deref(), full_text, out),
        SwitcherInput::FullText(on) => {
            if let Some(s) = model.switcher.as_mut().filter(|s| s.kind == SwitcherKind::Notes && s.full_text != on) {
                s.full_text = on;
                s.selected = 0;
                refresh(model);
            }
        }
        SwitcherInput::InFolder(on) => {
            if let Some(s) = model.switcher.as_mut().filter(|s| s.kind == SwitcherKind::Notes && s.scope.is_some() && s.in_folder != on) {
                s.in_folder = on;
                s.selected = 0;
                refresh(model);
            }
        }
        SwitcherInput::Query(q) => {
            if let Some(s) = model.switcher.as_mut() {
                s.query = q;
                s.selected = 0;
                refresh(model);
            }
        }
        SwitcherInput::Move(d) => {
            if let Some(s) = model.switcher.as_mut() {
                let last = s.rows.len().saturating_sub(1) as i64;
                s.selected = (s.selected as i64 + d as i64).clamp(0, last) as usize;
            }
        }
        SwitcherInput::Confirm { new_window } => confirm(model, None, new_window, out),
        SwitcherInput::Choose { index, new_window } => confirm(model, Some(index), new_window, out),
        SwitcherInput::Close => model.switcher = None,
    }
}

/// Opens `kind`, or closes it if it is what's open.
pub fn toggle(model: &mut Model, kind: SwitcherKind) {
    if model.switcher.as_ref().is_some_and(|s| s.kind == kind) {
        model.switcher = None;
        return;
    }
    if kind != SwitcherKind::Commands && model.vault.is_none() {
        return;
    }
    if kind == SwitcherKind::Days {
        // Its rows come with today's date: daily notes open it.
        return daily::pick(model);
    }
    show(model, kind, Vec::new(), 0);
}

/// Opens an agents' kind working in `folder` (one that isn't in the vault:
/// a notice).
pub fn open_in(model: &mut Model, kind: SwitcherKind, folder: &str, out: &mut Out) {
    let Some(vault) = model.vault.as_ref() else { return };
    let rel = vault.rel(folder.trim()).filter(|f| f.is_empty() || vault.is_folder(f));
    let Some(rel) = rel else {
        let message = format!("There’s no folder “{folder}” in the vault");
        return crate::notices::show(model, &message, out);
    };
    show(model, kind, Vec::new(), 0);
    if let Some(s) = model.switcher.as_mut() {
        s.folder = Some(rel);
    }
    refresh(model);
}

/// Open Note… (⌘O, by name) and Find in Notes… (⇧⌘F, in the text): Search
/// Notes in that mode; in the other mode it changes to this one; in this
/// one it closes.
pub fn toggle_search(model: &mut Model, full_text: bool, out: &mut Out) {
    match model.switcher.as_mut() {
        Some(s) if s.kind == SwitcherKind::Notes && s.full_text == full_text => model.switcher = None,
        Some(s) if s.kind == SwitcherKind::Notes => {
            s.full_text = full_text;
            s.selected = 0;
            refresh(model);
        }
        _ => open_search(model, None, full_text, out),
    }
}

/// Search Notes for `folder` (only the notes under it) or the vault, by
/// name or in the text (a folder that isn't in the vault: a notice).
pub fn open_search(model: &mut Model, folder: Option<&str>, full_text: bool, out: &mut Out) {
    let Some(vault) = model.vault.as_ref() else { return };
    let rel = match folder.map(str::trim) {
        None => None,
        Some(f) => match vault.rel(f).filter(|r| r.is_empty() || vault.is_folder(r)) {
            Some(r) => Some(r),
            None => {
                let message = format!("There’s no folder “{f}” in the vault");
                return crate::notices::show(model, &message, out);
            }
        },
    };
    show(model, SwitcherKind::Notes, Vec::new(), 0);
    if let Some(s) = model.switcher.as_mut() {
        s.full_text = full_text;
        if let Some(rel) = rel.filter(|r| !r.is_empty()) {
            s.scope = Some(rel);
            s.in_folder = true;
        }
    }
    refresh(model);
}

/// Opens `kind` choosing from `items` (Days), with `selected` selected.
pub fn show(model: &mut Model, kind: SwitcherKind, items: Vec<SwitcherRow>, selected: usize) {
    model.switcher = Some(Switcher {
        kind,
        query: String::new(),
        selected,
        rows: Arc::new(Vec::new()),
        empty: None,
        items: Arc::new(items),
        origin: model.focus,
        window: model.active,
        folder: None,
        full_text: false,
        // The window's note's folder.
        scope: (kind == SwitcherKind::Notes)
            .then(|| windows::note_path(model, model.active?))
            .flatten()
            .map(|p| crate::paths::parent(&p).to_string())
            .filter(|f| !f.is_empty()),
        in_folder: false,
        corpus_seen: 0,
    });
    refresh(model);
}

/// More of the notes' text is known: the full text's rows again (while
/// the notes are being read, every 64 notes).
pub fn corpus_changed(model: &mut Model) {
    let version = model.corpus.version;
    let complete = model.reader.complete();
    let Some(s) = model.switcher.as_ref() else { return };
    let behind = version.saturating_sub(s.corpus_seen);
    if s.kind == SwitcherKind::Notes && s.full_text && behind > 0 && (complete || behind >= 64) {
        refresh(model);
    }
}

/// Recomputes the rows (the query or the vault changed).
pub fn refresh(model: &mut Model) {
    let Some(s) = model.switcher.as_ref() else { return };
    let (rows, empty) = match s.kind {
        SwitcherKind::Notes => {
            let Some(vault) = model.vault.as_ref() else { return };
            let current = s.window.and_then(|w| windows::note_path(model, w));
            let options = search::Options {
                full_text: s.full_text,
                folder: if s.in_folder { s.scope.as_deref().unwrap_or("") } else { "" },
                limit: NOTE_LIMIT,
                recent: &model.recent_notes,
                current: current.as_deref(),
            };
            let rows: Vec<SwitcherRow> =
                search::search(&vault.index, &model.corpus, &s.query, &options).into_iter().map(note_row).collect();
            let typed = !search::terms(&s.query).is_empty();
            let empty = if !rows.is_empty() {
                None
            } else if vault.index.notes.is_empty() {
                Some("No Notes")
            } else if s.full_text && typed && !model.reader.complete() {
                Some("Still reading the notes…")
            } else if s.full_text && typed {
                Some("No Matches")
            } else {
                None
            };
            (rows, empty)
        }
        SwitcherKind::Commands => {
            enum Item {
                Command(&'static CommandSpec),
                /// Ranked by its own name, shown as "Skill: <name>".
                Skill { id: String, name: String, title: String, folder: String },
                /// Ranked by its own name, shown as "Script: <name>".
                Script { id: String, name: String, title: String, folder: String },
            }
            let here = agents::folder_of(model, s.window);
            let skills = match model.vault.as_ref().filter(|_| model.shell.agents) {
                Some(v) => agents::context(&v.index, &model.agents.skills, &here).skills,
                None => Vec::new(),
            };
            let scripts = match model.vault.as_ref().filter(|_| model.shell.agents) {
                Some(_) => scripts::available(&model.scripts.list, &here),
                None => Vec::new(),
            };
            let items: Vec<Item> = commands::palette_commands(model, s.origin)
                .into_iter()
                .map(Item::Command)
                .chain(skills.into_iter().map(|k| Item::Skill {
                    id: format!("{}{}", agents::SKILL_COMMAND, k.name),
                    title: format!("Skill: {}", k.name),
                    name: k.name,
                    folder: k.folder,
                }))
                .chain(scripts.into_iter().map(|k| Item::Script {
                    id: format!("{}{}", scripts::SCRIPT_COMMAND, k.name),
                    title: format!("{}: {}", scripts::SCRIPT_CATEGORY, k.name),
                    name: k.name,
                    folder: k.folder,
                }))
                .collect();
            let id = |i: &Item| match i {
                Item::Command(c) => c.id.to_string(),
                Item::Skill { id, .. } | Item::Script { id, .. } => id.clone(),
            };
            let ranked = commands::rank(
                items,
                &s.query,
                &model.recent,
                |i| match i {
                    Item::Command(c) => c.id,
                    Item::Skill { id, .. } | Item::Script { id, .. } => id,
                },
                |i| match i {
                    Item::Command(c) => c.name,
                    Item::Skill { name, .. } | Item::Script { name, .. } => name,
                },
                |i| match i {
                    Item::Command(c) => c.title(),
                    Item::Skill { title, .. } => format!("{}: {title}", commands::AGENTS),
                    Item::Script { title, .. } => format!("{}: {title}", scripts::SCRIPTS),
                },
            );
            let rows = ranked
                .into_iter()
                .map(|i| SwitcherRow {
                    id: id(&i),
                    title: match &i {
                        Item::Command(c) => c.name.to_string(),
                        Item::Skill { title, .. } | Item::Script { title, .. } => title.clone(),
                    },
                    subtitle: Some(match &i {
                        Item::Command(c) => c.category.to_string(),
                        Item::Skill { .. } => commands::AGENTS.to_string(),
                        Item::Script { .. } => scripts::SCRIPTS.to_string(),
                    }),
                    detail: match &i {
                        Item::Command(c) => model.keys.hotkeys(c.id).first().map(|k| keys::display(k)),
                        // A folder's skill or script says which folder.
                        Item::Skill { folder, .. } | Item::Script { folder, .. } => Some(folder.clone()).filter(|f| !f.is_empty()),
                    },
                    ..SwitcherRow::default()
                })
                .collect();
            (rows, None)
        }
        SwitcherKind::Prompt => {
            let query = s.query.trim();
            if query.is_empty() {
                (Vec::new(), Some("Describe the task, then press Return"))
            } else {
                let row = SwitcherRow {
                    id: "agent.ask".into(),
                    title: query.lines().next().unwrap_or(query).to_string(),
                    subtitle: Some("Ask Agent".into()),
                    detail: place(model, &s.agent_folder(model)),
                    ..SwitcherRow::default()
                };
                (vec![row], None)
            }
        }
        SwitcherKind::Skills => {
            let folder = s.agent_folder(model);
            let skills = match model.vault.as_ref() {
                Some(v) => agents::context(&v.index, &model.agents.skills, &folder).skills,
                None => Vec::new(),
            };
            let query = s.query.trim();
            let mut scored: Vec<(i64, usize, SwitcherRow)> = skills
                .into_iter()
                .enumerate()
                .filter_map(|(i, k)| {
                    let score = if query.is_empty() {
                        Some(0)
                    } else {
                        let by_name = fuzzy_score(query, &k.name).map(|x| x + 10);
                        let by_description = fuzzy_score(query, &k.description);
                        by_name.into_iter().chain(by_description).max()
                    };
                    let row = SwitcherRow {
                        id: k.path.clone(),
                        title: k.name.clone(),
                        subtitle: Some(agents::stream::first_line(&k.description, 80)).filter(|d| !d.is_empty()),
                        detail: place(model, &k.folder),
                        ..SwitcherRow::default()
                    };
                    score.map(|x| (x, i, row))
                })
                .collect();
            scored.sort_by(|a, b| b.0.cmp(&a.0).then(a.1.cmp(&b.1)));
            let mut rows: Vec<SwitcherRow> = scored.into_iter().map(|x| x.2).collect();
            rows.push(SwitcherRow {
                id: NEW_SKILL_ROW.into(),
                title: if query.is_empty() { "New Skill…".into() } else { format!("New Skill “{}”", agents::skill_slug(query)) },
                subtitle: None,
                detail: place(model, &folder),
                ..SwitcherRow::default()
            });
            (rows, None)
        }
        SwitcherKind::NewSkill => {
            let slug = agents::skill_slug(&s.query);
            if slug.is_empty() {
                (Vec::new(), Some("Name the skill, then press Return"))
            } else {
                let row = SwitcherRow {
                    id: NEW_SKILL_ROW.into(),
                    title: slug,
                    subtitle: Some("New Skill".into()),
                    detail: place(model, &s.agent_folder(model)),
                    ..SwitcherRow::default()
                };
                (vec![row], None)
            }
        }
        SwitcherKind::Days if s.query.is_empty() => ((*s.items).clone(), None),
        SwitcherKind::Days => {
            let mut scored: Vec<(i64, usize, &SwitcherRow)> = s
                .items
                .iter()
                .enumerate()
                .filter_map(|(i, row)| {
                    let by_title = fuzzy_score(&s.query, &row.title).map(|x| x + 10);
                    let by_detail = row.detail.as_deref().and_then(|d| fuzzy_score(&s.query, d));
                    by_title.into_iter().chain(by_detail).max().map(|score| (score, i, row))
                })
                .collect();
            scored.sort_by(|a, b| b.0.cmp(&a.0).then(a.1.cmp(&b.1)));
            (scored.into_iter().map(|x| x.2.clone()).collect(), None)
        }
    };
    let corpus = model.corpus.version;
    if let Some(s) = model.switcher.as_mut() {
        s.corpus_seen = corpus;
        if *s.rows != rows {
            s.rows = Arc::new(rows);
        }
        s.empty = empty;
        s.selected = s.selected.min(s.rows.len().saturating_sub(1));
    }
}

/// A note Search Notes found, as its row: the name, the folder, and for
/// the full text the line with the words.
pub fn note_row(h: search::Hit) -> SwitcherRow {
    SwitcherRow {
        id: h.path,
        title: h.name,
        subtitle: h.snippet,
        detail: Some(h.folder).filter(|f| !f.is_empty()),
        title_marks: h.name_marks,
        subtitle_marks: h.snippet_marks,
        line: h.line,
    }
}

/// A folder as rows name it: the vault's name for the vault.
fn place(model: &Model, folder: &str) -> Option<String> {
    if folder.is_empty() { model.vault.as_ref().map(|v| v.name.clone()) } else { Some(folder.to_string()) }
}

fn confirm(model: &mut Model, index: Option<usize>, new_window: bool, out: &mut Out) {
    let Some(s) = model.switcher.take() else { return };
    let row = s.rows.get(index.unwrap_or(s.selected)).cloned();
    let window = s.window.filter(|w| windows::index_of(model, *w).is_some()).unwrap_or_else(|| windows::ensure_window(model));
    match (s.kind, row) {
        (SwitcherKind::Notes, Some(row)) => {
            let how = OpenHow { line: row.line, ..OpenHow::new_window(new_window) };
            windows::open(model, window, &row.id, how, out)
        }
        // By name, what is typed opens or makes that note (not a text search).
        (SwitcherKind::Notes, None) if !s.full_text && !s.query.trim().is_empty() => {
            files::open_link(model, window, &s.query, new_window, out)
        }
        (SwitcherKind::Notes, None) if !s.query.trim().is_empty() => {
            // Nothing found in the text: it stays.
            model.switcher = Some(s);
        }
        (SwitcherKind::Prompt, _) => {
            let prompt = s.query.trim().to_string();
            if prompt.is_empty() {
                // Nothing to ask yet: it stays.
                model.switcher = Some(s);
                return;
            }
            model.focus = s.origin;
            let note = windows::note_path(model, window);
            let folder = s.agent_folder(model);
            agents::start(model, Some(folder), None, Some(prompt), note, out);
        }
        (SwitcherKind::Skills, Some(row)) if row.id == NEW_SKILL_ROW => {
            let folder = s.agent_folder(model);
            if s.query.trim().is_empty() {
                // Name it first.
                show(model, SwitcherKind::NewSkill, Vec::new(), 0);
                if let Some(n) = model.switcher.as_mut() {
                    n.origin = s.origin;
                    n.window = s.window;
                    n.folder = Some(folder);
                }
                return refresh(model);
            }
            model.focus = s.origin;
            agents::new_skill(model, window, &folder, &s.query, out);
        }
        (SwitcherKind::Skills, Some(row)) => {
            model.focus = s.origin;
            let skill = model.agents.skills.iter().find(|k| k.path == row.id).cloned();
            let Some(skill) = skill else { return };
            if new_window {
                // ⌘↩: the skill's instructions, to edit.
                return windows::open(model, window, &skill.path, OpenHow::default(), out);
            }
            let note = windows::note_path(model, window);
            let folder = s.agent_folder(model);
            agents::start(model, Some(folder), Some(skill.name), None, note, out);
        }
        (SwitcherKind::NewSkill, _) => {
            if agents::skill_slug(&s.query).is_empty() {
                model.switcher = Some(s);
                return;
            }
            model.focus = s.origin;
            let folder = s.agent_folder(model);
            agents::new_skill(model, window, &folder, &s.query, out);
        }
        (SwitcherKind::Commands, Some(row)) if agents::skill_command(&row.id).is_some() => {
            model.focus = s.origin;
            commands::run(model, &row.id, Source::Palette, out);
        }
        (SwitcherKind::Commands, Some(row)) if scripts::script_command(&row.id).is_some() => {
            // For the folder of the note the palette opened over.
            model.focus = s.origin;
            commands::note_recent(model, &row.id);
            let name = scripts::script_command(&row.id).unwrap_or_default().to_string();
            let folder = agents::folder_of(model, Some(window));
            let note = windows::note_path(model, window);
            if let Err(why) = scripts::start(model, &name, Some(&folder), note, out) {
                notices::show(model, &why.message(), out);
            }
        }
        (SwitcherKind::Commands, Some(row)) => {
            // Focus goes back where it was; then the command runs there.
            model.focus = s.origin;
            match commands::spec(&row.id).map(|c| c.owner) {
                Some(Owner::Core) => {
                    commands::run(model, &row.id, Source::Palette, out);
                }
                Some(Owner::Shell) => {
                    commands::note_recent(model, &row.id);
                    let n = model.ids.serial();
                    model.run_request = Some((row.id, n));
                }
                None => {}
            }
        }
        (SwitcherKind::Days, Some(row)) => daily::picked(model, &row.id),
        _ => {}
    }
}
