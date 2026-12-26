//! Folder scripts: programs a folder keeps for itself, run on the user's
//! word from the folder's menu (Run Script ▸), the palette ("Script:
//! <name>", the active note's folder) or `sunderstone script run`; never by
//! themselves (not when the vault opens, not when a file changes). They
//! talk to the user through the same API agents have (`sunderstone app notify`,
//! `sunderstone pane put`…).
//!
//! Discovery. Walking from the vault's root down to a folder, every folder
//! may keep scripts in `.sunderstone/scripts`: each visible file there,
//! `<name>[.<ext>]`, is the script `<name>` (its file name without the
//! extension), the nearest one of a name winning (in one folder, the first
//! file name). Folders inside it, hidden files and files over [`MAX_BYTES`]
//! aren't scripts. A script's description is a `description:` comment in
//! its first lines ([`description`]: `# description: …`, `// …`, `-- …`).
//! The panes' scan (`FsOp::ScanPanes`) lists the files, which are read
//! when their stamps move; the watcher reports `.sunderstone/scripts` folders
//! and their files. Where processes don't run (iOS: `ShellInfo::agents`)
//! there are none.
//!
//! Running. The script's file is read again (its interpreter now, not as
//! discovery last saw it), then run as `<interpreter> [arguments]
//! <file>` from its shebang line ([`command_line`]; none: `/bin/sh`), so
//! it needs no execute bit (iCloud drops it), as `AgentOp::Start`: in a
//! process group of its own, in the folder the user ran it for, with
//! `SUNDERSTONE_VAULT`, `SUNDERSTONE_FOLDER` (that folder, absolute), `SUNDERSTONE_NOTE`
//! (the active note, absolute, when there is one), `SUNDERSTONE_SOCKET` (the
//! bridge's) and the `sunderstone` helper's folder first on its `PATH`, the
//! login shell's after it. What it writes is kept, the last
//! [`OUTPUT_KEEP`] bytes of each stream. Nothing shows while it runs or
//! when it ends well; one that fails says so in a notice, “name” failed:
//! with the last line of its standard error. A script runs once at a time
//! for a folder: asking again while it runs says it is already running.

use std::collections::{BTreeMap, VecDeque};
use std::sync::Arc;

use crate::agents::{chain, stream};
use crate::capabilities::*;
use crate::ids::RunId;
use crate::model::{Model, Reply};
use crate::paths::{self, file_name, has_hidden_component, is_hidden, parent, stem};
use crate::{Out, bridge, notes, notices, switcher, windows};

/// Where a folder keeps its scripts.
pub const SCRIPTS_DIR: &str = ".sunderstone/scripts";
/// The palette's rows of scripts (`script.run:hello`).
pub const SCRIPT_COMMAND: &str = "script.run:";
/// What the palette says scripts are ("Script: <name>").
pub const SCRIPT_CATEGORY: &str = "Script";
/// The palette's category of scripts' rows.
pub const SCRIPTS: &str = "Scripts";
/// Bigger files aren't scripts.
pub const MAX_BYTES: u64 = 1024 * 1024;
/// What a run keeps of each of its output streams: the last bytes.
pub const OUTPUT_KEEP: usize = 64 * 1024;
/// The lines a description may be on (the first ones).
pub const DESCRIPTION_LINES: usize = 10;
/// The interpreter of a script without a shebang line.
pub const DEFAULT_INTERPRETER: &str = "/bin/sh";
/// Finished runs kept (for `script.run --wait`); running ones always are.
const KEEP: usize = 5;
/// What a run says where scripts don't run (`ShellInfo::agents`).
pub const UNAVAILABLE: &str = "Scripts run in Sunderstone on the Mac";

// ----- where scripts are ---------------------------------------------------------------

