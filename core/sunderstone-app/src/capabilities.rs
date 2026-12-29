//! The operations the core asks of its runtime, and their answers.
//!
//! This is the contract between `sunderstone-app` (which only describes what it
//! needs) and `sunderstone-runtime` (which does it, on macOS, Linux and, through
//! the shell, iOS). Every path here is absolute, with `/` separators; the
//! core keeps vault-relative paths and joins them with the vault root.
//!
//! Ported from the Swift `SunderstoneCore` (`Disk.swift`, `Vault.swift`,
//! `VaultWatcher.swift`, `Settings.swift`): the runtime reproduces what
//! those functions did on disk, the core what they decided.

use crux_core::capability::Operation;
use serde::{Deserialize, Serialize};
use sunderstone_lock::{Fail, Hidden, Key, To, With};

// ----- identity and stamps --------------------------------------------------

/// A file's identity on its volume (device and inode). Survives renames and
/// moves, so an open note and the sidebar's folder state can follow them.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
pub struct FileId {
    pub dev: u64,
    pub ino: u64,
}

/// What a file was when last read or written: identity, length,
/// modification and change times. Two equal stamps mean "unchanged" (Swift
/// `Stamp`): the change time cannot be set by user tools, so even a writer
/// that puts the old modification time back (rsync -t, some sync clients)
/// is noticed.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Stamp {
    pub id: FileId,
    pub len: u64,
    /// Modification time in nanoseconds since the Unix epoch.
    pub mtime_ns: i128,
    /// Status change time (`st_ctime`) in nanoseconds since the Unix epoch.
    pub ctime_ns: i128,
}

/// How a note's bytes were laid out, so a write keeps them (Swift `TextFormat`).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct TextFormat {
    pub bom: bool,
    pub crlf: bool,
}

// ----- files ------------------------------------------------------------------

/// File operations. Request/response: `Command::request_from_shell(op)`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum FsOp {
    /// Every visible file and folder under `root` (names starting with "."
    /// and `node_modules` skipped; symlinked files followed, symlinked
    /// folders not). Swift `Vault.scan`.
    Scan { root: String },
    /// A note's text ("\n" line endings, no BOM), retried until a stable
    /// read (Swift `Disk.readNote`).
    Read { path: String },
    /// Writes a note atomically (safe replace, else write and rename).
    /// With `expect`, writes only if the file still has that stamp;
    /// otherwise answers `Changed` with what is there now. `expect: None`
    /// writes unconditionally (a new file, or after a merge the core did
    /// against a fresh read).
    Write { path: String, text: String, format: TextFormat, expect: Option<Stamp> },
    /// Creates a new file in `dir` named `base.ext`, or `base 1.ext`,
    /// `base 2.ext`… whichever is free (Swift `uniqueURL`), with `text`.
    Create { dir: String, base: String, ext: String, text: String },
    /// Creates a new folder in `dir` named `base` (or `base 1`, …).
    CreateFolder { dir: String, base: String },
    /// Renames or moves a file or folder. Fails with `Exists` if `to` is taken
    /// (a case-only rename of the same file is allowed).
    Rename { from: String, to: String },
    /// Moves a file or folder to the Trash (the platform's; on Linux the
    /// freedesktop trash).
    Trash { path: String },
    /// The stamp of a file, or `NotFound`.
    Stat { path: String },
    /// Copies a file from outside the vault into `dir` (made if missing)
    /// as `name`, or, if `dir` has a file of that name, `stem-k3x9qa.ext`
    /// with a random suffix (attachments dropped on the editor; the core
    /// picks `name` so no other file of the vault has it).
    CopyIn { src: String, dir: String, name: String },
    /// Writes new bytes (a pasted image) into `dir` (made if missing) as
    /// `base.ext`, or with a random suffix as `CopyIn`.
    WriteBytes { dir: String, base: String, ext: String, bytes: Vec<u8> },
    /// Every pane file under `root`: the `*.md` files (names not starting
    /// with ".") of the `.sunderstone/panes` folder of `root` and of every
    /// folder `Scan` lists (hidden folders and `node_modules` skipped,
    /// symlinked folders not followed, symlinked files followed), with
    /// their stamps. Also every agent skill of those folders: the
    /// `.claude/skills/<name>/SKILL.md` files (`<name>` not starting with
    /// "."; a symlinked skill folder is followed); and their scripts: the
    /// files of `.sunderstone/scripts` (names not starting with ".", symlinked
    /// files followed, folders skipped). Answers `Panes`.
    ScanPanes { root: String },
    /// Writes `text` to `path` as `Write` without `expect` does (a new
    /// file, or over what is there), first making the folders above it
    /// that are missing (an agent's pane in a folder that has no
    /// `.sunderstone/panes` yet). Answers `Written`.
    Put { path: String, text: String },
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum FsOutput {
    Scanned(Vec<ScanEntry>),
    /// `ScanPanes`: in any order.
    Panes(Vec<PaneEntry>),
    Read(NoteFile),
    Written(Stamp),
    /// `Write` with `expect`: the file is no longer what the core saw.
    /// `None` if it is gone.
    Changed(Option<Stamp>),
    /// `Create`, `CreateFolder`, `CopyIn`, `WriteBytes`: what was made.
    Created { path: String, stamp: Stamp },
    Renamed,
    Trashed,
    Stat(Stamp),
    NotFound,
    /// The target of a rename or create exists already.
    Exists,
    /// Anything else, as a message for a notice.
    Failed(String),
}

