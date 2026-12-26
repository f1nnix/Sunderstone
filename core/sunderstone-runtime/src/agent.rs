//! Agent runs and folder scripts (`AgentOp`): child processes started in a
//! vault folder, read line by line, stopped on request.
//!
//! Each run has an `sunderstone-agent` thread of its own, which finds the program,
//! starts it (in a process group of its own, standard input closed) and
//! waits for it, and two `sunderstone-agent-out` threads reading its standard
//! output and error line by line. Everything they learn goes to the runtime
//! thread as tasks, in order: `Started`, the lines, then `Exited` once the
//! program ended and its output was read (or, if a program left behind
//! keeps the pipes open, two seconds after it ended). The runtime thread
//! never blocks on a run.
//!
//! Cancelling sends SIGTERM to the run's process group and SIGKILL three
//! seconds later if it is still there; a signal goes only to a process not
//! yet reaped, so never to a stranger that took over its id. Shutdown
//! terminates every run, and kills what is left at the very end.
//!
//! A bare program name is looked up in the run's own first folders
//! (`path_first`: a script's `sunderstone` helper), then on the user's login
//! shell `PATH` (asked once per launch: `$SHELL -lc`, else `/bin/zsh`),
//! then on the app's own `PATH` and the usual install folders
//! (`/opt/homebrew/bin`, `/usr/local/bin`, `~/.local/bin`,
//! `~/.claude/local`). Apps started from the Finder don't get the shell's
//! `PATH`, so the program gets that one too, after its first folders.

use std::collections::HashMap;
use std::io::{BufRead, BufReader, Read};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, OnceLock, mpsc};
use std::time::{Duration, Instant};

use sunderstone_app::AgentEvent;
use parking_lot::Mutex;

use crate::CoreApp;
use crate::exec::Inbox;

/// After SIGTERM, how long a run has before SIGKILL.
pub const KILL_AFTER: Duration = Duration::from_secs(3);
/// After the program ended, how long its output may take to finish.
const DRAIN: Duration = Duration::from_secs(2);
/// How often the run's thread looks whether the program ended.
const POLL: Duration = Duration::from_millis(20);
/// How long the login shell may take to say its `PATH`.
const SHELL_TIMEOUT: Duration = Duration::from_secs(5);

/// A run's process, shared by its thread and the runtime thread.
#[derive(Default)]
pub(crate) struct Proc {
    child: Mutex<Option<Child>>,
    cancelled: AtomicBool,
}

impl Proc {
    /// Signals the process group if the program is still there (not reaped).
    fn signal(&self, signal: i32) {
        let mut child = self.child.lock();
        if let Some(child) = child.as_mut()
            && matches!(child.try_wait(), Ok(None))
            && let Ok(pid) = i32::try_from(child.id())
        {
            // The program leads its own group: the tools it started go too.
            // SAFETY: `kill` has no memory effects; the group is the
            // program's, which is not reaped yet.
            unsafe {
                libc::kill(-pid, signal);
            }
        }
    }

    /// SIGTERM now (or as soon as it starts).
    pub fn terminate(&self) {
        self.cancelled.store(true, Ordering::SeqCst);
        self.signal(libc::SIGTERM);
    }

    pub fn kill(&self) {
        self.cancelled.store(true, Ordering::SeqCst);
        self.signal(libc::SIGKILL);
    }
}

/// What to run.
pub(crate) struct Spec {
    pub cwd: String,
    pub program: String,
    pub args: Vec<String>,
    pub env: Vec<(String, String)>,
    /// Folders put before the `PATH` it gets.
    pub path_first: Vec<String>,
}

/// Starts run `run` on a thread of its own; its events go to
/// `Rt::agent_event`. `false` if no thread could be made.
pub(crate) fn start<A: CoreApp>(run: u64, spec: Spec, proc: Arc<Proc>, inbox: Inbox<A>) -> bool {
    std::thread::Builder::new()
        .name("sunderstone-agent".into())
        .spawn(move || execute(run, spec, &proc, &inbox))
        .map_err(|err| log::error!("cannot start an agent thread: {err}"))
        .is_ok()
}

