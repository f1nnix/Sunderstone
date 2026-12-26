//! Notices: short messages at the bottom of the window (Swift
//! `ContentViewController.notice`; spec-app.md §2.1): at most three, the
//! oldest dropped first; the same text again moves to the end with a fresh
//! timeout; a timeout is 4 s unless asked, clamped to 0.5…60 s.

use crate::capabilities::TimeOp;
use crate::ids::NoticeId;
use crate::model::{Model, Reply};
use crate::Out;

pub const MAX: usize = 3;
pub const DEFAULT_MS: u64 = 4000;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Notice {
    pub id: NoticeId,
    pub text: String,
    /// An SF Symbol name, if any (shells map it to their own icons).
    pub symbol: Option<String>,
}

/// A notice for 4 s.
pub fn show(model: &mut Model, text: &str, out: &mut Out) {
    show_with(model, text, None, DEFAULT_MS, out);
}

pub fn show_with(model: &mut Model, text: &str, symbol: Option<&str>, timeout_ms: u64, out: &mut Out) {
    model.notices.retain(|n| n.text != text);
    while model.notices.len() >= MAX {
        model.notices.remove(0);
    }
    let id = model.ids.notice();
    model.notices.push(Notice { id, text: text.to_string(), symbol: symbol.map(str::to_string) });
    let ms = timeout_ms.clamp(500, 60_000);
    out.time(TimeOp::Sleep { ms }, move |_| Reply::NoticeExpired(id));
}

pub fn expired(model: &mut Model, id: NoticeId) {
    model.notices.retain(|n| n.id != id);
}
