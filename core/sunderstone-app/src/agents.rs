//! Agents in folders: what an agent started in a vault folder gets (the
//! rules files and skills of that folder and the folders above it), asking
//! one in the Claude app, and the runs in the background.
//!
//! Discovery. Walking up from a folder to the vault's root, every folder
//! may hold rules (`AGENTS.md`, `CLAUDE.md`, any case: visible notes, so
//! the vault index knows them) and skills (`.claude/skills/<name>/SKILL.md`
//! in the Agent Skills format: YAML frontmatter with `name` and
//! `description`). Skills are hidden from the vault scan, so the panes'
//! scan (`FsOp::ScanPanes`) lists them too; their files are read when
//! their stamps move, and the watcher reports them (`.claude`, its
//! `skills` folder, the skill folders and their `SKILL.md`). A window's
//! [`AgentContext`] is its note's folder chain with the rules present and
//! the skills available, a folder's skill hiding one of the same name
//! above it. The palette lists each available skill as "Skill: <name>"
//! (category "Agents", command id `agent.skill:<name>`).
//!
//! Asking. Sunderstone has no chat of its own: Ask Agent… (⌘J, or a folder's
//! Ask Agent Here…), a skill's palette entry or Run Skill, and a
//! `sunderstone://agent` link open a new session of Claude Code in the Claude
//! app ([`ask`]: `claude://code/new`), in the note's folder (or the one
//! given), its composer holding the note (`@<file>`) and the skill to use,
//! for the user to send. The app asks whether to trust the folder.
//!
//! Runs in the background. `Event::Agent(AgentInput::Start)` (Shortcuts,
//! the API's `agent.ask`, scripts) starts one in a folder (the active
//! note's unless given), with nothing shown while it works. The program
//! and arguments come from the `agent_command` setting (Claude Code by
//! default; see [`DEFAULT_COMMAND`]) and run as `AgentOp::Start`; the lines
//! it writes are read here ([`stream`]) into steps (what it said, the
//! tools it called), the files it changed (from its edit tools, and,
//! loosely, what the watcher or an open note saw change while it ran) and
//! its result. What it asks permission for comes as an approval (the
//! shell's sheet). When it ends, a notification says how (and a notice,
//! in front); a click opens its session in the Claude app
//! ([`resume_url`]). The last [`KEEP`] runs that ended are kept (running
//! ones always), for the API and Shortcuts.

pub mod stream;

use std::collections::{BTreeMap, HashMap, VecDeque};
use std::sync::Arc;

use crate::capabilities::*;
use crate::ids::RunId;
use crate::index::VaultIndex;
use crate::model::{Model, Reply};
use crate::paths::{self, extension, file_name, has_hidden_component, is_hidden, parent};
use crate::{Out, bridge, notes, notices, panes, switcher, windows};

use self::stream::{Outcome, StreamEvent};

/// Where a folder keeps its skills.
pub const SKILLS_DIR: &str = ".claude/skills";
/// A skill's file in its folder.
pub const SKILL_FILE: &str = "SKILL.md";
/// The rules files agents read in each folder, in this order.
pub const RULES_FILES: [&str; 2] = ["AGENTS.md", "CLAUDE.md"];
/// Command ids of skills (`agent.skill:day-picture`).
pub const SKILL_COMMAND: &str = "agent.skill:";
/// Finished runs kept (running ones are always kept).
pub const KEEP: usize = 5;
/// After a run ends, changes the watcher reports still count as its own
/// for this long (they arrive a little after the program exits).
pub const SETTLE_MS: u64 = 1500;
/// Lines of standard error kept per run (the last ones).
const STDERR_KEEP: usize = 20;
/// The SF Symbol of runs' notices.
pub const RUN_ICON: &str = "sparkles";
/// A new Claude Code session in the Claude app (`folder`, `q`: its
/// composer's text, sent by the user).
pub const CLAUDE_NEW: &str = "claude://code/new";
/// A Claude Code session started elsewhere, opened in the Claude app
/// (`session`). The app's own link, not in its documentation (which has
/// `claude --desktop --resume <session>` instead).
pub const CLAUDE_RESUME: &str = "claude://resume";

/// The permission modes a run may start in (Claude Code's
/// `--permission-mode`; the `agent_permission_mode` setting, filled in as
/// `{permission_mode}`), the default first.
pub const PERMISSION_MODES: [&str; 5] = ["acceptEdits", "manual", "auto", "plan", "bypassPermissions"];
pub const DEFAULT_PERMISSION_MODE: &str = PERMISSION_MODES[0];

/// The default `agent_command`: Claude Code in print mode, streaming JSON,
/// with Sunderstone's context appended to its system prompt, in the permission
/// mode the user chose (editing files without asking unless they chose
/// otherwise), with Sunderstone's MCP server (`sunderstone mcp`, see
/// [`crate::bridge`]) and its permission prompt: whatever would ask asks
/// the user in Sunderstone (without the bridge, or a shell that can't ask,
/// those two pairs are left out and the rest is turned down).
/// `{prompt}`, `{system}`, `{cwd}`, `{permission_mode}` and `{mcp_config}`
/// (also `{vault}`, `{note}`, `{skill}`) are filled in per run.
pub const DEFAULT_COMMAND: [&str; 14] = [
    "claude",
    "-p",
    "{prompt}",
    "--output-format",
    "stream-json",
    "--verbose",
    "--append-system-prompt",
    "{system}",
    "--permission-mode",
    "{permission_mode}",
    "--mcp-config",
    "{mcp_config}",
    "--permission-prompt-tool",
    crate::bridge::APPROVE_TOOL,
];

/// `args` without what needs the bridge when it isn't there: a
/// `--mcp-config` whose file is unknown (an empty value), and Sunderstone's
/// `--permission-prompt-tool` without its server (`mcp`) or a shell that
/// asks (`approvals`).
pub fn without_unavailable(args: Vec<String>, mcp: bool, approvals: bool) -> Vec<String> {
    let mut out = Vec::with_capacity(args.len());
    let mut i = 0;
    while i < args.len() {
        let next = args.get(i + 1);
        let drop = match args[i].as_str() {
            "--mcp-config" => next.is_some_and(|n| n.is_empty()),
            "--permission-prompt-tool" => !(mcp && approvals) && next.is_some_and(|n| n.starts_with("mcp__sunderstone__")),
            _ => false,
        };
        if drop {
            i += 2;
            continue;
        }
        out.push(args[i].clone());
        i += 1;
    }
    out
}

// ----- where skills are --------------------------------------------------------------

/// The folder (`""`: the vault) and name of a skill file:
/// `<folder>/.claude/skills/<name>/SKILL.md`, the folder and the name
/// visible.
pub fn skill_of(rel: &str) -> Option<(&str, &str)> {
    let dir = rel.strip_suffix(SKILL_FILE)?.strip_suffix('/')?;
    let name = file_name(dir);
    if name.is_empty() || is_hidden(name) {
        return None;
    }
    let skills = parent(dir);
    let folder = if skills == SKILLS_DIR { "" } else { skills.strip_suffix(SKILLS_DIR)?.strip_suffix('/')? };
    (folder.is_empty() || !has_hidden_component(folder)).then_some((folder, name))
}

