//! The shell's side of the runtime: [`Host`] is implemented in Swift, and
//! [`HostUi`] adapts it to `sunderstone_runtime::Ui`.
//!
//! Every method is called on the runtime's thread: the implementation hops
//! to its UI thread and returns at once. Never call `Core::shutdown` from
//! inside one of them (hop first).
//!
//! [`Notifier`] is the host's too, given apart (`Core::set_notifier`) so a
//! shell built before it still builds: system notifications for agents.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use parking_lot::Mutex;

#[uniffi::export(with_foreign)]
pub trait Host: Send + Sync {
    /// The view changed: take a new `Core::snapshot`. Bursts are coalesced
    /// here already: after one `changed()` the next comes only once
    /// `snapshot()` has been called, so the shell must always take the
    /// snapshot (it may still coalesce on its side, to one per run-loop
    /// turn), and take one right after `Core::start` returns (the first
    /// `changed()` can come before the shell holds the core).
    fn changed(&self);
    fn open_url(&self, url: String);
    /// Shows a file or folder in Finder.
    fn reveal(&self, path: String);
    fn write_clipboard(&self, text: String);
    fn beep(&self);
    /// The core saved what it had: end the app (the shell then calls
    /// `Core::shutdown`, off the main thread).
    fn quit(&self);
}

/// System notifications (an agent's `app.notify`, a run that ended): UserNotifications on the
/// Mac. Called on the runtime's thread, like `Host`'s methods. Until a
/// shell sets one (`Core::set_notifier`), notifications show only as
/// notices.
#[uniffi::export(with_foreign)]
pub trait Notifier: Send + Sync {
    /// Post a notification from Sunderstone: `title` its bold line (if any; the
    /// app's name shows anyway), `body` the text; a click opens `open` (a
    /// URL: a run's session in the Claude app), else brings Sunderstone forward.
    fn notify(&self, title: Option<String>, body: String, open: Option<String>);
}

pub(crate) struct HostUi {
    pub host: Arc<dyn Host>,
    /// A `changed()` went out and no snapshot has been taken since.
    pub pending: Arc<AtomicBool>,
    pub notifier: Arc<Mutex<Option<Arc<dyn Notifier>>>>,
}

impl sunderstone_runtime::Ui for HostUi {
    fn render(&self) {
        if !self.pending.swap(true, Ordering::AcqRel) {
            self.host.changed();
        }
    }

    fn open_url(&self, url: &str) {
        self.host.open_url(url.to_string());
    }

    fn reveal(&self, path: &str) {
        self.host.reveal(path.to_string());
    }

    fn write_clipboard(&self, text: String) {
        self.host.write_clipboard(text);
    }

    fn beep(&self) {
        self.host.beep();
    }

    fn quit(&self) {
        self.host.quit();
    }

    fn notify(&self, title: Option<&str>, body: &str, open: Option<&str>) {
        let notifier = self.notifier.lock().clone();
        match notifier {
            Some(n) => n.notify(title.map(str::to_string), body.to_string(), open.map(str::to_string)),
            None => log::info!("notification (no notifier): {} {body}", title.unwrap_or("")),
        }
    }
}
