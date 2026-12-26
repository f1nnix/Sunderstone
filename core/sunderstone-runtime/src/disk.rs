//! The file operations of [`FsOp`], on the local disk: the port of Swift
//! `Disk.swift` (stamps, the text format, stable reads, atomic writes, the
//! Trash) and the disk side of `Vault.swift` (scan, unique names,
//! attachments).
//!
//! The runtime reaches them through [`FileSystem`], so a shell can put its
//! own in place (iOS: NSFileCoordinator and security-scoped folders),
//! calling back into these functions for the I/O where it can.

use std::ffi::OsString;
use std::fs::{self, File, Metadata, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use sunderstone_app::{FileId, FsOp, FsOutput, NoteFile, PaneEntry, ScanEntry, Stamp, TextFormat};

use crate::meta;

/// Carries out the core's file operations. Called on worker threads, one
/// call per operation; it may block. Operations on the same path arrive one
/// at a time, in the order the core asked for them (the runtime queues the
/// rest); others run in parallel.
pub trait FileSystem: Send + Sync + 'static {
    fn execute(&self, op: FsOp) -> FsOutput;
}

/// The local disk: what macOS and Linux use.
#[derive(Clone, Copy, Debug, Default)]
pub struct LocalFs;

impl FileSystem for LocalFs {
    fn execute(&self, op: FsOp) -> FsOutput {
        match op {
            FsOp::Scan { root } => match scan(Path::new(&root)) {
                Ok(entries) => FsOutput::Scanned(entries),
                Err(err) => failed(&root, &err),
            },
            FsOp::ScanPanes { root } => match scan_panes(Path::new(&root)) {
                Ok(entries) => FsOutput::Panes(entries),
                Err(err) => not_found_or(&root, &err),
            },
            FsOp::Read { path } => match read_note(Path::new(&path)) {
                Ok(note) => FsOutput::Read(note),
                Err(err) => not_found_or(&path, &err),
            },
            FsOp::Write {
                path,
                text,
                format,
                expect,
            } => match write_note(Path::new(&path), &text, format, expect) {
                Ok(Written::Done(stamp)) => FsOutput::Written(stamp),
                Ok(Written::Changed(now)) => FsOutput::Changed(now),
                Err(err) => failed(&path, &err),
            },
            FsOp::Create { dir, base, ext, text } => {
                match create_file(Path::new(&dir), &base, &ext, text.as_bytes()) {
                    Ok(path) => created(path),
                    Err(err) => failed(&dir, &err),
                }
            }
            FsOp::CreateFolder { dir, base } => match create_folder(Path::new(&dir), &base) {
                Ok(path) => created(path),
                Err(err) => failed(&dir, &err),
            },
            FsOp::Rename { from, to } => match rename(Path::new(&from), Path::new(&to)) {
                Ok(true) => FsOutput::Renamed,
                Ok(false) => FsOutput::Exists,
                Err(err) => not_found_or(&from, &err),
            },
            FsOp::Trash { path } => match trash(Path::new(&path)) {
                Ok(()) => FsOutput::Trashed,
                Err(err) => not_found_or(&path, &err),
            },
            FsOp::Stat { path } => match stamp_of(Path::new(&path)) {
                Ok(stamp) => FsOutput::Stat(stamp),
                Err(err) => not_found_or(&path, &err),
            },
            FsOp::CopyIn { src, dir, name } => match copy_in(Path::new(&src), Path::new(&dir), &name) {
                Ok(path) => created(path),
                Err(err) => not_found_or(&src, &err),
            },
            FsOp::WriteBytes { dir, base, ext, bytes } => {
                match write_attachment(Path::new(&dir), &base, &ext, &bytes) {
                    Ok(path) => created(path),
                    Err(err) => failed(&dir, &err),
                }
            }
            FsOp::Put { path, text } => match put(Path::new(&path), &text) {
                Ok(stamp) => FsOutput::Written(stamp),
                Err(err) => failed(&path, &err),
            },
        }
    }
}

fn created(path: PathBuf) -> FsOutput {
    match stamp_of(&path) {
        Ok(stamp) => match path.into_os_string().into_string() {
            Ok(path) => FsOutput::Created { path, stamp },
            Err(path) => FsOutput::Failed(format!("{}: the name is not UTF-8", Path::new(&path).display())),
        },
        Err(err) => failed(&path.to_string_lossy(), &err),
    }
}