/// A changed path discovery cares about: a skill file, or a `.claude`,
/// `.claude/skills` or skill folder of a visible folder (made, removed,
/// renamed).
pub fn is_skill_path(rel: &str) -> bool {
    if skill_of(rel).is_some() {
        return true;
    }
    let parts: Vec<&str> = rel.split('/').collect();
    let Some(at) = parts.iter().position(|p| is_hidden(p)) else { return false };
    if parts[at] != ".claude" {
        return false;
    }
    match &parts[at + 1..] {
        [] | ["skills"] => true,
        ["skills", name] => !is_hidden(name),
        _ => false,
    }
}

/// `folder/name` (`name` at the top).
fn child(folder: &str, name: &str) -> String {
    if folder.is_empty() { name.to_string() } else { format!("{folder}/{name}") }
}

/// The folders from the vault down to `folder`: `""`, `a`, `a/b`.
pub fn chain(folder: &str) -> Vec<String> {
    let mut out = vec![String::new()];
    let mut at = String::new();
    for part in folder.split('/').filter(|p| !p.is_empty()) {
        at = child(&at, part);
        out.push(at.clone());
    }
    out
}

// ----- what a skill says --------------------------------------------------------------

/// A skill of the vault.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Skill {
    /// Its frontmatter's `name`, else its folder's name.
    pub name: String,
    pub description: String,
    /// The vault folder that has it (`""`: the vault).
    pub folder: String,
    /// Vault-relative path of its `SKILL.md`.
    pub path: String,
}

fn unquote(s: &str) -> String {
    let s = s.trim();
    if s.len() >= 2 && s.starts_with('"') && s.ends_with('"') {
        return s[1..s.len() - 1].replace("\\\"", "\"").replace("\\n", "\n").replace("\\\\", "\\");
    }
    if s.len() >= 2 && s.starts_with('\'') && s.ends_with('\'') {
        return s[1..s.len() - 1].replace("''", "'");
    }
    s.to_string()
}

/// The `name` and `description` of a `SKILL.md`'s frontmatter: plain or
/// quoted scalars (continued on indented lines), or block scalars (`>`
/// folded, `|` literal).
pub fn skill_meta(text: &str) -> (Option<String>, Option<String>) {
    let text = text.strip_prefix('\u{feff}').unwrap_or(text);
    let mut lines = text.lines();
    if lines.next().map(str::trim_end) != Some("---") {
        return (None, None);
    }
    let body: Vec<&str> = lines.take_while(|l| !matches!(l.trim_end(), "---" | "...")).collect();
    let indented = |l: &str| l.starts_with([' ', '\t']);
    let value = |key: &str| -> Option<String> {
        let i = body.iter().position(|l| !indented(l) && l.split_once(':').is_some_and(|(k, _)| k.trim() == key))?;
        let first = body[i].split_once(':')?.1.trim();
        let more: Vec<&str> = body[i + 1..].iter().take_while(|l| l.trim().is_empty() || indented(l)).map(|l| l.trim()).collect();
        let fold = |parts: &[&str]| parts.iter().filter(|p| !p.is_empty()).copied().collect::<Vec<_>>().join(" ");
        let v = if first.starts_with('|') {
            more.join("\n").trim().to_string()
        } else if first.starts_with('>') {
            fold(&more)
        } else {
            let mut parts = vec![first];
            parts.extend(more);
            unquote(&fold(&parts))
        };
        let v = v.trim().to_string();
        (!v.is_empty()).then_some(v)
    };
    (value("name"), value("description"))
}

fn skill_from(path: &str, text: &str) -> Option<Skill> {
    let (folder, dir) = skill_of(path)?;
    let (name, description) = skill_meta(text);
    Some(Skill {
        name: name.unwrap_or_else(|| dir.to_string()),
        description: description.unwrap_or_default(),
        folder: folder.to_string(),
        path: path.to_string(),
    })
}

// ----- discovery -----------------------------------------------------------------------

/// A skill file of the vault, as last seen.
#[derive(Debug, Default)]
struct SkillFile {
    /// The stamp the last scan saw.
    seen: Option<Stamp>,
    /// The scan's stamp when the last read was asked for: what was read is
    /// at least that new.
    read: Option<Stamp>,
    asked: Option<Stamp>,
    skill: Option<Skill>,
    reading: bool,
    op: u64,
}

/// Agents of the open vault: its skills and the runs.
#[derive(Debug, Default)]
pub struct Agents {
    /// The vault's generation: answers for another are dropped.
    generation: u64,
    files: BTreeMap<String, SkillFile>,
    /// Every skill of the vault, by path.
    pub skills: Arc<Vec<Skill>>,
    /// Newest first.
    pub runs: Vec<Run>,
}

impl Agents {
    pub fn run(&self, id: RunId) -> Option<&Run> {
        self.runs.iter().find(|r| r.id == id)
    }

    fn run_mut(&mut self, id: RunId) -> Option<&mut Run> {
        self.runs.iter_mut().find(|r| r.id == id)
    }
}

/// The folders' rules, and the skills, an agent in `folder` gets.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct AgentContext {
    /// Where agents run (the note's folder; `""`: the vault).
    pub folder: String,
    /// From the vault down to `folder`, each with its rules files.
    pub folders: Vec<RulesFolder>,
    /// By name: those of `folder` and the folders above it, the nearest
    /// one of a name winning.
    pub skills: Vec<Skill>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct RulesFolder {
    /// Vault-relative (`""`: the vault).
    pub path: String,
    /// Vault-relative paths of the rules files in it (`AGENTS.md`, then
    /// `CLAUDE.md`).
    pub rules: Vec<String>,
}

/// What an agent run in `folder` gets.
pub fn context(index: &VaultIndex, skills: &[Skill], folder: &str) -> AgentContext {
    let folders = chain(folder);
    let mut by_name: BTreeMap<String, &Skill> = BTreeMap::new();
    for f in &folders {
        for s in skills.iter().filter(|s| s.folder == *f) {
            by_name.insert(s.name.clone(), s);
        }
    }
    let mut skills: Vec<Skill> = by_name.into_values().cloned().collect();
    skills.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()).then_with(|| a.name.cmp(&b.name)));
    AgentContext {
        folder: folders.last().cloned().unwrap_or_default(),
        folders: folders
            .iter()
            .map(|f| RulesFolder {
                path: f.clone(),
                rules: RULES_FILES.iter().filter_map(|name| index.file_any_case(&child(f, name)).map(str::to_string)).collect(),
            })
            .collect(),
        skills,
    }
}

/// The folder runs start in from window `window` (its note's; the vault
/// without one).
pub fn folder_of(model: &Model, window: Option<crate::ids::WindowId>) -> String {
    window.and_then(|w| windows::note_path(model, w)).map(|p| parent(&p).to_string()).unwrap_or_default()
}

/// The context of the active window.
pub fn active_context(model: &Model) -> AgentContext {
    match model.vault.as_ref() {
        Some(v) => context(&v.index, &model.agents.skills, &folder_of(model, model.active)),
        None => AgentContext::default(),
    }
}

