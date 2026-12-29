//! What must not be seen: passwords, keys, the text of a private note.
//! None of them says itself in a log, and passwords and keys are wiped from
//! memory when the last holder lets go.

use std::fmt;
use std::sync::Arc;

use age::DecryptError;
use age_core::format::{FileKey, Stanza};
use age_core::secrecy::ExposeSecret;
use chacha20poly1305::aead::{Aead, KeyInit};
use chacha20poly1305::{ChaCha20Poly1305, Nonce};
use hkdf::Hkdf;
use rand::RngCore;
use rand::rngs::OsRng;
use sha2::Sha256;
use zeroize::Zeroizing;

/// A password or a private key.
#[derive(Clone, PartialEq, Eq)]
pub struct Secret(Arc<Zeroizing<String>>);

impl Secret {
    pub fn as_str(&self) -> &str {
        &self.0
    }

    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }
}

impl From<&str> for Secret {
    fn from(s: &str) -> Secret {
        Secret(Arc::new(Zeroizing::new(s.to_string())))
    }
}

impl From<String> for Secret {
    fn from(s: String) -> Secret {
        Secret(Arc::new(Zeroizing::new(s)))
    }
}

impl fmt::Debug for Secret {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("Secret(…)")
    }
}

/// The text of a private note on its way to or from being encrypted.
#[derive(Clone, PartialEq, Eq)]
pub struct Hidden(Arc<String>);

impl Hidden {
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl From<String> for Hidden {
    fn from(s: String) -> Hidden {
        Hidden(Arc::new(s))
    }
}

impl From<&str> for Hidden {
    fn from(s: &str) -> Hidden {
        Hidden(Arc::new(s.to_string()))
    }
}

impl fmt::Debug for Hidden {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "Hidden({} bytes)", self.0.len())
    }
}

/// An open file's key and its header, as they are in the file: enough to
/// read it again and to write its next text, not to open another file.
#[derive(Clone)]
pub struct Key(Arc<Inner>);

struct Inner {
    head: Vec<u8>,
    file: Zeroizing<[u8; 16]>,
}

/// The plain text of one piece of the payload.
const CHUNK: usize = 64 * 1024;

impl Key {
    pub(crate) fn new(head: Vec<u8>, file: &FileKey) -> Key {
        Key(Arc::new(Inner { head, file: Zeroizing::new(*file.expose_secret()) }))
    }

    /// An age file with this header and `text`. The format lets a file key
    /// be used again: each payload has a key of its own, made of the file
    /// key and 16 random bytes that stand before it.
    /// <https://c2sp.org/age#payload>
    pub(crate) fn write(&self, text: &[u8]) -> Result<Vec<u8>, String> {
        let mut salt = [0u8; 16];
        OsRng.try_fill_bytes(&mut salt).map_err(|e| e.to_string())?;
        let mut key = Zeroizing::new([0u8; 32]);
        Hkdf::<Sha256>::new(Some(&salt), &*self.0.file).expand(b"payload", &mut *key).map_err(|e| e.to_string())?;
        let cipher = ChaCha20Poly1305::new_from_slice(&*key).map_err(|e| e.to_string())?;
        let mut out = Vec::with_capacity(self.0.head.len() + 16 + text.len() + (text.len() / CHUNK + 1) * 16);
        out.extend_from_slice(&self.0.head);
        out.extend_from_slice(&salt);
        // An empty text is one empty piece; otherwise the last isn't empty.
        let count = text.len().div_ceil(CHUNK).max(1);
        for n in 0..count {
            let piece = &text[n * CHUNK..text.len().min((n + 1) * CHUNK)];
            // Eleven bytes count the pieces, the twelfth marks the last.
            let mut nonce = [0u8; 12];
            nonce[3..11].copy_from_slice(&(n as u64).to_be_bytes());
            nonce[11] = u8::from(n + 1 == count);
            out.extend(cipher.encrypt(Nonce::from_slice(&nonce), piece).map_err(|e| e.to_string())?);
        }
        Ok(out)
    }
}

/// The same file, whatever text it has now.
impl PartialEq for Key {
    fn eq(&self, o: &Key) -> bool {
        self.0.head == o.0.head
    }
}

impl Eq for Key {}

impl fmt::Debug for Key {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("Key(…)")
    }
}

/// Fits the file it came from: any other's header says it doesn't by its MAC.
impl age::Identity for Key {
    fn unwrap_stanza(&self, _: &Stanza) -> Option<Result<FileKey, DecryptError>> {
        Some(Ok(FileKey::new(Box::new(*self.0.file))))
    }
}
