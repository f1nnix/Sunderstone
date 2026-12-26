//! The file system and the vault watcher a shell can bring
//! (`StartOptions.file_system`, `StartOptions.watcher`): iOS, where a vault
//! is a security-scoped folder in iCloud Drive or a File Provider, and
//! reads and writes go through `NSFileCoordinator`.
//!
//! The shell doesn't redo the I/O: [`FileSystem::execute`] gets each of the
//! core's operations as a [`FileOperation`], which says what it touches and
//! how ([`FileOperation::accesses`], what to coordinate), and carries
//! itself out on the local disk as macOS does
//! ([`FileOperation::run_locally`]: stable reads, atomic writes, stamps,
//! numbered and unique names), so the shell coordinates around it,
//! downloads what is only in the cloud first, and does what the local disk
//! can't (iOS has no Trash for folders like these: the vault's `.trash`),
//! answering with a [`FileResult`].
//!
//! [`FolderWatcher`] stands in for the runtime's `notify` watcher: the
//! shell tells a [`WatchSink`] what changed under the vault folder (iOS: a
//! file presenter, which hears iCloud Drive's and File Providers'
//! coordinated writes) and the runtime takes it from there, as from its own
//! watcher.

use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};

use sunderstone_app::{FsOp, FsOutput};
use sunderstone_runtime::LocalFs;
use parking_lot::Mutex;

/// How an operation touches a path, for coordinating access to it.
#[derive(uniffi::Enum, Clone, Copy, Debug, PartialEq, Eq)]
pub enum FileIntent {
    /// Reads the file's contents: wait for writers, and download the file
    /// first if it is only in the cloud.
    Read,
    /// Reads only names, sizes and times (a folder's listing, a stamp):
    /// nothing to download.
    Metadata,
    /// Replaces the file's contents, or makes the file.
    Write,
    /// Adds a new item to the folder (its name is picked as it is made).
    Create,
    /// Moves the item away (a rename's source).
    Move,
    /// Removes the item (to the Trash).
    Delete,
}

/// A path an operation touches, and how.
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct FileAccess {
    pub path: String,
    pub intent: FileIntent,
}

/// What a [`FileOperation`] does (`sunderstone_app::FsOp`).
#[derive(uniffi::Enum, Clone, Copy, Debug, PartialEq, Eq)]
pub enum FileOperationKind {
    /// Lists every visible file and folder under the vault folder.
    Scan,
    /// Lists the panes (the `.md` files of `.sunderstone/panes` folders), the
    /// agent skills and the folders' scripts (`.sunderstone/scripts`) under it.
    ScanPanes,
    /// Reads a note.
    Read,
    /// Writes a note (if it is still what the core saw).
    Write,
    /// Makes a new file in a folder (the first free numbered name).
    Create,
    /// Makes a new folder in a folder.
    CreateFolder,
    /// Renames or moves a file or folder (`target`).
    Rename,
    /// Moves a file or folder to the Trash.
    Trash,
    /// A file's stamp.
    Stat,
    /// Copies a file from outside the vault into a folder of it.
    CopyIn,
    /// Stores new bytes (a pasted picture) in a folder.
    WriteBytes,
    /// Writes a file, making the folders above it (an agent's pane).
    Put,
}

/// One of the core's file operations, for the shell's [`FileSystem`].
#[derive(uniffi::Object, Debug)]
pub struct FileOperation {
    op: FsOp,
}

impl FileOperation {
    pub fn new(op: FsOp) -> Arc<FileOperation> {
        Arc::new(FileOperation { op })
    }
}

#[uniffi::export]
impl FileOperation {
    pub fn kind(&self) -> FileOperationKind {
        match &self.op {
            FsOp::Scan { .. } => FileOperationKind::Scan,
            FsOp::ScanPanes { .. } => FileOperationKind::ScanPanes,
            FsOp::Read { .. } => FileOperationKind::Read,
            FsOp::Write { .. } => FileOperationKind::Write,
            FsOp::Create { .. } => FileOperationKind::Create,
            FsOp::CreateFolder { .. } => FileOperationKind::CreateFolder,
            FsOp::Rename { .. } => FileOperationKind::Rename,
            FsOp::Trash { .. } => FileOperationKind::Trash,
            FsOp::Stat { .. } => FileOperationKind::Stat,
            FsOp::CopyIn { .. } => FileOperationKind::CopyIn,
            FsOp::WriteBytes { .. } => FileOperationKind::WriteBytes,
            FsOp::Put { .. } => FileOperationKind::Put,
        }
    }