/// Another vault opened: its skills are looked for (with its panes), and
/// the runs of the one before go (running ones are cancelled).
pub fn reset(model: &mut Model, out: &mut Out) {
    let generation = model.vault.as_ref().map_or(0, |v| v.generation);
    for r in model.agents.runs.iter().filter(|r| r.running()) {
        out.agent_cancel(r.id);
    }
    model.agents = Agents { generation, ..Agents::default() };
}

/// The panes' scan answered: the skill files among its entries.
pub fn scanned(model: &mut Model, generation: u64, entries: &[PaneEntry], out: &mut Out) {
    if generation != model.agents.generation {
        return;
    }
    let found: BTreeMap<&str, Stamp> = entries.iter().filter(|e| skill_of(&e.rel).is_some()).map(|e| (e.rel.as_str(), e.stamp)).collect();
    model.agents.files.retain(|p, _| found.contains_key(p.as_str()));
    for (path, stamp) in found {
        model.agents.files.entry(path.to_string()).or_default().seen = Some(stamp);
    }
    kick(model, out);
    rebuild(model);
}

/// Reads the skill files that are new or changed.
fn kick(model: &mut Model, out: &mut Out) {
    let Some(root) = model.vault.as_ref().map(|v| v.root.clone()) else { return };
    let generation = model.agents.generation;
    for (path, f) in model.agents.files.iter_mut() {
        if f.reading || (f.read.is_some() && f.read == f.seen) {
            continue;
        }
        f.reading = true;
        f.asked = f.seen;
        f.op += 1;
        let (op, path) = (f.op, path.clone());
        out.fs(FsOp::Read { path: paths::join(&root, &path) }, move |o| Reply::Agents(AgentsReply::Skill { generation, path, op, out: o }));
    }
}

/// The skills as the files say now; the palette follows.
fn rebuild(model: &mut Model) {
    let skills: Vec<Skill> = model.agents.files.values().filter_map(|f| f.skill.clone()).collect();
    if *model.agents.skills != skills {
        model.agents.skills = Arc::new(skills);
        switcher::refresh(model);
    }
}

fn skill_read(model: &mut Model, generation: u64, path: String, op: u64, answer: FsOutput, out: &mut Out) {
    if generation != model.agents.generation {
        return;
    }
    let Some(f) = model.agents.files.get_mut(&path).filter(|f| f.op == op) else { return };
    f.reading = false;
    match answer {
        FsOutput::Read(file) => {
            f.skill = skill_from(&path, &file.text);
            f.read = f.asked.or(Some(file.stamp));
        }
        FsOutput::NotFound => {
            model.agents.files.remove(&path);
        }
        // Unreadable: not a skill until it changes.
        _ => {
            f.skill = None;
            f.read = f.asked;
        }
    }
    kick(model, out);
    rebuild(model);
}

/// The watcher saw `changed` (vault-relative): skills are looked for again
/// if any is theirs; what the runs under way changed is noted.
///
/// The watcher's news can come late (FSEvents takes its time, more so on a
/// busy Mac): a file written just before a run started may be reported
/// while it runs. So each file is looked at first, and counts only for the
/// runs it changed after they started ([`Run::changed_before_start`]).
pub fn watched(model: &mut Model, changed: &[String], out: &mut Out) {
    if changed.iter().any(|p| is_skill_path(p)) {
        panes::rescan(model, out);
    }
    let runs = attributing(model);
    if runs.is_empty() {
        return;
    }
    let Some((root, index)) = model.vault.as_ref().map(|v| (v.root.clone(), v.index.clone())) else { return };
    for p in changed {
        // Open notes say themselves when the disk changed under them
        // (`changed_on_disk`); our own saves don't count.
        let open = model.notes.iter().any(|n| n.root == root && n.path == *p && !n.discarded);
        let file = index.has_file(p) || (!index.has_folder(p) && !extension(file_name(p)).is_empty());
        if !open && file && !has_hidden_component(p) {
            let (path, runs) = (p.clone(), runs.clone());
            out.fs(FsOp::Stat { path: paths::join(&root, p) }, move |o| Reply::Agents(AgentsReply::Changed { path, runs, out: o }));
        }
    }
}

/// The note at `path` changed on disk, not by us, at `changed_ns` (its
/// status-change time, when known): runs under way changed it.
pub fn changed_on_disk(model: &mut Model, path: &str, changed_ns: Option<i128>) {
    let runs = attributing(model);
    attribute(model, path, &runs, changed_ns);
}

/// The runs that changes seen on disk count for now.
fn attributing(model: &Model) -> Vec<RunId> {
    model.agents.runs.iter().filter(|r| r.attributes()).map(|r| r.id).collect()
}

/// `path` changed (at `changed_ns`, when known): one of `runs` did it,
/// unless that was before it started. A file that is gone by the time it
/// is looked at counts: when it went can't be told.
fn attribute(model: &mut Model, path: &str, runs: &[RunId], changed_ns: Option<i128>) {
    for r in model.agents.runs.iter_mut().filter(|r| runs.contains(&r.id)) {
        if changed_ns.is_some_and(|ns| r.changed_before_start(ns)) {
            continue;
        }
        if r.add_changed(path.to_string()) {
            r.touch();
        }
    }
}

// ----- runs -------------------------------------------------------------------------------

#[derive(Clone, Debug, PartialEq)]
pub enum RunState {
    /// Asked for; the program isn't running yet.
    Starting,
    Running,
    /// It ended: `ok` unless its result says it failed.
    Done { ok: bool },
    Failed { message: String },
    Cancelled,
}

/// One thing a run did.
#[derive(Clone, Debug, PartialEq)]
pub enum Step {
    /// What it said.
    Text(String),
    /// A tool it called (`name`), in a line: `Edit` / `daily/…/x.md`,
    /// `Bash:` / `git status`.
    Tool { id: Option<String>, name: String, label: String, detail: Option<String>, failed: bool },
}

#[derive(Debug)]
pub struct Run {
    pub id: RunId,
    /// The shell's number for the start that made it (`AgentInput::Start`),
    /// so a Shortcuts action can find its run and wait for its result.
    pub request: Option<u64>,
    /// "Run: <skill>" or "Run: <the prompt's first words>".
    pub title: String,
    /// Vault-relative (`""`: the vault).
    pub folder: String,
    /// The folder, absolute: the program's working directory.
    pub cwd: String,
    pub skill: Option<String>,
    pub prompt: Option<String>,
    /// The note that was active (vault-relative).
    pub note: Option<String>,
    /// When it was started, once the clock answered.
    pub started: Option<LocalTime>,
    pub state: RunState,
    /// Cancel was asked for: it is being stopped.
    pub cancelling: bool,
    pub pid: Option<u32>,
    pub session: Option<String>,
    pub model: Option<String>,
    pub steps: Vec<Step>,
    /// Files it changed: vault-relative, absolute outside the vault; in
    /// the order they first changed.
    pub changed: Vec<String>,
    pub result: Option<Outcome>,
    pub exit_code: Option<i32>,
    /// The last lines of its standard error.
    pub stderr: VecDeque<String>,
    /// Edit tool calls not answered yet: tool id → file.
    pending: HashMap<String, String>,
    /// The program waits for `mcp.json` to be written before it starts.
    waiting_start: Option<AgentOp>,
    /// Ended a moment ago: the watcher's news still counts as its own.
    settling: bool,
    /// Moves on every change of the run.
    pub rev: u64,
    vault_root: String,
}

