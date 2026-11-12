//! Reading and writing note files.
//!
//! * Reads retry while another program is still writing the file, so a
//!   half-written note is never loaded.
//! * The text format (UTF-8 BOM, CRLF line endings) is detected on read and
//!   restored on write, so notes keep their bytes the way other tools wrote
//!   them. Files that are not valid UTF-8 are flagged so they are never saved
//!   back (that would corrupt them).
//! * Writes are atomic. On macOS they go through `NSFileManager`'s
//!   `replaceItemAtURL`, the system "safe save" that also keeps the file's
//!   creation date, permissions and extended attributes (Finder tags).

use std::fs;
use std::io::{self, Write as _};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

/// A cheap fingerprint of a file's state on disk.
///
/// It changes whenever the file is written, replaced or touched: `ctime`
/// cannot be set by user tools, so even writers that restore `mtime`
/// (rsync -t, some sync clients) are noticed.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct Stamp {
    pub dev: u64,
    pub ino: u64,
    pub len: u64,
    pub mtime: (i64, i64),
    pub ctime: (i64, i64),
}

/// Identity of a file that survives renames and moves within a volume.
pub type FileId = (u64, u64);

impl Stamp {
    pub fn of(path: &Path) -> io::Result<Stamp> {
        Ok(Self::from_metadata(&fs::metadata(path)?))
    }

    pub fn from_metadata(m: &fs::Metadata) -> Stamp {
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt as _;
            Stamp {
                dev: m.dev(),
                ino: m.ino(),
                len: m.len(),
                mtime: (m.mtime(), m.mtime_nsec()),
                ctime: (m.ctime(), m.ctime_nsec()),
            }
        }
        #[cfg(not(unix))]
        {
            let t = |t: io::Result<SystemTime>| {
                t.ok()
                    .and_then(|t| t.duration_since(SystemTime::UNIX_EPOCH).ok())
                    .map(|d| (d.as_secs() as i64, d.subsec_nanos() as i64))
                    .unwrap_or_default()
            };
            Stamp { dev: 0, ino: 0, len: m.len(), mtime: t(m.modified()), ctime: t(m.created()) }
        }
    }

    pub fn id(&self) -> FileId {
        (self.dev, self.ino)
    }
}

/// How the text was stored, so it can be written back the same way.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct TextFormat {
    pub bom: bool,
    pub crlf: bool,
}

#[derive(Debug)]
pub struct NoteFile {
    /// Text with `\n` line endings and no BOM.
    pub text: String,
    pub format: TextFormat,
    /// The bytes were not valid UTF-8; `text` is a lossy rendering and must
    /// not be written back.
    pub lossy: bool,
    pub stamp: Stamp,
}

const BOM: &[u8] = b"\xEF\xBB\xBF";

pub fn decode(bytes: &[u8]) -> (String, TextFormat, bool) {
    let bom = bytes.starts_with(BOM);
    let bytes = if bom { &bytes[BOM.len()..] } else { bytes };
    let (text, lossy) = match std::str::from_utf8(bytes) {
        Ok(s) => (s.to_string(), false),
        Err(_) => (String::from_utf8_lossy(bytes).into_owned(), true),
    };
    let crlf = text.contains("\r\n");
    let text = if crlf { text.replace("\r\n", "\n") } else { text };
    (text, TextFormat { bom, crlf }, lossy)
}

pub fn encode(text: &str, format: TextFormat) -> Vec<u8> {
    let body = if format.crlf { text.replace('\n', "\r\n") } else { text.to_string() };
    let mut bytes = Vec::with_capacity(body.len() + 3);
    if format.bom {
        bytes.extend_from_slice(BOM);
    }
    bytes.extend_from_slice(body.as_bytes());
    bytes
}