/// The folder (`""`: the vault) and file name of a script file:
/// `<folder>/.sunderstone/scripts/<file>`, the folder and the file visible.
pub fn script_of(rel: &str) -> Option<(&str, &str)> {
    let name = file_name(rel);
    if name.is_empty() || is_hidden(name) {
        return None;
    }
    let dir = parent(rel);
    let folder = if dir == SCRIPTS_DIR { "" } else { dir.strip_suffix(SCRIPTS_DIR)?.strip_suffix('/')? };
    (folder.is_empty() || !has_hidden_component(folder)).then_some((folder, name))
}

/// A changed path discovery cares about: a script file, or a `.sunderstone` or
/// `.sunderstone/scripts` folder of a visible folder (made, removed, renamed).
pub fn is_script_path(rel: &str) -> bool {
    if script_of(rel).is_some() {
        return true;
    }
    let base = rel.strip_suffix("/scripts").unwrap_or(rel);
    let dir = if base == ".sunderstone" {
        ""
    } else {
        match base.strip_suffix("/.sunderstone") {
            Some(dir) => dir,
            None => return false,
        }
    };
    dir.is_empty() || !has_hidden_component(dir)
}

/// A script's name: its file's name without the extension (`hello.sh`:
/// `hello`).
pub fn script_name(file: &str) -> &str {
    stem(file)
}

// ----- what a script says ----------------------------------------------------------------

/// A script of the vault.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Script {
    /// Its file's name without the extension.
    pub name: String,
    /// Its `description:` comment (empty without one).
    pub description: String,
    /// The vault folder that has it (`""`: the vault).
    pub folder: String,
    /// Vault-relative path of its file.
    pub path: String,
}

/// The `description:` comment of a script's first [`DESCRIPTION_LINES`]
/// lines: `# description: …` (shells, Python, Ruby), `// description: …`
/// (JavaScript, Swift), `-- description: …` (Lua, AppleScript); the word
/// in any case.
pub fn description(text: &str) -> Option<String> {
    let text = text.strip_prefix('\u{feff}').unwrap_or(text);
    text.lines().take(DESCRIPTION_LINES).find_map(|line| {
        let line = line.trim();
        let rest = ["#", "//", "--"].iter().find_map(|m| line.strip_prefix(m))?;
        let (key, value) = rest.split_once(':')?;
        if !key.trim().eq_ignore_ascii_case("description") {
            return None;
        }
        let value = value.trim();
        (!value.is_empty()).then(|| value.to_string())
    })
}

/// The interpreter and its arguments a script's shebang line names
/// (`#!/usr/bin/env python3 -u`: `/usr/bin/env`, `["python3", "-u"]`;
/// split at spaces, as macOS does); `None` without one.
pub fn shebang(text: &str) -> Option<(String, Vec<String>)> {
    let text = text.strip_prefix('\u{feff}').unwrap_or(text);
    let line = text.lines().next()?.strip_prefix("#!")?;
    let mut words = line.split_whitespace().map(str::to_string);
    let interpreter = words.next()?;
    Some((interpreter, words.collect()))
}

/// The program and arguments that run the script `file` (absolute) whose
/// text is `text`: its shebang's interpreter, the shebang's arguments, the
/// file; without a shebang, `/bin/sh <file>`.
pub fn command_line(text: &str, file: &str) -> (String, Vec<String>) {
    let (program, mut args) = shebang(text).unwrap_or_else(|| (DEFAULT_INTERPRETER.to_string(), Vec::new()));
    args.push(file.to_string());
    (program, args)
}

fn script_from(path: &str, text: &str) -> Option<Script> {
    let (folder, file) = script_of(path)?;
    Some(Script {
        name: script_name(file).to_string(),
        description: description(text).unwrap_or_default(),
        folder: folder.to_string(),
        path: path.to_string(),
    })
}

/// The scripts of `folder` (vault-relative; `""`: the vault) and the
/// folders above it, by name: the nearest of a name wins, and in one
/// folder the first file name.
pub fn available(scripts: &[Script], folder: &str) -> Vec<Script> {
    let mut by_name: BTreeMap<String, &Script> = BTreeMap::new();
    for f in chain(folder) {
        let mut here: Vec<&Script> = scripts.iter().filter(|s| s.folder == f).collect();
        here.sort_by(|a, b| a.path.cmp(&b.path));
        let mut seen = Vec::new();
        for s in here {
            if !seen.contains(&s.name) {
                seen.push(s.name.clone());
                by_name.insert(s.name.clone(), s);
            }
        }
    }
    let mut out: Vec<Script> = by_name.into_values().cloned().collect();
    out.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()).then_with(|| a.name.cmp(&b.name)));
    out
}