impl Run {
    /// Starting or running.
    pub fn running(&self) -> bool {
        matches!(self.state, RunState::Starting | RunState::Running)
    }

    /// Changes seen on disk now count as its own.
    fn attributes(&self) -> bool {
        self.running() || self.settling
    }

    /// A file whose status-change time (`st_ctime`, which every write,
    /// rename and copy moves and nothing can set back, unlike the
    /// modification time `cp -p`, `mv` or `rsync -t` keep) is `ns` changed
    /// before this run started: not its doing. The start is the clock's
    /// before the program was spawned, so whatever the program changes is
    /// at or after it. A time of whole seconds may be a file system that
    /// keeps no more (HFS+, FAT, some network volumes), rounded down by up
    /// to two seconds. Not known before the clock answered: not before.
    fn changed_before_start(&self, ns: i128) -> bool {
        let Some(started) = self.started else { return false };
        let start = i128::from(started.unix_ms) * 1_000_000;
        let slack = if ns % 1_000_000_000 == 0 { 2_000_000_000 } else { 0 };
        ns + slack < start
    }

    /// `path` (as a tool gave it, or vault-relative) changed; false if it
    /// was known.
    fn add_changed(&mut self, path: String) -> bool {
        let path = if path.starts_with('/') { paths::to_rel(&self.vault_root, &path).unwrap_or(path) } else { path };
        if path.is_empty() || self.changed.contains(&path) {
            return false;
        }
        self.changed.push(path);
        true
    }

    /// It changed: the views follow.
    fn touch(&mut self) {
        self.rev += 1;
    }

    fn apply(&mut self, event: StreamEvent) {
        match event {
            StreamEvent::Init { session, model } => {
                self.session = session.or(self.session.take());
                self.model = model.or(self.model.take());
            }
            StreamEvent::Text { text, nested: false } => self.steps.push(Step::Text(text.trim().to_string())),
            StreamEvent::Text { nested: true, .. } | StreamEvent::Thinking { .. } => {}
            StreamEvent::ToolUse { id, name, input, .. } => {
                let summary = stream::summarize(&name, &input, &self.vault_root, &self.cwd);
                if let Some(file) = stream::edited_file(&name, &input) {
                    let abs = if file.starts_with('/') { file } else { paths::join(&self.cwd, &file) };
                    match &id {
                        Some(id) => {
                            self.pending.insert(id.clone(), abs);
                        }
                        None => {
                            self.add_changed(abs);
                        }
                    }
                }
                self.steps.push(Step::Tool { id, name, label: summary.label, detail: summary.detail, failed: false });
            }
            StreamEvent::ToolResult { id: Some(id), is_error } => {
                if let Some(Step::Tool { failed, .. }) =
                    self.steps.iter_mut().rev().find(|s| matches!(s, Step::Tool { id: Some(x), .. } if *x == id))
                {
                    *failed = is_error;
                }
                if let Some(file) = self.pending.remove(&id)
                    && !is_error
                {
                    self.add_changed(file);
                }
            }
            StreamEvent::ToolResult { id: None, .. } => {}
            StreamEvent::Result(outcome) => {
                if self.session.is_none() {
                    self.session = outcome.session.clone();
                }
                self.result = Some(outcome);
            }
        }
    }

    /// The program ended with `code`.
    fn exited(&mut self, code: Option<i32>) {
        self.exit_code = code;
        // Edits it made without hearing back: they may well be on disk.
        let mut pending: Vec<String> = self.pending.drain().map(|(_, f)| f).collect();
        pending.sort();
        for f in pending {
            self.add_changed(f);
        }
        let last_err = || self.stderr.iter().rev().find(|l| !l.trim().is_empty()).map(|l| l.trim().to_string());
        self.state = if self.cancelling {
            RunState::Cancelled
        } else {
            match (&self.result, code) {
                (Some(r), Some(0)) => RunState::Done { ok: !r.is_error },
                (Some(r), _) if r.is_error => RunState::Failed {
                    message: r
                        .text
                        .as_deref()
                        .map(|t| stream::first_line(t, 200))
                        .or_else(last_err)
                        .unwrap_or_else(|| r.subtype.clone().unwrap_or_else(|| "it failed".into())),
                },
                (_, Some(0)) => RunState::Done { ok: true },
                (_, Some(c)) => RunState::Failed { message: last_err().unwrap_or_else(|| format!("it exited with code {c}")) },
                (_, None) => RunState::Failed { message: last_err().unwrap_or_else(|| "it was stopped by a signal".into()) },
            }
        };
    }
}

// ----- titles and notifications ------------------------------------------------------------

/// "Run: <skill>", else "Run: <the prompt's first words>".
fn title(skill: Option<&str>, prompt: Option<&str>) -> String {
    if let Some(s) = skill {
        return format!("Run: {s}");
    }
    let line = prompt.unwrap_or("").trim().lines().next().unwrap_or("").trim();
    let words: Vec<&str> = line.split_whitespace().collect();
    let mut t = words.iter().take(6).copied().collect::<Vec<_>>().join(" ");
    let mut cut = words.len() > 6 || prompt.unwrap_or("").trim().lines().nth(1).is_some();
    if t.chars().count() > 40 {
        t = t.chars().take(40).collect::<String>().trim_end().to_string();
        cut = true;
    }
    if cut {
        t.push('…');
    }
    format!("Run: {t}")
}

/// What the notification of a run that ended says: (its bold line, the
/// text). `None` for one that was cancelled (whoever cancelled it knows).
pub fn ended_note(r: &Run) -> Option<(String, String)> {
    let what = r.title.strip_prefix("Run: ").unwrap_or(&r.title).to_string();
    let answer = || r.result.as_ref().and_then(|o| o.text.as_deref()).map(|t| stream::first_line(t, 200)).filter(|t| !t.is_empty());
    let body = match &r.state {
        RunState::Done { ok: true } => answer().unwrap_or_else(|| "Done".into()),
        RunState::Done { ok: false } => answer().map_or_else(|| "Finished with an error".into(), |a| format!("Finished with an error: {a}")),
        RunState::Failed { message } => format!("Failed: {message}"),
        RunState::Cancelled | RunState::Starting | RunState::Running => return None,
    };
    Some((what, body))
}

/// The link that opens session `session` in the Claude app.
pub fn resume_url(session: &str) -> String {
    format!("{CLAUDE_RESUME}?session={}", paths::percent_encode(session))
}

// ----- asking in the Claude app --------------------------------------------------------------

/// The Claude app's link for a new session of Claude Code in `cwd`
/// (absolute), its composer holding `text` (none: empty).
pub fn claude_url(cwd: &str, text: &str) -> String {
    let mut url = format!("{CLAUDE_NEW}?folder={}", paths::percent_encode(cwd));
    if !text.is_empty() {
        url.push_str("&q=");
        url.push_str(&paths::percent_encode(text));
    }
    url
}

/// A note as Claude Code's composer mentions a file: `@<name>`, in quotes
/// when it has spaces (`@"Weekly plan.md"`).
pub fn mention(name: &str) -> String {
    if name.chars().any(char::is_whitespace) { format!("@\"{name}\"") } else { format!("@{name}") }
}

