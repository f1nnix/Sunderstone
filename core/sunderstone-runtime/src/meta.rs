//! What the platform offers beyond `std::fs`: keeping a note's metadata
//! across an atomic replace, and a rename that never replaces.

use std::ffi::CString;
use std::fs::{self, Metadata};
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::path::Path;

fn c_path(path: &Path) -> io::Result<CString> {
    CString::new(path.as_os_str().as_bytes()).map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "a path with a NUL"))
}

/// Gives `tmp` what the file it replaces had: permissions, and on Apple
/// platforms extended attributes (Finder tags, quarantine), ACLs and the
/// creation date, as FileManager's `replaceItemAt` keeps them. Best effort:
/// a note is saved even if some of this cannot be copied.
pub(crate) fn carry_over(old: &Path, tmp: &Path, meta: &Metadata) {
    if let Err(err) = fs::set_permissions(tmp, meta.permissions()) {
        log::warn!("cannot keep the permissions of {}: {err}", old.display());
    }
    #[cfg(target_vendor = "apple")]
    apple::carry_over(old, tmp, meta);
}

/// `rename(from, to)` that fails with `AlreadyExists` instead of replacing
/// `to`. Where the file system cannot do that in one step, checks first.
pub(crate) fn rename_noreplace(from: &Path, to: &Path) -> io::Result<()> {
    let (cfrom, cto) = (c_path(from)?, c_path(to)?);
    match atomic_noreplace(&cfrom, &cto) {
        Some(Ok(())) => Ok(()),
        Some(Err(err)) if err.kind() == io::ErrorKind::AlreadyExists => Err(err),
        Some(Err(err)) if !unsupported(&err) => Err(err),
        _ => {
            if fs::symlink_metadata(to).is_ok() {
                return Err(io::Error::from(io::ErrorKind::AlreadyExists));
            }
            fs::rename(from, to)
        }
    }
}

fn unsupported(err: &io::Error) -> bool {
    matches!(err.raw_os_error(), Some(libc::ENOTSUP | libc::EINVAL | libc::ENOSYS))
        || err.kind() == io::ErrorKind::Unsupported
}

#[cfg(target_vendor = "apple")]
fn atomic_noreplace(from: &CString, to: &CString) -> Option<io::Result<()>> {
    // SAFETY: both are valid NUL-terminated paths.
    let rc = unsafe { libc::renamex_np(from.as_ptr(), to.as_ptr(), libc::RENAME_EXCL) };
    Some(if rc == 0 { Ok(()) } else { Err(io::Error::last_os_error()) })
}

#[cfg(all(target_os = "linux", any(target_env = "gnu", target_env = "musl")))]
fn atomic_noreplace(from: &CString, to: &CString) -> Option<io::Result<()>> {
    // SAFETY: both are valid NUL-terminated paths, relative to the working
    // directory only if relative (they are absolute here).
    let rc = unsafe {
        libc::renameat2(libc::AT_FDCWD, from.as_ptr(), libc::AT_FDCWD, to.as_ptr(), libc::RENAME_NOREPLACE)
    };
    Some(if rc == 0 { Ok(()) } else { Err(io::Error::last_os_error()) })
}

#[cfg(not(any(target_vendor = "apple", all(target_os = "linux", any(target_env = "gnu", target_env = "musl")))))]
fn atomic_noreplace(_from: &CString, _to: &CString) -> Option<io::Result<()>> {
    None
}

#[cfg(target_vendor = "apple")]
mod apple {
    use std::fs::Metadata;
    use std::path::Path;
    use std::time::UNIX_EPOCH;

    use super::c_path;

    pub(super) fn carry_over(old: &Path, tmp: &Path, meta: &Metadata) {
        let (Ok(cold), Ok(ctmp)) = (c_path(old), c_path(tmp)) else { return };
        // SAFETY: valid paths; no copyfile state.
        let rc = unsafe {
            libc::copyfile(
                cold.as_ptr(),
                ctmp.as_ptr(),
                std::ptr::null_mut(),
                libc::COPYFILE_XATTR | libc::COPYFILE_ACL,
            )
        };
        if rc != 0 {
            log::warn!(
                "cannot keep the extended attributes of {}: {}",
                old.display(),
                std::io::Error::last_os_error()
            );
        }
        let Ok(created) = meta.created() else { return };
        let Ok(since) = created.duration_since(UNIX_EPOCH) else { return };
        let mut attrs = libc::attrlist {
            bitmapcount: libc::ATTR_BIT_MAP_COUNT,
            reserved: 0,
            commonattr: libc::ATTR_CMN_CRTIME,
            volattr: 0,
            dirattr: 0,
            fileattr: 0,
            forkattr: 0,
        };
        let mut time = libc::timespec {
            tv_sec: since.as_secs() as libc::time_t,
            tv_nsec: since.subsec_nanos() as libc::c_long,
        };
        // SAFETY: `attrs` asks for exactly one timespec, which `time` is.
        let rc = unsafe {
            libc::setattrlist(
                ctmp.as_ptr(),
                (&raw mut attrs).cast(),
                (&raw mut time).cast(),
                std::mem::size_of::<libc::timespec>(),
                0,
            )
        };
        if rc != 0 {
            log::warn!(
                "cannot keep the creation date of {}: {}",
                old.display(),
                std::io::Error::last_os_error()
            );
        }
    }
}
