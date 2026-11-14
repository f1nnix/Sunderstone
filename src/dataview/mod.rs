//! DataviewJS and Dataview queries, as a part of Safire (not a plugin).
//!
//! ` ```dataviewjs ` blocks run their JavaScript, and ` ```dataview ` blocks
//! their query, against Safire's own index of the vault (`index`), on a
//! thread of their own (`engine`, with JavaScriptCore). The editor shows
//! the [`Output`] in place of the block in Reading view, and in Live Preview
//! while the caret is outside it. Outputs are kept per note and block, and
//! the blocks of the open note run again when the vault changes.

mod engine;
mod index;

use std::collections::HashMap;
use std::hash::{Hash, Hasher};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::mpsc::Sender;
use std::time::{Duration, Instant};

use gpui::{App, Global};
use serde::Deserialize;

use engine::{FromEngine, Job, ToEngine};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Lang {
    /// ` ```dataviewjs `
    Js,
    /// ` ```dataview ` (a DQL query)
    Query,
}

impl Lang {
    /// The block language a code fence names, if it is one of Dataview's.
    pub fn of(fence: &str) -> Option<Lang> {
        match fence {
            "dataviewjs" => Some(Lang::Js),
            "dataview" => Some(Lang::Query),
            _ => None,
        }
    }
}

// -- What a block shows ------------------------------------------------------------

/// What a block rendered, in order.
#[derive(Clone, Debug, Default, PartialEq, Deserialize)]
pub struct Output {
    #[serde(default)]
    pub nodes: Vec<Node>,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
#[serde(tag = "t", rename_all = "lowercase")]
pub enum Node {
    Table {
        headers: Vec<Rich>,
        rows: Vec<Vec<Rich>>,
    },
    List {
        items: Vec<Item>,
        #[serde(default)]
        ordered: bool,
    },
    Tasks {
        groups: Vec<TaskGroup>,
    },
    Header {
        level: u8,
        text: Rich,
    },
    Paragraph {
        text: Rich,
    },
    Error {
        message: String,
    },
    /// A query that found nothing (`what`: "table", "list", "task").
    Empty {
        what: String,
    },
}

/// Text with Markdown (links, emphasis, tags) in parts: `quiet` parts are
/// smaller and fainter, a `line` part starts a new line.
pub type Rich = Vec<Part>;

#[derive(Clone, Debug, Default, PartialEq, Deserialize)]
#[serde(default)]
pub struct Part {
    pub md: String,
    pub quiet: bool,
    pub line: bool,
    pub bold: bool,
    pub italic: bool,
    pub strike: bool,
    pub code: bool,
    pub mark: bool,
}

#[derive(Clone, Debug, Default, PartialEq, Deserialize)]
#[serde(default)]
pub struct Item {
    pub text: Rich,
    pub children: Vec<Item>,
}

#[derive(Clone, Debug, Default, PartialEq, Deserialize)]
#[serde(default)]
pub struct TaskGroup {
    /// The note the tasks are in (when grouped by file).
    pub title: Option<Rich>,
    pub items: Vec<TaskItem>,
}

#[derive(Clone, Debug, Default, PartialEq, Deserialize)]
#[serde(default)]
pub struct TaskItem {
    /// The item's text after its box, as written (Tasks fields included).
    pub text: String,
    /// The character in the box; `None` for a plain list item under a task.
    pub status: Option<String>,
    pub path: String,
    pub line: usize,
    /// The whole line as written (to find it again when checking it off).
    pub raw: String,
    pub children: Vec<TaskItem>,
}

impl Output {
    pub fn error(message: &str) -> Output {
        Output { nodes: vec![Node::Error { message: message.to_string() }] }
    }

