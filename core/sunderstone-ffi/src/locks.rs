//! Private notes: what a shell asks of them (`Input::Lock`), what it shows
//! of one (`NoteSnapshot.private`), and their keys.

use std::fmt;

use sunderstone_app as app;
use sunderstone_app::sunderstone_lock as lock;

/// Paths are vault-relative.
#[derive(uniffi::Enum, Clone, Debug, PartialEq)]
pub enum LockInput {
    /// Encrypt the note's text, whatever window shows it, if any. Hand the
    /// editor's text over first. The note is closed at once.
    Protect { path: String, to: LockTo },
    /// Show a closed note's text. `NoteSnapshot.private` says how it went.
    Open { path: String, with: LockWith },
    /// Close an open note. Hand the editor's text over first.
    Close { path: String },
    /// Close every open note.
    CloseAll,
    /// Make an open private note an ordinary one (after `Open`, once that
    /// is done).
    Unprotect { path: String },
}

/// What a note is encrypted for.
#[derive(uniffi::Enum, Clone, PartialEq)]
pub enum LockTo {
    Password { password: String },
    /// `LockKeys.public_key`.
    Key { public_key: String },
}

/// What opens a note.
#[derive(uniffi::Enum, Clone, PartialEq)]
pub enum LockWith {
    Password { password: String },
    /// `LockKeys.code`s: the first that fits.
    Keys { codes: Vec<String> },
}

/// `Input` is `Debug`: a password or a key must not say itself in a log.
impl fmt::Debug for LockTo {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            LockTo::Password { .. } => "Password(…)",
            LockTo::Key { .. } => "Key(…)",
        })
    }
}

impl fmt::Debug for LockWith {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            LockWith::Password { .. } => "Password(…)",
            LockWith::Keys { .. } => "Keys(…)",
        })
    }
}

/// A private note, as an editor shows it.
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct PrivateNote {
    /// Its text is here. Closed, the note's text is its front matter.
    pub open: bool,
    pub kind: LockKind,
    /// Being opened, closed, or made an ordinary note.
    pub busy: bool,
    /// Why it stayed closed the last time it was to be opened.
    pub refused: Option<LockRefusal>,
    /// Grows each time it stays closed.
    pub refusals: u64,
}

#[derive(uniffi::Enum, Clone, Copy, Debug, PartialEq, Eq)]
pub enum LockKind {
    Password,
    Key,
    /// Encrypted by another program in a way of its own.
    Other,
}

#[derive(uniffi::Enum, Clone, Copy, Debug, PartialEq, Eq)]
pub enum LockRefusal {
    /// Another password, or none of the keys.
    Wrong,
    /// The encrypted text was cut short or changed.
    Damaged,
    /// Encrypted in a way this can't open.
    Unknown,
}

/// A pair of keys.
#[derive(uniffi::Record, Clone, PartialEq, Eq)]
pub struct LockKeys {
    /// The private one, `AGE-SECRET-KEY-1…`: opens every note encrypted for
    /// the other, here or in any age program.
    pub code: String,
    /// `age1…`: encrypts, opens nothing.
    pub public_key: String,
}

impl fmt::Debug for LockKeys {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "LockKeys({})", self.public_key)
    }
}

/// A new pair.
#[uniffi::export]
pub fn new_lock_keys() -> LockKeys {
    let (code, public_key) = lock::new_keys();
    LockKeys { code: code.as_str().to_string(), public_key }
}

/// The pair of a code as it was typed or pasted; `None` if it isn't one.
#[uniffi::export]
pub fn lock_keys(code: String) -> Option<LockKeys> {
    let (code, public_key) = lock::code(&code)?;
    Some(LockKeys { code: code.as_str().to_string(), public_key })
}

impl From<LockInput> for app::LockInput {
    fn from(input: LockInput) -> Self {
        use app::LockInput as L;
        match input {
            LockInput::Protect { path, to } => L::Protect {
                path,
                to: match to {
                    LockTo::Password { password } => lock::To::Password(password.into()),
                    LockTo::Key { public_key } => lock::To::Key(public_key),
                },
            },
            LockInput::Open { path, with } => L::Open {
                path,
                with: match with {
                    LockWith::Password { password } => lock::With::Password(password.into()),
                    LockWith::Keys { codes } => lock::With::Keys(codes.into_iter().map(Into::into).collect()),
                },
            },
            LockInput::Close { path } => L::Close { path },
            LockInput::CloseAll => L::CloseAll,
            LockInput::Unprotect { path } => L::Unprotect { path },
        }
    }
}

impl From<&app::view::PrivateView> for PrivateNote {
    fn from(p: &app::view::PrivateView) -> Self {
        PrivateNote {
            open: p.open,
            kind: match p.kind {
                lock::Kind::Password => LockKind::Password,
                lock::Kind::Key => LockKind::Key,
                lock::Kind::Other => LockKind::Other,
            },
            busy: p.busy,
            refused: p.refused.map(|r| match r {
                lock::Fail::Wrong => LockRefusal::Wrong,
                lock::Fail::Damaged => LockRefusal::Damaged,
                lock::Fail::Unknown => LockRefusal::Unknown,
            }),
            refusals: p.refusals,
        }
    }
}
