//! Sunderstone's effect runtime: the side of the Crux app that touches files,
//! watchers, clocks and the settings files.
//!
//! [`Runtime::start`] creates the [`Sunderstone`] core and a runtime thread that
//! owns every call that changes it (`process_event`, `resolve`) and every
//! request still waiting for an answer, so events and answers are applied
//! in one deterministic order. Blocking work (file operations) runs on a
//! cached worker pool through a [`FileSystem`]; workers never touch the
//! core, they send their result back to the runtime thread as a task. After
//! each batch of messages (at most [`BATCH`]) the shell's [`Ui::render`] is
//! called once if the core asked for a render.
//!
//! Threads, all named `sunderstone-*`:
//! * `sunderstone-runtime`: the core and the request tables.
//! * `sunderstone-worker`: a pool that grows when every worker is busy and
//!   shrinks when they idle.
//! * `sunderstone-store`: reads and writes the support folder's files in order.
//! * `sunderstone-timer`: `TimeOp::Sleep`.
//! * `sunderstone-watch`: gathers a vault watcher's events into batches.
//! * `sunderstone-agent` (one per agent run or folder script) and
//!   `sunderstone-agent-out` (its output's readers).
//! * `sunderstone-bridge` (with [`Config::bridge`]): the agents' socket, with a
//!   `sunderstone-bridge-in` and an `sunderstone-bridge-out` thread per connection.
//! * `sunderstone-remote` (with [`Config::bridge`], while the settings turn it
//!   on): remote access, MCP over HTTP ([`remote`]), with a
//!   `sunderstone-remote-conn` thread per connection.
//!
//! How each operation is carried out:
//! * `LockOp`: on a worker: a password takes a moment.
//! * `FsOp`: on a worker, through [`Config::file_system`]. Operations on the
//!   same path run one after another in the order they were asked for.
//! * `WatchOp::Start`: a recursive `notify` watcher (visible paths, the
//!   `.sunderstone/panes` and `.sunderstone/scripts` folders' files and the agent
//!   skills), or the shell's
//!   own ([`Config::watcher`]: iOS); batches resolve the stream until
//!   `Stop` with its generation, a newer `Start`, or the core dropping the
//!   stream.
//! * `StoreOp`: on the store thread, in order; a save that changes nothing
//!   writes nothing.
//! * `TimeOp::Now` at once (the user's time zone), `Sleep` on the timer.
//! * `PlatformOp` and `Render`: the shell's [`Ui`], on the runtime thread.
//! * `AgentOp::Start`: a child process (an agent, a folder's script) on
//!   threads of its own ([`agent`]);
//!   its events resolve the stream until it exited. `Cancel`: SIGTERM to
//!   its process group, SIGKILL three seconds later. Runs don't count as
//!   activity for `settle` (like idle watchers); their events do.
//! * `BridgeOp::Reply`: the answer goes to its connection's writer
//!   ([`bridge`]); requests come in as events (`CoreApp::bridge_event`).
//! * `BridgeOp::Remote`: remote access stops, then listens where it says
//!   (making the token first, if there is none); `NewToken` replaces the
//!   token. Both answer with `BridgeEvent::Remote` ([`remote`]).

pub mod agent;
pub mod bridge;
pub mod disk;
mod exec;
mod meta;
pub mod remote;
mod store;
pub mod support;
mod watch;

use std::any::Any;
use std::collections::{HashMap, VecDeque};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc;
use std::thread::{JoinHandle, ThreadId};
use std::time::{Duration, Instant};

use crux_core::{App, Core, Request, RequestHandle, Resolvable, ResolveError};
use sunderstone_app::{
    AgentEvent, AgentOp, BridgeEvent, BridgeInfo, BridgeOp, Effect, Event, FsOp, FsOutput, Sunderstone, LocalTime, LockOp, LockOutput, PlatformOp,
    RemoteListen, StoreOp, StoreOutput, TimeOp, TimeOutput, WatchEvent, WatchOp,
};
use sunderstone_app::bridge::RemoteStatus;
use parking_lot::Mutex;

pub use crate::bridge::{BridgeConfig, BridgeStats};
pub use crate::disk::{FileSystem, LocalFs};
pub use crate::watch::{WatchSink, Watcher};
pub use crate::support::{ephemeral_dir, standard_dir};

use crate::exec::{Activity, Inbox, Msg, Pool, Timer};
use crate::store::Store;

/// What the runtime asks of the window system. Called on the runtime
/// thread: the shell hops to its UI thread. Never call
/// [`Runtime::shutdown`] from inside one of these (hop first).
pub trait Ui: Send + Sync + 'static {
    /// The view changed: read [`Runtime::view`] and redraw.
    fn render(&self);
    fn open_url(&self, url: &str);
    /// Shows a file or folder in Finder (or the system file manager).
    fn reveal(&self, path: &str);
    fn write_clipboard(&self, text: String);
    fn beep(&self);
    /// The core saved what it had: end the app. The shell then calls
    /// [`Runtime::shutdown`] (which sends `Quitting` once more).
    fn quit(&self);
    /// A system notification from Sunderstone (`PlatformOp::Notify`: an agent's
    /// `app.notify`, a run that ended), its click opening `open` (a URL).
    /// Shells that can't show one leave it (the core shows a notice too).
    fn notify(&self, title: Option<&str>, body: &str, open: Option<&str>) {
        let _ = (title, body, open);
    }
}