fn not_found_or(path: &str, err: &io::Error) -> FsOutput {
    if err.kind() == io::ErrorKind::NotFound {
        FsOutput::NotFound
    } else {
        failed(path, err)
    }
}

fn failed(path: &str, err: &io::Error) -> FsOutput {
    FsOutput::Failed(format!("{path}: {}", describe(err)))
}

/// An error as a person reads it: "Permission denied", without the
/// "(os error 13)".
pub fn describe(err: &io::Error) -> String {
    let text = err.to_string();
    match text.find(" (os error ") {
        Some(at) => text[..at].to_string(),
        None => text,
    }
}

fn invalid(what: impl Into<String>) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, what.into())
}

// ----- stamps ------------------------------------------------------------------------

/// The stamp of what is at `path`, following symlinks (Swift `Stamp.of`).
pub fn stamp_of(path: &Path) -> io::Result<Stamp> {
    Ok(stamp(&fs::metadata(path)?))
}

pub fn stamp(meta: &Metadata) -> Stamp {
    Stamp {
        id: file_id(meta),
        len: meta.size(),
        mtime_ns: i128::from(meta.mtime()) * 1_000_000_000 + i128::from(meta.mtime_nsec()),
        ctime_ns: i128::from(meta.ctime()) * 1_000_000_000 + i128::from(meta.ctime_nsec()),
    }
}

/// When the file was made, in nanoseconds since the Unix epoch (macOS
/// `st_birthtime`; Linux where `statx` and the file system have it).
pub fn birth_ns(meta: &Metadata) -> Option<i128> {
    let created = meta.created().ok()?;
    Some(match created.duration_since(std::time::UNIX_EPOCH) {
        Ok(after) => i128::try_from(after.as_nanos()).ok()?,
        Err(before) => -i128::try_from(before.duration().as_nanos()).ok()?,
    })
}

fn file_id(meta: &Metadata) -> FileId {
    FileId {
        dev: meta.dev(),
        ino: meta.ino(),
    }
}


// ----- the text format -------------------------------------------------------------

const BOM: &[u8] = &[0xEF, 0xBB, 0xBF];

/// A note's bytes as text with "\n" line endings and no BOM, how they were
/// laid out, and whether they were not valid UTF-8 (Swift `Disk.decode`).
pub fn decode(bytes: &[u8]) -> (String, TextFormat, bool) {
    let (bom, body) = match bytes.strip_prefix(BOM) {
        Some(rest) => (true, rest),
        None => (false, bytes),
    };
    let (mut text, lossy) = match std::str::from_utf8(body) {
        Ok(text) => (text.to_owned(), false),
        Err(_) => (String::from_utf8_lossy(body).into_owned(), true),
    };
    let crlf = text.contains("\r\n");
    if crlf {
        text = text.replace("\r\n", "\n");
    }
    (text, TextFormat { bom, crlf }, lossy)
}

/// The bytes of `text` laid out as `format` says (Swift `Disk.encode`).
pub fn encode(text: &str, format: TextFormat) -> Vec<u8> {
    let mut data = Vec::with_capacity(text.len() + 3);
    if format.bom {
        data.extend_from_slice(BOM);
    }
    if format.crlf {
        data.extend_from_slice(text.replace('\n', "\r\n").as_bytes());
    } else {
        data.extend_from_slice(text.as_bytes());
    }
    data
}

// ----- reading -------------------------------------------------------------------------

/// How often a read is tried while the file keeps changing under it.
const READ_ATTEMPTS: u32 = 6;

/// Reads a note. If the file changes while it is read (another program is
/// still writing it), waits a moment and reads again, up to six times
/// (Swift `Disk.readNote`).
pub fn read_note(path: &Path) -> io::Result<NoteFile> {
    let mut attempt = 0;
    let (data, stamp) = loop {
        // The stamps have the change time, which user tools cannot set:
        // two agree only if nothing touched the file in between (even a
        // writer that puts the old `mtime` back).
        let before = stamp_of(path)?;
        let data = fs::read(path)?;
        let after = stamp_of(path)?;
        attempt += 1;
        if (before == after && after.len == data.len() as u64) || attempt == READ_ATTEMPTS {
            break (data, after);
        }
        std::thread::sleep(Duration::from_millis(10 * u64::from(attempt)));
    };
    let (text, format, lossy) = decode(&data);
    Ok(NoteFile {
        text,
        format,
        lossy,
        stamp,
    })
}