/// Read a note. If the file changes while it is being read (another program
/// is writing it), wait a moment and read again.
pub fn read_note(path: &Path) -> io::Result<NoteFile> {
    let mut last = None;
    for attempt in 0..6u64 {
        let before = Stamp::of(path)?;
        let bytes = fs::read(path)?;
        let after = Stamp::of(path)?;
        let stable = before == after && after.len == bytes.len() as u64;
        last = Some((bytes, after));
        if stable {
            break;
        }
        std::thread::sleep(Duration::from_millis(10 * (attempt + 1)));
    }
    let (bytes, stamp) = last.expect("loop runs at least once");
    let (text, format, lossy) = decode(&bytes);
    Ok(NoteFile { text, format, lossy, stamp })
}

/// Write a note atomically and return its new stamp.
pub fn write_note(path: &Path, text: &str, format: TextFormat) -> io::Result<Stamp> {
    let bytes = encode(text, format);
    #[cfg(target_os = "macos")]
    if path.exists() {
        match safe_replace(path, &bytes) {
            Ok(()) => return Stamp::of(path),
            Err(err) => log_fallback(path, &err),
        }
    }
    write_via_rename(path, &bytes)?;
    Stamp::of(path)
}

#[cfg(target_os = "macos")]
fn log_fallback(path: &Path, err: &io::Error) {
    eprintln!("safire: safe save of {} failed ({err}); writing via rename", path.display());
}

/// Write to a temporary file next to `path`, flush it to disk, then rename
/// it over `path` (atomic on the same volume).
fn write_via_rename(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let dir = path.parent().ok_or_else(|| io::Error::other("note has no parent folder"))?;
    let name = path.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_default();
    let nonce = SystemTime::now().duration_since(SystemTime::UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0);
    let tmp = dir.join(format!(".{name}.safire-{}-{nonce}.tmp", std::process::id()));
    let result = (|| {
        let mut file = fs::File::create(&tmp)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        if let Ok(meta) = fs::metadata(path) {
            let _ = fs::set_permissions(&tmp, meta.permissions());
        }
        fs::rename(&tmp, path)
    })();
    if result.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    result
}

/// macOS safe save: write the new contents into a temporary item-replacement
/// directory on the same volume, then let `NSFileManager` swap it in. This
/// keeps the original's creation date, permissions and extended attributes.
#[cfg(target_os = "macos")]
fn safe_replace(path: &Path, bytes: &[u8]) -> io::Result<()> {
    use objc2_foundation::{
        NSFileManager, NSFileManagerItemReplacementOptions, NSSearchPathDirectory, NSSearchPathDomainMask, NSString,
        NSURL,
    };
    let ns_err = |e: objc2::rc::Retained<objc2_foundation::NSError>| io::Error::other(e.localizedDescription().to_string());
    let path_str = path.to_str().ok_or_else(|| io::Error::other("path is not UTF-8"))?;
    let name = path.file_name().ok_or_else(|| io::Error::other("no file name"))?;
    let manager = NSFileManager::defaultManager();
    let target = NSURL::fileURLWithPath(&NSString::from_str(path_str));
    let tmp_dir_url = manager
        .URLForDirectory_inDomain_appropriateForURL_create_error(
            NSSearchPathDirectory::ItemReplacementDirectory,
            NSSearchPathDomainMask::UserDomainMask,
            Some(&target),
            true,
        )
        .map_err(ns_err)?;
    let tmp_dir = tmp_dir_url
        .path()
        .map(|p| PathBuf::from(p.to_string()))
        .ok_or_else(|| io::Error::other("no temporary folder"))?;
    let result = (|| {
        let tmp = tmp_dir.join(name);
        let mut file = fs::File::create(&tmp)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        let tmp_str = tmp.to_str().ok_or_else(|| io::Error::other("path is not UTF-8"))?;
        let tmp_url = NSURL::fileURLWithPath(&NSString::from_str(tmp_str));
        manager
            .replaceItemAtURL_withItemAtURL_backupItemName_options_resultingItemURL_error(
                &target,
                &tmp_url,
                None,
                NSFileManagerItemReplacementOptions::empty(),
                None,
            )
            .map_err(ns_err)
    })();
    let _ = fs::remove_dir_all(&tmp_dir);
    result
}