/// Where the runtime keeps things and how it reaches files.
#[derive(Clone)]
pub struct Config {
    /// Holds `settings.json`, `state.json` and `keymap.json`.
    pub support_dir: PathBuf,
    /// `support_dir` is a scratch folder: it is removed at shutdown.
    pub ephemeral: bool,
    /// Carries out the file operations ([`LocalFs`] unless a shell brings
    /// its own, as iOS does: coordinated, in security-scoped folders).
    pub file_system: Arc<dyn FileSystem>,
    /// Watches the vault (`None`, the default: `notify`). iOS brings its
    /// own: a file presenter, which hears iCloud Drive's and File
    /// Providers' coordinated changes.
    pub watcher: Option<Arc<dyn Watcher>>,
    /// The agents' socket ([`bridge`]): listens in the support folder while
    /// the runtime runs. `None` (the default): no socket.
    pub bridge: Option<BridgeConfig>,
}

impl Config {
    /// This user's support folder ([`standard_dir`]).
    pub fn standard() -> Config {
        Config::at(standard_dir())
    }

    /// A fresh temporary support folder, removed at shutdown: scripted and
    /// test runs start from the defaults and save nothing over the user's.
    pub fn ephemeral() -> Config {
        Config {
            ephemeral: true,
            ..Config::at(ephemeral_dir())
        }
    }

    /// The support folder `dir`, as it is.
    pub fn at(dir: impl Into<PathBuf>) -> Config {
        Config {
            support_dir: dir.into(),
            ephemeral: false,
            file_system: Arc::new(LocalFs),
            watcher: None,
            bridge: None,
        }
    }

    pub fn with_file_system(self, file_system: Arc<dyn FileSystem>) -> Config {
        Config { file_system, ..self }
    }

    /// With the shell's watcher in place of `notify`.
    pub fn with_watcher(self, watcher: Arc<dyn Watcher>) -> Config {
        Config { watcher: Some(watcher), ..self }
    }

    /// With the agents' socket.
    pub fn with_bridge(self, bridge: BridgeConfig) -> Config {
        Config { bridge: Some(bridge), ..self }
    }
}

/// An app the runtime can drive: [`Sunderstone`], or a stand-in in tests. It
/// asks for Sunderstone's [`Effect`]s and has a start and a quit event.
pub trait CoreApp: App<Effect = Effect, Model: Default + Send + Sync> + Default + Send + Sync + 'static {
    /// The first event, sent by [`Runtime::start`].
    fn start_event(seed: u64, now: LocalTime) -> Self::Event;
    /// Sent by [`Runtime::shutdown`]: write what is pending.
    fn quitting_event() -> Self::Event;
    /// The bridge's news as an event (`None`: the app has no bridge, and
    /// its requests are answered with an error).
    fn bridge_event(event: BridgeEvent) -> Option<Self::Event> {
        let _ = event;
        None
    }
}

impl CoreApp for Sunderstone {
    fn start_event(seed: u64, now: LocalTime) -> Event {
        Event::Start { seed, now }
    }

    fn quitting_event() -> Event {
        Event::Quitting
    }

    fn bridge_event(event: BridgeEvent) -> Option<Event> {
        Some(Event::Bridge(event))
    }
}

/// How long [`Runtime::shutdown`] waits for the runtime thread.
const SHUTDOWN_TIMEOUT: Duration = Duration::from_secs(20);
/// How long shutdown waits for the file and settings work the core asked
/// for (the last saves) before giving up on it.
const DRAIN_TIMEOUT: Duration = Duration::from_secs(10);
/// Messages handled before the view is rendered, even if more are queued.
pub const BATCH: usize = 64;
/// Sleeps this long or longer (the core's 1 s vault poll, notice
/// timeouts) are background timers that `Runtime::settle` doesn't wait for.
pub const BACKGROUND_SLEEP_MS: u64 = 1000;

/// A running app: the core and the threads that answer it. Cheap to clone;
/// `Send + Sync`.
pub struct Runtime<A: CoreApp = Sunderstone> {
    inner: Arc<Inner<A>>,
}

impl<A: CoreApp> Clone for Runtime<A> {
    fn clone(&self) -> Self {
        Runtime {
            inner: self.inner.clone(),
        }
    }
}

struct Inner<A: CoreApp> {
    core: Arc<Core<A>>,
    inbox: Inbox<A>,
    thread: Mutex<Option<JoinHandle<()>>>,
    thread_id: Option<ThreadId>,
    stopped: AtomicBool,
    bridge: Arc<bridge::BridgeActivity>,
}

