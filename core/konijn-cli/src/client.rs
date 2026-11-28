//! Requests to the running app over its socket: one connection per
//! request, one JSON line each way (`konijn_runtime::bridge`); the method
//! is an operation's name (`konijn_api::OPS`).

use std::io::{self, BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::time::Duration;

use serde_json::{Value, json};

/// How long an ordinary request may take.
pub const TIMEOUT: Duration = Duration::from_secs(30);

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum CallError {
    /// Nobody listens: Konijn isn't running (or has no bridge).
    NotRunning,
    /// The app answered with an error (JSON-RPC code and message).
    Remote { code: i64, message: String },
    /// The connection failed or the answer made no sense.
    Broken(String),
}

impl std::fmt::Display for CallError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            CallError::NotRunning => write!(f, "Konijn isn’t running"),
            CallError::Remote { message, .. } => write!(f, "{message}"),
            CallError::Broken(why) => write!(f, "couldn’t talk to Konijn: {why}"),
        }
    }
}

/// Connects to the app's socket.
pub fn connect(socket: &Path) -> Result<UnixStream, CallError> {
    UnixStream::connect(socket).map_err(|err| match err.kind() {
        io::ErrorKind::NotFound | io::ErrorKind::ConnectionRefused => CallError::NotRunning,
        _ => CallError::Broken(format!("{}: {err}", socket.display())),
    })
}

/// Sends `method` with `params` on `stream` and waits up to `timeout` for
/// the answer.
pub fn request(stream: &UnixStream, method: &str, params: &Value, timeout: Duration) -> Result<Value, CallError> {
    let broken = |e: io::Error| CallError::Broken(e.to_string());
    stream.set_read_timeout(Some(timeout)).map_err(broken)?;
    let mut line = json!({ "id": 1, "method": method, "params": params }).to_string();
    line.push('\n');
    let mut writer = stream;
    writer.write_all(line.as_bytes()).map_err(broken)?;
    let mut answer = String::new();
    BufReader::new(stream).read_line(&mut answer).map_err(broken)?;
    if answer.is_empty() {
        return Err(CallError::Broken("the app closed the connection".into()));
    }
    let answer: Value = serde_json::from_str(&answer).map_err(|e| CallError::Broken(format!("the answer isn’t JSON: {e}")))?;
    if let Some(e) = answer.get("error") {
        return Err(CallError::Remote {
            code: e.get("code").and_then(Value::as_i64).unwrap_or(konijn_api::FAILED),
            message: e.get("message").and_then(Value::as_str).unwrap_or("it failed").to_string(),
        });
    }
    answer.get("result").cloned().ok_or_else(|| CallError::Broken("the answer has no result".into()))
}

/// One request on a connection of its own.
pub fn call(socket: &Path, method: &str, params: &Value, timeout: Duration) -> Result<Value, CallError> {
    let stream = connect(socket)?;
    request(&stream, method, params, timeout)
}