// ----- discovery ---------------------------------------------------------------------------

/// A script file of the vault, as last seen.
#[derive(Debug, Default)]
struct ScriptFile {
    /// The stamp the last scan saw.
    seen: Option<Stamp>,
    /// The scan's stamp when the last read was asked for.
    read: Option<Stamp>,
    asked: Option<Stamp>,
    script: Option<Script>,
    reading: bool,
    op: u64,
}

/// The open vault's scripts and their runs.
#[derive(Debug, Default)]
pub struct Scripts {
    /// The vault's generation: answers for another are dropped.
    generation: u64,
    files: BTreeMap<String, ScriptFile>,
    /// Every script of the vault, by path.
    pub list: Arc<Vec<Script>>,
    /// Newest first: those running, and the last few that ended.
    pub runs: Vec<ScriptRun>,
    /// The first scan's scripts were read.
    settled: bool,
}

impl Scripts {
    pub fn run(&self, id: RunId) -> Option<&ScriptRun> {
        self.runs.iter().find(|r| r.id == id)
    }

    fn run_mut(&mut self, id: RunId) -> Option<&mut ScriptRun> {
        self.runs.iter_mut().find(|r| r.id == id)
    }

    /// The run of `name` for `folder` under way.
    pub fn running(&self, name: &str, folder: &str) -> Option<&ScriptRun> {
        self.runs.iter().find(|r| r.running() && r.name == name && r.folder == folder)
    }
}

/// The scripts the vault's first scan found are read (the bridge's
/// requests wait for that, as for the panes: `sunderstone script run` may be
/// what started Sunderstone). At once where scripts don't run.
pub fn settled(model: &mut Model) -> bool {
    let s = &mut model.scripts;
    if !s.settled && (!model.shell.agents || (model.panes.scanned() && s.files.values().all(|f| !f.reading))) {
        s.settled = true;
    }
    s.settled
}

/// Another vault opened: its scripts are looked for (with its panes), and
/// the runs of the one before are stopped.
pub fn reset(model: &mut Model, out: &mut Out) {
    let generation = model.vault.as_ref().map_or(0, |v| v.generation);
    for r in model.scripts.runs.iter().filter(|r| r.running() && r.state != ScriptState::Reading) {
        out.agent_cancel(r.id);
    }
    model.scripts = Scripts { generation, ..Scripts::default() };
}

/// The panes' scan answered: the script files among its entries.
pub fn scanned(model: &mut Model, generation: u64, entries: &[PaneEntry], out: &mut Out) {
    if generation != model.scripts.generation || !model.shell.agents {
        return;
    }
    let found: BTreeMap<&str, Stamp> =
        entries.iter().filter(|e| script_of(&e.rel).is_some() && e.stamp.len <= MAX_BYTES).map(|e| (e.rel.as_str(), e.stamp)).collect();
    model.scripts.files.retain(|p, _| found.contains_key(p.as_str()));
    for (path, stamp) in found {
        model.scripts.files.entry(path.to_string()).or_default().seen = Some(stamp);
    }
    kick(model, out);
    rebuild(model);
}

/// Reads the script files that are new or changed.
fn kick(model: &mut Model, out: &mut Out) {
    let Some(root) = model.vault.as_ref().map(|v| v.root.clone()) else { return };
    let generation = model.scripts.generation;
    for (path, f) in model.scripts.files.iter_mut() {
        if f.reading || (f.read.is_some() && f.read == f.seen) {
            continue;
        }
        f.reading = true;
        f.asked = f.seen;
        f.op += 1;
        let (op, path) = (f.op, path.clone());
        out.fs(FsOp::Read { path: paths::join(&root, &path) }, move |o| Reply::Scripts(ScriptsReply::File { generation, path, op, out: o }));
    }
}

