//! Identifiers the core hands out. All of them come from one counter in the
//! model, so a run is deterministic and a test can predict them.

use serde::{Deserialize, Serialize};

macro_rules! id {
    ($(#[$doc:meta])* $name:ident) => {
        $(#[$doc])*
        #[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
        pub struct $name(pub u64);
    };
}

id!(
    /// A window: one native window (a tab of the window group on the Mac)
    /// showing at most one note, with its own Back and Forward.
    WindowId
);
id!(
    /// An open note: the core's side of one editor's text, from the moment
    /// it is read until its last save has landed.
    NoteId
);
id!(
    /// A notice at the bottom of the window.
    NoticeId
);
id!(
    /// A background job rewriting links after a rename.
    JobId
);
id!(
    /// An agent pane: a Markdown file in a `.konijn/panes` folder, for as
    /// long as it is at its path.
    PaneId
);

id!(
    /// An agent run: a program started in a vault folder, shown as a
    /// transient pane until it is dismissed.
    RunId
);

id!(
    /// A question for the user from an agent's permission prompt
    /// (`agent.approve` on the bridge): allow or deny one tool call.
    ApprovalId
);

/// Hands out ids in order. The seed (from `Event::Start`) is for anything
/// that must differ between runs (random file name suffixes).
#[derive(Clone, Debug, Default)]
pub struct Ids {
    next: u64,
    seed: u64,
}

impl Ids {
    pub fn reseed(&mut self, seed: u64) {
        self.seed = seed;
    }

    fn bump(&mut self) -> u64 {
        self.next = self.next.max(1);
        let id = self.next;
        self.next += 1;
        id
    }

    /// A number for generations and one-shot requests.
    pub fn serial(&mut self) -> u64 {
        self.bump()
    }

    pub fn window(&mut self) -> WindowId {
        WindowId(self.bump())
    }

    pub fn note(&mut self) -> NoteId {
        NoteId(self.bump())
    }

    pub fn notice(&mut self) -> NoticeId {
        NoticeId(self.bump())
    }

    pub fn job(&mut self) -> JobId {
        JobId(self.bump())
    }

    pub fn pane(&mut self) -> PaneId {
        PaneId(self.bump())
    }

    pub fn run(&mut self) -> RunId {
        RunId(self.bump())
    }

    pub fn approval(&mut self) -> ApprovalId {
        ApprovalId(self.bump())
    }

    /// Six characters of `[a-z0-9]`, from the seed and the counter (Swift's
    /// attachment name suffixes).
    pub fn suffix(&mut self) -> String {
        let n = self.bump();
        let mut z = (self.seed ^ n.rotate_left(29)).wrapping_add(0x9E37_79B9_7F4A_7C15);
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^= z >> 31;
        const ALPHABET: &[u8; 36] = b"abcdefghijklmnopqrstuvwxyz0123456789";
        (0..6)
            .map(|i| {
                let ix = ((z >> (i * 10)) % 36) as usize;
                ALPHABET[ix] as char
            })
            .collect()
    }
}