/// Move a file or folder to the Trash. On macOS this uses `NSFileManager`
/// (no Finder automation permission needed, unlike the crate's default).
pub fn move_to_trash(path: &Path) -> io::Result<()> {
    let mut ctx = trash::TrashContext::default();
    #[cfg(target_os = "macos")]
    {
        use trash::macos::{DeleteMethod, TrashContextExtMacos as _};
        ctx.set_delete_method(DeleteMethod::NsFileManager);
    }
    ctx.delete(path).map_err(io::Error::other)
}

/// `Note (conflict 2026-11-12 15.30.12).md` next to `path`, not yet taken.
pub fn conflict_copy_path(path: &Path) -> PathBuf {
    let dir = path.parent().map(Path::to_path_buf).unwrap_or_default();
    let stem = path.file_stem().map(|s| s.to_string_lossy().to_string()).unwrap_or_default();
    let ext = path.extension().map(|e| e.to_string_lossy().to_string()).unwrap_or_else(|| "md".into());
    let stamp = crate::vault::local_timestamp();
    let mut candidate = dir.join(format!("{stem} (conflict {stamp}).{ext}"));
    let mut n = 2;
    while candidate.exists() {
        candidate = dir.join(format!("{stem} (conflict {stamp} {n}).{ext}"));
        n += 1;
    }
    candidate
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_dir(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("safire-disk-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn format_round_trips() {
        for bytes in [&b"plain\ntext\n"[..], b"\xEF\xBB\xBFbom\n", b"crlf\r\nline\r\n", b"\xEF\xBB\xBFboth\r\n"] {
            let (text, format, lossy) = decode(bytes);
            assert!(!lossy);
            assert!(!text.contains('\r'));
            assert!(!text.starts_with('\u{feff}'));
            assert_eq!(encode(&text, format), bytes);
        }
    }

    #[test]
    fn invalid_utf8_is_flagged() {
        let (_, _, lossy) = decode(b"caf\xE9");
        assert!(lossy);
    }

    #[test]
    fn write_keeps_format_and_replaces_atomically() {
        let dir = temp_dir("write");
        let path = dir.join("note.md");
        fs::write(&path, b"\xEF\xBB\xBFold\r\n").unwrap();
        let file = read_note(&path).unwrap();
        assert_eq!(file.text, "old\n");
        let stamp = write_note(&path, "new\ntext\n", file.format).unwrap();
        assert_eq!(fs::read(&path).unwrap(), b"\xEF\xBB\xBFnew\r\ntext\r\n");
        assert_eq!(Stamp::of(&path).unwrap(), stamp);
        // No temporary files are left behind.
        let leftovers: Vec<_> = fs::read_dir(&dir).unwrap().filter_map(|e| e.ok()).collect();
        assert_eq!(leftovers.len(), 1);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn write_creates_missing_file() {
        let dir = temp_dir("create");
        let path = dir.join("fresh.md");
        write_note(&path, "hi\n", TextFormat::default()).unwrap();
        assert_eq!(fs::read_to_string(&path).unwrap(), "hi\n");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn stamp_changes_on_write() {
        let dir = temp_dir("stamp");
        let path = dir.join("a.md");
        fs::write(&path, "one").unwrap();
        let a = Stamp::of(&path).unwrap();
        std::thread::sleep(Duration::from_millis(5));
        fs::write(&path, "two").unwrap();
        assert_ne!(a, Stamp::of(&path).unwrap());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn conflict_copies_get_unique_names() {
        let dir = temp_dir("conflict");
        let path = dir.join("Note.md");
        let first = conflict_copy_path(&path);
        fs::write(&first, "x").unwrap();
        let second = conflict_copy_path(&path);
        assert_ne!(first, second);
        assert!(first.file_name().unwrap().to_string_lossy().starts_with("Note (conflict "));
        let _ = fs::remove_dir_all(&dir);
    }
}