/// One entry of a scan. `rel` is relative to the scanned root, with `/`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScanEntry {
    pub rel: String,
    pub folder: bool,
    pub id: FileId,
    /// Creation time in nanoseconds since the Unix epoch (macOS
    /// `st_birthtime`, Linux `statx` where the file system keeps it);
    /// `None` where the platform doesn't say.
    pub birth_ns: Option<i128>,
    /// Last modification, in nanoseconds since the Unix epoch.
    #[serde(default)]
    pub modified_ns: Option<i128>,
}

/// A pane, skill or script file found by `ScanPanes`. `rel` is relative to
/// the scanned root, with `/` (`.sunderstone/panes/Today.md`,
/// `job/.sunderstone/panes/x.md`, `job/.claude/skills/review/SKILL.md`,
/// `job/.sunderstone/scripts/hello.sh`).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct PaneEntry {
    pub rel: String,
    pub stamp: Stamp,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct NoteFile {
    pub text: String,
    pub format: TextFormat,
    /// The bytes were not valid UTF-8: `text` is a lossy rendering and must
    /// not be written back.
    pub lossy: bool,
    pub stamp: Stamp,
}

impl Operation for FsOp {
    type Output = FsOutput;
}

// ----- watching ---------------------------------------------------------------

/// Watching the vault folder: its visible files and folders, the
/// `.sunderstone/panes` and `.sunderstone/scripts` folders in it (the folders
/// themselves and the visible files in them) and the agent skills (`.claude`, `.claude/skills`, the
/// visible skill folders in that and their `SKILL.md`); nothing else under
/// a hidden name. `Start` is a stream
/// (`Command::stream_from_shell`) that ends when the core sends `Stop` with
/// the same generation, or a new `Start`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum WatchOp {
    Start { root: String, generation: u64 },
    Stop { generation: u64 },
}

/// What changed, coalesced by the runtime (Swift `VaultSignal`).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum WatchEvent {
    /// Files changed. `structure`: something was created, deleted, renamed
    /// or moved (the tree needs a rescan); `paths`: what changed, absolute.
    Changed { structure: bool, paths: Vec<String> },
    /// Events were dropped or the volume changed: check everything.
    Resync,
}

impl Operation for WatchOp {
    type Output = WatchEvent;
}

// ----- settings and state files -------------------------------------------------

