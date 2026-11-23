//! `konijn mcp`: an MCP server on standard input and output (JSON-RPC 2.0,
//! one message per line), written by hand for the little it needs:
//! `initialize` (the client's protocol version if it is one of
//! [`PROTOCOL_VERSIONS`], else [`LATEST`]), `notifications/initialized`,
//! `ping`, `tools/list`, `tools/call` and `notifications/cancelled`.
//!
//! Tool calls run on threads of their own, so an approval waiting for the
//! user holds up nothing else; their answers are written as they finish.
//! A cancelled call closes its connection to the app, which drops what it
//! waited for, and gets no answer. When standard input ends, the approvals
//! still waiting are cancelled so, and the other calls finish. A tool that fails answers `isError: true` with the reason; an
//! unknown tool is a protocol error (-32602).

use std::collections::HashMap;
use std::io::{BufRead, Write};
use std::net::Shutdown;
use std::os::unix::net::UnixStream;
use std::sync::{Arc, Mutex, PoisonError};
use std::thread::JoinHandle;

use serde_json::{Value, json};

use crate::{Env, VERSION, tools};

/// The protocol versions this server speaks (the tools are the same in all).
pub const PROTOCOL_VERSIONS: &[&str] = &["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];
/// The version answered to a client that asks for one not in the list.
pub const LATEST: &str = "2025-06-18";

pub const PARSE_ERROR: i64 = -32700;
pub const INVALID_REQUEST: i64 = -32600;
pub const METHOD_NOT_FOUND: i64 = -32601;
pub const INVALID_PARAMS: i64 = -32602;

pub const INSTRUCTIONS: &str = "Konijn is the app the user views and edits their notes in (a vault of Markdown files). \
Do the work in the files; use these tools for what files can't tell you or show: ui_state says what the user is looking at \
(the note, the selection, the panes), ui_open shows them a note, panes_put writes a pane beside their notes (results, \
dashboards, live embeds of note parts), ui_notify tells them when something long is done.";

type Out = Arc<Mutex<Box<dyn Write + Send>>>;

/// A tool call under way.
#[derive(Default)]
struct Call {
    /// It waits for the user (`approve`).
    asks: bool,
    /// Standard input ended: an approval stops waiting (and answers a
    /// denial nobody reads).
    ending: bool,
    /// Its connection to the app, once there is one.
    stream: Option<UnixStream>,
    cancelled: bool,
}

type Calls = Arc<Mutex<HashMap<String, Call>>>;

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

fn send(out: &Out, message: &Value) {
    let mut out = lock(out);
    let _ = writeln!(out, "{message}").and_then(|()| out.flush());
}

fn error(id: &Value, code: i64, message: &str) -> Value {
    json!({ "jsonrpc": "2.0", "id": id, "error": { "code": code, "message": message } })
}

fn result(id: &Value, result: Value) -> Value {
    json!({ "jsonrpc": "2.0", "id": id, "result": result })
}

/// The answer to `initialize`.
pub fn initialize(params: &Value) -> Value {
    let asked = params.get("protocolVersion").and_then(Value::as_str).unwrap_or(LATEST);
    let version = if PROTOCOL_VERSIONS.contains(&asked) { asked } else { LATEST };
    json!({
        "protocolVersion": version,
        "capabilities": { "tools": { "listChanged": false } },
        "serverInfo": { "name": "konijn", "title": "Konijn", "version": VERSION },
        "instructions": INSTRUCTIONS,
    })
}

/// A tool's answer: its JSON as text (compact for `approve`, which Claude
/// Code parses; readable for the rest).
pub fn tool_result(name: &str, answer: Result<Value, tools::ToolError>) -> Value {
    match answer {
        Ok(v) => {
            let text = if name == "approve" { v.to_string() } else { serde_json::to_string_pretty(&v).unwrap_or_default() };
            json!({ "content": [{ "type": "text", "text": text }], "isError": false })
        }
        Err(e) => json!({ "content": [{ "type": "text", "text": e.message }], "isError": true }),
    }
}

/// Serves MCP on `input` and `output` until `input` ends; then cancels the
/// calls still under way and waits for them.
pub fn serve(env: Env, mut input: impl BufRead, output: impl Write + Send + 'static) {
    let out: Out = Arc::new(Mutex::new(Box::new(output)));
    let calls: Calls = Arc::default();
    let env = Arc::new(env);
    let mut threads: Vec<JoinHandle<()>> = Vec::new();
    let mut line = Vec::new();
    loop {
        line.clear();
        match input.read_until(b'\n', &mut line) {
            Ok(0) | Err(_) => break,
            Ok(_) => {}
        }
        if line.iter().all(u8::is_ascii_whitespace) {
            continue;
        }
        let message: Value = match serde_json::from_slice(&line) {
            Ok(m) => m,
            Err(_) => {
                send(&out, &error(&Value::Null, PARSE_ERROR, "Parse error"));
                continue;
            }
        };
        if let Some(t) = handle(&env, &out, &calls, message) {
            threads.push(t);
        }
        threads.retain(|t| !t.is_finished());
    }
    for call in lock(&calls).values_mut().filter(|c| c.asks) {
        call.ending = true;
        if let Some(s) = &call.stream {
            let _ = s.shutdown(Shutdown::Both);
        }
    }
    for t in threads {
        let _ = t.join();
    }
}

/// One message; a tool call's thread, if it started one.
fn handle(env: &Arc<Env>, out: &Out, calls: &Calls, message: Value) -> Option<JoinHandle<()>> {
    if !message.is_object() {
        send(out, &error(&Value::Null, INVALID_REQUEST, "Invalid request (batches aren’t supported)"));
        return None;
    }
    let id = message.get("id").filter(|v| !v.is_null()).cloned();
    let params = message.get("params").cloned().unwrap_or_else(|| json!({}));
    let Some(method) = message.get("method").and_then(Value::as_str) else {
        // An answer to a request of ours (there are none), or nonsense.
        if let Some(id) = id.filter(|_| message.get("result").is_none() && message.get("error").is_none()) {
            send(out, &error(&id, INVALID_REQUEST, "Invalid request"));
        }
        return None;
    };
    let Some(id) = id else {
        // A notification: no answer.
        if method == "notifications/cancelled"
            && let Some(request) = params.get("requestId")
            && let Some(call) = lock(calls).get_mut(&request.to_string())
        {
            call.cancelled = true;
            if let Some(s) = &call.stream {
                let _ = s.shutdown(Shutdown::Both);
            }
        }
        return None;
    };
    match method {
        "initialize" => send(out, &result(&id, initialize(&params))),
        "ping" => send(out, &result(&id, json!({}))),
        "tools/list" => send(out, &result(&id, tools::list())),
        "tools/call" => return call(env, out, calls, id, &params),
        _ => send(out, &error(&id, METHOD_NOT_FOUND, &format!("Method not found: {method}"))),
    }
    None
}

fn call(env: &Arc<Env>, out: &Out, calls: &Calls, id: Value, params: &Value) -> Option<JoinHandle<()>> {
    let Some(name) = params.get("name").and_then(Value::as_str) else {
        send(out, &error(&id, INVALID_PARAMS, "tools/call needs a tool name"));
        return None;
    };
    let Some(tool) = tools::find(name) else {
        send(out, &error(&id, INVALID_PARAMS, &format!("Unknown tool: {name}")));
        return None;
    };
    let args = params.get("arguments").cloned().unwrap_or_else(|| json!({}));
    let key = id.to_string();
    lock(calls).insert(key.clone(), Call { asks: tool.name == "approve", ..Call::default() });
    let (failed_id, failed_key) = (id.clone(), key.clone());
    let (outer_out, outer_calls) = (out.clone(), calls.clone());
    let (env, out, calls) = (env.clone(), out.clone(), calls.clone());
    let spawned = std::thread::Builder::new().name("konijn-mcp-call".into()).spawn(move || {
        let mut on_connect = |s: &UnixStream| {
            let Ok(clone) = s.try_clone() else { return };
            if let Some(call) = lock(&calls).get_mut(&key) {
                if call.cancelled || call.ending {
                    let _ = clone.shutdown(Shutdown::Both);
                }
                call.stream = Some(clone);
            }
        };
        let answer = tools::call(&env, tool.name, &args, &mut on_connect);
        let cancelled = lock(&calls).remove(&key).is_some_and(|c| c.cancelled);
        if !cancelled {
            send(&out, &result(&id, tool_result(tool.name, answer)));
        }
    });
    match spawned {
        Ok(t) => Some(t),
        Err(e) => {
            lock(&outer_calls).remove(&failed_key);
            send(&outer_out, &error(&failed_id, -32603, &format!("couldn’t start a thread for the call: {e}")));
            None
        }
    }
}

/// A line for the log (standard error: standard output is the protocol's).
pub fn log(message: &str) {
    eprintln!("konijn mcp: {message}");
}