/// What a new session's composer holds: the skill to use (with its file,
/// when known), what to do, then the note (and a space after it, to go on
/// typing); empty when there's none of them.
pub fn claude_text(skill: Option<&str>, file: Option<&str>, prompt: Option<&str>, note: Option<&str>) -> String {
    let mut parts = Vec::new();
    if let Some(k) = skill {
        parts.push(prompt_text(Some(k), file, None));
    }
    if let Some(p) = prompt {
        parts.push(p.to_string());
    }
    if let Some(n) = note {
        parts.push(format!("{} ", mention(n)));
    }
    parts.join("\n\n")
}

/// Ask Agent…, Run Skill, a skill's palette entry, an `sunderstone://agent`
/// link: a new session of Claude Code in the Claude app, in `folder`
/// (vault-relative or absolute; `None`: window `window`'s note's folder,
/// the note mentioned in its composer), with `skill` to use and `prompt`
/// in the composer for the user to send. The notes are saved first: the
/// agent reads them from disk.
pub fn ask(
    model: &mut Model,
    window: Option<crate::ids::WindowId>,
    folder: Option<String>,
    skill: Option<String>,
    prompt: Option<String>,
    out: &mut Out,
) {
    if !model.shell.agents {
        return notices::show(model, UNAVAILABLE, out);
    }
    let Some(vault) = model.vault.as_ref() else { return out.platform(PlatformOp::Beep) };
    let root = vault.root.clone();
    let note = window.and_then(|w| windows::note_path(model, w)).filter(|n| !n.is_empty());
    let (folder, note) = match folder {
        Some(f) => match vault.rel(f.trim()) {
            Some(r) if r.is_empty() || vault.is_folder(&r) => (r, None),
            _ => return notices::show(model, &format!("There’s no folder “{}” in the vault", f.trim()), out),
        },
        None => (note.as_deref().map(|n| parent(n).to_string()).unwrap_or_default(), note),
    };
    let skill = clean(skill);
    // The skill's own file: the app may not look for skills above the folder.
    let file = skill.as_deref().and_then(|k| {
        context(&vault.index, &model.agents.skills, &folder).skills.into_iter().find(|s| s.name == k).map(|s| paths::join(&root, &s.path))
    });
    let text = claude_text(skill.as_deref(), file.as_deref(), clean(prompt).as_deref(), note.as_deref().map(file_name));
    notes::save_all(model, out);
    out.platform(PlatformOp::OpenUrl(claude_url(&paths::join(&root, &folder), &text)));
}

// ----- starting and cancelling -----------------------------------------------------------------

/// What `Event::Agent` asks.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AgentInput {
    /// Ask Agent… ([`ask`]): a new session in the Claude app, in `folder`
    /// (vault-relative or absolute; `None`: the active note's folder),
    /// with `skill` to use.
    Ask { folder: Option<String>, skill: Option<String> },
    /// Start a run in `folder` (vault-relative or absolute; `None`: the
    /// active note's folder) with a skill, a prompt or both; `note` is the
    /// note it is about (`None`: the active one). With `request` (the
    /// shell's number), the run carries it, and a start that can't run
    /// (no vault, nothing asked, no such folder) still makes a run, failed
    /// with the reason, instead of a beep or a notice.
    Start { folder: Option<String>, skill: Option<String>, prompt: Option<String>, note: Option<String>, request: Option<u64> },
    /// Stop a run under way.
    Cancel(RunId),
}

pub fn input(model: &mut Model, input: AgentInput, out: &mut Out) {
    match input {
        AgentInput::Ask { folder, skill } => ask(model, model.active, folder, skill, None, out),
        AgentInput::Start { folder, skill, prompt, note, request } => start_for(model, request, folder, skill, prompt, note, out),
        AgentInput::Cancel(run) => cancel(model, run, out),
    }
}

/// Sunderstone's context for the agent (`{system}`).
pub fn system_prompt(root: &str, cwd: &str, note: Option<&str>) -> String {
    let mut s = format!(
        "You were started from Sunderstone, the app the user views and edits their notes in. Their vault (a folder of Markdown notes) is {root}; you run in {cwd}."
    );
    if let Some(n) = note {
        s.push_str(&format!(" The user is looking at the note {n}."));
    }
    s.push_str(
        " Notes link each other with [[wiki links]] by name; change notes in place and keep their frontmatter. \
Sunderstone shows panes beside the note: the Markdown files in a .sunderstone/panes folder (the vault's, everywhere; a folder's, while a note in that folder is open). \
A pane's frontmatter may set title, pinned (true or false), order (a number) and icon (an SF Symbol name). \
A line that is only ![[note#^block-id]], ![[note#Heading]] or ![[note]] shows that part of the note live, and edits there go into the note; \
a block id is a ^id at the end of a list item or paragraph.",
    );
    s
}

/// `arg` with `{key}` placeholders filled from `vars` in one pass (a value
/// that holds a placeholder isn't filled again); unknown ones stay.
pub fn expand(arg: &str, vars: &[(&str, &str)]) -> String {
    let mut out = String::with_capacity(arg.len());
    let mut rest = arg;
    while let Some(open) = rest.find('{') {
        out.push_str(&rest[..open]);
        let after = &rest[open + 1..];
        match after.find('}').and_then(|close| vars.iter().find(|(k, _)| *k == &after[..close]).map(|(_, v)| (close, v))) {
            Some((close, value)) => {
                out.push_str(value);
                rest = &after[close + 1..];
            }
            None => {
                out.push('{');
                rest = after;
            }
        }
    }
    out.push_str(rest);
    out
}

/// `args` without Sunderstone's MCP server (`--mcp-config <config>`) and its
/// permission prompt tool.
pub fn without_bridge(args: Vec<String>, config: &str) -> Vec<String> {
    let mut out = Vec::with_capacity(args.len());
    let mut i = 0;
    while i < args.len() {
        let next = args.get(i + 1).map(String::as_str);
        let ours = match args[i].as_str() {
            "--mcp-config" => next == Some(config),
            "--permission-prompt-tool" => next.is_some_and(|n| n.starts_with("mcp__sunderstone__")),
            _ => false,
        };
        if ours {
            i += 2;
            continue;
        }
        out.push(args[i].clone());
        i += 1;
    }
    out
}

/// The prompt the program gets: the user's, after the skill to use (with
/// its file, when known: an agent may not look for skills above the
/// folder it runs in).
pub fn prompt_text(skill: Option<&str>, file: Option<&str>, prompt: Option<&str>) -> String {
    let skill = skill.map(|s| match file {
        Some(f) => format!("Use the “{s}” skill ({f})."),
        None => format!("Use the “{s}” skill."),
    });
    match (skill, prompt) {
        (Some(s), Some(p)) => format!("{s}\n\n{p}"),
        (Some(s), None) => s,
        (None, Some(p)) => p.to_string(),
        (None, None) => String::new(),
    }
}

fn clean(s: Option<String>) -> Option<String> {
    s.map(|s| s.trim().to_string()).filter(|s| !s.is_empty())
}