/// The app's own files in its support folder (Swift `SupportFolder`): the
/// runtime knows where that is (and makes it a temporary folder for
/// scripted runs).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum StoreFile {
    /// `settings.json`
    Settings,
    /// `state.json`: open tabs, last notes, window frames.
    State,
    /// `keymap.json`: the user's key bindings.
    Keymap,
    /// `mcp.json`: how agents reach Sunderstone (`--mcp-config`), written before
    /// an agent run starts ([`crate::bridge`]). Never loaded.
    Mcp,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum StoreOp {
    /// The file's JSON text, `None` if it doesn't exist.
    Load(StoreFile),
    /// Writes the file (in order with other saves; skipped if unchanged).
    Save(StoreFile, String),
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum StoreOutput {
    Loaded(Option<String>),
    Saved,
    Failed(String),
}

impl Operation for StoreOp {
    type Output = StoreOutput;
}

// ----- private notes ----------------------------------------------------------------

/// The text of a private note, encrypted or opened ([`sunderstone_lock`]).
/// Asked of the runtime because a password takes a good part of a second,
/// and encrypting needs random numbers. Not serializable, unlike the other
/// operations: what is in here is never written anywhere.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum LockOp {
    /// Encrypts a text that wasn't.
    Lock { text: Hidden, to: To },
    /// Encrypts the next text of an open note.
    Relock { text: Hidden, key: Key },
    /// Opens the armoured `block` of a file.
    Open { block: String, with: With },
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum LockOutput {
    Locked { block: String, key: Key },
    Opened { text: Hidden, key: Key },
    /// `Open`: it stays closed.
    Closed(Fail),
    /// `Lock`, `Relock`: why it couldn't be done.
    Failed(String),
}

impl Operation for LockOp {
    type Output = LockOutput;
}

impl LockOp {
    /// Does it. Slow for a password: not on the core's thread.
    pub fn run(self) -> LockOutput {
        let locked = |r| match r {
            Ok((block, key)) => LockOutput::Locked { block, key },
            Err(why) => LockOutput::Failed(why),
        };
        match self {
            LockOp::Lock { text, to } => locked(sunderstone_lock::lock(text.as_str(), &to)),
            LockOp::Relock { text, key } => locked(sunderstone_lock::relock(text.as_str(), &key).map(|block| (block, key))),
            LockOp::Open { block, with } => match sunderstone_lock::open(&block, &with) {
                Ok((text, key)) => LockOutput::Opened { text, key },
                Err(why) => LockOutput::Closed(why),
            },
        }
    }
}

// ----- time ---------------------------------------------------------------------

/// The clock, asked for when a rule needs today (daily notes) or now
/// (conflict copy names, template times).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum TimeOp {
    Now,
    /// Answers after `ms` milliseconds (notice timeouts, debounces, polls).
    Sleep { ms: u64 },
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum TimeOutput {
    Now(LocalTime),
    Slept,
}

/// A moment in the user's time zone.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct LocalTime {
    pub unix_ms: i64,
    pub year: i32,
    pub month: u8,
    pub day: u8,
    pub hour: u8,
    pub minute: u8,
    pub second: u8,
    /// Minutes east of UTC.
    pub utc_offset_min: i32,
}

impl Operation for TimeOp {
    type Output = TimeOutput;
}

// ----- the platform -------------------------------------------------------------

/// One-way requests to the platform (`Command::notify_shell`): the shell
/// does them and answers nothing.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum PlatformOp {
    OpenUrl(String),
    /// Shows a file or folder in Finder (or the system file manager).
    Reveal(String),
    WriteClipboard(String),
    Beep,
    /// The core saved what it had: end the app.
    Quit,
    /// A system notification from Sunderstone (an agent's `app.notify`, an
    /// agent run that ended): UserNotifications on the Mac. `title` is the
    /// notification's bold line, if any; the app's name shows anyway. A
    /// click opens `open` (a URL: a run's session in the Claude app), else
    /// brings Sunderstone forward.
    Notify { title: Option<String>, body: String, open: Option<String> },
}