fn send<A: CoreApp>(inbox: &Inbox<A>, run: u64, event: AgentEvent) {
    inbox.task(move |rt| rt.agent_event(run, event));
}

fn execute<A: CoreApp>(run: u64, spec: Spec, proc: &Proc, inbox: &Inbox<A>) {
    let (program, path) = match resolve(&spec.program, &spec.path_first) {
        Ok(found) => found,
        Err(message) => return send(inbox, run, AgentEvent::Failed(message)),
    };
    let mut command = Command::new(&program);
    command
        .args(&spec.args)
        .current_dir(&spec.cwd)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .process_group(0);
    if let Some(path) = path {
        command.env("PATH", path);
    }
    command.envs(spec.env.iter().map(|(k, v)| (k, v)));
    let mut child = match command.spawn() {
        Ok(child) => child,
        Err(err) => {
            let message = if !Path::new(&spec.cwd).is_dir() {
                format!("the folder {} isn’t there", spec.cwd)
            } else {
                format!("couldn’t start {}: {err}", program.display())
            };
            return send(inbox, run, AgentEvent::Failed(message));
        }
    };
    let pid = child.id();
    let (stdout, stderr) = (child.stdout.take(), child.stderr.take());
    *proc.child.lock() = Some(child);
    send(inbox, run, AgentEvent::Started { pid });
    // A cancel that came before the program was there.
    if proc.cancelled.load(Ordering::SeqCst) {
        proc.signal(libc::SIGTERM);
    }

    let (done_tx, done_rx) = mpsc::channel::<()>();
    let mut readers = 0;
    if let Some(out) = stdout {
        readers += read_lines(out, run, inbox.clone(), done_tx.clone(), AgentEvent::Line);
    }
    if let Some(err) = stderr {
        readers += read_lines(err, run, inbox.clone(), done_tx.clone(), AgentEvent::Stderr);
    }
    drop(done_tx);

    let status = loop {
        let polled = proc.child.lock().as_mut().map(Child::try_wait);
        match polled {
            Some(Ok(None)) => std::thread::sleep(POLL),
            Some(Ok(Some(status))) => break Some(status),
            Some(Err(err)) => {
                log::warn!("agent run {run}: cannot wait for it: {err}");
                break None;
            }
            None => break None,
        }
    };
    // Its output to the end, unless something it left keeps the pipes.
    let deadline = Instant::now() + DRAIN;
    for _ in 0..readers {
        if done_rx.recv_timeout(deadline.saturating_duration_since(Instant::now())).is_err() {
            break;
        }
    }
    let code = status.and_then(|s| s.code());
    send(inbox, run, AgentEvent::Exited { code });
}

/// Reads `from` line by line on a thread of its own; 1 if it runs.
fn read_lines<A: CoreApp>(
    from: impl Read + Send + 'static,
    run: u64,
    inbox: Inbox<A>,
    done: mpsc::Sender<()>,
    event: fn(String) -> AgentEvent,
) -> usize {
    let spawned = std::thread::Builder::new().name("sunderstone-agent-out".into()).spawn(move || {
        let mut reader = BufReader::new(from);
        let mut line = Vec::new();
        loop {
            line.clear();
            match reader.read_until(b'\n', &mut line) {
                Ok(0) | Err(_) => break,
                Ok(_) => {
                    while line.last().is_some_and(|b| *b == b'\n' || *b == b'\r') {
                        line.pop();
                    }
                    send(&inbox, run, event(String::from_utf8_lossy(&line).into_owned()));
                }
            }
        }
        let _ = done.send(());
    });
    match spawned {
        Ok(_) => 1,
        Err(err) => {
            log::error!("cannot read an agent's output: {err}");
            0
        }
    }
}

// ----- finding the program -----------------------------------------------------------------