pub fn start(model: &mut Model, folder: Option<String>, skill: Option<String>, prompt: Option<String>, note: Option<String>, out: &mut Out) {
    start_for(model, None, folder, skill, prompt, note, out);
}

/// A start the shell numbered (`request`), or not.
pub fn start_for(
    model: &mut Model,
    request: Option<u64>,
    folder: Option<String>,
    skill: Option<String>,
    prompt: Option<String>,
    note: Option<String>,
    out: &mut Out,
) {
    let (skill, prompt) = (clean(skill), clean(prompt));
    if !model.shell.agents {
        return refuse(model, request, skill, prompt, Refusal::Unavailable, out);
    }
    let Some(vault) = model.vault.as_ref() else { return refuse(model, request, skill, prompt, Refusal::NoVault, out) };
    if skill.is_none() && prompt.is_none() {
        return refuse(model, request, skill, prompt, Refusal::NothingAsked, out);
    }
    let root = vault.root.clone();
    let note = match note {
        Some(n) => vault.rel(&n).filter(|n| !n.is_empty()),
        None => windows::active_path(model),
    };
    let folder = match folder {
        Some(f) => match vault.rel(&f) {
            Some(f) if f.is_empty() || vault.is_folder(&f) => f,
            _ => return refuse(model, request, skill, prompt, Refusal::NoFolder(f), out),
        },
        None => note.as_deref().map(|n| parent(n).to_string()).unwrap_or_default(),
    };
    let cwd = paths::join(&root, &folder);
    // The skill's own file, for an agent that doesn't look above its folder.
    let skill_file = skill.as_deref().and_then(|k| {
        context(&vault.index, &model.agents.skills, &folder).skills.into_iter().find(|s| s.name == k).map(|s| paths::join(&root, &s.path))
    });
    let run = new_run(model, request, skill, prompt, note, folder, cwd, root);
    let id = run.id;
    add(model, run);
    let Some(r) = model.agents.run(id) else { return };
    let text = prompt_text(r.skill.as_deref(), skill_file.as_deref(), r.prompt.as_deref());
    launch(model, id, &text, out);
}

/// Starts run `id`'s program with `text` (the prompt it gets).
fn launch(model: &mut Model, id: RunId, text: &str, out: &mut Out) {
    let Some(r) = model.agents.run(id) else { return };
    let (root, cwd, skill) = (r.vault_root.clone(), r.cwd.clone(), r.skill.clone());
    let note_abs = r.note.as_deref().map(|n| paths::join(&root, n));
    let mcp = bridge::mcp_setup(model, &root);
    let mut system = system_prompt(&root, &cwd, note_abs.as_deref());
    if mcp.is_some() {
        system.push_str(&bridge::system_hint());
    }
    let vars = [
        ("prompt", text),
        ("system", system.as_str()),
        ("cwd", cwd.as_str()),
        ("vault", root.as_str()),
        ("note", note_abs.as_deref().unwrap_or("")),
        ("skill", skill.as_deref().unwrap_or("")),
        ("permission_mode", model.settings.agent_permission_mode.as_str()),
        ("mcp_config", mcp.as_ref().map_or("", |m| m.config.as_str())),
    ];
    let template = model.settings.agent_command();
    let mut args = template.iter().map(|a| expand(a, &vars));
    let program = args.next().map(|p| p.trim().to_string()).filter(|p| !p.is_empty());
    let args = without_unavailable(args.collect(), mcp.is_some(), mcp.as_ref().is_some_and(|m| m.approvals));

    let Some(program) = program else {
        if let Some(r) = model.agents.run_mut(id) {
            r.state = RunState::Failed { message: "the agent_command setting names no program".into() };
            r.touch();
        }
        return ended(model, id, out);
    };
    // The agent reads the notes from disk: what the core has goes there first.
    notes::save_all(model, out);
    out.time(TimeOp::Now, move |o| Reply::Agents(AgentsReply::Now { run: id, out: o }));
    let mut env = vec![("SUNDERSTONE_VAULT".to_string(), root.clone()), ("SUNDERSTONE_RUN".to_string(), id.0.to_string())];
    if let Some(n) = note_abs {
        env.push(("SUNDERSTONE_NOTE".into(), n));
    }
    if let Some(socket) = bridge::socket(model) {
        env.push(("SUNDERSTONE_SOCKET".into(), socket));
    }
    // The agent can call `sunderstone <group> <verb>` as well as its MCP tools.
    let path_first: Vec<String> =
        bridge::helper(model).map(|h| paths::parent(&h).to_string()).filter(|d| !d.is_empty()).into_iter().collect();
    let op = AgentOp::Start { run: id.0, cwd, program, args, env, path_first };
    match mcp {
        // How it reaches Sunderstone goes on disk first.
        Some(m) => {
            if let Some(r) = model.agents.run_mut(id) {
                r.waiting_start = Some(op);
            }
            out.store(StoreOp::Save(StoreFile::Mcp, m.json), move |o| Reply::Agents(AgentsReply::Configured { run: id, out: o }));
        }
        None => out.agent_start(id, op),
    }
}

// ----- making skills -----------------------------------------------------------------------

/// A skill's name as its folder and frontmatter have it: lowercase ASCII
/// letters, digits and hyphens (Cyrillic spelled in Latin letters), at most
/// 64 characters: “Sort the Day” → `sort-the-day`, «Разбор дня» →
/// `razbor-dnya`.
pub fn skill_slug(name: &str) -> String {
    let mut out = String::new();
    for c in name.trim().chars().flat_map(char::to_lowercase) {
        let latin = match c {
            'a'..='z' | '0'..='9' => c.to_string(),
            'а' => "a".into(), 'б' => "b".into(), 'в' => "v".into(), 'г' => "g".into(), 'д' => "d".into(),
            'е' | 'э' => "e".into(), 'ё' => "yo".into(), 'ж' => "zh".into(), 'з' => "z".into(), 'и' => "i".into(),
            'й' => "y".into(), 'к' => "k".into(), 'л' => "l".into(), 'м' => "m".into(), 'н' => "n".into(),
            'о' => "o".into(), 'п' => "p".into(), 'р' => "r".into(), 'с' => "s".into(), 'т' => "t".into(),
            'у' => "u".into(), 'ф' => "f".into(), 'х' => "kh".into(), 'ц' => "ts".into(), 'ч' => "ch".into(),
            'ш' => "sh".into(), 'щ' => "shch".into(), 'ы' => "y".into(), 'ю' => "yu".into(), 'я' => "ya".into(),
            'ъ' | 'ь' => String::new(),
            _ if c.is_alphanumeric() => String::new(),
            _ => "-".into(),
        };
        for l in latin.chars() {
            if l == '-' && (out.is_empty() || out.ends_with('-')) {
                continue;
            }
            out.push(l);
        }
    }
    let mut out = out.trim_end_matches('-').to_string();
    if out.len() > 64 {
        out.truncate(64);
        out = out.trim_end_matches('-').to_string();
    }
    out
}

/// A new skill's `SKILL.md`: its name, an empty description to write, and
/// a heading with the name as typed.
pub fn skill_template(slug: &str, title: &str) -> String {
    format!("---\nname: {slug}\ndescription: \n---\n# {}\n\nWhat to do, step by step.\n", title.trim())
}