impl Runtime<Sunderstone> {
    /// Creates the Sunderstone core, starts the runtime's threads and sends
    /// `Event::Start` with a seed and the time now.
    pub fn start(config: Config, ui: Arc<dyn Ui>) -> Runtime<Sunderstone> {
        Runtime::start_app(config, ui)
    }
}

impl<A: CoreApp> Runtime<A> {
    /// [`Runtime::start`] for any [`CoreApp`].
    pub fn start_app(config: Config, ui: Arc<dyn Ui>) -> Runtime<A> {
        let activity = Activity::default();
        let (inbox, rx) = Inbox::new(activity.clone());
        let core = Arc::new(Core::<A>::new());
        if let Err(err) = std::fs::create_dir_all(&config.support_dir) {
            log::error!("cannot create {}: {err}", config.support_dir.display());
        }
        let mut ready = None;
        let bridge_activity = Arc::new(bridge::BridgeActivity::default());
        let listener = config.bridge.as_ref().and_then(|b| {
            let path = bridge::socket_path(&config.support_dir);
            match bridge::listen(path.clone(), inbox.clone(), bridge_activity.clone()) {
                Ok(listener) => {
                    ready = Some(BridgeInfo {
                        socket: path.to_string_lossy().into_owned(),
                        mcp_config: config.support_dir.join(bridge::MCP_CONFIG).to_string_lossy().into_owned(),
                        helper: b.helper.as_ref().map(|h| h.to_string_lossy().into_owned()),
                        approvals: b.approvals,
                        shell: b.shell,
                    });
                    Some(listener)
                }
                Err(err) => {
                    log::error!("the agents’ bridge can’t listen at {}: {err}", path.display());
                    None
                }
            }
        });
        let rt = Rt {
            core: core.clone(),
            ui,
            inbox: inbox.clone(),
            pool: Pool::new(activity),
            timer: Timer::start(inbox.clone()),
            store: Store::start(config.support_dir.clone(), inbox.clone()),
            file_system: config.file_system,
            watcher: config.watcher,
            lanes: HashMap::new(),
            fs_running: 0,
            store_pending: 0,
            watch: None,
            watch_serial: 0,
            agents: HashMap::new(),
            has_bridge: config.bridge.is_some(),
            bridge: listener,
            bridge_conns: HashMap::new(),
            bridge_activity: bridge_activity.clone(),
            remote: None,
            remote_status: RemoteStatus::default(),
            effects: VecDeque::new(),
            render: false,
            draining: None,
            support_dir: config.support_dir,
            ephemeral: config.ephemeral,
        };
        let thread = std::thread::Builder::new()
            .name("sunderstone-runtime".into())
            .spawn(move || rt.run(rx));
        let (thread, thread_id) = match thread {
            Ok(handle) => {
                let id = handle.thread().id();
                (Some(handle), Some(id))
            }
            Err(err) => {
                log::error!("cannot start the runtime thread: {err}");
                (None, None)
            }
        };
        let runtime = Runtime {
            inner: Arc::new(Inner {
                core,
                inbox,
                thread: Mutex::new(thread),
                thread_id,
                stopped: AtomicBool::new(false),
                bridge: bridge_activity,
            }),
        };
        runtime.dispatch(A::start_event(seed(), local_now()));
        if let Some(event) = ready.and_then(|info| A::bridge_event(BridgeEvent::Ready(info))) {
            runtime.dispatch(event);
        }
        runtime
    }

    /// Queues an event for the core; returns at once.
    pub fn dispatch(&self, event: A::Event) {
        self.inner.inbox.send(Msg::Event(event));
    }

    /// What the shells draw now.
    pub fn view(&self) -> A::ViewModel {
        self.inner.core.view()
    }

    /// What the agents' bridge is doing now: connections open, requests so
    /// far (zeros without a bridge). A shell that quits when idle waits
    /// while a connection is open or requests keep coming.
    pub fn bridge_activity(&self) -> BridgeStats {
        self.inner.bridge.stats()
    }

    /// Waits until nothing is going on: no message queued, no file or
    /// settings work running, no sleep about to end, no watcher batch being
    /// gathered. Watchers waiting for changes do not count (a change the
    /// runtime has not heard of yet cannot be waited for). `false` if that
    /// did not happen within `timeout`.
    pub fn settle(&self, timeout: Duration) -> bool {
        let deadline = Instant::now() + timeout;
        let activity = self.inner.inbox.activity();
        loop {
            if activity.is_idle() {
                return true;
            }
            if Instant::now() >= deadline {
                return false;
            }
            std::thread::sleep(Duration::from_millis(1));
        }
    }

    /// Tells the core the app quits, carries out the file and settings
    /// work that follows (the last saves; at most ten seconds), then
    /// stops the watcher, the timer and the threads, and removes an
    /// ephemeral support folder. Sleeps still pending are dropped. Later
    /// calls do nothing; dropping the last handle does the same.
    pub fn shutdown(&self) {
        self.inner.shutdown();
    }
}