/// The program to run, and the `PATH` to give it (`None`: the app's own):
/// `first`, then the login shell's.
fn resolve(program: &str, first: &[String]) -> Result<(PathBuf, Option<String>), String> {
    let program = program.trim();
    let shell_path = login_path();
    let path = with_first(first, child_path(shell_path.as_deref(), std::env::var("PATH").ok().as_deref(), &fallbacks()));
    if program.contains('/') {
        return Ok((PathBuf::from(program), path));
    }
    // A run's own folders aren't remembered: another run may have others.
    if let Some(p) = find_program(program, &first.join(":"), &[]) {
        return Ok((p, path));
    }
    static FOUND: OnceLock<Mutex<HashMap<String, PathBuf>>> = OnceLock::new();
    let found = FOUND.get_or_init(Mutex::default);
    if let Some(p) = found.lock().get(program).filter(|p| is_executable(p)) {
        return Ok((p.clone(), path));
    }
    match find_program(program, path.as_deref().unwrap_or(""), &[]) {
        Some(p) => {
            found.lock().insert(program.to_string(), p.clone());
            Ok((p, path))
        }
        None => Err(format!(
            "couldn’t find “{program}”: install it, or set agent_command in Sunderstone’s settings.json to its full path"
        )),
    }
}

/// `path` with the folders `first` before it (once each: a folder of
/// `first` that `path` has too goes from there).
pub fn with_first(first: &[String], path: Option<String>) -> Option<String> {
    let first: Vec<&str> = first.iter().map(String::as_str).filter(|d| !d.is_empty()).collect();
    if first.is_empty() {
        return path;
    }
    let mut dirs: Vec<&str> = Vec::new();
    for d in first.iter().copied().chain(path.as_deref().unwrap_or("").split(':')) {
        if !d.is_empty() && !dirs.contains(&d) {
            dirs.push(d);
        }
    }
    Some(dirs.join(":"))
}

/// The usual folders programs are installed in that a GUI app's `PATH`
/// lacks.
pub fn fallbacks() -> Vec<PathBuf> {
    let mut dirs = vec![PathBuf::from("/opt/homebrew/bin"), PathBuf::from("/usr/local/bin")];
    if let Some(home) = std::env::var_os("HOME") {
        let home = PathBuf::from(home);
        dirs.push(home.join(".local/bin"));
        dirs.push(home.join(".claude/local"));
    }
    dirs
}

/// The `PATH` a program gets: the login shell's (else the app's), with the
/// fallback folders that are there appended.
pub fn child_path(shell: Option<&str>, app: Option<&str>, fallbacks: &[PathBuf]) -> Option<String> {
    let mut dirs: Vec<String> = shell.or(app).unwrap_or("").split(':').filter(|d| !d.is_empty()).map(str::to_string).collect();
    for d in fallbacks {
        let Some(s) = d.to_str() else { continue };
        if d.is_dir() && !dirs.iter().any(|x| x == s) {
            dirs.push(s.to_string());
        }
    }
    (!dirs.is_empty()).then(|| dirs.join(":"))
}

fn is_executable(path: &Path) -> bool {
    std::fs::metadata(path).is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
}

/// `name` in the first folder of `path` (`:`-separated), then of `extra`,
/// that has it as an executable file.
pub fn find_program(name: &str, path: &str, extra: &[PathBuf]) -> Option<PathBuf> {
    path.split(':')
        .filter(|d| !d.is_empty())
        .map(PathBuf::from)
        .chain(extra.iter().cloned())
        .map(|d| d.join(name))
        .find(|p| is_executable(p))
}

/// The login shell's `PATH`, asked once.
fn login_path() -> Option<String> {
    static PATH: OnceLock<Option<String>> = OnceLock::new();
    PATH.get_or_init(|| {
        let shell = std::env::var("SHELL").ok().filter(|s| s.starts_with('/') && is_executable(Path::new(s)));
        let found = shell.as_deref().and_then(ask_shell).or_else(|| ask_shell("/bin/zsh"));
        if found.is_none() {
            log::warn!("couldn’t read the login shell’s PATH; agents get the app’s");
        }
        found
    })
    .clone()
}

const MARK: &str = "__SUNDERSTONE_PATH__";