// ----- writing -------------------------------------------------------------------------

/// What [`write_note`] did.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Written {
    Done(Stamp),
    /// The file is not what `expect` said (`None`: it is gone); nothing
    /// was written.
    Changed(Option<Stamp>),
}

/// Writes a note atomically and returns its new stamp. With `expect`,
/// writes only if the file still has that stamp. A symlinked note is
/// written where the link points, so the link stays.
pub fn write_note(path: &Path, text: &str, format: TextFormat, expect: Option<Stamp>) -> io::Result<Written> {
    check_absolute(path)?;
    if let Some(expect) = expect {
        match stamp_of(path) {
            Ok(now) if now == expect => {}
            Ok(now) => return Ok(Written::Changed(Some(now))),
            Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(Written::Changed(None)),
            Err(err) => return Err(err),
        }
    }
    let target = match fs::symlink_metadata(path) {
        Ok(meta) if meta.file_type().is_symlink() => fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf()),
        _ => path.to_path_buf(),
    };
    replace_file(&target, &encode(text, format))?;
    Ok(Written::Done(stamp_of(path)?))
}

/// Writes `text` to `path` (as [`write_note`] without `expect`, keeping a
/// file's BOM and line endings if it has them), making the folders above
/// it that are missing.
pub fn put(path: &Path, text: &str) -> io::Result<Stamp> {
    check_absolute(path)?;
    if let Some(dir) = path.parent() {
        fs::create_dir_all(dir)?;
    }
    let format = fs::read(path).map(|bytes| decode(&bytes).1).unwrap_or_default();
    match write_note(path, text, format, None)? {
        Written::Done(stamp) => Ok(stamp),
        Written::Changed(_) => Err(io::Error::other("the file changed while it was written")),
    }
}

static NONCE: AtomicU64 = AtomicU64::new(0);

/// A number no other temporary file of this process has.
fn nonce() -> u64 {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(0);
    nanos.wrapping_add(NONCE.fetch_add(1, Ordering::Relaxed))
}

/// Whether `name` is one of the runtime's own temporary files.
pub fn is_temp_name(name: &str) -> bool {
    name.starts_with('.') && name.ends_with(".tmp") && name.contains(".sunderstone-")
}

/// `.<name>.sunderstone-<pid>-<nonce>.tmp` next to `target`, created empty (the
/// Swift app's name, so either app's leftovers look the same).
fn create_temp(target: &Path) -> io::Result<(PathBuf, File)> {
    let dir = target.parent().ok_or_else(|| invalid("no parent folder"))?;
    let name = target.file_name().map(|n| n.to_string_lossy()).unwrap_or_default();
    // Names are at most 255 bytes: a long one leaves out the note's name.
    let name = if name.len() > 200 { String::new() } else { format!(".{name}") };
    loop {
        let tmp = dir.join(format!("{name}.sunderstone-{}-{}.tmp", std::process::id(), nonce()));
        match OpenOptions::new().write(true).create_new(true).open(&tmp) {
            Ok(file) => return Ok((tmp, file)),
            Err(err) if err.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(err) => return Err(err),
        }
    }
}

/// Replaces `target` with `data` atomically: write a temporary file next to
/// it, flush it to disk, give it the old file's permissions, extended
/// attributes (Finder tags) and creation date, then rename it over `target`
/// (Swift `safeReplace` / `writeViaRename`).
pub fn replace_file(target: &Path, data: &[u8]) -> io::Result<()> {
    let (tmp, mut file) = create_temp(target)?;
    let result = (|| {
        file.write_all(data)?;
        file.sync_all()?;
        drop(file);
        if let Ok(old) = fs::metadata(target) {
            meta::carry_over(target, &tmp, &old);
        }
        fs::rename(&tmp, target)
    })();
    if result.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    result
}

// ----- names ---------------------------------------------------------------------------

