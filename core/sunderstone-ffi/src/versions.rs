//! Version counters for the big parts of the view (Translocator's
//! `tl-ffi/src/versions.rs`).
//!
//! The core hands out its tree, rows, commands, keys, settings and notices
//! as shared `Arc`s and replaces an `Arc` whenever what it holds changes,
//! so the addresses say whether anything changed. A [`Tracker`] turns a key
//! made of such addresses into a number that changes exactly when the key
//! does; the snapshot carries the number, and the shell fetches the data
//! again only when it moves.
//!
//! The key compared against is the previous snapshot's, whose `Arc`s
//! [`crate::Core`] keeps cached until the new snapshot replaces it, so an
//! address cannot be freed and reused in between.

use std::sync::Arc;

/// A counter that moves when its key changes.
#[derive(Debug, Default)]
pub struct Tracker<K> {
    key: Option<K>,
    version: u64,
}

impl<K: PartialEq> Tracker<K> {
    /// The version for `key`: the last one if the key is unchanged, the
    /// next one otherwise. Starts at 1.
    pub fn version(&mut self, key: K) -> u64 {
        if self.key.as_ref() != Some(&key) {
            self.key = Some(key);
            self.version += 1;
        }
        self.version
    }
}

/// The address of what an `Arc` points to, as part of a key.
pub fn addr<T: ?Sized>(arc: &Arc<T>) -> usize {
    Arc::as_ptr(arc) as *const () as usize
}

/// [`addr`] of a list, with every empty list the same key: the view makes
/// a fresh empty `Arc` where there is nothing (no vault, no tree), and that
/// must not look like a change.
pub fn list_key<T>(arc: &Arc<Vec<T>>) -> usize {
    if arc.is_empty() { 0 } else { addr(arc) }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn moves_only_when_the_key_does() {
        let mut t = Tracker::default();
        assert_eq!(t.version(1), 1);
        assert_eq!(t.version(1), 1);
        assert_eq!(t.version(2), 2);
        assert_eq!(t.version(1), 3);
    }

    #[test]
    fn empty_lists_share_a_key() {
        let a: Arc<Vec<u8>> = Arc::default();
        let b: Arc<Vec<u8>> = Arc::default();
        assert_eq!(list_key(&a), list_key(&b));
        let c = Arc::new(vec![1u8]);
        assert_eq!(list_key(&c), addr(&c));
    }
}
