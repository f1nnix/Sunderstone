//! Tasks across the vault, the planner's data, and the two-way sync with
//! Apple Reminders.
//!
//! * [`index`] — every task line in the vault, refreshed by file stamp.
//! * [`edit`] — compare-and-swap edits of task lines in note files.
//! * [`eventkit`] — the bridge to Reminders and Calendar (its own thread).
//! * [`store`], [`reconcile`], [`engine`] — the sync: what was linked, how
//!   one pair is merged, and the background passes.

pub mod edit;
pub mod engine;
pub mod eventkit;
pub mod index;
pub mod reconcile;
pub mod selftest;
pub mod store;

use std::hash::{BuildHasher as _, Hasher as _};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};

use chrono::NaiveDate;
use gpui::App;

use crate::settings::Settings;

/// The sync engine and the EventKit thread, for the whole app.
pub struct TaskServices {
    pub engine: engine::Engine,
    pub ek: eventkit::EventKit,
    /// The open vault (the sync runs for it).
    vault: Option<PathBuf>,
    /// Scripted test runs never touch Reminders.
    disabled: bool,
}

impl gpui::Global for TaskServices {}

/// Start the EventKit and sync threads. Sync status changes repaint the
/// windows (Settings and the planner show it).
pub fn start(disabled: bool, cx: &mut App) {
    let (tx, mut rx) = futures::channel::mpsc::unbounded::<()>();
    let (engine, ek) = engine::Engine::start(move || {
        let _ = tx.unbounded_send(());
    });
    cx.set_global(TaskServices { engine, ek, vault: None, disabled });
    cx.spawn(async move |cx| {
        use futures::StreamExt as _;
        while rx.next().await.is_some() {
            while rx.try_recv().is_ok() {}
            cx.update(|cx| cx.refresh_windows());
        }
    })
    .detach();
}

/// Tell the sync which vault is open and whether it is on.
pub fn set_vault(vault: Option<PathBuf>, cx: &mut App) {
    if let Some(s) = cx.try_global::<TaskServices>()
        && s.vault == vault
    {
        return configure(cx);
    }
    if cx.has_global::<TaskServices>() {
        cx.global_mut::<TaskServices>().vault = vault;
    }
    configure(cx);
}

/// Re-read the settings (after they changed).
pub fn configure(cx: &App) {
    let Some(s) = cx.try_global::<TaskServices>() else { return };
    let enabled = Settings::get(cx).reminders_sync && !s.disabled;
    s.engine.configure(s.vault.clone(), enabled);
}

/// The EventKit handle, unless this is a scripted test run (which must
/// never touch Reminders or Calendar, or ask for access).
pub fn eventkit(cx: &App) -> Option<eventkit::EventKit> {
    cx.try_global::<TaskServices>().filter(|s| !s.disabled).map(|s| s.ek.clone())
}

/// Something in the notes may have changed: sync soon.
pub fn poke(cx: &App) {
    if let Some(s) = cx.try_global::<TaskServices>() {
        s.engine.poke();
    }
}

pub fn sync_state(cx: &App) -> Option<engine::SyncState> {
    cx.try_global::<TaskServices>().map(|s| s.engine.state())
}

/// Put a task's reminder in the Reminders list `list` (see the planner).
pub fn set_task_list(block_id: String, list: String, cx: &App) {
    if let Some(s) = cx.try_global::<TaskServices>().filter(|s| !s.disabled) {
        s.engine.set_list(block_id, list);
    }
}

/// Send new reminders to the Reminders list `list` (see Settings ▸ Tasks).
pub fn set_default_list(list: String, cx: &App) {
    if let Some(s) = cx.try_global::<TaskServices>().filter(|s| !s.disabled) {
        s.engine.set_default_list(list);
    }
}

/// Ask for Reminders access, or open the privacy settings if it was denied.
pub fn request_reminders_access(open_settings: bool, cx: &mut App) {
    if open_settings {
        cx.open_url("x-apple.systempreferences:com.apple.preference.security?Privacy_Reminders");
    } else if let Some(s) = cx.try_global::<TaskServices>() {
        s.engine.request_access();
    }
}

/// Today in the local time zone.
pub fn today() -> NaiveDate {
    chrono::Local::now().date_naive()
}

/// The link a reminder carries back to its task (`safire://task/k3x9qa`).
pub fn task_url(block_id: &str) -> String {
    format!("safire://task/{block_id}")
}

/// The block id in a `safire://task/…` link.
pub fn block_id_from_url(url: &str) -> Option<&str> {
    let id = url.strip_prefix("safire://task/")?.trim_end_matches('/');
    (!id.is_empty() && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-')).then_some(id)
}

/// A fresh block id like Obsidian makes: six lowercase letters and digits.
pub fn new_block_id(taken: impl Fn(&str) -> bool) -> String {
    const ALPHABET: &[u8] = b"abcdefghijklmnopqrstuvwxyz0123456789";
    static COUNTER: AtomicU64 = AtomicU64::new(0);
    loop {
        let mut h = std::collections::hash_map::RandomState::new().build_hasher();
        h.write_u64(COUNTER.fetch_add(1, Ordering::Relaxed));
        h.write_u128(std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0));
        let mut n = h.finish();
        let id: String = (0..6)
            .map(|_| {
                let c = ALPHABET[(n % ALPHABET.len() as u64) as usize] as char;
                n /= ALPHABET.len() as u64;
                c
            })
            .collect();
        if id.chars().any(|c| c.is_ascii_alphabetic()) && !taken(&id) {
            return id;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn block_ids_are_fresh() {
        let mut seen = std::collections::HashSet::new();
        for _ in 0..500 {
            let id = new_block_id(|c| seen.contains(c));
            assert_eq!(id.len(), 6);
            assert!(seen.insert(id));
        }
        assert_eq!(block_id_from_url(&task_url("k3x9qa")), Some("k3x9qa"));
        assert_eq!(block_id_from_url("safire://task/"), None);
        assert_eq!(block_id_from_url("https://x"), None);
    }
}
