//! `konijn`: the command line of Konijn, and `konijn mcp`, the MCP server
//! Claude Code (and other agents) start to reach the running app.
//!
//! Both are thin: the operations, the command line's words, the tools and
//! the protocol are `konijn_api`'s; this crate does them through the app
//! ([`call::AppCaller`]), over its local socket ([`client`]; the protocol
//! is in `konijn_runtime::bridge`). When nothing listens there, the app is
//! started in the background first ([`call::Launcher`]).
//!
//! Where things are ([`Env`]): the socket is `KONIJN_SOCKET` (agent runs
//! started by Konijn get it), else the one in Konijn's support folder; the
//! vault the caller works in (requests about paths say it, so they don't
//! land in another vault) is `KONIJN_VAULT`, else the folder above the
//! working directory that has `.obsidian` (else the topmost one with
//! `.konijn`).

pub mod call;
pub mod client;

use std::path::{Component, Path, PathBuf};

/// The version, `0.5.0`.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

/// Where the command line looks for the app and the vault. Built from the
/// process's environment by [`Env::from_process`]; tests make their own.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Env {
    /// The app's socket.
    pub socket: PathBuf,
    /// `KONIJN_SOCKET` named the socket (an agent run of a Konijn): when
    /// nothing listens there, no Konijn is started.
    pub socket_given: bool,
    /// `KONIJN_NO_LAUNCH`: never start Konijn.
    pub no_launch: bool,
    /// The vault the caller works in.
    pub vault: Option<PathBuf>,
    /// Relative paths starting with `./` or `../` are relative to this.
    pub cwd: PathBuf,
    /// The agent run this process belongs to (`KONIJN_RUN`).
    pub run: Option<String>,
    /// How long an approval waits (`KONIJN_APPROVE_TIMEOUT_MS`; `None`:
    /// the app's ten minutes).
    pub approve_timeout_ms: Option<u64>,
}

fn var(name: &str) -> Option<String> {
    std::env::var(name).ok().map(|v| v.trim().to_string()).filter(|v| !v.is_empty())
}

impl Env {
    pub fn from_process() -> Env {
        let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("/"));
        let given = var("KONIJN_SOCKET").map(PathBuf::from);
        let socket_given = given.is_some();
        let socket = given.unwrap_or_else(|| konijn_runtime::bridge::socket_path(&konijn_runtime::support::standard_dir()));
        let vault = var("KONIJN_VAULT").map(|v| absolute(&cwd, &v)).or_else(|| find_vault(&cwd));
        Env {
            socket,
            socket_given,
            no_launch: var("KONIJN_NO_LAUNCH").is_some(),
            vault,
            cwd,
            run: var("KONIJN_RUN"),
            approve_timeout_ms: var("KONIJN_APPROVE_TIMEOUT_MS").and_then(|v| v.parse().ok()),
        }
    }

    /// Konijn may be started when nothing listens.
    pub fn may_launch(&self) -> bool {
        !self.socket_given && !self.no_launch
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
        assert!(env.may_launch());
        assert!(!Env { socket_given: true, ..env.clone() }.may_launch());
        assert!(!Env { no_launch: true, ..env }.may_launch());
    }
}