/// The scripts as the files say now; the palette follows.
fn rebuild(model: &mut Model) {
    let list: Vec<Script> = model.scripts.files.values().filter_map(|f| f.script.clone()).collect();
    if *model.scripts.list != list {
        model.scripts.list = Arc::new(list);
        switcher::refresh(model);
    }
}

fn file_read(model: &mut Model, generation: u64, path: String, op: u64, answer: FsOutput, out: &mut Out) {
    if generation != model.scripts.generation {
        return;
    }
    let Some(f) = model.scripts.files.get_mut(&path).filter(|f| f.op == op) else { return };
    f.reading = false;
    match answer {
        FsOutput::Read(file) => {
            f.script = (file.stamp.len <= MAX_BYTES).then(|| script_from(&path, &file.text)).flatten();
            f.read = f.asked.or(Some(file.stamp));
        }
        FsOutput::NotFound => {
            model.scripts.files.remove(&path);
        }
        // Unreadable: not a script until it changes.
        _ => {
            f.script = None;
            f.read = f.asked;
        }
    }
    kick(model, out);
    rebuild(model);
}

/// The watcher saw `changed` (vault-relative): scripts are looked for
/// again if any is theirs.
pub fn watched(model: &mut Model, changed: &[String], out: &mut Out) {
    if model.shell.agents && changed.iter().any(|p| is_script_path(p)) {
        crate::panes::rescan(model, out);
    }
}

// ----- runs --------------------------------------------------------------------------------

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ScriptState {
    /// Its file is being read (its interpreter).
    Reading,
    /// Asked for; the program isn't running yet.
    Starting,
    Running,
    /// It ended with this exit code (`None`: a signal ended it).
    Exited(Option<i32>),
    /// It couldn't be started: why.
    Failed(String),
    Cancelled,
}

/// The last bytes of an output stream, line by line.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Output {
    lines: VecDeque<String>,
    /// Bytes kept, a line break counted after each line.
    bytes: usize,
    /// Earlier output was dropped.
    pub truncated: bool,
}

impl Output {
    /// A line (without its line break) more; the oldest go past [`OUTPUT_KEEP`].
    pub fn push(&mut self, line: String) {
        self.push_capped(line, OUTPUT_KEEP);
    }

    fn push_capped(&mut self, mut line: String, cap: usize) {
        if line.len() + 1 > cap {
            // Its end.
            let mut at = line.len() + 1 - cap;
            while !line.is_char_boundary(at) {
                at += 1;
            }
            line.drain(..at);
            self.truncated = true;
        }
        self.bytes += line.len() + 1;
        self.lines.push_back(line);
        while self.bytes > cap {
            let Some(old) = self.lines.pop_front() else { break };
            self.bytes -= old.len() + 1;
            self.truncated = true;
        }
    }

    /// What was kept, a line break after each line.
    pub fn text(&self) -> String {
        let mut s = String::with_capacity(self.bytes);
        for l in &self.lines {
            s.push_str(l);
            s.push('\n');
        }
        s
    }

    /// The last line that says something.
    pub fn last_line(&self) -> Option<&str> {
        self.lines.iter().rev().map(|l| l.trim()).find(|l| !l.is_empty())
    }
}

/// A script started for a folder.
#[derive(Debug)]
pub struct ScriptRun {
    /// From the agents' runs' numbers: the runtime knows both by them.
    pub id: RunId,
    pub name: String,
    /// The script's file, vault-relative.
    pub path: String,
    /// The folder it was run for (vault-relative; `""`: the vault): its
    /// working directory.
    pub folder: String,
    /// The note that was active (vault-relative).
    pub note: Option<String>,
    pub state: ScriptState,
    /// Cancel was asked for: it is being stopped.
    pub cancelling: bool,
    pub pid: Option<u32>,
    pub stdout: Output,
    pub stderr: Output,
}