fn check_absolute(path: &Path) -> io::Result<()> {
    if path.is_absolute() {
        Ok(())
    } else {
        Err(invalid(format!("not an absolute path: {}", path.display())))
    }
}

/// A name the core made for a new item: one path component.
fn check_name(name: &str) -> io::Result<()> {
    if name.is_empty() || name == "." || name == ".." || name.contains(['/', '\0']) {
        Err(invalid(format!("not a valid name: “{name}”")))
    } else {
        Ok(())
    }
}

/// `base.ext`, then `base 1.ext`, `base 2.ext`… (Swift `uniqueURL`); no
/// extension when `ext` is empty.
pub fn numbered_name(base: &str, ext: &str, n: u32) -> String {
    let stem = if n == 0 { base.to_string() } else { format!("{base} {n}") };
    if ext.is_empty() { stem } else { format!("{stem}.{ext}") }
}

/// How many numbered names are tried before giving up.
const MAX_NUMBER: u32 = 10_000;

/// Creates `dir/base.ext` (or the first free numbered name) holding `data`.
/// Taking the name and creating the file is one step, so two creates at
/// once never get the same name.
pub fn create_file(dir: &Path, base: &str, ext: &str, data: &[u8]) -> io::Result<PathBuf> {
    check_absolute(dir)?;
    check_name(base)?;
    if !ext.is_empty() {
        check_name(ext)?;
    }
    for n in 0..MAX_NUMBER {
        let path = dir.join(numbered_name(base, ext, n));
        match OpenOptions::new().write(true).create_new(true).open(&path) {
            Ok(file) => {
                fill(&path, file, data)?;
                return Ok(path);
            }
            Err(err) if err.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(err) => return Err(err),
        }
    }
    Err(io::Error::new(io::ErrorKind::AlreadyExists, format!("no free name for “{base}”")))
}

/// Creates the folder `dir/base` (or `base 1`, …).
pub fn create_folder(dir: &Path, base: &str) -> io::Result<PathBuf> {
    check_absolute(dir)?;
    check_name(base)?;
    for n in 0..MAX_NUMBER {
        let path = dir.join(numbered_name(base, "", n));
        match fs::create_dir(&path) {
            Ok(()) => return Ok(path),
            Err(err) if err.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(err) => return Err(err),
        }
    }
    Err(io::Error::new(io::ErrorKind::AlreadyExists, format!("no free name for “{base}”")))
}

/// Writes `data` into a file just created, removing it if that fails.
fn fill(path: &Path, mut file: File, data: &[u8]) -> io::Result<()> {
    let result = file.write_all(data).and_then(|()| file.sync_all());
    if result.is_err() {
        drop(file);
        let _ = fs::remove_file(path);
    }
    result
}

// ----- rename ----------------------------------------------------------------------------

/// Renames or moves `from` to `to`. `Ok(false)` if `to` is taken by another
/// file; a case-only rename of the same file is allowed (Swift
/// `Vault.rename`). Never replaces an existing file.
pub fn rename(from: &Path, to: &Path) -> io::Result<bool> {
    check_absolute(from)?;
    check_absolute(to)?;
    if from == to {
        fs::symlink_metadata(from)?;
        return Ok(true);
    }
    let src = fs::symlink_metadata(from)?;
    match fs::symlink_metadata(to) {
        Ok(dst) => {
            let same = file_id(&src) == file_id(&dst);
            let case_only = from.to_string_lossy().to_lowercase() == to.to_string_lossy().to_lowercase();
            if same && case_only {
                fs::rename(from, to)?;
                Ok(true)
            } else {
                Ok(false)
            }
        }
        Err(err) if err.kind() == io::ErrorKind::NotFound => match meta::rename_noreplace(from, to) {
            Ok(()) => Ok(true),
            Err(err) if err.kind() == io::ErrorKind::AlreadyExists => Ok(false),
            Err(err) => Err(err),
        },
        Err(err) => Err(err),
    }
}

// ----- trash -----------------------------------------------------------------------------

/// Moves a file or folder to the Trash: on macOS the user's Trash (through
/// NSFileManager, so no Finder automation prompt and no sound), on Linux
/// the freedesktop trash. A symlink goes, its target stays.
pub fn trash(path: &Path) -> io::Result<()> {
    check_absolute(path)?;
    fs::symlink_metadata(path)?;
    platform_trash(path)
}

