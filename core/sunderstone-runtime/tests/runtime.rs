//! A real runtime driving a scripted stand-in core (`Script`, which asks for
//! whatever effects an event lists and records the answers) and the Sunderstone
//! skeleton core, against temporary folders.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use crux_core::render::render;
use crux_core::{App, Command};
use sunderstone_app::{
    AgentEvent, AgentOp, Effect, FsOp, FsOutput, LocalTime, PlatformOp, StoreFile, StoreOp, StoreOutput, TextFormat,
    TimeOp, TimeOutput, WatchEvent, WatchOp,
};
use sunderstone_runtime::{Config, CoreApp, FileSystem, LocalFs, Runtime, Ui, WatchSink, Watcher};
use parking_lot::Mutex;

// ----- the scripted core ---------------------------------------------------------------------

#[derive(Clone, Debug)]
enum Step {
    Fs(&'static str, FsOp),
    Store(&'static str, StoreOp),
    Time(&'static str, TimeOp),
    Watch(&'static str, WatchOp),
    /// A one-way request: `WatchOp::Stop`.
    Notify(WatchOp),
    Platform(PlatformOp),
    /// An agent run (a stream).
    Agent(&'static str, AgentOp),
    /// `AgentOp::Cancel`.
    NotifyAgent(AgentOp),
}

#[derive(Clone, Debug, PartialEq)]
enum Answer {
    Fs(FsOutput),
    Store(StoreOutput),
    Time(TimeOutput),
    Watch(WatchEvent),
    Agent(AgentEvent),
}

#[derive(Debug)]
enum Ev {
    Start,
    Quitting,
    Do(Vec<Step>),
    /// What to ask for when `Quitting` arrives.
    OnQuit(Vec<Step>),
    Got(&'static str, Answer),
    Panic,
}

#[derive(Default)]
struct Model {
    started: u32,
    quitting: u32,
    got: Vec<(&'static str, Answer)>,
    on_quit: Vec<Step>,
}

#[derive(Clone, Debug, Default)]
struct View {
    started: u32,
    quitting: u32,
    got: Vec<(&'static str, Answer)>,
}

impl View {
    fn answers(&self, label: &str) -> Vec<&Answer> {
        self.got.iter().filter(|(l, _)| *l == label).map(|(_, a)| a).collect()
    }

    fn order(&self) -> Vec<&'static str> {
        self.got.iter().map(|(l, _)| *l).collect()
    }
}

#[derive(Default)]
struct Script;

fn command(step: Step) -> Command<Effect, Ev> {
    match step {
        Step::Fs(label, op) => Command::request_from_shell(op).then_send(move |o| Ev::Got(label, Answer::Fs(o))),
        Step::Store(label, op) => {
            Command::request_from_shell(op).then_send(move |o| Ev::Got(label, Answer::Store(o)))
        }
        Step::Time(label, op) => Command::request_from_shell(op).then_send(move |o| Ev::Got(label, Answer::Time(o))),
        Step::Watch(label, op) => Command::stream_from_shell(op).then_send(move |o| Ev::Got(label, Answer::Watch(o))),
        Step::Notify(op) => Command::notify_shell(op).into(),
        Step::Platform(op) => Command::notify_shell(op).into(),
        Step::Agent(label, op) => Command::stream_from_shell(op).then_send(move |o| Ev::Got(label, Answer::Agent(o))),
        Step::NotifyAgent(op) => Command::notify_shell(op).into(),
    }
}

impl App for Script {
    type Event = Ev;
    type Model = Model;
    type ViewModel = View;
    type Effect = Effect;

    fn update(&self, event: Ev, model: &mut Model) -> Command<Effect, Ev> {
        let steps = match event {
            Ev::Start => {
                model.started += 1;
                vec![]
            }
            Ev::Quitting => {
                model.quitting += 1;
                std::mem::take(&mut model.on_quit)
            }
            Ev::Do(steps) => steps,
            Ev::OnQuit(steps) => {
                model.on_quit = steps;
                vec![]
            }
            Ev::Got(label, answer) => {
                model.got.push((label, answer));
                vec![]
            }
            Ev::Panic => panic!("the core failed on purpose"),
        };
        Command::all(steps.into_iter().map(command).chain([render()]))
    }

    fn view(&self, model: &Model) -> View {
        View {
            started: model.started,
            quitting: model.quitting,
            got: model.got.clone(),
        }
    }
}

impl CoreApp for Script {
    fn start_event(_seed: u64, _now: LocalTime) -> Ev {
        Ev::Start
    }

    fn quitting_event() -> Ev {
        Ev::Quitting
    }
}

// ----- a window that only takes notes ------------------------------------------------------------

#[derive(Clone, Debug, PartialEq)]
enum Call {
    Url(String),
    Reveal(String),
    Clipboard(String),
    Beep,
    Quit,
    Notify(Option<String>, String, Option<String>),
}

#[derive(Default)]
struct Recorder {
    renders: AtomicUsize,
    calls: Mutex<Vec<Call>>,
    /// Panics in `render` while set.
    broken: AtomicBool,
}

impl Ui for Recorder {
    fn render(&self) {
        self.renders.fetch_add(1, Ordering::SeqCst);
        assert!(!self.broken.load(Ordering::SeqCst), "the shell failed to render");
    }
    fn open_url(&self, url: &str) {
        self.calls.lock().push(Call::Url(url.into()));
    }
    fn reveal(&self, path: &str) {
        self.calls.lock().push(Call::Reveal(path.into()));
    }
    fn write_clipboard(&self, text: String) {
        self.calls.lock().push(Call::Clipboard(text));
    }
    fn beep(&self) {
        self.calls.lock().push(Call::Beep);
    }
    fn quit(&self) {
        self.calls.lock().push(Call::Quit);
    }
    fn notify(&self, title: Option<&str>, body: &str, open: Option<&str>) {
        self.calls.lock().push(Call::Notify(title.map(str::to_string), body.to_string(), open.map(str::to_string)));
    }
}

// ----- a file system that takes its time -------------------------------------------------------------

/// The local disk, slowed down for writes, keeping a log of when each
/// operation started and ended.
struct SlowFs {
    delay: Duration,
    log: Mutex<Vec<String>>,
}

impl SlowFs {
    fn new(delay: Duration) -> Arc<SlowFs> {
        Arc::new(SlowFs {
            delay,
            log: Mutex::new(Vec::new()),
        })
    }
}

fn name_of(op: &FsOp) -> String {
    let path = match op {
        FsOp::Write { path, .. } | FsOp::Stat { path } | FsOp::Read { path } => path,
        other => return format!("{other:?}"),
    };
    let file = Path::new(path).file_name().unwrap().to_string_lossy();
    let kind = match op {
        FsOp::Write { .. } => "write",
        FsOp::Stat { .. } => "stat",
        _ => "read",
    };
    format!("{kind} {file}")
}

impl FileSystem for SlowFs {
    fn execute(&self, op: FsOp) -> FsOutput {
        let name = name_of(&op);
        self.log.lock().push(format!("start {name}"));
        if matches!(op, FsOp::Write { .. }) {
            std::thread::sleep(self.delay);
        }
        let out = LocalFs.execute(op);
        self.log.lock().push(format!("end {name}"));
        out
    }
}

// ----- the fixture ------------------------------------------------------------------------------------

const WAIT: Duration = Duration::from_secs(15);

struct Fixture {
    tmp: tempfile::TempDir,
    /// The vault, as the temporary folder names it (on macOS under the
    /// `/var` symlink: watcher paths must come back in this form).
    root: PathBuf,
    support: PathBuf,
    ui: Arc<Recorder>,
    rt: Runtime<Script>,
}

impl Fixture {
    fn start() -> Fixture {
        Fixture::start_with(Arc::new(LocalFs))
    }

    fn start_with(file_system: Arc<dyn FileSystem>) -> Fixture {
        Fixture::start_config(|c| c.with_file_system(file_system))
    }

    fn start_config(config: impl FnOnce(Config) -> Config) -> Fixture {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().join("vault");
        let support = tmp.path().join("support");
        std::fs::create_dir_all(&root).unwrap();
        let ui = Arc::new(Recorder::default());
        let config = config(Config::at(&support));
        let rt = Runtime::<Script>::start_app(config, ui.clone());
        let f = Fixture {
            tmp,
            root,
            support,
            ui,
            rt,
        };
        f.wait("the start", |v| v.started == 1);
        f
    }

    fn s(&self, rel: &str) -> String {
        self.root.join(rel).to_str().unwrap().to_string()
    }

    fn run(&self, steps: Vec<Step>) {
        self.rt.dispatch(Ev::Do(steps));
    }

    /// Lets everything finish, then waits (for watchers, which the runtime
    /// cannot see coming) until `done` holds.
    fn wait(&self, what: &str, done: impl Fn(&View) -> bool) -> View {
        let deadline = Instant::now() + WAIT;
        loop {
            assert!(self.rt.settle(WAIT), "the runtime did not settle while waiting for {what}");
            let view = self.rt.view();
            if done(&view) {
                return view;
            }
            assert!(Instant::now() < deadline, "timed out waiting for {what}: {view:#?}");
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    fn settled(&self) -> View {
        assert!(self.rt.settle(WAIT), "the runtime did not settle");
        self.rt.view()
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        self.rt.shutdown();
    }
}

fn write(path: String, text: &str) -> FsOp {
    FsOp::Write {
        path,
        text: text.into(),
        format: TextFormat::default(),
        expect: None,
    }
}

// ----- the Sunderstone core -------------------------------------------------------------------------------------

#[test]
fn the_sunderstone_core_starts_renders_and_stops() {
    let ui = Arc::new(Recorder::default());
    let config = Config::ephemeral();
    let support = config.support_dir.clone();
    assert!(support.is_dir());
    let rt = Runtime::start(config, ui.clone());
    assert!(rt.settle(WAIT));
    assert!(ui.renders.load(Ordering::SeqCst) >= 1, "Start renders");
    // A fresh support folder: the settings are read (none yet), no vault.
    let view = rt.view();
    assert!(view.ready, "settings, state and keys are loaded");
    assert!(view.vault.is_none());
    rt.dispatch(sunderstone_app::Event::Quitting);
    assert!(rt.settle(WAIT));
    rt.shutdown();
    assert!(!support.exists(), "an ephemeral support folder goes at shutdown");
    // Later calls do nothing, and neither does dispatching.
    rt.shutdown();
    rt.dispatch(sunderstone_app::Event::Quitting);
}

#[test]
fn a_runtime_with_a_vault_open_settles() {
    // The core polls an open vault every second; that sleep is a background
    // timer, so `settle` still returns once the vault is scanned.
    let ui = Arc::new(Recorder::default());
    let vault = tempfile::tempdir().expect("temp vault");
    std::fs::write(vault.path().join("Note.md"), "hello\n").expect("write a note");
    let rt = Runtime::start(Config::ephemeral(), ui.clone());
    rt.dispatch(sunderstone_app::Event::OpenVault {
        path: vault.path().to_string_lossy().into_owned(),
        note: None,
    });
    assert!(rt.settle(WAIT), "settles with the poll running");
    assert!(rt.view().vault.is_some(), "the vault is open");
    rt.shutdown();
}

// ----- files --------------------------------------------------------------------------------------------

#[test]
fn file_operations_are_answered() {
    let f = Fixture::start();
    f.run(vec![Step::Fs("write", write(f.s("a.md"), "hello"))]);
    let view = f.wait("the write", |v| !v.answers("write").is_empty());
    let Answer::Fs(FsOutput::Written(stamp)) = view.answers("write")[0] else { panic!("{view:?}") };
    f.run(vec![Step::Fs("read", FsOp::Read { path: f.s("a.md") })]);
    let view = f.wait("the read", |v| !v.answers("read").is_empty());
    let Answer::Fs(FsOutput::Read(note)) = view.answers("read")[0] else { panic!("{view:?}") };
    assert_eq!(note.text, "hello");
    assert_eq!(note.stamp, *stamp);
}

#[test]
fn operations_on_one_path_keep_their_order() {
    let slow = SlowFs::new(Duration::from_millis(150));
    let f = Fixture::start_with(slow.clone());
    f.run(vec![
        Step::Fs("write", write(f.s("a.md"), "one")),
        Step::Fs("stat", FsOp::Stat { path: f.s("a.md") }),
    ]);
    let view = f.wait("both answers", |v| v.got.len() == 2);
    assert_eq!(view.order(), ["write", "stat"]);
    assert_eq!(*slow.log.lock(), ["start write a.md", "end write a.md", "start stat a.md", "end stat a.md"]);
    // The stat saw the written file.
    let (Answer::Fs(FsOutput::Written(written)), Answer::Fs(FsOutput::Stat(stat))) = (&view.got[0].1, &view.got[1].1)
    else {
        panic!("{view:?}")
    };
    assert_eq!(written, stat);
}

#[test]
fn operations_on_different_paths_run_side_by_side() {
    let slow = SlowFs::new(Duration::from_millis(300));
    let f = Fixture::start_with(slow.clone());
    let started = Instant::now();
    f.run(vec![
        Step::Fs("a", write(f.s("a.md"), "a")),
        Step::Fs("b", write(f.s("b.md"), "b")),
        Step::Fs("stat", FsOp::Stat { path: f.s("c.md") }),
    ]);
    let view = f.wait("three answers", |v| v.got.len() == 3);
    assert!(started.elapsed() < Duration::from_millis(550), "{:?}", started.elapsed());
    // The quick one did not wait for the slow ones.
    assert_eq!(view.order()[0], "stat");
    assert_eq!(view.answers("stat"), [&Answer::Fs(FsOutput::NotFound)]);
}

// ----- settings -----------------------------------------------------------------------------------------

#[test]
fn settings_round_trip_and_unchanged_saves_write_nothing() {
    let f = Fixture::start();
    let file = f.support.join("settings.json");
    f.run(vec![
        Step::Store("missing", StoreOp::Load(StoreFile::Keymap)),
        Step::Store("save", StoreOp::Save(StoreFile::Settings, r#"{"theme":"dark"}"#.into())),
        Step::Store("load", StoreOp::Load(StoreFile::Settings)),
    ]);
    let view = f.wait("three answers", |v| v.got.len() == 3);
    // In the order asked for.
    assert_eq!(view.order(), ["missing", "save", "load"]);
    assert_eq!(view.answers("missing"), [&Answer::Store(StoreOutput::Loaded(None))]);
    assert_eq!(view.answers("save"), [&Answer::Store(StoreOutput::Saved)]);
    assert_eq!(
        view.answers("load"),
        [&Answer::Store(StoreOutput::Loaded(Some(r#"{"theme":"dark"}"#.into())))]
    );
    assert_eq!(std::fs::read_to_string(&file).unwrap(), r#"{"theme":"dark"}"#);

    let ino = |p: &Path| std::os::unix::fs::MetadataExt::ino(&std::fs::metadata(p).unwrap());
    let before = ino(&file);
    f.run(vec![Step::Store("again", StoreOp::Save(StoreFile::Settings, r#"{"theme":"dark"}"#.into()))]);
    let view = f.wait("the second save", |v| !v.answers("again").is_empty());
    assert_eq!(view.answers("again"), [&Answer::Store(StoreOutput::Saved)]);
    assert_eq!(ino(&file), before, "an unchanged save leaves the file alone");

    f.run(vec![Step::Store("changed", StoreOp::Save(StoreFile::Settings, "{}".into()))]);
    f.wait("the third save", |v| !v.answers("changed").is_empty());
    assert_ne!(ino(&file), before);
    assert_eq!(std::fs::read_to_string(&file).unwrap(), "{}");
    let names: Vec<_> = std::fs::read_dir(&f.support).unwrap().map(|e| e.unwrap().file_name()).collect();
    assert_eq!(names, ["settings.json"], "no temporary file is left");
}

#[test]
fn a_save_that_cannot_be_written_fails() {
    let f = Fixture::start();
    // The support folder is a file now.
    std::fs::remove_dir_all(&f.support).unwrap();
    std::fs::write(&f.support, "not a folder").unwrap();
    f.run(vec![Step::Store("save", StoreOp::Save(StoreFile::State, "{}".into()))]);
    let view = f.wait("the save", |v| !v.answers("save").is_empty());
    assert!(matches!(view.answers("save")[0], Answer::Store(StoreOutput::Failed(_))), "{view:?}");
}

// ----- time ---------------------------------------------------------------------------------------------

#[test]
fn sleeps_end_in_the_order_of_their_deadlines() {
    let f = Fixture::start();
    let started = Instant::now();
    f.run(vec![
        Step::Time("long", TimeOp::Sleep { ms: 120 }),
        Step::Time("short", TimeOp::Sleep { ms: 30 }),
        Step::Time("zero", TimeOp::Sleep { ms: 0 }),
        Step::Time("also zero", TimeOp::Sleep { ms: 0 }),
    ]);
    // `settle` waits for sleeps.
    let view = f.settled();
    assert!(started.elapsed() >= Duration::from_millis(120));
    assert_eq!(view.order(), ["zero", "also zero", "short", "long"]);
    assert!(view.got.iter().all(|(_, a)| *a == Answer::Time(TimeOutput::Slept)));
}

#[test]
fn now_is_local_time() {
    let f = Fixture::start();
    f.run(vec![Step::Time("now", TimeOp::Now)]);
    let view = f.settled();
    let Answer::Time(TimeOutput::Now(now)) = view.answers("now")[0] else { panic!("{view:?}") };
    let unix_ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as i64;
    assert!((unix_ms - now.unix_ms).abs() < 5_000);
    assert!((1..=12).contains(&now.month) && (1..=31).contains(&now.day));
    assert_eq!(now.utc_offset_min * 60 * 1000 % 60_000, 0);
}

// ----- the platform --------------------------------------------------------------------------------------

#[test]
fn platform_requests_reach_the_shell_in_order() {
    let f = Fixture::start();
    f.run(vec![
        Step::Platform(PlatformOp::OpenUrl("https://example.com".into())),
        Step::Platform(PlatformOp::Reveal("/v/a.md".into())),
        Step::Platform(PlatformOp::WriteClipboard("copied".into())),
        Step::Platform(PlatformOp::Beep),
        Step::Platform(PlatformOp::Quit),
    ]);
    f.settled();
    assert_eq!(
        *f.ui.calls.lock(),
        [
            Call::Url("https://example.com".into()),
            Call::Reveal("/v/a.md".into()),
            Call::Clipboard("copied".into()),
            Call::Beep,
            Call::Quit,
        ]
    );
}

#[test]
fn a_burst_of_events_renders_in_batches() {
    let f = Fixture::start();
    let before = f.ui.renders.load(Ordering::SeqCst);
    for _ in 0..500 {
        f.run(vec![]);
    }
    f.settled();
    let renders = f.ui.renders.load(Ordering::SeqCst) - before;
    assert!((1..500).contains(&renders), "{renders} renders for 500 events");
}

#[test]
fn a_shell_that_panics_while_rendering_does_not_stop_the_runtime() {
    let f = Fixture::start();
    f.ui.broken.store(true, Ordering::SeqCst);
    f.run(vec![Step::Time("now", TimeOp::Now)]);
    f.settled();
    f.ui.broken.store(false, Ordering::SeqCst);
    f.run(vec![Step::Time("later", TimeOp::Now)]);
    let view = f.settled();
    assert_eq!(view.order(), ["now", "later"]);
}

// ----- watching -------------------------------------------------------------------------------------------

fn changes(view: &View) -> Vec<(bool, Vec<String>)> {
    view.answers("watch")
        .into_iter()
        .filter_map(|a| match a {
            Answer::Watch(WatchEvent::Changed { structure, paths }) => Some((*structure, paths.clone())),
            _ => None,
        })
        .collect()
}

fn reported(view: &View, path: &str, structure: bool) -> bool {
    changes(view).iter().any(|(s, paths)| *s == structure && paths.iter().any(|p| p == path))
}

#[test]
fn the_watcher_tells_structure_from_content() {
    let f = Fixture::start();
    let old = f.root.join("old.md");
    std::fs::write(&old, "old").unwrap();
    // Let the creation leave the system's event buffers before watching.
    std::thread::sleep(Duration::from_millis(1500));
    f.run(vec![Step::Watch(
        "watch",
        WatchOp::Start {
            root: f.s(""),
            generation: 1,
        },
    )]);
    f.settled();
    std::thread::sleep(Duration::from_millis(300));

    // An edit in place is reported with the path as the core named the
    // vault: a content change where the system says what happened
    // (inotify). FSEvents keeps a new file's ItemCreated flag on every event
    // for it for several seconds (here 5 to 12 s; old.md is about 2 s old),
    // so on macOS the edit comes as Create + Modify, a structural change,
    // as any program's edit of a file it has just made does; the core
    // checks the paths either way.
    {
        use std::io::Write;
        let mut file = std::fs::OpenOptions::new().append(true).open(&old).unwrap();
        file.write_all(b" and more").unwrap();
    }
    let view = f.wait("the edit", |v| !changes(v).is_empty());
    let edit = f.s("old.md");
    let as_content = reported(&view, &edit, false);
    assert!(as_content || (cfg!(target_os = "macos") && reported(&view, &edit, true)), "{:?}", changes(&view));

    // A new file is a structure change.
    std::fs::write(f.root.join("new.md"), "new").unwrap();
    let view = f.wait("the new file", |v| reported(v, &f.s("new.md"), true));
    // Hidden files (the runtime's own temporary files among them) are not
    // reported.
    std::fs::write(f.root.join(".hidden.md"), "x").unwrap();
    std::fs::create_dir(f.root.join(".git")).unwrap();
    std::fs::write(f.root.join(".git/index"), "x").unwrap();
    std::thread::sleep(Duration::from_millis(600));
    let later = f.settled();
    let all: Vec<String> = changes(&later).into_iter().flat_map(|(_, p)| p).collect();
    let prefix = f.s("");
    assert!(
        all.iter().all(|p| p.strip_prefix(&prefix).is_some_and(|rel| !rel.contains("/."))),
        "{all:?}"
    );
    assert!(reported(&view, &f.s("new.md"), true));
}

#[test]
fn the_watcher_reports_panes_in_hidden_folders() {
    let f = Fixture::start();
    std::fs::create_dir_all(f.root.join("job")).unwrap();
    std::thread::sleep(Duration::from_millis(1500));
    f.run(vec![Step::Watch(
        "watch",
        WatchOp::Start {
            root: f.s(""),
            generation: 1,
        },
    )]);
    f.settled();
    std::thread::sleep(Duration::from_millis(300));

    // An agent makes the vault's panes folder and writes a pane.
    std::fs::create_dir_all(f.root.join(".sunderstone/panes")).unwrap();
    std::fs::write(f.root.join(".sunderstone/panes/Today.md"), "today").unwrap();
    f.wait("the new pane", |v| reported(v, &f.s(".sunderstone/panes/Today.md"), true));
    // A folder's pane, rewritten in place.
    std::fs::create_dir_all(f.root.join("job/.sunderstone/panes")).unwrap();
    std::fs::write(f.root.join("job/.sunderstone/panes/run.md"), "run").unwrap();
    f.wait("the folder's pane", |v| reported(v, &f.s("job/.sunderstone/panes/run.md"), true));
    {
        use std::io::Write;
        let mut file = std::fs::OpenOptions::new().append(true).open(f.root.join("job/.sunderstone/panes/run.md")).unwrap();
        file.write_all(b" more").unwrap();
    }
    f.wait("the changed pane", |v| {
        changes(v).iter().filter(|(_, p)| p.iter().any(|p| *p == f.s("job/.sunderstone/panes/run.md"))).count() >= 2
    });
    // Removed.
    std::fs::remove_file(f.root.join(".sunderstone/panes/Today.md")).unwrap();
    f.wait("the removed pane", |v| {
        changes(v).iter().filter(|(s, p)| *s && p.iter().any(|p| *p == f.s(".sunderstone/panes/Today.md"))).count() >= 2
    });
    // The rest of what is hidden stays quiet.
    let before = f.settled().answers("watch").len();
    std::fs::create_dir_all(f.root.join(".sunderstone/plugins")).unwrap();
    std::fs::write(f.root.join(".sunderstone/plugins/x.json"), "{}").unwrap();
    std::fs::write(f.root.join(".sunderstone/panes/.tmp.sunderstone-1-2.tmp"), "x").unwrap();
    std::thread::sleep(Duration::from_millis(800));
    let later = f.settled();
    let all: Vec<String> = changes(&later).into_iter().skip(before).flat_map(|(_, p)| p).collect();
    assert!(all.iter().all(|p| !p.contains("plugins") && !p.ends_with(".tmp")), "{all:?}");
}

#[test]
fn a_stopped_watcher_reports_nothing_more() {
    let f = Fixture::start();
    f.run(vec![Step::Watch(
        "watch",
        WatchOp::Start {
            root: f.s(""),
            generation: 7,
        },
    )]);
    f.settled();
    std::thread::sleep(Duration::from_millis(300));
    std::fs::write(f.root.join("a.md"), "a").unwrap();
    f.wait("the first file", |v| reported(v, &f.s("a.md"), true));

    // A Stop for another generation changes nothing; its own stops it.
    f.run(vec![Step::Notify(WatchOp::Stop { generation: 6 })]);
    f.settled();
    std::fs::write(f.root.join("b.md"), "b").unwrap();
    f.wait("the second file", |v| reported(v, &f.s("b.md"), true));

    f.run(vec![Step::Notify(WatchOp::Stop { generation: 7 })]);
    f.settled();
    let count = f.rt.view().answers("watch").len();
    std::fs::write(f.root.join("c.md"), "c").unwrap();
    std::thread::sleep(Duration::from_millis(800));
    assert_eq!(f.settled().answers("watch").len(), count);
}

#[test]
fn a_new_watch_replaces_the_old_one() {
    let f = Fixture::start();
    let other = f.tmp.path().join("other");
    std::fs::create_dir(&other).unwrap();
    f.run(vec![Step::Watch(
        "watch",
        WatchOp::Start {
            root: f.s(""),
            generation: 1,
        },
    )]);
    f.settled();
    f.run(vec![Step::Watch(
        "second",
        WatchOp::Start {
            root: other.to_str().unwrap().into(),
            generation: 2,
        },
    )]);
    f.settled();
    std::thread::sleep(Duration::from_millis(300));
    std::fs::write(f.root.join("a.md"), "a").unwrap();
    std::fs::write(other.join("b.md"), "b").unwrap();
    f.wait("the second watch", |v| !v.answers("second").is_empty());
    std::thread::sleep(Duration::from_millis(600));
    assert!(f.settled().answers("watch").is_empty(), "the replaced watch is quiet");
}

#[test]
fn watching_a_missing_folder_ends_the_stream() {
    let f = Fixture::start();
    f.run(vec![Step::Watch(
        "watch",
        WatchOp::Start {
            root: f.s("missing"),
            generation: 1,
        },
    )]);
    let view = f.settled();
    assert!(view.answers("watch").is_empty());
}

/// A shell's watcher (iOS's file presenter): the test tells its sinks what
/// changed.
#[derive(Default)]
struct ShellWatcher {
    /// Every watch started, with its sink and whether it was stopped.
    watches: Mutex<Vec<(String, WatchSink, Arc<AtomicBool>)>>,
}

struct Watch(Arc<AtomicBool>);

impl Drop for Watch {
    fn drop(&mut self) {
        self.0.store(true, Ordering::SeqCst);
    }
}

impl Watcher for ShellWatcher {
    fn watch(&self, root: &str, sink: WatchSink) -> Result<Box<dyn Send>, String> {
        if root.ends_with("missing") {
            return Err(format!("{root}: no such folder"));
        }
        let stopped = Arc::new(AtomicBool::new(false));
        self.watches.lock().push((root.to_string(), sink, stopped.clone()));
        Ok(Box::new(Watch(stopped)))
    }
}

impl ShellWatcher {
    fn sink(&self, i: usize) -> WatchSink {
        self.watches.lock()[i].1.clone()
    }

    fn stopped(&self, i: usize) -> bool {
        self.watches.lock()[i].2.load(Ordering::SeqCst)
    }
}

#[test]
fn a_shells_watcher_stands_in_for_notify() {
    let watcher = Arc::new(ShellWatcher::default());
    let w = watcher.clone();
    let f = Fixture::start_config(move |c| c.with_watcher(w));
    let watch = |generation, root: String| Step::Watch(if generation == 1 { "watch" } else { "second" }, WatchOp::Start { root, generation });
    f.run(vec![watch(1, f.s(""))]);
    f.settled();
    assert_eq!(watcher.watches.lock().len(), 1);
    // What the shell hears, as the notify watcher reports it: hidden paths
    // dropped (but panes), the paths under the root as the core named it.
    let real = std::fs::canonicalize(&f.root).unwrap();
    watcher.sink(0).changed(true, &[f.s("a.md"), f.s(".git/index"), real.join("b/c.md").to_str().unwrap().into()]);
    watcher.sink(0).changed(false, &[f.s(".sunderstone/panes/Today.md"), f.s(".obsidian/app.json")]);
    watcher.sink(0).changed(false, &[f.s(".a.md.sunderstone-1-2.tmp")]);
    watcher.sink(0).resync();
    let view = f.wait("the shell's news", |v| v.answers("watch").len() >= 3);
    assert_eq!(
        view.answers("watch"),
        [
            &Answer::Watch(WatchEvent::Changed { structure: true, paths: vec![f.s("a.md"), f.s("b/c.md")] }),
            &Answer::Watch(WatchEvent::Changed { structure: false, paths: vec![f.s(".sunderstone/panes/Today.md")] }),
            &Answer::Watch(WatchEvent::Resync),
        ]
    );
    // A new watch stops the old one; what the old sink says is dropped.
    f.run(vec![watch(2, f.s("sub"))]);
    f.settled();
    assert!(watcher.stopped(0) && !watcher.stopped(1));
    watcher.sink(0).changed(true, &[f.s("late.md")]);
    watcher.sink(1).changed(true, &[f.s("sub/x.md")]);
    let view = f.wait("the second watch", |v| !v.answers("second").is_empty());
    assert_eq!(view.answers("watch").len(), 3, "the replaced watch is quiet");
    // Its own Stop ends it; a watcher that can't watch ends the stream.
    f.run(vec![Step::Notify(WatchOp::Stop { generation: 2 })]);
    f.settled();
    assert!(watcher.stopped(1));
    f.run(vec![watch(3, f.s("missing"))]);
    f.settled();
    assert_eq!(watcher.watches.lock().len(), 2);
}

// ----- shutdown --------------------------------------------------------------------------------------------

#[test]
fn shutdown_finishes_the_last_saves_and_drops_sleeps() {
    let slow = SlowFs::new(Duration::from_millis(400));
    let f = Fixture::start_with(slow.clone());
    let note = f.root.join("note.md");
    // What the core writes when it hears it quits; a long sleep is pending.
    f.rt.dispatch(Ev::OnQuit(vec![
        Step::Fs("last save", write(note.to_str().unwrap().into(), "the last words")),
        Step::Store("state", StoreOp::Save(StoreFile::State, r#"{"tabs":[]}"#.into())),
    ]));
    f.run(vec![Step::Time("forever", TimeOp::Sleep { ms: 60_000 })]);
    let started = Instant::now();
    f.rt.shutdown();
    assert!(started.elapsed() < Duration::from_secs(5), "{:?}", started.elapsed());
    assert_eq!(std::fs::read_to_string(&note).unwrap(), "the last words");
    assert_eq!(std::fs::read_to_string(f.support.join("state.json")).unwrap(), r#"{"tabs":[]}"#);
    let view = f.rt.view();
    assert_eq!(view.quitting, 1);
    assert_eq!(view.order(), ["state", "last save"]);
    assert!(view.answers("forever").is_empty());
}

// ----- a core that panics ------------------------------------------------------------------------------------

/// A panic in `update` poisons the core's model: the runtime must end the
/// process (here a child process running just this test) rather than keep
/// a window that does nothing.
#[test]
fn a_panic_in_update_ends_the_app() {
    const CHILD: &str = "SUNDERSTONE_RUNTIME_PANIC_CHILD";
    if std::env::var_os(CHILD).is_some() {
        let f = Fixture::start();
        f.rt.dispatch(Ev::Panic);
        std::thread::sleep(Duration::from_secs(10));
        // Not reached: the parent checks for the abort.
        return;
    }
    let out = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "a_panic_in_update_ends_the_app", "--nocapture", "--test-threads=1"])
        .env(CHILD, "1")
        .output()
        .unwrap();
    use std::os::unix::process::ExitStatusExt;
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert_eq!(out.status.signal(), Some(libc::SIGABRT), "{:?}\n{stderr}", out.status);
    assert!(stderr.contains("the core failed on purpose"), "{stderr}");
}

// ----- agents ---------------------------------------------------------------------------------------------------

/// An executable script in the fixture's folder (outside the vault).
fn script(f: &Fixture, name: &str, body: &str) -> String {
    use std::os::unix::fs::PermissionsExt;
    let path = f.tmp.path().join(name);
    std::fs::write(&path, format!("#!/bin/sh\n{body}")).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    path.to_str().unwrap().to_string()
}

fn agent_events(view: &View, label: &str) -> Vec<AgentEvent> {
    view.answers(label)
        .into_iter()
        .filter_map(|a| match a {
            Answer::Agent(e) => Some(e.clone()),
            _ => None,
        })
        .collect()
}

fn ended(view: &View, label: &str) -> bool {
    agent_events(view, label).iter().any(|e| matches!(e, AgentEvent::Exited { .. } | AgentEvent::Failed(_)))
}

fn start_agent(f: &Fixture, label: &'static str, run: u64, program: String, args: &[&str]) {
    f.run(vec![Step::Agent(
        label,
        AgentOp::Start {
            run,
            cwd: f.s(""),
            program,
            args: args.iter().map(|a| a.to_string()).collect(),
            env: vec![("SUNDERSTONE_TEST".into(), "yes".into())],
            path_first: Vec::new(),
        },
    )]);
}

#[test]
fn an_agent_runs_in_its_folder_and_its_lines_come_back_in_order() {
    let f = Fixture::start();
    let program = script(
        &f,
        "agent.sh",
        r#"echo '{"type":"system","subtype":"init","session_id":"s1"}'
echo "cwd=$(pwd -P)"
echo "arg=$1"
echo "env=$SUNDERSTONE_TEST"
echo 'a warning' >&2
printf 'caf\303\251 \377 end'
exit 3
"#,
    );
    start_agent(&f, "run", 1, program, &["hello world"]);
    let view = f.wait("the agent's end", |v| ended(v, "run"));
    let events = agent_events(&view, "run");
    assert!(matches!(events[0], AgentEvent::Started { pid } if pid > 0), "{events:?}");
    assert_eq!(events.last(), Some(&AgentEvent::Exited { code: Some(3) }));
    let lines: Vec<&str> = events
        .iter()
        .filter_map(|e| match e {
            AgentEvent::Line(l) => Some(l.as_str()),
            _ => None,
        })
        .collect();
    let real = std::fs::canonicalize(&f.root).unwrap();
    assert_eq!(
        lines,
        [
            r#"{"type":"system","subtype":"init","session_id":"s1"}"#,
            &format!("cwd={}", real.display()),
            "arg=hello world",
            "env=yes",
            "café \u{fffd} end",
        ]
    );
    assert!(events.contains(&AgentEvent::Stderr("a warning".into())));
}

#[test]
fn a_runs_own_folders_come_first_on_its_path() {
    use std::os::unix::fs::PermissionsExt;
    let f = Fixture::start();
    // A helper only its first folder has, found by its bare name.
    let helpers = f.tmp.path().join("Helpers");
    std::fs::create_dir_all(&helpers).unwrap();
    let tool = helpers.join("sunderstone-test-tool");
    std::fs::write(&tool, "#!/bin/sh\necho \"tool says $1\"\n").unwrap();
    std::fs::set_permissions(&tool, std::fs::Permissions::from_mode(0o755)).unwrap();
    // A script without the execute bit, run by its interpreter.
    let file = f.tmp.path().join("plain.sh");
    std::fs::write(&file, "echo \"path=$PATH\"\nsunderstone-test-tool hi\n").unwrap();
    f.run(vec![Step::Agent(
        "run",
        AgentOp::Start {
            run: 3,
            cwd: f.s(""),
            program: "/bin/sh".into(),
            args: vec![file.to_str().unwrap().to_string()],
            env: Vec::new(),
            path_first: vec![helpers.to_str().unwrap().to_string()],
        },
    )]);
    let view = f.wait("its end", |v| ended(v, "run"));
    let events = agent_events(&view, "run");
    assert_eq!(events.last(), Some(&AgentEvent::Exited { code: Some(0) }), "{events:?}");
    let path = events.iter().find_map(|e| if let AgentEvent::Line(l) = e { l.strip_prefix("path=") } else { None }).unwrap();
    assert!(path.starts_with(&format!("{}:", helpers.display())), "{path}");
    assert!(path.split(':').skip(1).any(|d| d == "/bin" || d == "/usr/bin"), "the login shell's after it: {path}");
    assert!(events.contains(&AgentEvent::Line("tool says hi".into())), "{events:?}");
}

#[test]
fn a_cancelled_agent_stops_with_what_it_started() {
    let f = Fixture::start();
    let marker = f.tmp.path().join("child-still-here");
    // It starts a child of its own that would leave a mark if it lived.
    let body = format!("(sleep 2; touch '{}') &\necho ready\nsleep 30\n", marker.display());
    start_agent(&f, "run", 7, script(&f, "slow.sh", &body), &[]);
    f.wait("ready", |v| agent_events(v, "run").contains(&AgentEvent::Line("ready".into())));
    let asked = Instant::now();
    f.run(vec![Step::NotifyAgent(AgentOp::Cancel { run: 7 })]);
    let view = f.wait("the end", |v| ended(v, "run"));
    assert!(asked.elapsed() < Duration::from_secs(2), "{:?}", asked.elapsed());
    assert_eq!(agent_events(&view, "run").last(), Some(&AgentEvent::Exited { code: None }), "a signal ended it");
    std::thread::sleep(Duration::from_millis(2500));
    assert!(!marker.exists(), "its process group went with it");
    // Cancelling a run that ended does nothing.
    f.run(vec![Step::NotifyAgent(AgentOp::Cancel { run: 7 })]);
    f.settled();
}

#[test]
fn an_agent_that_ignores_sigterm_is_killed() {
    let f = Fixture::start();
    start_agent(&f, "run", 8, script(&f, "stubborn.sh", "trap '' TERM\necho ready\nsleep 30\n"), &[]);
    f.wait("ready", |v| agent_events(v, "run").contains(&AgentEvent::Line("ready".into())));
    let asked = Instant::now();
    f.run(vec![Step::NotifyAgent(AgentOp::Cancel { run: 8 })]);
    f.wait("the end", |v| ended(v, "run"));
    let took = asked.elapsed();
    assert!(took >= Duration::from_millis(2500) && took < Duration::from_secs(8), "{took:?}");
}

#[test]
fn an_agent_that_cannot_start_says_why() {
    let f = Fixture::start();
    start_agent(&f, "missing", 1, f.s("no-such-agent"), &[]);
    start_agent(&f, "unknown", 2, "sunderstone-no-such-agent-program".into(), &[]);
    let view = f.wait("both", |v| ended(v, "missing") && ended(v, "unknown"));
    let [AgentEvent::Failed(why)] = &agent_events(&view, "missing")[..] else { panic!("{view:?}") };
    assert!(why.contains("no-such-agent"), "{why}");
    let [AgentEvent::Failed(why)] = &agent_events(&view, "unknown")[..] else { panic!("{view:?}") };
    assert!(why.contains("couldn’t find “sunderstone-no-such-agent-program”"), "{why}");
}

#[test]
fn shutdown_stops_the_agents() {
    let f = Fixture::start();
    let marker = f.tmp.path().join("survived");
    let body = format!("echo ready\nsleep 3\ntouch '{}'\n", marker.display());
    start_agent(&f, "run", 1, script(&f, "long.sh", &body), &[]);
    f.wait("ready", |v| agent_events(v, "run").contains(&AgentEvent::Line("ready".into())));
    let started = Instant::now();
    f.rt.shutdown();
    assert!(started.elapsed() < Duration::from_secs(3), "{:?}", started.elapsed());
    std::thread::sleep(Duration::from_millis(3500));
    assert!(!marker.exists(), "the agent didn't outlive the app");
}

/// The Sunderstone core runs a folder's script: found up the folder chain, run
/// by `/bin/sh` (no shebang, no execute bit) in the folder it was run for,
/// with Sunderstone's environment and the `sunderstone` helper (a stand-in here)
/// first on its `PATH`; one that fails says so in a notice.
#[test]
fn the_sunderstone_core_runs_a_folders_script() {
    use sunderstone_runtime::BridgeConfig;
    use std::os::unix::fs::PermissionsExt;
    let tmp = tempfile::tempdir().unwrap();
    let base = tmp.path().canonicalize().unwrap();
    let vault = base.join("vault");
    std::fs::create_dir_all(vault.join("job/.sunderstone/scripts")).unwrap();
    std::fs::create_dir_all(vault.join(".sunderstone/scripts")).unwrap();
    std::fs::write(vault.join("job/Spec.md"), "Spec\n").unwrap();
    let out = base.join("out.txt");
    let script = format!(
        "# description: Writes what it gets\n{{\n  echo \"pwd=$(pwd -P)\"\n  echo \"folder=$SUNDERSTONE_FOLDER\"\n  echo \"vault=$SUNDERSTONE_VAULT\"\n  echo \"socket=$SUNDERSTONE_SOCKET\"\n  echo \"note=$SUNDERSTONE_NOTE\"\n  echo \"path=$PATH\"\n  sunderstone app notify \"Hello from a script\"\n}} > '{}'\n",
        out.display()
    );
    std::fs::write(vault.join(".sunderstone/scripts/hello.sh"), script).unwrap();
    std::fs::write(vault.join("job/.sunderstone/scripts/broken"), "#!/bin/sh\necho 'half way'\necho 'it broke' >&2\nexit 4\n").unwrap();
    // The helper: says what it was asked.
    let helpers = base.join("Sunderstone.app/Contents/Helpers");
    std::fs::create_dir_all(&helpers).unwrap();
    let asked = base.join("asked.txt");
    let helper = helpers.join("sunderstone");
    std::fs::write(&helper, format!("#!/bin/sh\necho \"$@\" > '{}'\n", asked.display())).unwrap();
    std::fs::set_permissions(&helper, std::fs::Permissions::from_mode(0o755)).unwrap();

    let support = base.join("support");
    std::fs::create_dir_all(&support).unwrap();
    std::fs::write(support.join("settings.json"), format!(r#"{{"vault": "{}"}}"#, vault.display())).unwrap();
    let config = Config::at(&support).with_bridge(BridgeConfig { helper: Some(helper.clone()), approvals: false, shell: false });
    let rt = Runtime::start(config, Arc::new(Recorder::default()));
    let deadline = Instant::now() + WAIT;
    while rt.view().vault.is_none() || sunderstone_app::scripts::available(&rt.view().scripts, "job").len() < 2 {
        assert!(Instant::now() < deadline, "the scripts weren't found: {:?}", rt.view().scripts);
        std::thread::sleep(Duration::from_millis(10));
    }
    let found = sunderstone_app::scripts::available(&rt.view().scripts, "job");
    assert_eq!(
        found.iter().map(|s| (s.name.as_str(), s.description.as_str())).collect::<Vec<_>>(),
        [("broken", ""), ("hello", "Writes what it gets")]
    );
    let note = rt.view().windows.iter().find_map(|w| w.note.as_ref().map(|n| vault.join(&n.path))).expect("a note open");

    rt.dispatch(sunderstone_app::Event::Script(sunderstone_app::ScriptInput::Run { name: "hello".into(), folder: Some("job".into()) }));
    while !asked.exists() {
        assert!(Instant::now() < deadline, "the script didn't run");
        std::thread::sleep(Duration::from_millis(10));
    }
    let said = std::fs::read_to_string(&out).unwrap();
    let get = |key: &str| said.lines().find_map(|l| l.strip_prefix(&format!("{key}="))).unwrap_or_else(|| panic!("{key} in {said}")).to_string();
    let job = vault.join("job");
    assert_eq!(get("pwd"), job.display().to_string(), "the folder it was run for");
    assert_eq!(get("folder"), job.display().to_string());
    assert_eq!(get("vault"), vault.display().to_string());
    assert_eq!(get("socket"), support.join("sunderstone.sock").display().to_string());
    assert_eq!(get("note"), note.display().to_string());
    assert!(get("path").starts_with(&format!("{}:", helpers.display())), "{}", get("path"));
    assert_eq!(std::fs::read_to_string(&asked).unwrap(), "app notify Hello from a script\n", "sunderstone on its PATH");
    assert!(rt.settle(WAIT));
    assert!(rt.view().notices.is_empty(), "it went well: {:?}", rt.view().notices);

    // One that fails: a notice with its last line of standard error.
    rt.dispatch(sunderstone_app::Event::Script(sunderstone_app::ScriptInput::Run { name: "broken".into(), folder: Some("job".into()) }));
    loop {
        assert!(rt.settle(WAIT));
        if rt.view().notices.iter().any(|n| n.text == "“broken” failed: it broke") {
            break;
        }
        assert!(Instant::now() < deadline, "no notice: {:?}", rt.view().notices);
        std::thread::sleep(Duration::from_millis(10));
    }
    rt.shutdown();
}

/// The Sunderstone core with a fake Claude Code: a run started in a folder in
/// the background edits a note, the core reads its stream, and a
/// notification says how it went.
#[test]
fn the_sunderstone_core_runs_a_fake_agent() {
    use sunderstone_app::agents::RunState;
    let tmp = tempfile::tempdir().unwrap();
    let vault = tmp.path().join("vault");
    std::fs::create_dir_all(vault.join("job")).unwrap();
    std::fs::write(vault.join("job/Spec.md"), "- [ ] ship it\n").unwrap();
    let vault_s = vault.to_str().unwrap().to_string();
    let agent = tmp.path().join("fake-claude");
    let body = r#"#!/bin/sh
# A stand-in for `claude -p <prompt> --output-format stream-json --verbose`.
note="$2/Spec.md"
echo '{"type":"system","subtype":"init","session_id":"fake-1","model":"fake"}'
echo "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"Asked: $1\"}]},\"parent_tool_use_id\":null}"
echo "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"Edit\",\"input\":{\"file_path\":\"$note\",\"old_string\":\"[ ]\",\"new_string\":\"[x]\"}}]},\"parent_tool_use_id\":null}"
printf -- '- [x] ship it\n' > "$note"
echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"ok"}]}}'
echo '{"type":"result","subtype":"success","is_error":false,"result":"Shipped.","duration_ms":1500,"num_turns":2,"total_cost_usd":0.01,"session_id":"fake-1"}'
"#;
    std::fs::write(&agent, body).unwrap();
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&agent, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let support = tmp.path().join("support");
    std::fs::create_dir_all(&support).unwrap();
    let settings = format!(
        r#"{{"vault": "{vault_s}", "agent_command": ["{}", "{{prompt}}", "{{cwd}}"]}}"#,
        agent.display()
    );
    std::fs::write(support.join("settings.json"), settings).unwrap();
    let ui = Arc::new(Recorder::default());
    let rt = Runtime::start(Config::at(&support), ui.clone());
    let deadline = Instant::now() + WAIT;
    while rt.view().vault.is_none() {
        assert!(Instant::now() < deadline, "the vault didn't open");
        std::thread::sleep(Duration::from_millis(10));
    }
    rt.dispatch(sunderstone_app::Event::Agent(sunderstone_app::AgentInput::Start {
        folder: Some("job".into()),
        skill: None,
        prompt: Some("Ship it".into()),
        note: Some("job/Spec.md".into()),
        request: None,
    }));
    let run = loop {
        assert!(rt.settle(WAIT));
        let view = rt.view();
        if let Some(run) = view.runs.first().filter(|r| !matches!(r.state, RunState::Starting | RunState::Running)) {
            break run.clone();
        }
        assert!(Instant::now() < deadline, "the run didn't end: {:?}", view.runs);
        std::thread::sleep(Duration::from_millis(10));
    };
    assert_eq!(run.state, RunState::Done { ok: true }, "{run:?}");
    assert_eq!(run.session.as_deref(), Some("fake-1"));
    assert_eq!(run.changed, ["job/Spec.md"]);
    assert_eq!(run.result.as_deref(), Some("Shipped."));
    assert_eq!(std::fs::read_to_string(vault.join("job/Spec.md")).unwrap(), "- [x] ship it\n");
    assert!(rt.view().panes.is_empty(), "no pane");
    let note = Call::Notify(Some("Ship it".into()), "Shipped.".into(), Some("claude://resume?session=fake-1".into()));
    let deadline = Instant::now() + WAIT;
    while !ui.calls.lock().contains(&note) {
        assert!(Instant::now() < deadline, "no notification: {:?}", ui.calls.lock());
        std::thread::sleep(Duration::from_millis(10));
    }
    rt.shutdown();
}
