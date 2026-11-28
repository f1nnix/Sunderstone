//! Operations done through the running app: [`AppCaller`], the
//! [`Caller`] of the command line and `konijn mcp`.
//!
//! A call checks its parameters against the operation (`konijn_api::check`),
//! makes `./` and `../` paths absolute from the working folder, says which
//! vault the caller works in when the operation takes a path, and sends it
//! over the socket. `agent.approve` always answers a decision: a denial
//! when Konijn can't ask.
//!
//! When nothing listens on the socket, and neither `KONIJN_SOCKET` (an
//! agent run's app, which is gone) nor `KONIJN_NO_LAUNCH` is set, Konijn
//! is started in the background ([`Launcher`]; [`OpenApp`]: `open -g -j
//! Konijn.app --args --background-launch`, no window, quitting by itself
//! once idle) and the call waits for its socket, up to [`LAUNCH_WAIT`].

use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

use konijn_api::mcp::{Cancel, Caller};
use konijn_api::{APPROVE_TIMEOUT_MS, ApiError, FAILED, Kind, METHOD_NOT_FOUND, NOT_RUNNING, decision};
use serde_json::{Map, Value, json};

use crate::Env;
use crate::client::{self, CallError};

/// The app's bundle identifier: what is started when this program isn't
/// inside a `Konijn.app`.
pub const BUNDLE_ID: &str = "app.konijn.Konijn";
/// How long a call waits for a Konijn it started.
pub const LAUNCH_WAIT: Duration = Duration::from_secs(10);
/// How often it looks meanwhile.
const LAUNCH_POLL: Duration = Duration::from_millis(50);

/// Starts Konijn (and returns: the caller waits for its socket).
pub trait Launcher: Send + Sync + 'static {
    fn launch(&self) -> Result<(), String>;
}

/// The `Konijn.app` this program is the helper of
/// (`Konijn.app/Contents/Helpers/konijn`, through symbolic links).
pub fn own_app(exe: &Path) -> Option<PathBuf> {
    let exe = exe.canonicalize().ok()?;
    let helpers = exe.parent()?;
    let contents = helpers.parent()?;
    let app = contents.parent()?;
    let fits = helpers.file_name()? == "Helpers" && contents.file_name()? == "Contents" && app.extension()? == "app";
    fits.then(|| app.to_path_buf())
}

/// Konijn in the background, as a Shortcuts action starts it: `open -g
/// -j <its Konijn.app> --args --background-launch` (else `-b app.konijn.Konijn`).
pub struct OpenApp;

impl Launcher for OpenApp {
    #[cfg(target_os = "macos")]
    fn launch(&self) -> Result<(), String> {
        let mut open = std::process::Command::new("/usr/bin/open");
        open.args(["-g", "-j"]);
        match std::env::current_exe().ok().and_then(|exe| own_app(&exe)) {
            Some(app) => open.arg(app),
            None => open.args(["-b", BUNDLE_ID]),
        };
        open.args(["--args", "--background-launch"]).stdin(std::process::Stdio::null()).stdout(std::process::Stdio::null());
        let done = open.output().map_err(|e| format!("open: {e}"))?;
        if done.status.success() {
            return Ok(());
        }
        let why = String::from_utf8_lossy(&done.stderr).trim().to_string();
        Err(if why.is_empty() { format!("open: {}", done.status) } else { why })
    }

    #[cfg(not(target_os = "macos"))]
    fn launch(&self) -> Result<(), String> {
        Err("starting Konijn works on macOS only".into())
    }
}

/// Operations through the app at `env.socket`.
pub struct AppCaller {
    env: Env,
    launcher: Arc<dyn Launcher>,
    wait: Duration,
    /// One start at a time: calls at once (`konijn mcp`) wait for it.
    starting: Mutex<()>,
}

fn not_running(message: impl Into<String>) -> ApiError {
    ApiError::new(NOT_RUNNING, message)
}

impl From<CallError> for ApiError {
    fn from(e: CallError) -> ApiError {
        match e {
            CallError::NotRunning => not_running("Konijn isn’t running"),
            CallError::Remote { code, message } => ApiError::new(code, message),
            CallError::Broken(why) => ApiError::new(FAILED, format!("couldn’t talk to Konijn: {why}")),
        }
    }
}

impl AppCaller {
    pub fn new(env: Env, launcher: Arc<dyn Launcher>) -> AppCaller {
        AppCaller { env, launcher, wait: LAUNCH_WAIT, starting: Mutex::new(()) }
    }

    /// The process's: its environment, and Konijn started with `open`.
    pub fn from_process() -> AppCaller {
        AppCaller::new(Env::from_process(), Arc::new(OpenApp))
    }

    /// Waits this long for a Konijn it started (tests).
    pub fn with_wait(self, wait: Duration) -> AppCaller {
        AppCaller { wait, ..self }
    }

    pub fn env(&self) -> &Env {
        &self.env
    }