#[cfg(target_os = "macos")]
fn platform_trash(path: &Path) -> io::Result<()> {
    use trash::macos::{DeleteMethod, TrashContextExtMacos};
    let mut ctx = trash::TrashContext::default();
    ctx.set_delete_method(DeleteMethod::NsFileManager);
    ctx.delete(path).map_err(io::Error::other)
}

#[cfg(all(not(target_os = "macos"), not(any(target_os = "ios", target_os = "android"))))]
fn platform_trash(path: &Path) -> io::Result<()> {
    trash::delete(path).map_err(io::Error::other)
}

#[cfg(any(target_os = "ios", target_os = "android"))]
fn platform_trash(_path: &Path) -> io::Result<()> {
    Err(io::Error::new(io::ErrorKind::Unsupported, "this platform has no Trash here"))
}

// ----- scan -------------------------------------------------------------------------------

/// Names a vault does not show (Swift `isHidden`): dot files and folders
/// (`.git`, `.obsidian`, `.trash`, temporary files) and `node_modules`.
pub fn is_hidden(name: &str) -> bool {
    name.starts_with('.') || name == "node_modules"
}

/// Every visible file and folder under `root`, parents before their
/// children, names in byte order (Swift `Vault.scan`). Symlinked files are
/// followed, symlinked folders are not (cycles); an unreadable subfolder is
/// listed without its contents. Only an unreadable root is an error.
pub fn scan(root: &Path) -> io::Result<Vec<ScanEntry>> {
    check_absolute(root)?;
    let names = read_names(root)?;
    let mut entries = Vec::new();
    scan_dir(root, "", names, &mut entries);
    Ok(entries)
}

fn read_names(dir: &Path) -> io::Result<Vec<OsString>> {
    let mut names: Vec<OsString> = fs::read_dir(dir)?.filter_map(|e| e.ok().map(|e| e.file_name())).collect();
    names.sort();
    Ok(names)
}

fn scan_dir(dir: &Path, prefix: &str, names: Vec<OsString>, out: &mut Vec<ScanEntry>) {
    for name in names {
        let Some(name) = name.to_str() else {
            log::warn!("skipping a file in {} whose name is not UTF-8", dir.display());
            continue;
        };
        if is_hidden(name) {
            continue;
        }
        let path = dir.join(name);
        let Ok(lmeta) = fs::symlink_metadata(&path) else { continue };
        let link = lmeta.file_type().is_symlink();
        let meta = if link {
            match fs::metadata(&path) {
                Ok(meta) => meta,
                Err(_) => continue,
            }
        } else {
            lmeta
        };
        let rel = if prefix.is_empty() { name.to_string() } else { format!("{prefix}/{name}") };
        let id = file_id(&meta);
        if meta.is_dir() {
            if link {
                continue;
            }
            out.push(ScanEntry {
                rel: rel.clone(),
                folder: true,
                id,
                birth_ns: birth_ns(&meta),
                modified_ns: Some(stamp(&meta).mtime_ns),
            });
            if let Ok(children) = read_names(&path) {
                scan_dir(&path, &rel, children, out);
            }
        } else if meta.is_file() {
            out.push(ScanEntry {
                rel,
                folder: false,
                id,
                birth_ns: birth_ns(&meta),
                modified_ns: Some(stamp(&meta).mtime_ns),
            });
        }
    }
}

/// Where a folder keeps its panes.
pub const PANES_DIR: &str = ".sunderstone/panes";
/// Where a folder keeps its agent skills (`<name>/SKILL.md`).
pub const SKILLS_DIR: &str = ".claude/skills";
/// Where a folder keeps its scripts (`<name>[.<ext>]`).
pub const SCRIPTS_DIR: &str = ".sunderstone/scripts";

