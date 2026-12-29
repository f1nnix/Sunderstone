//! Private notes: a note whose text is encrypted and whose name and
//! properties are not.
//!
//! The file stays plain text: the front matter as it was, a blank line, and
//! one code block with the text as an [age](https://age-encryption.org/v1)
//! file in its text armour. Nothing here is a format of Sunderstone's own:
//! what is between the `-----BEGIN AGE…` and `-----END AGE…` lines opens in
//! any age program with the note's password, or with the recovery code (an
//! age identity).
//!
//! * [`parts`] finds the two halves of such a file; it only reads.
//! * [`lock`] encrypts a text for a password or a public key, [`open`]
//!   decrypts one. A password costs a good part of a second and 128 MB on
//!   purpose, so neither belongs on the core's thread.
//! * An open note is saved many times. [`Key`] is what opening it left: the
//!   file's own key and header, with which [`relock`] encrypts the next text
//!   at once and without the password.

mod file;
mod secret;
#[cfg(test)]
mod tests;

use std::collections::HashSet;
use std::io::{Read, Write};
use std::sync::Mutex;

use age::armor::{ArmoredReader, ArmoredWriter, Format};
use age::{DecryptError, Decryptor, EncryptError, Encryptor, Identity, Recipient, scrypt, x25519};
use age_core::format::{FileKey, Stanza};
use age_core::secrecy::{ExposeSecret, SecretString};

pub use file::{Parts, compose, front, parts};
pub use secret::{Hidden, Key, Secret};

/// scrypt's cost: 2^17 blocks of 1 KB, what OWASP asks for.
const WORK: u8 = 17;
/// The most a file made elsewhere may ask for: 1 GB, more would end the app
/// on a phone.
const MOST_WORK: u8 = 20;

/// Whom a text is encrypted for.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum To {
    Password(Secret),
    /// A public key, `age1…`: only the holder of its other half opens it.
    Key(String),
}

/// What opens a text.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum With {
    Password(Secret),
    /// Private keys, `AGE-SECRET-KEY-1…`: the first that fits.
    Keys(Vec<Secret>),
    /// What opening the file before left.
    Key(Key),
}

/// How a text is encrypted, as its header says without being opened.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Kind {
    Password,
    Key,
    /// Made by another program for something else (a hardware key, a plugin).
    Other,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Fail {
    /// Another password, or none of the keys.
    Wrong,
    /// Cut short or changed: no key opens it.
    Damaged,
    /// Encrypted in a way this can't open.
    Unknown,
}

/// The text of a note, encrypted: the armoured lines, and the key to write
/// it again with.
pub fn lock(text: &str, to: &To) -> Result<(String, Key), String> {
    lock_at(text, to, WORK)
}

fn lock_at(text: &str, to: &To, work: u8) -> Result<(String, Key), String> {
    let recipient: Box<dyn Recipient> = match to {
        To::Password(p) => {
            let mut r = scrypt::Recipient::new(phrase(p));
            r.set_work_factor(work);
            Box::new(r)
        }
        To::Key(k) => Box::new(k.parse::<x25519::Recipient>().map_err(str::to_string)?),
    };
    let seen = Seen { inner: recipient, key: Mutex::new(None) };
    let encryptor = Encryptor::with_recipients(std::iter::once(&seen as &dyn Recipient)).map_err(|e| e.to_string())?;
    let mut bytes = Vec::with_capacity(text.len() + 512);
    let mut w = encryptor.wrap_output(&mut bytes).map_err(|e| e.to_string())?;
    w.write_all(text.as_bytes()).and_then(|()| w.finish().map(drop)).map_err(|e| e.to_string())?;
    let file = seen.key.into_inner().ok().flatten().ok_or("no key was made")?;
    let head = header(&bytes).ok_or("no header was made")?.to_vec();
    Ok((armour(&bytes)?, Key::new(head, &file)))
}

/// The text of `block` (its armoured lines), and the key to write it again.
pub fn open(block: &str, with: &With) -> Result<(Hidden, Key), Fail> {
    let mut bytes = Vec::new();
    ArmoredReader::new(block.as_bytes()).read_to_end(&mut bytes).map_err(|_| Fail::Damaged)?;
    let head = header(&bytes).ok_or(Fail::Damaged)?;
    let decryptor = Decryptor::new_buffered(&bytes[..]).map_err(|e| fail(&e))?;
    let by_password = decryptor.is_scrypt();
    let inner: Vec<Box<dyn Identity>> = match with {
        With::Password(p) => {
            if !by_password {
                return Err(Fail::Wrong);
            }
            let mut i = scrypt::Identity::new(phrase(p));
            i.set_max_work_factor(MOST_WORK);
            vec![Box::new(i)]
        }
        With::Keys(all) => all.iter().filter_map(|k| k.as_str().trim().parse::<x25519::Identity>().ok()).map(|i| Box::new(i) as Box<dyn Identity>).collect(),
        With::Key(k) => vec![Box::new(k.clone())],
    };
    let seen = Found { inner, key: Mutex::new(None) };
    let mut reader = decryptor.decrypt(std::iter::once(&seen as &dyn Identity)).map_err(|e| fail(&e))?;
    let mut text = Vec::new();
    // A key that didn't fit was told above: from here on it's the file.
    reader.read_to_end(&mut text).map_err(|_| Fail::Damaged)?;
    let text = String::from_utf8(text).map_err(|_| Fail::Damaged)?;
    let file = seen.key.into_inner().ok().flatten().ok_or(Fail::Damaged)?;
    Ok((Hidden::from(text), Key::new(head.to_vec(), &file)))
}