impl ScriptRun {
    /// Not ended yet.
    pub fn running(&self) -> bool {
        matches!(self.state, ScriptState::Reading | ScriptState::Starting | ScriptState::Running)
    }

    /// The exit code, once it exited.
    pub fn exit_code(&self) -> Option<i32> {
        match self.state {
            ScriptState::Exited(code) => code,
            _ => None,
        }
    }

    /// What the notice says when it failed: why (its last line of standard
    /// error, else how it ended); `None` if it went well, was cancelled or
    /// still runs.
    pub fn failure(&self) -> Option<String> {
        let why = match &self.state {
            ScriptState::Exited(Some(0)) | ScriptState::Cancelled | ScriptState::Reading | ScriptState::Starting | ScriptState::Running => {
                return None;
            }
            ScriptState::Exited(code) => self.stderr.last_line().map(str::to_string).unwrap_or_else(|| match code {
                Some(c) => format!("it exited with code {c}"),
                None => "it was stopped by a signal".into(),
            }),
            ScriptState::Failed(why) => why.clone(),
        };
        Some(failed(&self.name, &why))
    }
}

/// “name” failed: why.
pub fn failed(name: &str, why: &str) -> String {
    format!("“{name}” failed: {}", stream::first_line(why, 200))
}

/// Why a script didn't start.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Refusal {
    /// This shell runs no processes (iOS).
    Unavailable,
    NoVault,
    /// The folder asked for isn't one.
    NoFolder(String),
    /// The folder (its name as said; `""`: the vault) has no script of
    /// that name; it has these.
    NoScript { folder: String, name: String, has: Vec<String> },
    /// It runs for that folder already.
    Running { name: String, folder: String },
    /// No such run under way (cancel).
    NotRunning { name: String, folder: String },
}

impl Refusal {
    pub fn message(&self) -> String {
        let place = |f: &str| if f.is_empty() { "the vault".to_string() } else { format!("“{f}”") };
        match self {
            Refusal::Unavailable => UNAVAILABLE.into(),
            Refusal::NoVault => crate::plugins::daily::capture::NO_VAULT.into(),
            Refusal::NoFolder(f) => format!("There’s no folder “{f}” in the vault"),
            Refusal::NoScript { folder, name, has } => {
                let has = if has.is_empty() { "none".to_string() } else { has.join(", ") };
                format!("{} has no script “{name}” (its scripts: {has})", place(folder))
            }
            Refusal::Running { name, .. } => format!("“{name}” is already running"),
            Refusal::NotRunning { name, folder } => format!("“{name}” isn’t running for {}", place(folder)),
        }
    }
}

/// What `Event::Script` asks: from the folder's menu.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ScriptInput {
    /// Run script `name` for `folder` (vault-relative or absolute; `None`:
    /// the active note's folder).
    Run { name: String, folder: Option<String> },
    /// Stop it, if it runs for that folder.
    Cancel { name: String, folder: Option<String> },
}

pub fn input(model: &mut Model, input: ScriptInput, out: &mut Out) {
    let refused = match input {
        ScriptInput::Run { name, folder } => start(model, &name, folder.as_deref(), None, out).err(),
        ScriptInput::Cancel { name, folder } => cancel(model, &name, folder.as_deref(), out).err(),
    };
    match refused {
        None => {}
        Some(Refusal::NoVault) | Some(Refusal::NotRunning { .. }) => out.platform(PlatformOp::Beep),
        Some(why) => notices::show(model, &why.message(), out),
    }
}

/// The folder (vault-relative) `folder` names: the active note's when
/// `None`.
fn folder_for(model: &Model, folder: Option<&str>) -> Result<String, Refusal> {
    let Some(vault) = model.vault.as_ref() else { return Err(Refusal::NoVault) };
    match folder {
        None => Ok(crate::agents::folder_of(model, model.active)),
        Some(f) => match vault.rel(f) {
            Some(rel) if rel.is_empty() => Ok(rel),
            Some(rel) if !has_hidden_component(&rel) && vault.is_folder(&rel) => Ok(rel),
            _ => Err(Refusal::NoFolder(f.to_string())),
        },
    }
}