impl<A: CoreApp> Inner<A> {
    fn shutdown(&self) {
        if self.stopped.swap(true, Ordering::SeqCst) {
            return;
        }
        self.inbox.send(Msg::Event(A::quitting_event()));
        let (tx, rx) = mpsc::channel();
        if !self.inbox.send(Msg::Shutdown(tx)) {
            return;
        }
        if self.thread_id == Some(std::thread::current().id()) {
            // Called from a `Ui` method: the runtime thread cannot wait for
            // itself. It stops once it gets to the message.
            log::error!("Runtime::shutdown called on the runtime thread; not waiting for it");
            return;
        }
        if rx.recv_timeout(SHUTDOWN_TIMEOUT).is_err() {
            log::error!("the runtime did not stop within {SHUTDOWN_TIMEOUT:?}");
            return;
        }
        if let Some(thread) = self.thread.lock().take() {
            let _ = thread.join();
        }
    }
}

impl<A: CoreApp> Drop for Inner<A> {
    fn drop(&mut self) {
        self.shutdown();
    }
}

/// The moment now, in the user's time zone.
pub fn local_now() -> LocalTime {
    local_time(chrono::Local::now())
}

/// `time` as the core reads it.
pub fn local_time<Tz: chrono::TimeZone>(time: chrono::DateTime<Tz>) -> LocalTime {
    use chrono::{Datelike, Offset, Timelike};
    LocalTime {
        unix_ms: time.timestamp_millis(),
        year: time.year(),
        month: time.month() as u8,
        day: time.day() as u8,
        hour: time.hour() as u8,
        minute: time.minute() as u8,
        second: time.second() as u8,
        utc_offset_min: time.offset().fix().local_minus_utc() / 60,
    }
}

fn seed() -> u64 {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(0);
    let mut z = nanos ^ (u64::from(std::process::id()) << 32);
    z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
    z ^ (z >> 31)
}

// ----- the runtime thread ------------------------------------------------------------------

struct WatchEntry {
    handle: RequestHandle<WatchEvent>,
    /// The core's generation, for `Stop`.
    generation: u64,
    /// The runtime's own count: tells this watcher's batches from those of
    /// one it replaced.
    serial: u64,
    /// The watch (`notify`'s or the shell's): dropping it stops it.
    _watching: Box<dyn Send>,
}

/// An agent run under way.
struct AgentEntry {
    handle: RequestHandle<AgentEvent>,
    proc: Arc<agent::Proc>,
}

/// Shutdown has begun: the last work is being finished.
struct Drain {
    ack: mpsc::Sender<()>,
    deadline: Instant,
}

/// The state the runtime thread owns.
pub(crate) struct Rt<A: CoreApp> {
    core: Arc<Core<A>>,
    ui: Arc<dyn Ui>,
    inbox: Inbox<A>,
    pool: Pool,
    timer: Timer<A>,
    store: Store,
    file_system: Arc<dyn FileSystem>,
    /// The shell's watcher, if it brings one.
    watcher: Option<Arc<dyn Watcher>>,
    /// File operations waiting for an earlier one on the same path, by path.
    /// A path is in here while an operation on it runs.
    lanes: HashMap<String, VecDeque<Request<FsOp>>>,
    fs_running: usize,
    store_pending: usize,
    watch: Option<WatchEntry>,
    watch_serial: u64,
    /// Agent runs under way, by the core's run id.
    agents: HashMap<u64, AgentEntry>,
    /// The runtime has the agents' bridge ([`Config::bridge`]): remote
    /// access may listen.
    has_bridge: bool,
    /// The agents' socket, while it listens.
    bridge: Option<bridge::Listener>,
    /// Where each open connection's answers go (the socket's, and each
    /// remote call's).
    pub(crate) bridge_conns: HashMap<u64, mpsc::Sender<String>>,
    bridge_activity: Arc<bridge::BridgeActivity>,
    /// Remote access, while it listens, and what the core was told of it.
    remote: Option<remote::Listener>,
    remote_status: RemoteStatus,
    /// Effects still to be carried out, in the order the core issued them.
    effects: VecDeque<Effect>,
    /// The core asked for a render in this batch.
    render: bool,
    draining: Option<Drain>,
    support_dir: PathBuf,
    ephemeral: bool,
}

/// Resolves through `Core::resolve` without tripping its debug assertion:
/// a request the core no longer listens to (a stream it dropped) is
/// reported back instead.
struct Guarded<'a, O> {
    handle: &'a mut RequestHandle<O>,
    open: bool,
}

impl<O> Resolvable<O> for Guarded<'_, O> {
    fn resolve(&mut self, output: O) -> Result<(), ResolveError> {
        if self.handle.resolve(output).is_err() {
            self.open = false;
        }
        Ok(())
    }
}