    /// The file or folder it is about (absolute): the scanned folder, the
    /// note, the folder a new item goes in, a rename's source.
    pub fn path(&self) -> String {
        match &self.op {
            FsOp::Scan { root } | FsOp::ScanPanes { root } => root.clone(),
            FsOp::Read { path } | FsOp::Write { path, .. } | FsOp::Stat { path } | FsOp::Trash { path } | FsOp::Put { path, .. } => {
                path.clone()
            }
            FsOp::Create { dir, .. } | FsOp::CreateFolder { dir, .. } | FsOp::CopyIn { dir, .. } | FsOp::WriteBytes { dir, .. } => {
                dir.clone()
            }
            FsOp::Rename { from, .. } => from.clone(),
        }
    }

    /// A rename's destination (absolute).
    pub fn target(&self) -> Option<String> {
        match &self.op {
            FsOp::Rename { to, .. } => Some(to.clone()),
            _ => None,
        }
    }

    /// What it touches and how: what to coordinate around
    /// [`FileOperation::run_locally`]. At most two paths.
    pub fn accesses(&self) -> Vec<FileAccess> {
        let at = |path: &str, intent| FileAccess { path: path.to_string(), intent };
        match &self.op {
            FsOp::Scan { root } | FsOp::ScanPanes { root } => vec![at(root, FileIntent::Metadata)],
            FsOp::Stat { path } => vec![at(path, FileIntent::Metadata)],
            FsOp::Read { path } => vec![at(path, FileIntent::Read)],
            FsOp::Write { path, .. } => vec![at(path, FileIntent::Write)],
            // The folders above it may be missing: the nearest that is
            // there is where it is made.
            FsOp::Put { path, .. } => vec![at(path, FileIntent::Write)],
            FsOp::Create { dir, .. } | FsOp::CreateFolder { dir, .. } | FsOp::WriteBytes { dir, .. } => vec![at(dir, FileIntent::Create)],
            FsOp::CopyIn { src, dir, .. } => vec![at(src, FileIntent::Read), at(dir, FileIntent::Create)],
            FsOp::Rename { from, to } => vec![at(from, FileIntent::Move), at(to, FileIntent::Write)],
            FsOp::Trash { path } => vec![at(path, FileIntent::Delete)],
        }
    }

    /// Carries it out on the local disk, as macOS does (call it inside the
    /// coordination). On iOS a trash fails here (no Trash for such
    /// folders): the shell moves the item itself.
    pub fn run_locally(&self) -> Arc<FileResult> {
        FileResult::new(sunderstone_runtime::FileSystem::execute(&LocalFs, self.op.clone()))
    }

    /// The operation in a line, for logs.
    pub fn describe(&self) -> String {
        let kind = format!("{:?}", self.kind());
        match self.target() {
            Some(to) => format!("{kind} {} → {to}", self.path()),
            None => format!("{kind} {}", self.path()),
        }
    }
}

/// What a [`FileOperation`] came to, for the core.
#[derive(uniffi::Object, Debug)]
pub struct FileResult {
    out: Mutex<Option<FsOutput>>,
}

impl FileResult {
    pub fn new(out: FsOutput) -> Arc<FileResult> {
        Arc::new(FileResult { out: Mutex::new(Some(out)) })
    }

    /// The answer, once (then `Failed`).
    pub fn take(&self) -> FsOutput {
        self.out.lock().take().unwrap_or_else(|| FsOutput::Failed("the file operation was answered twice".into()))
    }
}

#[uniffi::export]
impl FileResult {
    /// A trash that was done (the item is gone from where it was).
    #[uniffi::constructor]
    pub fn trashed() -> Arc<FileResult> {
        FileResult::new(FsOutput::Trashed)
    }

    /// There is nothing at the path.
    #[uniffi::constructor]
    pub fn not_found() -> Arc<FileResult> {
        FileResult::new(FsOutput::NotFound)
    }

    /// It couldn't be done: `message` says why, as the user reads it
    /// ("“Note.md” couldn’t be saved: …").
    #[uniffi::constructor]
    pub fn failed(message: String) -> Arc<FileResult> {
        FileResult::new(FsOutput::Failed(message))
    }

    /// Why it failed, if it did (`None` also for "not found": an answer).
    pub fn failure(&self) -> Option<String> {
        match &*self.out.lock() {
            Some(FsOutput::Failed(message)) => Some(message.clone()),
            _ => None,
        }
    }