/// The script `name` runs for `folder` (vault-relative or absolute;
/// `None`: the active note's folder), `note` the note it is about (`None`:
/// the active one): the nearest script of that name up the folder's chain.
/// Its file is read, then it starts.
pub fn start(model: &mut Model, name: &str, folder: Option<&str>, note: Option<String>, out: &mut Out) -> Result<RunId, Refusal> {
    if !model.shell.agents {
        return Err(Refusal::Unavailable);
    }
    let folder = folder_for(model, folder)?;
    let name = name.trim();
    let scripts = available(&model.scripts.list, &folder);
    let Some(script) = scripts.iter().find(|s| s.name == name) else {
        return Err(Refusal::NoScript { folder, name: name.to_string(), has: scripts.into_iter().map(|s| s.name).collect() });
    };
    if model.scripts.running(name, &folder).is_some() {
        return Err(Refusal::Running { name: name.to_string(), folder });
    }
    let Some(vault) = model.vault.as_ref() else { return Err(Refusal::NoVault) };
    let note = match note {
        Some(n) => vault.rel(&n).filter(|n| !n.is_empty()),
        None => windows::active_path(model),
    };
    let abs = vault.abs(&script.path);
    let id = model.ids.run();
    model.scripts.runs.insert(
        0,
        ScriptRun {
            id,
            name: script.name.clone(),
            path: script.path.clone(),
            folder,
            note,
            state: ScriptState::Reading,
            cancelling: false,
            pid: None,
            stdout: Output::default(),
            stderr: Output::default(),
        },
    );
    // It may read the notes from disk: what the core has goes there first.
    notes::save_all(model, out);
    out.fs(FsOp::Read { path: abs }, move |o| Reply::Scripts(ScriptsReply::Source { run: id, out: o }));
    Ok(id)
}

/// Stops the run of `name` for `folder` under way.
pub fn cancel(model: &mut Model, name: &str, folder: Option<&str>, out: &mut Out) -> Result<RunId, Refusal> {
    let folder = folder_for(model, folder)?;
    let name = name.trim();
    let Some(id) = model.scripts.running(name, &folder).map(|r| r.id) else {
        return Err(Refusal::NotRunning { name: name.to_string(), folder });
    };
    if let Some(r) = model.scripts.run_mut(id)
        && !r.cancelling
    {
        r.cancelling = true;
        // Not started yet: it won't be.
        if r.state != ScriptState::Reading {
            out.agent_cancel(id);
        }
    }
    Ok(id)
}

/// The script's file was read: it starts.
fn source_read(model: &mut Model, id: RunId, answer: FsOutput, out: &mut Out) {
    let Some(r) = model.scripts.run(id).filter(|r| r.state == ScriptState::Reading) else { return };
    if r.cancelling {
        return ended(model, id, ScriptState::Cancelled, out);
    }
    let Some(vault) = model.vault.as_ref() else {
        return ended(model, id, ScriptState::Failed(crate::plugins::daily::capture::NO_VAULT.into()), out);
    };
    let (root, abs, cwd) = (vault.root.clone(), vault.abs(&r.path), vault.abs(&r.folder));
    let note_abs = r.note.as_deref().map(|n| vault.abs(n));
    let text = match answer {
        FsOutput::Read(file) if file.stamp.len > MAX_BYTES => return ended(model, id, ScriptState::Failed("it’s over 1 MiB".into()), out),
        FsOutput::Read(file) => file.text,
        FsOutput::NotFound => return ended(model, id, ScriptState::Failed("it isn’t there any more".into()), out),
        FsOutput::Failed(why) => return ended(model, id, ScriptState::Failed(format!("couldn’t read it: {why}")), out),
        other => return ended(model, id, ScriptState::Failed(format!("couldn’t read it: {other:?}")), out),
    };
    let (program, args) = command_line(&text, &abs);
    let mut env = vec![("SUNDERSTONE_VAULT".to_string(), root), ("SUNDERSTONE_FOLDER".to_string(), cwd.clone())];
    if let Some(n) = note_abs {
        env.push(("SUNDERSTONE_NOTE".into(), n));
    }
    if let Some(socket) = bridge::socket(model) {
        env.push(("SUNDERSTONE_SOCKET".into(), socket));
    }
    // `sunderstone` finds itself.
    let path_first: Vec<String> =
        bridge::helper(model).map(|h| parent(&h).to_string()).filter(|d| !d.is_empty()).into_iter().collect();
    if let Some(r) = model.scripts.run_mut(id) {
        r.state = ScriptState::Starting;
    }
    out.script_start(id, AgentOp::Start { run: id.0, cwd, program, args, env, path_first });
}