    fn parse(json: &str) -> Output {
        serde_json::from_str(json).unwrap_or_else(|e| Output::error(&format!("Safire couldn't read what the block rendered: {e}")))
    }
}

// -- Keeping outputs ---------------------------------------------------------------

/// How long after a change of the vault the open note's blocks run again
/// (changes come in bursts).
const SETTLE: Duration = Duration::from_millis(300);
/// Outputs not shown for this long are forgotten.
const FORGET: Duration = Duration::from_secs(600);

struct Entry {
    path: String,
    lang: Lang,
    source: String,
    output: Option<Arc<Output>>,
    /// The vault generation the output (or the run under way) is for.
    generation: u64,
    running: bool,
    shown: Instant,
}

pub struct Dataview {
    to_engine: Sender<ToEngine>,
    root: Option<PathBuf>,
    /// Bumped when the vault changes; older outputs are run again when shown.
    generation: u64,
    entries: HashMap<u64, Entry>,
    /// Run id → (entry key, generation).
    jobs: HashMap<u64, (u64, u64)>,
    next_job: u64,
    /// Bumped whenever a shown output changes (part of the editor's layout key).
    version: u64,
    /// The note whose blocks were shown last.
    current: Option<String>,
    change_pending: bool,
}

impl Global for Dataview {}

pub fn init(cx: &mut App) {
    let (tx, mut rx) = futures::channel::mpsc::unbounded();
    let to_engine = engine::spawn(tx);
    cx.set_global(Dataview {
        to_engine,
        root: None,
        generation: 1,
        entries: HashMap::new(),
        jobs: HashMap::new(),
        next_job: 1,
        version: 0,
        current: None,
        change_pending: false,
    });
    cx.spawn(async move |cx| {
        use futures::StreamExt as _;
        while let Some(msg) = rx.next().await {
            cx.update(|cx| on_engine(msg, cx));
        }
    })
    .detach();
}

fn service(cx: &mut App) -> Option<&mut Dataview> {
    if cx.has_global::<Dataview>() { Some(cx.global_mut::<Dataview>()) } else { None }
}

fn key(path: &str, lang: Lang, source: &str) -> u64 {
    let mut h = std::collections::hash_map::DefaultHasher::new();
    (path, lang, source).hash(&mut h);
    h.finish()
}

fn on_engine(msg: FromEngine, cx: &mut App) {
    let FromEngine::Done { id, output } = msg;
    let Some(d) = service(cx) else { return };
    let Some((key, generation)) = d.jobs.remove(&id) else { return };
    let Some(e) = d.entries.get_mut(&key) else { return };
    e.running = false;
    if generation < e.generation {
        return; // A newer run is on its way.
    }
    e.generation = generation;
    let changed = e.output.as_deref() != Some(&output);
    if changed {
        e.output = Some(Arc::new(output));
        d.version += 1;
        cx.refresh_windows();
    }
}

/// The vault opened (or closed): outputs of the old one are gone.
pub fn set_vault(root: Option<PathBuf>, cx: &mut App) {
    let Some(d) = service(cx) else { return };
    if d.root == root {
        return;
    }
    d.root = root.clone();
    d.entries.clear();
    d.jobs.clear();
    d.current = None;
    d.version += 1;
    d.generation += 1;
    let _ = d.to_engine.send(ToEngine::Vault { root, locale: crate::plugins::system_locale() });
}

/// Files in the vault may have changed: the open note's blocks run again
/// (soon, once for a burst of changes).
pub fn vault_changed(cx: &mut App) {
    let Some(d) = service(cx) else { return };
    let _ = d.to_engine.send(ToEngine::Changed);
    if d.change_pending || d.entries.is_empty() {
        return;
    }
    d.change_pending = true;
    cx.spawn(async move |cx| {
        cx.background_executor().timer(SETTLE).await;
        cx.update(|cx| {
            let Some(d) = service(cx) else { return };
            d.change_pending = false;
            d.generation += 1;
            let Some(current) = d.current.clone() else { return };
            let now = Instant::now();
            let keys: Vec<u64> = d
                .entries
                .iter()
                .filter(|(_, e)| e.path == current && now.duration_since(e.shown) < Duration::from_secs(60))
                .map(|(k, _)| *k)
                .collect();
            for k in keys {
                d.start(k);
            }
            d.entries.retain(|_, e| now.duration_since(e.shown) < FORGET);
        });
    })
    .detach();
}

/// Part of the editor's layout key: changes when a shown output did.
pub fn version(cx: &App) -> u64 {
    cx.try_global::<Dataview>().map(|d| d.version).unwrap_or(0)
}

impl Dataview {
    fn start(&mut self, key: u64) {
        let Some(e) = self.entries.get_mut(&key) else { return };
        let id = self.next_job;
        self.next_job += 1;
        e.running = true;
        e.generation = self.generation;
        self.jobs.insert(id, (key, self.generation));
        let job = Job { id, path: e.path.clone(), lang: e.lang, source: e.source.clone() };
        let _ = self.to_engine.send(ToEngine::Run(job));
    }

    fn rel(&self, note: &Path) -> Option<String> {
        let root = self.root.as_deref()?;
        note.strip_prefix(root).ok().map(|p| p.to_string_lossy().replace('\\', "/"))
    }
}

/// The output of a block in `note` to show now: the latest one (`None`
/// before its first run has finished). Runs the block if it hasn't run, or
/// ran before the vault last changed.
pub fn output(note: &Path, lang: Lang, source: &str, cx: &mut App) -> Option<Arc<Output>> {
    let d = service(cx)?;
    let path = d.rel(note)?;
    let k = key(&path, lang, source);
    let generation = d.generation;
    let e = d.entries.entry(k).or_insert_with(|| Entry {
        path: path.clone(),
        lang,
        source: source.to_string(),
        output: None,
        generation: 0,
        running: false,
        shown: Instant::now(),
    });
    e.shown = Instant::now();
    let stale = e.generation < generation && !e.running;
    let out = e.output.clone();
    d.current = Some(path);
    if stale {
        d.start(k);
    }
    out
}

#[cfg(test)]
mod tests;