    /// There was nothing at the path.
    pub fn is_not_found(&self) -> bool {
        matches!(&*self.out.lock(), Some(FsOutput::NotFound))
    }
}

/// The shell's file system (`StartOptions.file_system`): called on the
/// runtime's worker threads, one call per operation, and may block (it
/// waits for coordination and downloads). Operations on the same path
/// arrive one at a time, in order; others run side by side. Never call
/// back into `Core` from here (only into the operation).
#[uniffi::export(with_foreign)]
pub trait FileSystem: Send + Sync {
    fn execute(&self, op: Arc<FileOperation>) -> Arc<FileResult>;
}

/// The shell's file system as the runtime's.
pub(crate) struct ForeignFiles(pub Arc<dyn FileSystem>);

impl sunderstone_runtime::FileSystem for ForeignFiles {
    fn execute(&self, op: FsOp) -> FsOutput {
        self.0.execute(FileOperation::new(op)).take()
    }
}

// ----- watching ---------------------------------------------------------------

/// Watches the vault folder for the runtime (`StartOptions.watcher`), in
/// place of its `notify` watcher: iOS's file presenter. Called on the
/// runtime's thread: return at once.
#[uniffi::export(with_foreign)]
pub trait FolderWatcher: Send + Sync {
    /// Start telling `sink` what changes under `root` (absolute, as the
    /// core named it), until `stop` is called with the same sink (by its
    /// `id`). False if the folder can't be watched (the core then rescans
    /// on its poll). A new start may come before the old watch's stop.
    fn start(&self, root: String, sink: Arc<WatchSink>) -> bool;
    /// The watch `sink` was given to ends.
    fn stop(&self, sink: Arc<WatchSink>);
}

static SINKS: AtomicU64 = AtomicU64::new(1);

/// Where a [`FolderWatcher`] reports what changed. Any thread; what it hears
/// after its watch was stopped is dropped.
#[derive(uniffi::Object)]
pub struct WatchSink {
    id: u64,
    root: String,
    sink: sunderstone_runtime::WatchSink,
    stopped: AtomicBool,
}

#[uniffi::export]
impl WatchSink {
    /// Tells this watch from others (a shell compares sinks by it).
    pub fn id(&self) -> u64 {
        self.id
    }

    /// The folder watched.
    pub fn root(&self) -> String {
        self.root.clone()
    }

    /// Files or folders changed: absolute paths under the root (its own
    /// form or its real path's); none if the watcher can't say which.
    /// `structure`: something may have been created, removed, renamed or
    /// moved (say true when unsure). Hidden paths (but panes and skills)
    /// are dropped, as the runtime's own watcher drops them.
    pub fn changed(&self, structure: bool, paths: Vec<String>) {
        if !self.stopped.load(Ordering::SeqCst) {
            self.sink.changed(structure, &paths);
        }
    }

    /// The watcher lost track (the folder moved, events were missed): the
    /// core checks everything.
    pub fn resync(&self) {
        if !self.stopped.load(Ordering::SeqCst) {
            self.sink.resync();
        }
    }
}

/// The shell's watcher as the runtime's.
pub(crate) struct ForeignWatcher(pub Arc<dyn FolderWatcher>);

/// A watch under way: dropping it stops it.
struct Watching {
    watcher: Arc<dyn FolderWatcher>,
    sink: Arc<WatchSink>,
}

impl Drop for Watching {
    fn drop(&mut self) {
        self.sink.stopped.store(true, Ordering::SeqCst);
        self.watcher.stop(self.sink.clone());
    }
}

impl sunderstone_runtime::Watcher for ForeignWatcher {
    fn watch(&self, root: &str, sink: sunderstone_runtime::WatchSink) -> Result<Box<dyn Send>, String> {
        if !Path::new(root).is_dir() {
            return Err(format!("{root}: not a folder"));
        }
        let sink = Arc::new(WatchSink { id: SINKS.fetch_add(1, Ordering::Relaxed), root: root.to_string(), sink, stopped: AtomicBool::new(false) });
        if !self.0.start(root.to_string(), sink.clone()) {
            sink.stopped.store(true, Ordering::SeqCst);
            return Err(format!("{root}: the shell can’t watch it"));
        }
        Ok(Box::new(Watching { watcher: self.0.clone(), sink }))
    }
}