/// Run `id` ended as `state`: a notice if it failed; the oldest ended runs go.
fn ended(model: &mut Model, id: RunId, state: ScriptState, out: &mut Out) {
    let Some(r) = model.scripts.run_mut(id) else { return };
    r.state = if r.cancelling { ScriptState::Cancelled } else { state };
    if let Some(message) = r.failure() {
        notices::show(model, &message, out);
    }
    let runs = &mut model.scripts.runs;
    while runs.iter().filter(|r| !r.running()).count() > KEEP {
        let Some(at) = runs.iter().rposition(|r| !r.running()) else { break };
        runs.remove(at);
    }
}

// ----- answers -------------------------------------------------------------------------------

#[derive(Debug)]
pub enum ScriptsReply {
    /// A script file read for discovery.
    File { generation: u64, path: String, op: u64, out: FsOutput },
    /// Run `run`'s script file read, to start it.
    Source { run: RunId, out: FsOutput },
    /// What run `run`'s program did.
    Run { run: RunId, event: AgentEvent },
}

pub fn reply(model: &mut Model, reply: ScriptsReply, out: &mut Out) {
    match reply {
        ScriptsReply::File { generation, path, op, out: answer } => file_read(model, generation, path, op, answer, out),
        ScriptsReply::Source { run, out: answer } => source_read(model, run, answer, out),
        ScriptsReply::Run { run, event } => {
            let Some(r) = model.scripts.run_mut(run).filter(|r| r.running()) else { return };
            match event {
                AgentEvent::Started { pid } => {
                    r.pid = Some(pid);
                    r.state = ScriptState::Running;
                }
                AgentEvent::Line(line) => r.stdout.push(line),
                AgentEvent::Stderr(line) => r.stderr.push(line),
                AgentEvent::Exited { code } => ended(model, run, ScriptState::Exited(code), out),
                AgentEvent::Failed(why) => ended(model, run, ScriptState::Failed(why), out),
            }
        }
    }
}