/// Answers `handle`; the effects that follow are queued. Returns whether
/// the request still takes answers (a stream the core still reads).
fn resolve_into<A: CoreApp, O>(
    core: &Core<A>,
    effects: &mut VecDeque<Effect>,
    handle: &mut RequestHandle<O>,
    output: O,
) -> bool {
    if matches!(handle, RequestHandle::Never) {
        return false;
    }
    let mut guarded = Guarded { handle, open: true };
    if let Ok(more) = core.resolve(&mut guarded, output) {
        effects.extend(more);
    }
    guarded.open && !matches!(guarded.handle, RequestHandle::Never)
}

/// The text of a panic, if it has one.
fn panic_message(payload: &(dyn Any + Send)) -> Option<&str> {
    payload
        .downcast_ref::<&str>()
        .copied()
        .or_else(|| payload.downcast_ref::<String>().map(String::as_str))
}

/// Whether a panic left the core unusable: its model lock is poisoned (a
/// panic in `update`; `view` panics) or the panic was crux reporting a
/// poisoned lock (a panic in a command's continuation poisons the lock its
/// executor sits behind). Every later event would panic the same way.
pub(crate) fn core_lost<A: App>(core: &Core<A>, payload: &(dyn Any + Send)) -> bool {
    panic_message(payload).is_some_and(|m| m.contains("poisoned"))
        || catch_unwind(AssertUnwindSafe(|| drop(core.view()))).is_err()
}

impl<A: CoreApp> Rt<A> {
    fn run(mut self, rx: mpsc::Receiver<Msg<A>>) {
        loop {
            let first = match &self.draining {
                None => match rx.recv() {
                    Ok(msg) => msg,
                    Err(_) => break,
                },
                Some(drain) => {
                    if self.outstanding() == 0 {
                        break;
                    }
                    match rx.recv_timeout(drain.deadline.saturating_duration_since(Instant::now())) {
                        Ok(msg) => msg,
                        Err(mpsc::RecvTimeoutError::Timeout) => {
                            log::error!(
                                "quitting without the last work: {} file and {} settings operations still running",
                                self.fs_running,
                                self.store_pending
                            );
                            break;
                        }
                        Err(mpsc::RecvTimeoutError::Disconnected) => break,
                    }
                }
            };
            let mut handled = 0;
            let mut next = Some(first);
            while let Some(msg) = next.take() {
                handled += 1;
                self.handle(msg);
                if handled < BATCH {
                    next = rx.try_recv().ok();
                }
            }
            if std::mem::take(&mut self.render) && catch_unwind(AssertUnwindSafe(|| self.ui.render())).is_err() {
                log::error!("the shell panicked while rendering");
            }
            for _ in 0..handled {
                self.inbox.activity().dec();
            }
        }
        self.finish(&rx);
    }

    /// File and settings work whose answer the core still waits for.
    fn outstanding(&self) -> usize {
        self.fs_running + self.store_pending + self.lanes.values().map(VecDeque::len).sum::<usize>()
    }

    /// One message and the effects that follow from it.
    fn handle(&mut self, msg: Msg<A>) {
        let result = catch_unwind(AssertUnwindSafe(|| {
            match msg {
                Msg::Event(event) => {
                    let effects = self.core.process_event(event);
                    self.effects.extend(effects);
                }
                Msg::Task(task) => task(self),
                Msg::Shutdown(ack) => self.begin_drain(ack),
            }
            while let Some(effect) = self.effects.pop_front() {
                self.effect(effect);
            }
        }));
        if let Err(payload) = result {
            self.effects.clear();
            // A panic inside the core's update poisons the lock its model
            // sits behind, and every later event would panic the same way:
            // the window would stay up but do nothing, not even quit.
            // Nothing can bring the model back, so the app ends here,
            // leaving a crash report, rather than hang like that.
            if core_lost(&self.core, &*payload) {
                log::error!("the core panicked and its state is lost; ending the app");
                std::process::abort();
            }
            log::error!(
                "the runtime caught a panic while handling a message: {}",
                panic_message(&*payload).unwrap_or("(no message)")
            );
        }
    }

    pub(crate) fn resolve<O>(&mut self, handle: &mut RequestHandle<O>, output: O) -> bool {
        resolve_into(&self.core, &mut self.effects, handle, output)
    }

