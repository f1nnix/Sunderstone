//! The agents' bridge on the runtime's side: a local socket that `sunderstone
//! mcp` and the `sunderstone` command line talk to (`sunderstone_app::bridge` has
//! the requests and what the core does with them).
//!
//! The socket is `<support folder>/sunderstone.sock` (or, if that path is too
//! long for a socket, one in `/tmp` named after it: [`socket_path`]),
//! mode 0600, and takes connections from the same user only. A socket
//! file left by an app that ended without cleaning up is replaced at
//! start; at shutdown the file goes (if it is still ours).
//!
//! The protocol: JSON lines. A request is `{"id":<u64>,"method":"…",
//! "params":{…}}`; its answer, in any order with others on the
//! connection, `{"id":…,"result":…}` or `{"id":…,"error":{"code":…,
//! "message":…}}` (JSON-RPC codes; a line that isn't a request gets
//! `"id":null`). A client may send many requests on one connection or one
//! per connection; closing a connection drops the approvals it waits for.
//!
//! What the bridge is doing ([`BridgeActivity`]: connections open,
//! requests so far) is there for a shell that quits when nothing happens
//! (an Sunderstone started in the background) to see.
//!
//! Threads: `sunderstone-bridge` accepts; each connection has a
//! `sunderstone-bridge-in` thread reading its requests (each becomes an
//! `Event::Bridge` for the core, queued like any other) and a
//! `sunderstone-bridge-out` thread writing the answers the core sends
//! (`BridgeOp::Reply`), so a client that doesn't read never blocks the
//! runtime thread.

use std::collections::HashMap;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::Shutdown;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{FileTypeExt, MetadataExt, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, mpsc};
use std::thread::JoinHandle;
use std::time::Duration;

use sunderstone_app::bridge::{BridgeEvent, BridgeRequest, INVALID_REQUEST, METHOD_NOT_FOUND};
use parking_lot::Mutex;
use serde_json::{Value, json};

use crate::CoreApp;
use crate::exec::{Inbox, Msg};

/// The socket's name in the support folder.
pub const SOCKET_NAME: &str = "sunderstone.sock";
/// `StoreFile::Mcp`'s name in the support folder.
pub const MCP_CONFIG: &str = "mcp.json";
/// The longest request line read; a longer one ends the connection.
pub const MAX_LINE: usize = 32 << 20;
/// A socket's path must fit `sockaddr_un.sun_path` (104 bytes on macOS,
/// 108 on Linux, with the final NUL).
const MAX_SOCKET_PATH: usize = 103;
const PARSE_ERROR: i64 = -32700;

/// What the bridge is doing, counted as it happens.
#[derive(Debug, Default)]
pub struct BridgeActivity {
    connections: AtomicU64,
    requests: AtomicU64,
}

/// [`BridgeActivity`] at a moment.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct BridgeStats {
    /// Connections open now (a request under way has one).
    pub connections: u64,
    /// Requests read since the start.
    pub requests: u64,
}

impl BridgeActivity {
    pub fn stats(&self) -> BridgeStats {
        BridgeStats { connections: self.connections.load(Ordering::SeqCst), requests: self.requests.load(Ordering::SeqCst) }
    }

    /// A request of remote access's (`crate::remote`): counted, and open
    /// as a connection until [`BridgeActivity::done`] (HTTP connections
    /// that wait idle between requests don't count).
    pub(crate) fn begin(&self) {
        self.requests.fetch_add(1, Ordering::SeqCst);
        self.connections.fetch_add(1, Ordering::SeqCst);
    }

    pub(crate) fn done(&self) {
        self.connections.fetch_sub(1, Ordering::SeqCst);
    }
}

/// The bridge of a runtime (`Config::bridge`).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct BridgeConfig {
    /// The `sunderstone` program agent runs start as their MCP server (`None`:
    /// runs get no server; the socket listens all the same).
    pub helper: Option<PathBuf>,
    /// The shell shows approvals and answers them (`Event::Approve`);
    /// without it agents' permission prompts are denied at once.
    pub approvals: bool,
    /// The shell does what the bridge asks of it (`ViewModel::run_request`,
    /// `shell_request`) and answers (`Event::ShellAnswered`): `app.run` of
    /// its commands, `editor.*`, the inspector. Without it those fail.
    pub shell: bool,
}