/// New Skill…: `<folder>/.claude/skills/<slug>/SKILL.md` made from the
/// template and opened in window `window`, the caret at its description
/// (one that is there already just opens).
pub fn new_skill(model: &mut Model, window: crate::ids::WindowId, folder: &str, name: &str, out: &mut Out) {
    let slug = skill_slug(name);
    let Some(vault) = model.vault.as_ref() else { return };
    if slug.is_empty() {
        return out.platform(PlatformOp::Beep);
    }
    let path = format!("{}/{slug}/{SKILL_FILE}", child(folder, SKILLS_DIR));
    if model.agents.skills.iter().any(|s| s.path == path) || model.agents.files.contains_key(&path) {
        return windows::open(model, window, &path, windows::OpenHow::default(), out);
    }
    let abs = vault.abs(&path);
    let text = skill_template(&slug, name);
    let caret = paths::utf16_len(text.split('\n').take(3).collect::<Vec<_>>().join("\n").as_str()) as u32;
    out.fs(FsOp::Put { path: abs, text }, move |o| Reply::Agents(AgentsReply::SkillMade { window, path, caret, out: o }));
}

/// What a start says where agents don't run (`ShellInfo::agents`).
pub const UNAVAILABLE: &str = "Agents run in Sunderstone on the Mac";

/// Why a run couldn't start.
enum Refusal {
    /// This shell runs no agents (iOS).
    Unavailable,
    NoVault,
    NothingAsked,
    NoFolder(String),
}

/// A start that can't run: a beep (a notice for a folder that isn't
/// there), or, for a numbered start, a run that failed with the reason.
fn refuse(model: &mut Model, request: Option<u64>, skill: Option<String>, prompt: Option<String>, why: Refusal, out: &mut Out) {
    let message = match &why {
        Refusal::Unavailable => UNAVAILABLE.to_string(),
        Refusal::NoVault => crate::plugins::daily::capture::NO_VAULT.to_string(),
        Refusal::NothingAsked => "Say what the agent should do: a prompt or a skill".to_string(),
        Refusal::NoFolder(f) => format!("There’s no folder “{f}” in the vault"),
    };
    if request.is_none() {
        return match why {
            Refusal::NoFolder(_) | Refusal::Unavailable => notices::show(model, &message, out),
            _ => out.platform(PlatformOp::Beep),
        };
    }
    let root = model.vault.as_ref().map(|v| v.root.clone()).unwrap_or_default();
    let mut run = new_run(model, request, skill, prompt, None, String::new(), root.clone(), root);
    run.state = RunState::Failed { message };
    add(model, run);
}

/// A run, not started yet.
#[allow(clippy::too_many_arguments)]
fn new_run(
    model: &mut Model,
    request: Option<u64>,
    skill: Option<String>,
    prompt: Option<String>,
    note: Option<String>,
    folder: String,
    cwd: String,
    root: String,
) -> Run {
    Run {
        id: model.ids.run(),
        request,
        title: title(skill.as_deref(), prompt.as_deref()),
        folder,
        cwd,
        skill,
        prompt,
        note,
        started: None,
        state: RunState::Starting,
        cancelling: false,
        pid: None,
        session: None,
        model: None,
        steps: Vec::new(),
        changed: Vec::new(),
        result: None,
        exit_code: None,
        stderr: VecDeque::new(),
        pending: HashMap::new(),
        waiting_start: None,
        settling: false,
        rev: 0,
        vault_root: root,
    }
}

/// A new run first.
fn add(model: &mut Model, run: Run) {
    model.agents.runs.insert(0, run);
    trim(&mut model.agents.runs);
}

/// Finished runs past [`KEEP`] go, the oldest first.
fn trim(runs: &mut Vec<Run>) {
    let finished = |r: &Run| !r.running();
    while runs.iter().filter(|r| finished(r)).count() > KEEP {
        let Some(at) = runs.iter().rposition(finished) else { break };
        runs.remove(at);
    }
}

pub fn cancel(model: &mut Model, id: RunId, out: &mut Out) {
    let Some(r) = model.agents.run_mut(id) else { return };
    if !r.running() || r.cancelling {
        return;
    }
    r.cancelling = true;
    r.touch();
    out.agent_cancel(id);
}

/// Run `id` ended: what it asked is denied, the oldest finished runs go,
/// and a notification says how it went (a notice too, for an Sunderstone in
/// front), its click opening the session in the Claude app.
fn ended(model: &mut Model, id: RunId, out: &mut Out) {
    let note = model.agents.run(id).and_then(|r| ended_note(r).map(|(title, body)| (title, body, r.session.as_deref().map(resume_url))));
    trim(&mut model.agents.runs);
    bridge::run_ended(model, id, out);
    if let Some((title, body, open)) = note {
        notices::show_with(model, &format!("{title}: {body}"), Some(RUN_ICON), 8000, out);
        out.platform(PlatformOp::Notify { title: Some(title), body, open });
    }
}

// ----- answers ---------------------------------------------------------------------------------

#[derive(Debug)]
pub enum AgentsReply {
    /// A skill file read.
    Skill { generation: u64, path: String, op: u64, out: FsOutput },
    /// What run `run` did.
    Run { run: RunId, event: AgentEvent },
    /// The time run `run` started.
    Now { run: RunId, out: TimeOutput },
    /// Run `run` ended a while ago.
    Settled { run: RunId },
    /// Run `run`'s `mcp.json` was written: it can start.
    Configured { run: RunId, out: StoreOutput },
    /// A file the watcher reported while `runs` attributed changes, looked
    /// at (`Stat`): when it changed.
    Changed { path: String, runs: Vec<RunId>, out: FsOutput },
    /// New Skill… wrote `path`: it opens in `window`, the caret at `caret`.
    SkillMade { window: crate::ids::WindowId, path: String, caret: u32, out: FsOutput },
}