/// Every pane file under `root`: the visible `.md` files of the
/// `.sunderstone/panes` folder of `root` and of every folder [`scan`] visits
/// (hidden folders and `node_modules` skipped, symlinked folders not
/// followed), with their stamps (symlinked files followed). And every skill
/// of those folders: `.claude/skills/<name>/SKILL.md`, the name visible (a
/// symlinked skill folder is followed); and every script: the visible files
/// of `.sunderstone/scripts` (symlinked files followed). Only an unreadable root
/// is an error.
pub fn scan_panes(root: &Path) -> io::Result<Vec<PaneEntry>> {
    check_absolute(root)?;
    let names = read_names(root)?;
    let mut out = Vec::new();
    panes_in(root, "", names, &mut out);
    Ok(out)
}

fn panes_in(dir: &Path, prefix: &str, names: Vec<OsString>, out: &mut Vec<PaneEntry>) {
    let skills = dir.join(SKILLS_DIR);
    if let Ok(found) = read_names(&skills) {
        for name in found {
            let Some(name) = name.to_str() else { continue };
            if is_hidden(name) {
                continue;
            }
            let Ok(meta) = fs::metadata(skills.join(name).join("SKILL.md")) else { continue };
            if meta.is_file() {
                let rel = format!("{SKILLS_DIR}/{name}/SKILL.md");
                out.push(PaneEntry {
                    rel: if prefix.is_empty() { rel } else { format!("{prefix}/{rel}") },
                    stamp: stamp(&meta),
                });
            }
        }
    }
    let scripts = dir.join(SCRIPTS_DIR);
    if let Ok(files) = read_names(&scripts) {
        for name in files {
            let Some(name) = name.to_str() else { continue };
            if is_hidden(name) {
                continue;
            }
            let Ok(meta) = fs::metadata(scripts.join(name)) else { continue };
            if meta.is_file() {
                let rel = if prefix.is_empty() { format!("{SCRIPTS_DIR}/{name}") } else { format!("{prefix}/{SCRIPTS_DIR}/{name}") };
                out.push(PaneEntry {
                    rel,
                    stamp: stamp(&meta),
                });
            }
        }
    }
    let panes = dir.join(PANES_DIR);
    if fs::metadata(&panes).is_ok_and(|m| m.is_dir())
        && let Ok(files) = read_names(&panes)
    {
        for name in files {
            let Some(name) = name.to_str() else { continue };
            let md = Path::new(name).extension().is_some_and(|e| e.eq_ignore_ascii_case("md"));
            if is_hidden(name) || !md {
                continue;
            }
            let Ok(meta) = fs::metadata(panes.join(name)) else { continue };
            if meta.is_file() {
                let rel = if prefix.is_empty() { format!("{PANES_DIR}/{name}") } else { format!("{prefix}/{PANES_DIR}/{name}") };
                out.push(PaneEntry {
                    rel,
                    stamp: stamp(&meta),
                });
            }
        }
    }
    for name in names {
        let Some(name) = name.to_str() else { continue };
        if is_hidden(name) {
            continue;
        }
        let path = dir.join(name);
        let Ok(lmeta) = fs::symlink_metadata(&path) else { continue };
        if !lmeta.is_dir() {
            continue;
        }
        let rel = if prefix.is_empty() { name.to_string() } else { format!("{prefix}/{name}") };
        if let Ok(children) = read_names(&path) {
            panes_in(&path, &rel, children, out);
        }
    }
}

// ----- attachments ---------------------------------------------------------------------

/// How many random names are tried for an attachment.
const ATTACHMENT_TRIES: usize = 50;

/// Creates a new attachment file in `dir` (made if missing) for `name`:
/// `name` itself if free, else `stem-k3x9qa.ext` with a random suffix, so
/// that `![[name]]` links to this file and no other (Swift
/// `VaultIndex.newAttachmentURL`).
fn create_attachment(dir: &Path, name: &str) -> io::Result<(PathBuf, File)> {
    check_absolute(dir)?;
    check_name(name)?;
    fs::create_dir_all(dir)?;
    let (stem, ext) = match name.rfind('.') {
        Some(dot) if dot > 0 => (&name[..dot], &name[dot + 1..]),
        _ => (name, ""),
    };
    let mut candidate = name.to_string();
    for _ in 0..=ATTACHMENT_TRIES {
        let path = dir.join(&candidate);
        match OpenOptions::new().write(true).create_new(true).open(&path) {
            Ok(file) => return Ok((path, file)),
            Err(err) if err.kind() == io::ErrorKind::AlreadyExists => {}
            Err(err) => return Err(err),
        }
        let suffix = random_suffix();
        candidate = if ext.is_empty() { format!("{stem}-{suffix}") } else { format!("{stem}-{suffix}.{ext}") };
    }
    Err(io::Error::new(io::ErrorKind::AlreadyExists, format!("no free name for “{name}”")))
}