/// The next text of a file that is open: the same header, a new payload.
pub fn relock(text: &str, key: &Key) -> Result<String, String> {
    armour(&key.write(text.as_bytes())?)
}

/// How `block` is encrypted.
pub fn kind(block: &str) -> Kind {
    let mut bytes = Vec::new();
    // Only the header matters: a file cut short still says what it was.
    let _ = ArmoredReader::new(block.as_bytes()).read_to_end(&mut bytes);
    let Some(head) = header(&bytes).and_then(|h| std::str::from_utf8(h).ok()) else { return Kind::Other };
    let mut tags = head.lines().filter_map(|l| l.strip_prefix("-> ")).filter_map(|l| l.split(' ').next());
    let first = tags.clone().next();
    if first == Some("scrypt") {
        Kind::Password
    } else if tags.any(|t| t == "X25519") {
        Kind::Key
    } else {
        Kind::Other
    }
}

/// A new pair of keys: the private one (what the user keeps as the recovery
/// code) and the public one.
pub fn new_keys() -> (Secret, String) {
    let i = x25519::Identity::generate();
    (Secret::from(i.to_string().expose_secret()), i.to_public().to_string())
}

/// A recovery code as it was typed or pasted, and its public key; `None` if
/// it isn't one (its last letters are a checksum: a slip is noticed).
pub fn code(typed: &str) -> Option<(Secret, String)> {
    let clean: zeroize::Zeroizing<String> = typed.chars().filter(|c| !c.is_whitespace()).flat_map(char::to_uppercase).collect::<String>().into();
    let i = clean.parse::<x25519::Identity>().ok()?;
    Some((Secret::from(clean.as_str()), i.to_public().to_string()))
}

fn phrase(p: &Secret) -> SecretString {
    SecretString::from(p.as_str().to_string())
}

fn fail(e: &DecryptError) -> Fail {
    match e {
        // A password that doesn't fit is told as a failed decryption of the
        // file's key; a file key that isn't this file's by the header's MAC.
        DecryptError::DecryptionFailed | DecryptError::NoMatchingKeys | DecryptError::KeyDecryptionFailed | DecryptError::InvalidMac => Fail::Wrong,
        DecryptError::ExcessiveWork { .. } | DecryptError::UnknownFormat => Fail::Unknown,
        _ => Fail::Damaged,
    }
}

/// The header of an age file, its last line included: `--- ` and the MAC.
fn header(bytes: &[u8]) -> Option<&[u8]> {
    let last = bytes.windows(5).position(|w| w == b"\n--- ")? + 1;
    let end = bytes[last..].iter().position(|b| *b == b'\n')?;
    Some(&bytes[..last + end + 1])
}

fn armour(bytes: &[u8]) -> Result<String, String> {
    let mut out = Vec::with_capacity(bytes.len() * 4 / 3 + 128);
    let mut w = ArmoredWriter::wrap_output(&mut out, Format::AsciiArmor).map_err(|e| e.to_string())?;
    w.write_all(bytes).and_then(|()| w.finish().map(drop)).map_err(|e| e.to_string())?;
    String::from_utf8(out).map_err(|e| e.to_string())
}

fn copy(k: &FileKey) -> FileKey {
    FileKey::new(Box::new(*k.expose_secret()))
}

/// Encrypts for `inner` and keeps the file key it was given.
struct Seen {
    inner: Box<dyn Recipient>,
    key: Mutex<Option<FileKey>>,
}

impl Recipient for Seen {
    fn wrap_file_key(&self, k: &FileKey) -> Result<(Vec<Stanza>, HashSet<String>), EncryptError> {
        if let Ok(mut key) = self.key.lock() {
            *key = Some(copy(k));
        }
        self.inner.wrap_file_key(k)
    }
}

/// Opens with one of `inner` and keeps the file key it found.
struct Found {
    inner: Vec<Box<dyn Identity>>,
    key: Mutex<Option<FileKey>>,
}

impl Identity for Found {
    fn unwrap_stanza(&self, _: &Stanza) -> Option<Result<FileKey, DecryptError>> {
        None
    }

    fn unwrap_stanzas(&self, stanzas: &[Stanza]) -> Option<Result<FileKey, DecryptError>> {
        let found = self.inner.iter().find_map(|i| i.unwrap_stanzas(stanzas))?;
        if let (Ok(k), Ok(mut key)) = (&found, self.key.lock()) {
            *key = Some(copy(k));
        }
        Some(found)
    }
}
