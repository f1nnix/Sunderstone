//! The app's own files in its support folder (`settings.json`,
//! `state.json`, `keymap.json`). One thread does every read and write, in
//! the order the core asked for them, so a save never overtakes an earlier
//! one and a flush only has to wait for the queue to drain.

use std::io;
use std::path::{Path, PathBuf};
use std::sync::mpsc;
use std::time::Duration;

use crux_core::Request;
use sunderstone_app::{StoreOp, StoreOutput};

use crate::CoreApp;
use crate::disk::{describe, replace_file};
use crate::support::file_name;
use crate::exec::{Activity, Inbox};

enum StoreMsg {
    Op(Request<StoreOp>),
    Flush(mpsc::Sender<()>),
}

pub(crate) struct Store {
    tx: mpsc::Sender<StoreMsg>,
    activity: Activity,
}

/// What a flush waits for at most: a disk that hangs must not hang quitting.
const FLUSH_TIMEOUT: Duration = Duration::from_secs(10);

impl Store {
    pub fn start<A: CoreApp>(dir: PathBuf, inbox: Inbox<A>) -> Store {
        let (tx, rx) = mpsc::channel();
        let activity = inbox.activity().clone();
        let thread_activity = activity.clone();
        let spawned = std::thread::Builder::new()
            .name("sunderstone-store".into())
            .spawn(move || store_thread(&dir, rx, inbox, thread_activity));
        if let Err(err) = spawned {
            log::error!("cannot start the settings thread: {err}");
        }
        Store { tx, activity }
    }

    /// Queues `request`; the answer comes back to the runtime thread as
    /// `Rt::store_done`. Gives the request back if the thread is gone.
    pub fn submit(&self, request: Request<StoreOp>) -> Result<(), Request<StoreOp>> {
        self.activity.inc();
        match self.tx.send(StoreMsg::Op(request)) {
            Ok(()) => Ok(()),
            Err(mpsc::SendError(msg)) => {
                self.activity.dec();
                match msg {
                    StoreMsg::Op(request) => Err(request),
                    StoreMsg::Flush(_) => Ok(()),
                }
            }
        }
    }

    /// Blocks until everything submitted before has been written.
    pub fn flush(&self) {
        let (tx, rx) = mpsc::channel();
        if self.tx.send(StoreMsg::Flush(tx)).is_ok() && rx.recv_timeout(FLUSH_TIMEOUT).is_err() {
            log::error!("settings were not written within {FLUSH_TIMEOUT:?}");
        }
    }
}

fn store_thread<A: CoreApp>(dir: &Path, rx: mpsc::Receiver<StoreMsg>, inbox: Inbox<A>, activity: Activity) {
    while let Ok(msg) = rx.recv() {
        match msg {
            StoreMsg::Op(request) => {
                let output = handle(dir, &request.operation);
                inbox.task(move |rt| rt.store_done(request, output));
                activity.dec();
            }
            StoreMsg::Flush(done) => {
                let _ = done.send(());
            }
        }
    }
}

/// Carries out one store operation on the files in `dir`.
pub(crate) fn handle(dir: &Path, op: &StoreOp) -> StoreOutput {
    match op {
        StoreOp::Load(file) => {
            let path = dir.join(file_name(*file));
            match std::fs::read_to_string(&path) {
                Ok(text) => StoreOutput::Loaded(Some(text)),
                Err(err) if err.kind() == io::ErrorKind::NotFound => StoreOutput::Loaded(None),
                Err(err) => {
                    log::error!("cannot read {}: {err}", path.display());
                    StoreOutput::Failed(format!("{}: {}", path.display(), describe(&err)))
                }
            }
        }
        StoreOp::Save(file, text) => {
            let path = dir.join(file_name(*file));
            match save(dir, &path, text) {
                Ok(()) => StoreOutput::Saved,
                Err(err) => {
                    log::error!("cannot save {}: {err}", path.display());
                    StoreOutput::Failed(format!("{}: {}", path.display(), describe(&err)))
                }
            }
        }
    }
}

/// Writes `text` atomically, unless the file already says exactly that.
fn save(dir: &Path, path: &Path, text: &str) -> io::Result<()> {
    if std::fs::read(path).is_ok_and(|old| old == text.as_bytes()) {
        return Ok(());
    }
    std::fs::create_dir_all(dir)?;
    replace_file(path, text.as_bytes())
}