impl BridgeConfig {
    /// The app's: the `sunderstone` program in its bundle, if it is there.
    pub fn app() -> BridgeConfig {
        BridgeConfig { helper: bundled_helper(), approvals: false, shell: false }
    }
}

fn is_executable(path: &Path) -> bool {
    std::fs::metadata(path).is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
}

/// `Sunderstone.app/Contents/Helpers/sunderstone` beside the running program
/// (`Sunderstone.app/Contents/MacOS/Sunderstone`), if it is there.
pub fn bundled_helper() -> Option<PathBuf> {
    let exe = std::env::current_exe().ok()?;
    let helper = exe.parent()?.parent()?.join("Helpers").join("sunderstone");
    is_executable(&helper).then_some(helper)
}

/// The socket of the support folder `dir`: `dir/sunderstone.sock`, or, when that
/// path is too long for a socket, `/tmp/sunderstone-<uid>-<hash of dir>.sock`.
pub fn socket_path(dir: &Path) -> PathBuf {
    let path = dir.join(SOCKET_NAME);
    if path.as_os_str().len() <= MAX_SOCKET_PATH {
        return path;
    }
    let hash = dir.as_os_str().as_bytes().iter().fold(0xcbf2_9ce4_8422_2325u64, |h, b| (h ^ u64::from(*b)).wrapping_mul(0x100_0000_01b3));
    // SAFETY: `geteuid` has no preconditions.
    let uid = unsafe { libc::geteuid() };
    PathBuf::from(format!("/tmp/sunderstone-{uid}-{hash:016x}.sock"))
}

/// The user at the other end of `stream`.
#[cfg(any(target_vendor = "apple", target_os = "freebsd", target_os = "openbsd", target_os = "netbsd"))]
fn peer_uid(stream: &UnixStream) -> Option<u32> {
    use std::os::fd::AsRawFd;
    let (mut uid, mut gid) = (0, 0);
    // SAFETY: the descriptor is the stream's, open for this call; the
    // pointers are to locals.
    let rc = unsafe { libc::getpeereid(stream.as_raw_fd(), &mut uid, &mut gid) };
    (rc == 0).then_some(uid)
}

#[cfg(any(target_os = "linux", target_os = "android"))]
fn peer_uid(stream: &UnixStream) -> Option<u32> {
    use std::os::fd::AsRawFd;
    let mut cred = libc::ucred { pid: 0, uid: 0, gid: 0 };
    let mut len = std::mem::size_of::<libc::ucred>() as libc::socklen_t;
    // SAFETY: the descriptor is the stream's; `cred` and `len` are locals
    // of the size the call expects.
    let rc = unsafe {
        libc::getsockopt(stream.as_raw_fd(), libc::SOL_SOCKET, libc::SO_PEERCRED, (&raw mut cred).cast(), &mut len)
    };
    (rc == 0).then_some(cred.uid)
}

/// Connections from another user are refused (the socket's mode already
/// keeps them out; this is in case it doesn't).
fn same_user(stream: &UnixStream) -> bool {
    #[cfg(any(
        target_vendor = "apple",
        target_os = "freebsd",
        target_os = "openbsd",
        target_os = "netbsd",
        target_os = "linux",
        target_os = "android"
    ))]
    {
        // SAFETY: `geteuid` has no preconditions.
        peer_uid(stream) == Some(unsafe { libc::geteuid() })
    }
    #[cfg(not(any(
        target_vendor = "apple",
        target_os = "freebsd",
        target_os = "openbsd",
        target_os = "netbsd",
        target_os = "linux",
        target_os = "android"
    )))]
    {
        let _ = stream;
        true
    }
}

/// An error line for request `id` (`None`: a line that wasn't one).
pub fn error_line(id: Option<u64>, code: i64, message: &str) -> String {
    json!({ "id": id, "error": { "code": code, "message": message } }).to_string()
}

/// The answer line for request `id`: `result` is JSON text already.
pub fn result_line(id: u64, result: &str) -> String {
    format!("{{\"id\":{id},\"result\":{result}}}")
}

/// A request line that isn't one: the id (if it has one), the code and why.
pub type BadRequest = (Option<u64>, i64, String);