impl Operation for PlatformOp {
    type Output = ();
}

// ----- agents --------------------------------------------------------------------

/// Running a child process: an agent (Claude Code, or another program the
/// settings name) or a folder's script ([`crate::scripts`]). `Start` is a
/// stream (`Command::stream_from_shell`): it answers `Started`, then the
/// lines the program writes as they come, then `Exited` (or only `Failed`
/// if it couldn't start), and ends there. `Cancel` is a notification
/// (`Command::notify_shell`).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum AgentOp {
    /// Runs `program` with `args` in the folder `cwd` (absolute), in a
    /// process group of its own, standard input closed, with `env` added
    /// to the app's environment. A bare `program` name (no `/`) is looked
    /// up in `path_first`, then on the user's login shell `PATH` (apps
    /// started from the Finder don't get it), then in the usual install
    /// folders; the program gets that `PATH` too, `path_first` at its
    /// start (a script finds the `sunderstone` helper there). Never blocks the
    /// runtime: the program runs and is read on threads of its own. `run`
    /// tags the run for `Cancel` (agents' and scripts' runs share the
    /// core's numbers).
    Start {
        run: u64,
        cwd: String,
        program: String,
        args: Vec<String>,
        env: Vec<(String, String)>,
        #[serde(default)]
        path_first: Vec<String>,
    },
    /// Ends run `run`: SIGTERM to its process group, SIGKILL three seconds
    /// later if it is still there. Its stream ends with `Exited` as usual.
    Cancel { run: u64 },
}

/// What a running agent did.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum AgentEvent {
    /// It runs, as process `pid`.
    Started { pid: u32 },
    /// A line of its standard output, without the line break (invalid
    /// UTF-8 replaced). The core reads them (`agents::stream`).
    Line(String),
    /// A line of its standard error.
    Stderr(String),
    /// It ended (and its output was read): its exit code, `None` if a
    /// signal ended it. The last event.
    Exited { code: Option<i32> },
    /// It couldn't be started (no such program, no such folder), as a
    /// message for the user. The last event.
    Failed(String),
}

impl Operation for AgentOp {
    type Output = AgentEvent;
}

// ----- the agents' bridge ------------------------------------------------------------

/// Answers to the agents' bridge (`sunderstone mcp`, the `sunderstone` command line):
/// requests come in as `Event::Bridge` on a connection of the runtime's
/// local socket, and the core answers each, at once or later (an approval
/// waits for the user), with a notification (`Command::notify_shell`).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum BridgeOp {
    /// The answer to request `id` of connection `conn`: its result as JSON
    /// text, or an error. The runtime writes it as one line,
    /// `{"id":…,"result":…}` or `{"id":…,"error":{"code":…,"message":…}}`;
    /// a connection that has closed drops it.
    Reply { conn: u64, id: u64, result: Result<String, BridgeError> },
    /// Remote access (MCP over HTTP, Settings ▸ Agents): listen where
    /// `listen` says, binding again if that changed; `None`: stop. The
    /// runtime answers with `BridgeEvent::Remote` (where it listens, why
    /// it can't, the token).
    Remote(Option<RemoteListen>),
    /// A new token for remote access: the old one stops working at once
    /// (answered with `BridgeEvent::Remote`).
    NewToken,
}

/// Where remote access listens (`remote_mcp` in settings.json).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct RemoteListen {
    /// An IP address (`127.0.0.1`, a Tailscale address, `0.0.0.0`), or `localhost`.
    pub address: String,
    /// 0: any free port.
    pub port: u16,
}

/// Why a bridge request failed (JSON-RPC style codes: see [`crate::bridge`]).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct BridgeError {
    pub code: i64,
    pub message: String,
}

impl Operation for BridgeOp {
    type Output = ();
}
