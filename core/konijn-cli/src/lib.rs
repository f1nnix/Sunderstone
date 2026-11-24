//! `konijn`: the command line of Konijn, and `konijn mcp`, the MCP server
//! Claude Code (and other agents) start to reach the running app.
//!
//! Both do the same operations ([`tools`]): what the user is looking at
//! (`ui_state`), opening and revealing notes, notifications, the agents'
//! panes (`.konijn/panes/*.md`) and Claude Code's permission prompt
//! (`approve`). They talk to the app's core over its local socket
//! ([`client`]; the protocol is in `konijn_runtime::bridge`). Panes also
//! work without the app: the files are written directly ([`files`]).
//!
//! Where things are ([`Env`]): the socket is `KONIJN_SOCKET` (agent runs
//! started by Konijn get it), else the one in Konijn's support folder; the
//! vault for writing panes without the app is `KONIJN_VAULT`, else the
//! folder above the working directory that has `.obsidian` (else the
//! topmost one with `.konijn`).

pub mod blocks;
pub mod client;
pub mod files;
pub mod mcp;
pub mod tools;

use std::path::{Component, Path, PathBuf};

/// The version, `0.4.0`.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

/// Where the command line looks for the app and the vault. Built from the
/// process's environment by [`Env::from_process`]; tests make their own.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Env {
    /// The app's socket.
    pub socket: PathBuf,
    /// The vault to write panes in when the app can't (and to tell the app
    /// which vault the caller works in).
    pub vault: Option<PathBuf>,
    /// Relative paths starting with `./` or `../` are relative to this.
    pub cwd: PathBuf,
    /// The agent run this process belongs to (`KONIJN_RUN`).
    pub run: Option<String>,
    /// How long an approval waits (`KONIJN_APPROVE_TIMEOUT_MS`; `None`:
    /// the app's ten minutes).
    pub approve_timeout_ms: Option<u64>,
    /// Removed panes go to the Trash (as in the app); `false`: their files
    /// are deleted (tests).
    pub use_trash: bool,
}

fn var(name: &str) -> Option<String> {
    std::env::var(name).ok().map(|v| v.trim().to_string()).filter(|v| !v.is_empty())
}

impl Env {
    pub fn from_process() -> Env {
        let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("/"));
        let socket = var("KONIJN_SOCKET")
            .map(PathBuf::from)
            .unwrap_or_else(|| konijn_runtime::bridge::socket_path(&konijn_runtime::support::standard_dir()));
        let vault = var("KONIJN_VAULT").map(|v| absolute(&cwd, &v)).or_else(|| find_vault(&cwd));
        Env {
            socket,
            vault,
            cwd,
            run: var("KONIJN_RUN"),
            approve_timeout_ms: var("KONIJN_APPROVE_TIMEOUT_MS").and_then(|v| v.parse().ok()),
            use_trash: true,
        }
    }

    /// `path` as the app reads it: `./x` and `../x` from the working
    /// directory made absolute; anything else as it is (vault-relative,
    /// absolute, or a note's name).
    pub fn resolve(&self, path: &str) -> String {
        let p = path.trim();
        if p == "." || p == ".." || p.starts_with("./") || p.starts_with("../") {
            absolute(&self.cwd, p).to_string_lossy().into_owned()
        } else {
            p.to_string()
        }
    }
}

/// `path` from `base`, `.` and `..` worked out (without touching the disk).
pub fn absolute(base: &Path, path: &str) -> PathBuf {
    let joined = base.join(path);
    let mut out = PathBuf::new();
    for c in joined.components() {
        match c {
            Component::ParentDir => {
                out.pop();
            }
            Component::CurDir => {}
            other => out.push(other.as_os_str()),
        }
    }
    out
}

/// The vault `dir` is in: the nearest folder up from it with `.obsidian`,
/// else the topmost one with `.konijn` (a folder's panes live in its own
/// `.konijn`, so the nearest one may be a folder of the vault).
pub fn find_vault(dir: &Path) -> Option<PathBuf> {
    let mut konijn = None;
    for d in dir.ancestors() {
        if d.join(".obsidian").is_dir() {
            return Some(d.to_path_buf());
        }
        if d.join(".konijn").is_dir() {
            konijn = Some(d.to_path_buf());
        }
    }
    konijn
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn vaults_are_found_above_the_working_folder() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let vault = root.join("Notes");
        std::fs::create_dir_all(vault.join(".konijn/panes")).unwrap();
        std::fs::create_dir_all(vault.join("job/X/.konijn/panes")).unwrap();
        assert_eq!(find_vault(&vault.join("job/X")), Some(vault.clone()), "the topmost .konijn");
        std::fs::create_dir_all(vault.join("job/.obsidian")).unwrap();
        assert_eq!(find_vault(&vault.join("job/X")), Some(vault.join("job")), "the nearest .obsidian wins");
        assert_eq!(find_vault(&root), None);
        assert_eq!(absolute(Path::new("/v/job"), "../a/./b"), PathBuf::from("/v/a/b"));
        let env = Env { cwd: "/v/job".into(), ..Env::default() };
        assert_eq!(env.resolve("./Spec.md"), "/v/job/Spec.md");
        assert_eq!(env.resolve(".."), "/v");
        assert_eq!(env.resolve("job/Spec.md"), "job/Spec.md");
        assert_eq!(env.resolve(".konijn/panes/x.md"), ".konijn/panes/x.md");
    }
}