pub fn reply(model: &mut Model, reply: AgentsReply, out: &mut Out) {
    match reply {
        AgentsReply::Skill { generation, path, op, out: answer } => skill_read(model, generation, path, op, answer, out),
        AgentsReply::Run { run, event } => {
            let Some(r) = model.agents.run_mut(run) else { return };
            if !r.running() {
                return;
            }
            match event {
                AgentEvent::Started { pid } => {
                    r.pid = Some(pid);
                    r.state = RunState::Running;
                }
                AgentEvent::Line(line) => {
                    let events = stream::parse(&line);
                    if events.is_empty() {
                        return;
                    }
                    for e in events {
                        r.apply(e);
                    }
                }
                AgentEvent::Stderr(line) => {
                    r.stderr.push_back(line);
                    while r.stderr.len() > STDERR_KEEP {
                        r.stderr.pop_front();
                    }
                }
                AgentEvent::Exited { code } => {
                    r.exited(code);
                    r.settling = true;
                    out.time(TimeOp::Sleep { ms: SETTLE_MS }, move |_| Reply::Agents(AgentsReply::Settled { run }));
                }
                AgentEvent::Failed(message) => {
                    r.state = if r.cancelling { RunState::Cancelled } else { RunState::Failed { message } };
                }
            }
            r.touch();
            if !r.running() {
                ended(model, run, out);
            }
        }
        AgentsReply::Now { run, out: answer } => {
            if let (Some(r), TimeOutput::Now(t)) = (model.agents.run_mut(run), answer) {
                r.started = Some(t);
                r.rev += 1;
            }
        }
        AgentsReply::Changed { path, runs, out: answer } => {
            let changed_ns = match answer {
                FsOutput::Stat(stamp) => Some(stamp.ctime_ns),
                _ => None,
            };
            attribute(model, &path, &runs, changed_ns);
        }
        AgentsReply::SkillMade { window, path, caret, out: answer } => {
            if let FsOutput::Failed(e) = answer {
                return notices::show(model, &format!("Couldn’t make the skill: {e}"), out);
            }
            let window = if windows::index_of(model, window).is_some() { window } else { windows::ensure_window(model) };
            // The watcher tells discovery about it.
            windows::open(model, window, &path, windows::OpenHow { caret: Some(caret), ..windows::OpenHow::default() }, out);
        }
        AgentsReply::Settled { run } => {
            if let Some(r) = model.agents.run_mut(run) {
                r.settling = false;
            }
        }
        AgentsReply::Configured { run, out: answer } => {
            let ours = model.bridge.info.as_ref().map(|i| i.mcp_config.clone()).unwrap_or_default();
            let Some(r) = model.agents.run_mut(run) else { return };
            let Some(mut op) = r.waiting_start.take() else { return };
            if r.cancelling {
                r.state = RunState::Cancelled;
                r.touch();
                return ended(model, run, out);
            }
            if !matches!(answer, StoreOutput::Saved)
                && let AgentOp::Start { args, .. } = &mut op
            {
                // No config file: the run goes without Sunderstone's server.
                *args = without_bridge(std::mem::take(args), &ours);
            }
            out.agent_start(run, op);
        }
    }
}

/// A run's id from its command (`agent.skill:<name>`): the skill's name.
pub fn skill_command(id: &str) -> Option<&str> {
    id.strip_prefix(SKILL_COMMAND).filter(|s| !s.trim().is_empty())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn skills_and_their_folders() {
        assert_eq!(skill_of(".claude/skills/day-picture/SKILL.md"), Some(("", "day-picture")));
        assert_eq!(skill_of("job/X/.claude/skills/review/SKILL.md"), Some(("job/X", "review")));
        assert_eq!(skill_of(".claude/skills/.hidden/SKILL.md"), None);
        assert_eq!(skill_of(".claude/skills/SKILL.md"), None);
        assert_eq!(skill_of(".claude/skills/a/b/SKILL.md"), None);
        assert_eq!(skill_of(".claude/skills/a/skill.md"), None);
        assert_eq!(skill_of(".git/.claude/skills/a/SKILL.md"), None);
        assert_eq!(skill_of("notes/SKILL.md"), None);
        assert!(is_skill_path(".claude"));
        assert!(is_skill_path("job/.claude/skills"));
        assert!(is_skill_path("job/.claude/skills/review"));
        assert!(is_skill_path("job/.claude/skills/review/SKILL.md"));
        assert!(!is_skill_path("job/.claude/settings.json"));
        assert!(!is_skill_path("job/.claude/skills/review/notes.md"));
        assert!(!is_skill_path(".git/.claude"));
        assert!(!is_skill_path("job/claude"));
        assert_eq!(chain("a/b"), ["", "a", "a/b"]);
        assert_eq!(chain(""), [""]);
    }

    #[test]
    fn a_skills_frontmatter() {
        let plain = "---\nname: day-picture\ndescription: Builds the day's pane from the daily note. Use when asked for the day.\n---\n# Day picture\n";
        assert_eq!(
            skill_meta(plain),
            (Some("day-picture".into()), Some("Builds the day's pane from the daily note. Use when asked for the day.".into()))
        );
        let quoted = "---\nname: \"review\"\ndescription: 'Reviews a note: it''s thorough'\nallowed-tools: Read, Grep\n---\n";
        assert_eq!(skill_meta(quoted), (Some("review".into()), Some("Reviews a note: it's thorough".into())));
        let folded = "---\nname: weekly\ndescription: >\n  Writes the weekly review\n  from the daily notes.\nlicense: MIT\n---\n";
        assert_eq!(skill_meta(folded).1.as_deref(), Some("Writes the weekly review from the daily notes."));
        let literal = "---\ndescription: |\n  Line one\n  Line two\n---\n";
        assert_eq!(skill_meta(literal), (None, Some("Line one\nLine two".into())));
        let continued = "---\ndescription: Starts here\n  and goes on\nname: x\n---\n";
        assert_eq!(skill_meta(continued), (Some("x".into()), Some("Starts here and goes on".into())));
        assert_eq!(skill_meta("# No frontmatter\nname: x\n"), (None, None));
        let s = skill_from("job/.claude/skills/tidy/SKILL.md", "no frontmatter").unwrap();
        assert_eq!((s.name.as_str(), s.description.as_str(), s.folder.as_str()), ("tidy", "", "job"));
    }

    #[test]
    fn placeholders_fill_in_one_pass() {
        let vars = [("prompt", "say {cwd}"), ("cwd", "/v/job")];
        assert_eq!(expand("{prompt}", &vars), "say {cwd}");
        assert_eq!(expand("--dir={cwd}/x {other} {", &vars), "--dir=/v/job/x {other} {");
        assert_eq!(prompt_text(Some("tidy"), None, Some("only today")), "Use the “tidy” skill.\n\nonly today");
        assert_eq!(prompt_text(Some("tidy"), Some("/v/.claude/skills/tidy/SKILL.md"), None), "Use the “tidy” skill (/v/.claude/skills/tidy/SKILL.md).");
        assert_eq!(prompt_text(None, None, Some("hi")), "hi");
    }

    #[test]
    fn titles_say_the_skill_or_the_first_words() {
        assert_eq!(title(Some("day-picture"), Some("x")), "Run: day-picture");
        assert_eq!(title(None, Some("Summarize the week")), "Run: Summarize the week");
        assert_eq!(title(None, Some("one two three four five six seven")), "Run: one two three four five six…");
        assert_eq!(title(None, Some("first line\nsecond")), "Run: first line…");
    }

    #[test]
    fn the_claude_apps_links() {
        assert_eq!(mention("Plan.md"), "@Plan.md");
        assert_eq!(mention("Weekly plan.md"), "@\"Weekly plan.md\"");
        assert_eq!(claude_text(None, None, None, None), "");
        assert_eq!(claude_text(None, None, None, Some("Plan.md")), "@Plan.md ");
        assert_eq!(
            claude_text(Some("tidy"), Some("/v/.claude/skills/tidy/SKILL.md"), Some("only today"), Some("Plan.md")),
            "Use the “tidy” skill (/v/.claude/skills/tidy/SKILL.md).\n\nonly today\n\n@Plan.md "
        );
        assert_eq!(claude_url("/v/My notes", ""), "claude://code/new?folder=%2Fv%2FMy%20notes");
        assert_eq!(claude_url("/v", "@Plan.md "), "claude://code/new?folder=%2Fv&q=%40Plan.md%20");
        assert_eq!(resume_url("3f2a-b"), "claude://resume?session=3f2a-b");
    }
}
