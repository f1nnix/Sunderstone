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
//!   folder too, as "Skill: <name>" ([`crate::agents`]).
//! * Opening the kind that is open closes it; typing selects the first row.

use std::sync::Arc;

use crate::commands::{self, CommandSpec, Focus, Owner, Source};
use crate::ids::WindowId;
use crate::index::fuzzy_score;
use crate::keys;
use crate::model::Model;
use crate::windows::OpenHow;
use crate::{Out, agents, daily, files, windows};

/// How many notes Quick Open lists.
pub const NOTE_LIMIT: usize = 12;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum SwitcherKind {
    Notes,
    Commands,
    /// Daily Note…: a day to open (rows' ids are `YYYY-MM-DD`).
    Days,
    /// Ask Agent…: what an agent should do (the query); Return starts it.
    Prompt,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SwitcherRow {
    /// A note's path, or a command's id.
    pub id: String,
    pub title: String,
    /// Quiet text right after the title (a command's category).
    pub subtitle: Option<String>,
    /// Quiet text at the trailing edge, or under the title for notes (a
    /// note's folder, a command's shortcut).
    pub detail: Option<String>,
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
}

impl SwitcherKind {
    pub fn placeholder(self) -> &'static str {
        match self {
            SwitcherKind::Notes => "Search Notes",
            SwitcherKind::Commands => "Search Commands",
            SwitcherKind::Days => "Find a day…",
            SwitcherKind::Prompt => "What should the agent do?",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SwitcherInput {
    Open(SwitcherKind),
    Query(String),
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
    });
    refresh(model);
}

/// Recomputes the rows (the query or the vault changed).
pub fn refresh(model: &mut Model) {
    let Some(s) = model.switcher.as_ref() else { return };
    let (rows, empty) = match s.kind {
        SwitcherKind::Notes => {
            let Some(vault) = model.vault.as_ref() else { return };
            let rows: Vec<SwitcherRow> = vault
                .index
                .search(&s.query, NOTE_LIMIT)
                .into_iter()
                .map(|n| SwitcherRow {
                    id: n.path.clone(),
                    title: n.stem.clone(),
                    subtitle: None,
                    detail: Some(n.folder().to_string()).filter(|f| !f.is_empty()),
                })
                .collect();
            let empty = (rows.is_empty() && vault.index.notes.is_empty() && s.query.is_empty()).then_some("No Notes");
            (rows, empty)
        }
        SwitcherKind::Commands => {
            enum Item {
                Command(&'static CommandSpec),
                /// Ranked by its own name, shown as "Skill: <name>".
                Skill { id: String, name: String, title: String, folder: String },
            }
            let skills = match model.vault.as_ref().filter(|_| model.shell.agents) {
                Some(v) => agents::context(&v.index, &model.agents.skills, &agents::folder_of(model, s.window)).skills,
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
                .collect();
            let id = |i: &Item| match i {
                Item::Command(c) => c.id.to_string(),
                Item::Skill { id, .. } => id.clone(),
            };
            let ranked = commands::rank(
                items,
                &s.query,
                &model.recent,
                |i| match i {
                    Item::Command(c) => c.id,
                    Item::Skill { id, .. } => id,
                },
                |i| match i {
                    Item::Command(c) => c.name,
                    Item::Skill { name, .. } => name,
                },
                |i| match i {
                    Item::Command(c) => c.title(),
                    Item::Skill { title, .. } => format!("{}: {title}", commands::AGENTS),
                },
            );
            let rows = ranked
                .into_iter()
                .map(|i| SwitcherRow {
                    id: id(&i),
                    title: match &i {
                        Item::Command(c) => c.name.to_string(),
                        Item::Skill { title, .. } => title.clone(),
                    },
                    subtitle: Some(match &i {
                        Item::Command(c) => c.category.to_string(),
                        Item::Skill { .. } => commands::AGENTS.to_string(),
                    }),
                    detail: match &i {
                        Item::Command(c) => model.keys.hotkeys(c.id).first().map(|k| keys::display(k)),
                        // A folder's skill says which folder.
                        Item::Skill { folder, .. } => Some(folder.clone()).filter(|f| !f.is_empty()),
                    },
                })
                .collect();
            (rows, None)
        }
        SwitcherKind::Prompt => {
            let query = s.query.trim();
            if query.is_empty() {
                (Vec::new(), Some("Describe the task, then press Return"))
            } else {
                let folder = agents::folder_of(model, s.window);
                let place = if folder.is_empty() { model.vault.as_ref().map(|v| v.name.clone()) } else { Some(folder) };
                let row = SwitcherRow {
                    id: "agent.ask".into(),
                    title: query.lines().next().unwrap_or(query).to_string(),
                    subtitle: Some("Ask Agent".into()),
                    detail: place,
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
    if let Some(s) = model.switcher.as_mut() {
        if *s.rows != rows {
            s.rows = Arc::new(rows);
        }
        s.empty = empty;
        s.selected = s.selected.min(s.rows.len().saturating_sub(1));
    }
}

fn confirm(model: &mut Model, index: Option<usize>, new_window: bool, out: &mut Out) {
    let Some(s) = model.switcher.take() else { return };
    let row = s.rows.get(index.unwrap_or(s.selected)).cloned();
    let window = s.window.filter(|w| windows::index_of(model, *w).is_some()).unwrap_or_else(|| windows::ensure_window(model));
    match (s.kind, row) {
        (SwitcherKind::Notes, Some(row)) => windows::open(model, window, &row.id, OpenHow::new_window(new_window), out),
        (SwitcherKind::Notes, None) if !s.query.trim().is_empty() => files::open_link(model, window, &s.query, new_window, out),
        (SwitcherKind::Prompt, _) => {
            let prompt = s.query.trim().to_string();
            if prompt.is_empty() {
                // Nothing to ask yet: it stays.
                model.switcher = Some(s);
                return;
            }
            model.focus = s.origin;
            let note = windows::note_path(model, window);
            let folder = agents::folder_of(model, Some(window));
            agents::start(model, Some(folder), None, Some(prompt), note, out);
        }
        (SwitcherKind::Commands, Some(row)) if agents::skill_command(&row.id).is_some() => {
            model.focus = s.origin;
            commands::run(model, &row.id, Source::Palette, out);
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