    /// A connection to the app, started first if it isn't running (and may be).
    fn connect(&self) -> Result<UnixStream, ApiError> {
        match client::connect(&self.env.socket) {
            Err(CallError::NotRunning) if self.env.may_launch() => {}
            Err(CallError::NotRunning) if self.env.no_launch => {
                return Err(not_running("Konijn isn’t running (and KONIJN_NO_LAUNCH says not to start it)"));
            }
            other => return other.map_err(ApiError::from),
        }
        let _one = self.starting.lock().unwrap_or_else(PoisonError::into_inner);
        // Another call may have started it meanwhile.
        if let Ok(stream) = client::connect(&self.env.socket) {
            return Ok(stream);
        }
        self.launcher.launch().map_err(|why| not_running(format!("Konijn isn’t running and couldn’t be started: {why}")))?;
        let deadline = Instant::now() + self.wait;
        loop {
            std::thread::sleep(LAUNCH_POLL);
            match client::connect(&self.env.socket) {
                Ok(stream) => return Ok(stream),
                Err(CallError::NotRunning) if Instant::now() < deadline => {}
                Err(CallError::NotRunning) => {
                    return Err(not_running(format!("Konijn was started but didn’t answer within {} s", self.wait.as_secs_f64())));
                }
                Err(e) => return Err(e.into()),
            }
        }
    }

    /// `op` with `params` over a connection of its own, cancelled by
    /// closing it.
    fn request(&self, op: &str, params: &Value, timeout: Duration, cancel: &Cancel) -> Result<Value, ApiError> {
        let stream = self.connect()?;
        if let Ok(clone) = stream.try_clone() {
            cancel.on_cancel(move || {
                let _ = clone.shutdown(std::net::Shutdown::Both);
            });
        }
        Ok(client::request(&stream, op, params, timeout)?)
    }

    /// The permission prompt: a decision whatever happens.
    fn approve(&self, params: Value, cancel: &Cancel) -> Value {
        let deny = |message: &str| decision(false, &Value::Null, message);
        // Only what the operation knows (Claude Code may send more one day).
        let mut args = Map::new();
        for key in ["tool_name", "input", "tool_use_id"] {
            if let Some(v) = params.get(key).filter(|v| !v.is_null()) {
                args.insert(key.into(), v.clone());
            }
        }
        if args.get("tool_name").and_then(Value::as_str).is_none_or(|t| t.trim().is_empty()) {
            return deny("The permission request names no tool.");
        }
        if let Some(run) = &self.env.run {
            args.insert("run".into(), json!(run));
        }
        let wait = self.env.approve_timeout_ms.unwrap_or(APPROVE_TIMEOUT_MS).clamp(1, APPROVE_TIMEOUT_MS);
        if self.env.approve_timeout_ms.is_some() {
            args.insert("timeout_ms".into(), json!(wait));
        }
        // The app answers by its own timeout: wait a little longer than that.
        let timeout = Duration::from_millis(wait) + Duration::from_secs(60);
        match self.request("agent.approve", &Value::Object(args), timeout, cancel) {
            Ok(d) if d.get("behavior").is_some() => d,
            Ok(_) => deny("Konijn’s answer made no sense, so it was denied."),
            Err(e) if e.code == NOT_RUNNING => deny("Konijn isn’t running, so nobody can allow this."),
            Err(e) => deny(&format!("Konijn couldn’t ask the user: {}", e.message)),
        }
    }
}

impl Caller for AppCaller {
    fn call(&self, op: &str, params: Value, cancel: &Cancel) -> Result<Value, ApiError> {
        let Some(spec) = konijn_api::find(op) else {
            return Err(ApiError::new(METHOD_NOT_FOUND, format!("Konijn has no operation “{op}”")));
        };
        if spec.name == "agent.approve" {
            return Ok(self.approve(params, cancel));
        }
        let mut params = konijn_api::check(spec, params)?;
        for p in spec.params.iter().filter(|p| p.kind == Kind::Path) {
            if let Some(path) = params.get(p.name).and_then(Value::as_str) {
                let resolved = self.env.resolve(path);
                params.insert(p.name.into(), json!(resolved));
            }
        }
        if spec.takes_path()
            && let Some(vault) = self.env.vault.as_ref().and_then(|v| v.to_str())
        {
            params.insert("vault".into(), json!(vault));
        }
        let timeout = match konijn_api::waits_for_s(spec, &params) {
            Some(s) => Duration::from_secs(s + 60),
            None => client::TIMEOUT,
        };
        self.request(spec.name, &Value::Object(params), timeout, cancel)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_helper_knows_its_app() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let helper = root.join("Apps/Konijn.app/Contents/Helpers/konijn");
        std::fs::create_dir_all(helper.parent().unwrap()).unwrap();
        std::fs::write(&helper, "").unwrap();
        assert_eq!(own_app(&helper), Some(root.join("Apps/Konijn.app")));
        // Through a link on PATH.
        let bin = root.join("bin");
        std::fs::create_dir_all(&bin).unwrap();
        std::os::unix::fs::symlink(&helper, bin.join("konijn")).unwrap();
        assert_eq!(own_app(&bin.join("konijn")), Some(root.join("Apps/Konijn.app")));
        // A build of its own: no app.
        std::fs::write(bin.join("other"), "").unwrap();
        assert_eq!(own_app(&bin.join("other")), None);
        assert_eq!(own_app(&root.join("missing")), None);
    }
}