/// `shell -lc` printing its `PATH` between marks (whatever the profile
/// prints around it is skipped); `None` if it fails or takes too long.
pub fn ask_shell(shell: &str) -> Option<String> {
    let script = format!("printf '\\n{MARK}%s{MARK}\\n' \"$PATH\"");
    let mut child = Command::new(shell)
        .args(["-l", "-c", &script])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .ok()?;
    let mut out = child.stdout.take()?;
    let (tx, rx) = mpsc::channel();
    std::thread::Builder::new()
        .name("sunderstone-agent-path".into())
        .spawn(move || {
            let mut text = String::new();
            let _ = out.read_to_string(&mut text);
            let _ = tx.send(text);
        })
        .ok()?;
    let text = rx.recv_timeout(SHELL_TIMEOUT).ok();
    if text.is_none() {
        let _ = child.kill();
    }
    let _ = child.wait();
    let text = text?;
    let start = text.find(MARK)? + MARK.len();
    let len = text[start..].find(MARK)?;
    Some(text[start..start + len].to_string()).filter(|p| !p.is_empty())
}

/// Ends every run left when the runtime stops (SIGKILL).
pub(crate) fn kill_all<'a>(procs: impl Iterator<Item = &'a Arc<Proc>>) {
    for p in procs {
        p.kill();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn executable(dir: &Path, name: &str) -> PathBuf {
        let p = dir.join(name);
        std::fs::write(&p, "#!/bin/sh\n").unwrap();
        std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
        p
    }

    #[test]
    fn programs_are_found_on_the_path_then_in_the_fallbacks() {
        let tmp = tempfile::tempdir().unwrap();
        let (a, b, c) = (tmp.path().join("a"), tmp.path().join("b"), tmp.path().join("c"));
        for d in [&a, &b, &c] {
            std::fs::create_dir(d).unwrap();
        }
        let in_b = executable(&b, "claude");
        let in_c = executable(&c, "claude");
        std::fs::write(a.join("claude"), "not executable").unwrap();
        let path = format!("{}:{}", a.display(), b.display());
        let extra = std::slice::from_ref(&c);
        assert_eq!(find_program("claude", &path, extra), Some(in_b));
        assert_eq!(find_program("claude", &a.display().to_string(), extra), Some(in_c));
        assert_eq!(find_program("claude", "", std::slice::from_ref(&a)), None);
        assert_eq!(find_program("nope", &path, extra), None);
        // The program's PATH: the shell's, then the fallbacks that are there.
        let missing = tmp.path().join("missing");
        let joined = child_path(Some("/usr/bin:/bin"), Some("/ignored"), &[c.clone(), missing, PathBuf::from("/bin")]);
        assert_eq!(joined, Some(format!("/usr/bin:/bin:{}", c.display())));
        assert_eq!(child_path(None, Some("/usr/bin"), &[]), Some("/usr/bin".into()));
        assert_eq!(child_path(None, None, &[]), None);
        // A run's own folders come first, once.
        let first = ["/app/Helpers".to_string(), "/usr/bin".to_string()];
        assert_eq!(with_first(&first, Some("/usr/bin:/bin".into())), Some("/app/Helpers:/usr/bin:/bin".into()));
        assert_eq!(with_first(&first[..1], None), Some("/app/Helpers".into()));
        assert_eq!(with_first(&[], Some("/bin".into())), Some("/bin".into()));
        assert_eq!(with_first(&[], None), None);
    }

    #[test]
    fn the_login_shell_says_its_path() {
        let tmp = tempfile::tempdir().unwrap();
        // A "shell" whose profile talks before the answer.
        let shell = tmp.path().join("fake-shell");
        std::fs::write(&shell, "#!/bin/sh\necho 'Welcome!'\nPATH=/from/profile:/usr/bin\neval \"$3\"\necho bye\n").unwrap();
        std::fs::set_permissions(&shell, std::fs::Permissions::from_mode(0o755)).unwrap();
        assert_eq!(ask_shell(shell.to_str().unwrap()).as_deref(), Some("/from/profile:/usr/bin"));
        assert_eq!(ask_shell("/nonexistent/shell"), None);
    }
}