    /// Runs `work` on a worker, then `done` with its result (`None` if it
    /// panicked) back on the runtime thread.
    fn spawn<T: Send + 'static>(
        &self,
        work: impl FnOnce() -> T + Send + 'static,
        done: impl FnOnce(&mut Rt<A>, Option<T>) + Send + 'static,
    ) {
        let inbox = self.inbox.clone();
        self.pool.execute(move || {
            let result = catch_unwind(AssertUnwindSafe(work)).ok();
            inbox.task(move |rt| done(rt, result));
        });
    }

    fn effect(&mut self, effect: Effect) {
        match effect {
            Effect::Render(_) => self.render = true,
            Effect::Fs(request) => self.fs(request),
            Effect::Watch(request) => self.watch(request),
            Effect::Store(request) => self.store(request),
            Effect::Time(request) => self.time(request),
            Effect::Lock(request) => self.lock(request),
            Effect::Platform(request) => self.platform(request),
            Effect::Agent(request) => self.agent(request),
            Effect::Bridge(request) => self.bridge(request),
        }
    }

    // ----- files -----

    fn fs(&mut self, request: Request<FsOp>) {
        let Some(key) = lane(&request.operation) else {
            self.fs_run(None, request);
            return;
        };
        match self.lanes.get_mut(&key) {
            Some(waiting) => waiting.push_back(request),
            None => {
                self.lanes.insert(key.clone(), VecDeque::new());
                self.fs_run(Some(key), request);
            }
        }
    }

    fn fs_run(&mut self, lane: Option<String>, request: Request<FsOp>) {
        self.fs_running += 1;
        let file_system = self.file_system.clone();
        let (op, handle) = request.split();
        self.spawn(
            move || file_system.execute(op),
            move |rt, output| rt.fs_done(lane, handle, output),
        );
    }

    fn fs_done(&mut self, lane: Option<String>, mut handle: RequestHandle<FsOutput>, output: Option<FsOutput>) {
        self.fs_running -= 1;
        if let Some(key) = lane {
            match self.lanes.get_mut(&key).and_then(VecDeque::pop_front) {
                Some(next) => self.fs_run(Some(key), next),
                None => {
                    self.lanes.remove(&key);
                }
            }
        }
        let output = output.unwrap_or_else(|| FsOutput::Failed("the file operation crashed".into()));
        self.resolve(&mut handle, output);
    }

    /// Counts as file work: what is being encrypted is about to be saved.
    fn lock(&mut self, request: Request<LockOp>) {
        self.fs_running += 1;
        let (op, mut handle) = request.split();
        self.spawn(
            move || op.run(),
            move |rt, output| {
                rt.fs_running -= 1;
                rt.resolve(&mut handle, output.unwrap_or_else(|| LockOutput::Failed("encryption crashed".into())));
            },
        );
    }

    // ----- watching -----

    fn watch(&mut self, request: Request<WatchOp>) {
        let (op, handle) = request.split();
        match op {
            WatchOp::Start { root, generation } => {
                self.watch = None;
                if self.draining.is_some() {
                    return;
                }
                self.watch_serial += 1;
                let serial = self.watch_serial;
                let started = match &self.watcher {
                    Some(watcher) => {
                        let inbox = self.inbox.clone();
                        let sink = WatchSink::new(&root, move |event| {
                            inbox.task(move |rt| rt.watch_event(serial, event));
                        });
                        watcher.watch(&root, sink)
                    }
                    None => watch::start(&root, serial, self.inbox.clone()).map(|w| Box::new(w) as Box<dyn Send>),
                };
                match started {
                    Ok(watching) => {
                        self.watch = Some(WatchEntry {
                            handle,
                            generation,
                            serial,
                            _watching: watching,
                        });
                    }
                    // The request is dropped, which ends the core's stream.
                    Err(err) => log::warn!("cannot watch {err}"),
                }
            }
            WatchOp::Stop { generation } => {
                if self.watch.as_ref().is_some_and(|w| w.generation == generation) {
                    self.watch = None;
                }
            }
        }
    }

    pub(crate) fn watch_event(&mut self, serial: u64, event: WatchEvent) {
        let Some(watch) = self.watch.as_mut().filter(|w| w.serial == serial) else { return };
        if !resolve_into(&self.core, &mut self.effects, &mut watch.handle, event) {
            self.watch = None;
        }
    }

    // ----- settings -----

    fn store(&mut self, request: Request<StoreOp>) {
        self.store_pending += 1;
        if let Err(mut request) = self.store.submit(request) {
            self.store_pending -= 1;
            self.resolve(&mut request.handle, StoreOutput::Failed("the settings thread is gone".into()));
        }
    }

    pub(crate) fn store_done(&mut self, mut request: Request<StoreOp>, output: StoreOutput) {
        self.store_pending -= 1;
        self.resolve(&mut request.handle, output);
    }

    // ----- time -----

    fn time(&mut self, request: Request<TimeOp>) {
        let (op, mut handle) = request.split();
        match op {
            TimeOp::Now => {
                self.resolve(&mut handle, TimeOutput::Now(local_now()));
            }
            TimeOp::Sleep { ms } => {
                // Quitting does not wait for timers: the core writes what it
                // has on `Quitting`.
                if self.draining.is_none() {
                    // Polls and long timeouts are background: `settle`
                    // doesn't wait for them (see `Timer::after`).
                    let tracked = ms < BACKGROUND_SLEEP_MS;
                    self.timer.after(Duration::from_millis(ms), tracked, move |rt| {
                        rt.resolve(&mut handle, TimeOutput::Slept);
                    });
                }
            }
        }
    }

    // ----- the platform -----

    fn platform(&mut self, request: Request<PlatformOp>) {
        let (op, mut handle) = request.split();
        let ui = &self.ui;
        let called = catch_unwind(AssertUnwindSafe(|| match op {
            PlatformOp::OpenUrl(url) => ui.open_url(&url),
            PlatformOp::Reveal(path) => ui.reveal(&path),
            PlatformOp::WriteClipboard(text) => ui.write_clipboard(text),
            PlatformOp::Beep => ui.beep(),
            PlatformOp::Quit => ui.quit(),
            PlatformOp::Notify { title, body, open } => ui.notify(title.as_deref(), &body, open.as_deref()),
        }));
        if called.is_err() {
            log::error!("the shell panicked in a platform request");
        }
        self.resolve(&mut handle, ());
    }

    // ----- agents -----

    fn agent(&mut self, request: Request<AgentOp>) {
        let (op, mut handle) = request.split();
        match op {
            AgentOp::Start {
                run,
                cwd,
                program,
                args,
                env,
                path_first,
            } => {
                if self.draining.is_some() {
                    self.resolve(&mut handle, AgentEvent::Failed("the app is quitting".into()));
                    return;
                }
                let proc = Arc::new(agent::Proc::default());
                let spec = agent::Spec {
                    cwd,
                    program,
                    args,
                    env,
                    path_first,
                };
                if !agent::start(run, spec, proc.clone(), self.inbox.clone()) {
                    self.resolve(&mut handle, AgentEvent::Failed("couldn’t start a thread for it".into()));
                    return;
                }
                if let Some(old) = self.agents.insert(run, AgentEntry { handle, proc }) {
                    old.proc.terminate();
                }
            }
            AgentOp::Cancel { run } => {
                if let Some(entry) = self.agents.get(&run) {
                    entry.proc.terminate();
                    self.timer.after(agent::KILL_AFTER, false, move |rt| {
                        if let Some(entry) = rt.agents.get(&run) {
                            entry.proc.kill();
                        }
                    });
                }
            }
        }
    }

    /// What run `run` did; its stream ends with `Exited` or `Failed`.
    pub(crate) fn agent_event(&mut self, run: u64, event: AgentEvent) {
        let last = matches!(event, AgentEvent::Exited { .. } | AgentEvent::Failed(_));
        let Some(entry) = self.agents.get_mut(&run) else { return };
        let open = resolve_into(&self.core, &mut self.effects, &mut entry.handle, event);
        if (last || !open)
            && let Some(entry) = self.agents.remove(&run)
            && !last
        {
            // Nobody reads it any more.
            entry.proc.terminate();
        }
    }

    // ----- the bridge -----

    fn bridge(&mut self, request: Request<BridgeOp>) {
        let (op, mut handle) = request.split();
        match op {
            BridgeOp::Reply { conn, id, result } => {
                let line = match result {
                    Ok(json) => bridge::result_line(id, &json),
                    Err(e) => bridge::error_line(Some(id), e.code, &e.message),
                };
                // A connection that closed drops it.
                if let Some(tx) = self.bridge_conns.get(&conn)
                    && tx.send(line).is_err()
                {
                    self.bridge_conns.remove(&conn);
                }
            }
            BridgeOp::Remote(listen) => self.remote(listen),
            BridgeOp::NewToken => self.remote_token(),
        }
        self.resolve(&mut handle, ());
    }

    // ----- remote access -----

    /// Stops remote access, then listens where `listen` says (if anywhere).
    fn remote(&mut self, listen: Option<RemoteListen>) {
        if !self.has_bridge {
            return;
        }
        if let Some(mut old) = self.remote.take() {
            old.stop();
        }
        let mut status = RemoteStatus { token: remote::read_token(&self.support_dir), ..RemoteStatus::default() };
        if let Some(listen) = listen.filter(|_| self.draining.is_none()) {
            let token = match status.token.clone() {
                Some(token) => Ok(token),
                None => remote::new_token(&self.support_dir).map_err(|e| format!("its token couldn’t be made: {e}")),
            };
            let listening = token.and_then(|token| {
                status.token = Some(token.clone());
                remote::listen(&listen, token, self.inbox.clone(), self.bridge_activity.clone())
            });
            match listening {
                Ok(listener) => {
                    status.listening = Some(listener.addr().to_string());
                    self.remote = Some(listener);
                }
                Err(why) => {
                    log::warn!("remote access can’t listen: {why}");
                    status.error = Some(why);
                }
            }
        }
        self.remote_said(status);
    }

    /// A new token; the old one stops working at once.
    fn remote_token(&mut self) {
        if !self.has_bridge {
            return;
        }
        let mut status = self.remote_status.clone();
        match remote::new_token(&self.support_dir) {
            Ok(token) => {
                if let Some(listener) = &self.remote {
                    listener.set_token(&token);
                }
                status.token = Some(token);
            }
            Err(e) => status.error = Some(format!("a new token couldn’t be made: {e}")),
        }
        self.remote_said(status);
    }

    fn remote_said(&mut self, status: RemoteStatus) {
        self.remote_status = status.clone();
        if let Some(event) = A::bridge_event(BridgeEvent::Remote(status)) {
            self.inbox.send(Msg::Event(event));
        }
    }

    // ----- shutdown -----

    fn begin_drain(&mut self, ack: mpsc::Sender<()>) {
        if self.draining.is_some() {
            return;
        }
        self.draining = Some(Drain {
            ack,
            deadline: Instant::now() + DRAIN_TIMEOUT,
        });
        self.watch = None;
        self.timer.stop();
        // Agents don't outlive the app.
        for entry in self.agents.values() {
            entry.proc.terminate();
        }
    }

    fn finish(mut self, rx: &mpsc::Receiver<Msg<A>>) {
        self.store.flush();
        if let Some(mut listener) = self.bridge.take() {
            log::debug!("the agents’ bridge at {} stops", listener.path().display());
            listener.stop();
        }
        if let Some(mut remote) = self.remote.take() {
            remote.stop();
        }
        self.bridge_conns.clear();
        self.watch = None;
        agent::kill_all(self.agents.values().map(|e| &e.proc));
        self.agents.clear();
        self.timer.stop();
        self.pool.close();
        if self.ephemeral
            && let Err(err) = std::fs::remove_dir_all(&self.support_dir)
        {
            log::warn!("cannot remove {}: {err}", self.support_dir.display());
        }
        if let Some(drain) = self.draining.take() {
            let _ = drain.ack.send(());
        }
        // Whatever is still queued is dropped.
        while let Ok(msg) = rx.try_recv() {
            drop(msg);
            self.inbox.activity().dec();
        }
    }
}