/// Six characters of `a-z0-9`.
fn random_suffix() -> String {
    const ALPHABET: &[u8] = b"abcdefghijklmnopqrstuvwxyz0123456789";
    let mut x = nonce() ^ (u64::from(std::process::id()) << 32);
    (0..6)
        .map(|_| {
            // splitmix64
            x = x.wrapping_add(0x9E37_79B9_7F4A_7C15);
            let mut z = x;
            z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
            z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
            z ^= z >> 31;
            ALPHABET[(z % ALPHABET.len() as u64) as usize] as char
        })
        .collect()
}

/// Copies `src` (from outside the vault) into `dir` as `name`, or a free
/// name like it (Swift `VaultIndex.importFile`); an empty `name` is the
/// source's own.
pub fn copy_in(src: &Path, dir: &Path, name: &str) -> io::Result<PathBuf> {
    check_absolute(src)?;
    let meta = fs::metadata(src)?;
    if !meta.is_file() {
        return Err(invalid(format!("not a file: {}", src.display())));
    }
    let name = match name {
        "" => src.file_name().and_then(|n| n.to_str()).ok_or_else(|| invalid("the file name is not UTF-8"))?,
        name => name,
    };
    let (path, file) = create_attachment(dir, name)?;
    drop(file);
    if let Err(err) = fs::copy(src, &path) {
        let _ = fs::remove_file(&path);
        return Err(err);
    }
    Ok(path)
}

/// Stores new bytes (a pasted image) in `dir` as `base.ext` or a free name
/// like it (Swift `VaultIndex.saveAttachment`).
pub fn write_attachment(dir: &Path, base: &str, ext: &str, bytes: &[u8]) -> io::Result<PathBuf> {
    check_name(base)?;
    let name = if ext.is_empty() { base.to_string() } else { format!("{base}.{ext}") };
    let (path, file) = create_attachment(dir, &name)?;
    fill(&path, file, bytes)?;
    Ok(path)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decode_plain() {
        assert_eq!(decode(b"a\nb"), ("a\nb".into(), TextFormat::default(), false));
    }

    #[test]
    fn decode_bom_and_crlf_round_trip() {
        let bytes = b"\xEF\xBB\xBFone\r\ntwo\r\n";
        let (text, format, lossy) = decode(bytes);
        assert_eq!(text, "one\ntwo\n");
        assert_eq!(format, TextFormat { bom: true, crlf: true });
        assert!(!lossy);
        assert_eq!(encode(&text, format), bytes);
    }

    #[test]
    fn a_lone_cr_is_not_crlf() {
        let (text, format, _) = decode(b"a\rb\n");
        assert_eq!(text, "a\rb\n");
        assert!(!format.crlf);
    }

    #[test]
    fn invalid_utf8_is_lossy() {
        let (text, format, lossy) = decode(b"caf\xE9\r\n");
        assert!(lossy);
        assert!(format.crlf);
        assert_eq!(text, "caf\u{FFFD}\n");
    }

    #[test]
    fn numbered_names() {
        assert_eq!(numbered_name("Untitled", "md", 0), "Untitled.md");
        assert_eq!(numbered_name("Untitled", "md", 2), "Untitled 2.md");
        assert_eq!(numbered_name("Untitled folder", "", 1), "Untitled folder 1");
    }

    #[test]
    fn names_with_slashes_are_refused() {
        assert!(check_name("a/b").is_err());
        assert!(check_name("..").is_err());
        assert!(check_name("").is_err());
        assert!(check_name("Note").is_ok());
    }

    #[test]
    fn temp_names_are_recognised() {
        assert!(is_temp_name(".a.md.sunderstone-12-34.tmp"));
        assert!(!is_temp_name("a.md"));
    }

    #[test]
    fn random_suffixes_differ() {
        let a = random_suffix();
        assert_eq!(a.len(), 6);
        assert!(a.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit()));
        assert_ne!(a, random_suffix());
    }
}