/// A request line read: `(id, method, params)`, or the error to answer.
pub fn parse_request(line: &[u8]) -> Result<(u64, String, Value), BadRequest> {
    let value: Value = serde_json::from_slice(line).map_err(|e| (None, PARSE_ERROR, format!("not JSON: {e}")))?;
    let id = value.get("id").and_then(Value::as_u64);
    let Some(id) = id else { return Err((None, INVALID_REQUEST, "a request needs a numeric \"id\"".into())) };
    let Some(method) = value.get("method").and_then(Value::as_str) else {
        return Err((Some(id), INVALID_REQUEST, "a request needs a \"method\"".into()));
    };
    let params = value.get("params").cloned().unwrap_or(Value::Null);
    Ok((id, method.to_string(), params))
}

/// The socket listening, and its connections.
pub(crate) struct Listener {
    path: PathBuf,
    /// The socket file's identity: shutdown removes only ours.
    file: Option<(u64, u64)>,
    stop: Arc<AtomicBool>,
    streams: Arc<Mutex<HashMap<u64, UnixStream>>>,
    thread: Option<JoinHandle<()>>,
}

/// Binds the socket at `path` and accepts on a thread of its own, counting
/// in `activity`.
pub(crate) fn listen<A: CoreApp>(path: PathBuf, inbox: Inbox<A>, activity: Arc<BridgeActivity>) -> io::Result<Listener> {
    match std::fs::symlink_metadata(&path) {
        Ok(meta) if meta.file_type().is_socket() => {
            if UnixStream::connect(&path).is_ok() {
                log::warn!("another Sunderstone listened at {}: this one takes over", path.display());
            }
            std::fs::remove_file(&path)?;
        }
        Ok(_) => return Err(io::Error::new(io::ErrorKind::AlreadyExists, format!("{} is there and isn’t a socket", path.display()))),
        Err(err) if err.kind() == io::ErrorKind::NotFound => {}
        Err(err) => return Err(err),
    }
    let listener = UnixListener::bind(&path)?;
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600))?;
    let file = std::fs::metadata(&path).ok().map(|m| (m.dev(), m.ino()));
    let stop = Arc::new(AtomicBool::new(false));
    let streams: Arc<Mutex<HashMap<u64, UnixStream>>> = Arc::default();
    let thread = {
        let (stop, streams) = (stop.clone(), streams.clone());
        std::thread::Builder::new().name("sunderstone-bridge".into()).spawn(move || accept(&listener, &stop, &streams, &inbox, &activity))?
    };
    Ok(Listener { path, file, stop, streams, thread: Some(thread) })
}

fn accept<A: CoreApp>(
    listener: &UnixListener,
    stop: &AtomicBool,
    streams: &Arc<Mutex<HashMap<u64, UnixStream>>>,
    inbox: &Inbox<A>,
    activity: &Arc<BridgeActivity>,
) {
    let mut next = 0u64;
    for stream in listener.incoming() {
        if stop.load(Ordering::SeqCst) {
            return;
        }
        let stream = match stream {
            Ok(stream) => stream,
            Err(err) => {
                log::warn!("the bridge couldn’t take a connection: {err}");
                // Out of descriptors, say: not a busy loop.
                std::thread::sleep(Duration::from_millis(50));
                continue;
            }
        };
        if !same_user(&stream) {
            log::warn!("the bridge refused a connection from another user");
            continue;
        }
        next += 1;
        if let Err(err) = serve(next, stream, inbox.clone(), streams.clone(), activity.clone()) {
            log::warn!("the bridge couldn’t serve a connection: {err}");
        }
    }
}

/// Reads connection `conn`'s requests and writes its answers, on threads
/// of their own.
fn serve<A: CoreApp>(
    conn: u64,
    stream: UnixStream,
    inbox: Inbox<A>,
    streams: Arc<Mutex<HashMap<u64, UnixStream>>>,
    activity: Arc<BridgeActivity>,
) -> io::Result<()> {
    let mut writer = stream.try_clone()?;
    let reader = stream.try_clone()?;
    let (tx, rx) = mpsc::channel::<String>();
    std::thread::Builder::new().name("sunderstone-bridge-out".into()).spawn(move || {
        for mut line in rx {
            line.push('\n');
            if writer.write_all(line.as_bytes()).and_then(|()| writer.flush()).is_err() {
                break;
            }
        }
    })?;
    streams.lock().insert(conn, stream);
    // Before any of its requests: the runtime thread knows where answers go.
    let answers = tx.clone();
    inbox.task(move |rt| {
        rt.bridge_conns.insert(conn, answers);
    });
    std::thread::Builder::new().name("sunderstone-bridge-in".into()).spawn(move || {
        activity.connections.fetch_add(1, Ordering::SeqCst);
        read_requests(conn, reader, &tx, &inbox, &activity);
        activity.connections.fetch_sub(1, Ordering::SeqCst);
        inbox.task(move |rt| {
            rt.bridge_conns.remove(&conn);
        });
        if let Some(event) = A::bridge_event(BridgeEvent::Closed(conn)) {
            inbox.send(Msg::Event(event));
        }
        if let Some(stream) = streams.lock().remove(&conn) {
            let _ = stream.shutdown(Shutdown::Both);
        }
    })?;
    Ok(())
}