/// The path whose operations must not overtake each other: the file a
/// read, write, stat or trash is about, the source of a rename. Creating
/// new items needs no order (names are taken atomically).
fn lane(op: &FsOp) -> Option<String> {
    match op {
        FsOp::Read { path }
        | FsOp::Write { path, .. }
        | FsOp::Put { path, .. }
        | FsOp::Stat { path }
        | FsOp::Trash { path } => Some(path.clone()),
        FsOp::Rename { from, .. } => Some(from.clone()),
        FsOp::Scan { .. }
        | FsOp::ScanPanes { .. }
        | FsOp::Create { .. }
        | FsOp::CreateFolder { .. }
        | FsOp::CopyIn { .. }
        | FsOp::WriteBytes { .. } => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crux_core::Command;

    /// An app whose update panics on `true`.
    #[derive(Default)]
    struct Fragile;

    impl App for Fragile {
        type Event = bool;
        type Model = u32;
        type ViewModel = u32;
        type Effect = Effect;

        fn update(&self, panic: bool, model: &mut u32) -> Command<Effect, bool> {
            *model += 1;
            assert!(!panic, "update failed");
            Command::done()
        }

        fn view(&self, model: &u32) -> u32 {
            *model
        }
    }

    fn payload_of(f: impl FnOnce()) -> Box<dyn Any + Send> {
        catch_unwind(AssertUnwindSafe(f)).expect_err("it panics")
    }

    #[test]
    fn a_panic_in_update_loses_the_core() {
        let core = Core::<Fragile>::new();
        let _ = core.process_event(false);
        let payload = payload_of(|| drop(core.process_event(true)));
        assert!(core_lost(&core, &*payload));
    }

    #[test]
    fn a_panic_elsewhere_keeps_the_core() {
        let core = Core::<Fragile>::new();
        let _ = core.process_event(false);
        let payload = payload_of(|| panic!("a bug in the runtime"));
        assert!(!core_lost(&core, &*payload));
        assert_eq!(core.view(), 1);
    }

    #[test]
    fn crux_reporting_a_poisoned_lock_loses_the_core() {
        let core = Core::<Fragile>::new();
        let payload = payload_of(|| panic!("Capability runtime lock was poisoned: PoisonError {{ .. }}"));
        assert!(core_lost(&core, &*payload));
    }

    #[test]
    fn local_time_reads_the_offset() {
        use chrono::TimeZone;
        let zone = chrono::FixedOffset::east_opt(90 * 60).unwrap();
        let time = zone.with_ymd_and_hms(2026, 11, 23, 15, 30, 12).unwrap();
        let local = local_time(time);
        assert_eq!(
            (local.year, local.month, local.day, local.hour, local.minute, local.second),
            (2026, 11, 23, 15, 30, 12)
        );
        assert_eq!(local.utc_offset_min, 90);
        assert_eq!(local.unix_ms, time.timestamp_millis());
    }

    #[test]
    fn the_runtime_can_be_shared_between_threads() {
        fn shared<T: Send + Sync>() {}
        shared::<Runtime>();
        shared::<Config>();
    }

    #[test]
    fn lanes() {
        assert_eq!(lane(&FsOp::Stat { path: "/v/a.md".into() }), Some("/v/a.md".into()));
        assert_eq!(lane(&FsOp::Scan { root: "/v".into() }), None);
    }
}