/// A palette row's script (`script.run:<name>`): its name.
pub fn script_command(id: &str) -> Option<&str> {
    id.strip_prefix(SCRIPT_COMMAND).filter(|s| !s.trim().is_empty())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scripts_and_their_folders() {
        assert_eq!(script_of(".sunderstone/scripts/hello.sh"), Some(("", "hello.sh")));
        assert_eq!(script_of("job/X/.sunderstone/scripts/build"), Some(("job/X", "build")));
        assert_eq!(script_of(".sunderstone/scripts/.hello.sh.swp"), None);
        assert_eq!(script_of(".sunderstone/scripts"), None);
        assert_eq!(script_of(".sunderstone/scripts/lib/util.sh"), None);
        assert_eq!(script_of(".git/.sunderstone/scripts/x.sh"), None);
        assert_eq!(script_of("notes/scripts/x.sh"), None);
        assert_eq!(script_of(".sunderstone/panes/day.md"), None);
        assert!(is_script_path(".sunderstone"));
        assert!(is_script_path("job/.sunderstone/scripts"));
        assert!(is_script_path("job/.sunderstone/scripts/hello.sh"));
        assert!(!is_script_path("job/.sunderstone/panes"), "the panes' (they rescan too)");
        assert!(!is_script_path(".git/.sunderstone/scripts"));
        assert!(!is_script_path("job/scripts"));
        assert_eq!((script_name("hello.sh"), script_name("backup.tar.gz"), script_name("make")), ("hello", "backup.tar", "make"));
    }

    #[test]
    fn a_description_is_a_comment_in_the_first_lines() {
        assert_eq!(description("#!/bin/sh\n# description: Says hello\necho hi\n").as_deref(), Some("Says hello"));
        assert_eq!(description("#!/usr/bin/env node\n// Description:  Builds the site \n").as_deref(), Some("Builds the site"));
        assert_eq!(description("-- description: Lua or AppleScript\n").as_deref(), Some("Lua or AppleScript"));
        assert_eq!(description("#description:tight\n").as_deref(), Some("tight"));
        assert_eq!(description("# descriptions: no\n# description:\n"), None, "another word; an empty one");
        assert_eq!(description("echo '# description: not a comment'\n"), None);
        let late = format!("{}# description: too late\n", "#\n".repeat(DESCRIPTION_LINES));
        assert_eq!(description(&late), None);
        assert_eq!(description("\u{feff}# description: after a BOM\n").as_deref(), Some("after a BOM"));
    }

    #[test]
    fn the_shebang_names_the_interpreter() {
        assert_eq!(shebang("#!/bin/zsh\necho"), Some(("/bin/zsh".into(), vec![])));
        assert_eq!(shebang("#!/usr/bin/env python3 -u\nprint()"), Some(("/usr/bin/env".into(), vec!["python3".into(), "-u".into()])));
        assert_eq!(shebang("#! /bin/bash -e\r\n"), Some(("/bin/bash".into(), vec!["-e".into()])));
        assert_eq!(shebang("echo hi\n"), None);
        assert_eq!(shebang("#!\n"), None);
        assert_eq!(shebang(""), None);
        assert_eq!(command_line("#!/usr/bin/env python3\n", "/v/.sunderstone/scripts/a.py"), ("/usr/bin/env".into(), vec!["python3".into(), "/v/.sunderstone/scripts/a.py".into()]));
        assert_eq!(command_line("echo hi\n", "/v/x"), ("/bin/sh".into(), vec!["/v/x".into()]));
    }

    #[test]
    fn the_nearest_script_of_a_name_wins() {
        let s = |folder: &str, file: &str| Script {
            name: script_name(file).into(),
            description: String::new(),
            folder: folder.into(),
            path: if folder.is_empty() { format!("{SCRIPTS_DIR}/{file}") } else { format!("{folder}/{SCRIPTS_DIR}/{file}") },
        };
        let all = [s("", "hello.sh"), s("", "Sync.py"), s("job", "hello.zsh"), s("job", "build.sh"), s("job", "build.py"), s("other", "x.sh")];
        let names = |f: &str| available(&all, f).into_iter().map(|s| s.path).collect::<Vec<_>>();
        assert_eq!(names(""), [".sunderstone/scripts/hello.sh", ".sunderstone/scripts/Sync.py"]);
        assert_eq!(
            names("job/deep"),
            ["job/.sunderstone/scripts/build.py", "job/.sunderstone/scripts/hello.zsh", ".sunderstone/scripts/Sync.py"],
            "the folder's own hides the vault's; in one folder the first file name"
        );
    }

    #[test]
    fn output_keeps_its_last_bytes() {
        let mut o = Output::default();
        o.push_capped("one".into(), 10);
        o.push_capped("two".into(), 10);
        assert_eq!((o.text().as_str(), o.truncated), ("one\ntwo\n", false));
        o.push_capped("three".into(), 10);
        assert_eq!((o.text().as_str(), o.truncated), ("two\nthree\n", true), "the oldest went");
        // A line too long for it: its end, cut at a character.
        o.push_capped("ünïcödé-long-line".into(), 10);
        assert_eq!(o.text(), "long-line\n");
        let mut o = Output::default();
        o.push("the error".into());
        o.push("  ".into());
        assert_eq!(o.last_line(), Some("the error"), "a blank line says nothing");
        assert_eq!(Output::default().last_line(), None);
    }
}
