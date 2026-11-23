//! Konijn's foreign-function layer for the Swift shells (macOS, iOS).
//!
//! Two parts:
//! * synchronous helpers the editors call outside the core's event loop,
//!   because they run on every keystroke: [`markdown`] (parse a note into
//!   the Live Preview model), later highlighting, TeX and the editing rules;
//! * the running core (`Core`, `Host`, `Snapshot`), added with the shells.

uniffi::setup_scaffolding!();

pub mod markdown;
pub mod packed;