fn read_requests<A: CoreApp>(conn: u64, reader: UnixStream, tx: &mpsc::Sender<String>, inbox: &Inbox<A>, activity: &BridgeActivity) {
    let mut reader = BufReader::new(reader);
    let mut line = Vec::new();
    loop {
        line.clear();
        match (&mut reader).take(MAX_LINE as u64).read_until(b'\n', &mut line) {
            Ok(0) | Err(_) => return,
            Ok(_) => {}
        }
        if line.last() != Some(&b'\n') && line.len() >= MAX_LINE {
            let _ = tx.send(error_line(None, INVALID_REQUEST, "the request is too long"));
            return;
        }
        if line.iter().all(u8::is_ascii_whitespace) {
            continue;
        }
        activity.requests.fetch_add(1, Ordering::SeqCst);
        match parse_request(&line) {
            Ok((id, method, params)) => match A::bridge_event(BridgeEvent::Request(BridgeRequest { conn, id, method, params, remote: false })) {
                Some(event) => {
                    if !inbox.send(Msg::Event(event)) {
                        return;
                    }
                }
                None => {
                    let _ = tx.send(error_line(Some(id), METHOD_NOT_FOUND, "this app has no bridge"));
                }
            },
            Err((id, code, message)) => {
                let _ = tx.send(error_line(id, code, &message));
            }
        }
    }
}

impl Listener {
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// Stops accepting, ends the connections and removes the socket file
    /// (if it is still ours). Twice is harmless.
    pub fn stop(&mut self) {
        if self.stop.swap(true, Ordering::SeqCst) {
            return;
        }
        // Wakes the accepting thread, which then sees `stop` (if the
        // socket can't be reached, the thread is left to the process's end).
        let woken = UnixStream::connect(&self.path).is_ok();
        if let Some(thread) = self.thread.take()
            && woken
        {
            let _ = thread.join();
        }
        for (_, stream) in self.streams.lock().drain() {
            let _ = stream.shutdown(Shutdown::Both);
        }
        let ours = std::fs::symlink_metadata(&self.path).ok().map(|m| (m.dev(), m.ino()));
        if ours.is_some() && ours == self.file {
            let _ = std::fs::remove_file(&self.path);
        }
    }
}

impl Drop for Listener {
    fn drop(&mut self) {
        self.stop();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn long_support_folders_get_a_short_socket() {
        assert_eq!(socket_path(Path::new("/Users/me/Library/Application Support/Sunderstone")), PathBuf::from("/Users/me/Library/Application Support/Sunderstone/sunderstone.sock"));
        let long = PathBuf::from(format!("/tmp/{}", "x".repeat(120)));
        let short = socket_path(&long);
        assert!(short.as_os_str().len() <= MAX_SOCKET_PATH && short.starts_with("/tmp"), "{}", short.display());
        assert_eq!(short, socket_path(&long), "the same folder, the same socket");
        assert_ne!(short, socket_path(&long.join("y")));
    }

    #[test]
    fn request_lines() {
        assert_eq!(parse_request(br#"{"id":7,"method":"app.state"}"#), Ok((7, "app.state".into(), Value::Null)));
        assert_eq!(parse_request(br#"{"id":1,"method":"m","params":{"a":1}}"#).unwrap().2, json!({ "a": 1 }));
        assert_eq!(parse_request(b"nope").unwrap_err().1, PARSE_ERROR);
        assert_eq!(parse_request(br#"{"method":"m"}"#).unwrap_err(), (None, INVALID_REQUEST, "a request needs a numeric \"id\"".into()));
        assert_eq!(parse_request(br#"{"id":2}"#).unwrap_err().0, Some(2));
        assert_eq!(result_line(3, r#"{"ok":true}"#), r#"{"id":3,"result":{"ok":true}}"#);
        assert_eq!(error_line(None, -1, "x"), r#"{"id":null,"error":{"code":-1,"message":"x"}}"#);
    }
}
