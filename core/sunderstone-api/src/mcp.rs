//! MCP (JSON-RPC 2.0) over the operations, whatever carries the messages:
//! [`McpServer`] takes the client's messages one by one and sends its own
//! through a function; [`serve_lines`] is the stdio transport (one
//! message per line), which `sunderstone mcp` uses.
//!
//! It answers `initialize` (the client's protocol version if it is one of
//! [`PROTOCOL_VERSIONS`], else [`LATEST`]), `ping`, `tools/list` and
//! `tools/call`, and takes `notifications/initialized` and
//! `notifications/cancelled`; batches are refused. A tool is an operation
//! ([`tool_name`]: `pane.pin` is `pane_pin`), done by a [`Caller`]; a
//! [`Filter`] says which operations a transport offers ([`remote`] for one
//! reached from elsewhere). `approve`, the old name of `agent_approve`,
//! is still there ([`ALIASES`]) for agent commands set up with it.
//!
//! Calls run on threads of their own, so an approval waiting for the user
//! holds up nothing else; their answers go out as they finish. A
//! cancelled call is told so ([`Cancel`]) and gets no answer. When the
//! client goes away ([`McpServer::finish`]), the calls that wait for the
//! user are cancelled and the others finish. A tool that fails answers
//! `isError: true` with `{"error":{"code":…,"message":…}}` as its text; an
//! unknown tool is a protocol error (-32602).

use std::collections::HashMap;
use std::io::{BufRead, Write};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::thread::JoinHandle;

use serde_json::{Map, Value, json};

use crate::{ApiError, INTERNAL_ERROR, INVALID_PARAMS, INVALID_REQUEST, Kind, METHOD_NOT_FOUND, OPS, OpSpec, PARSE_ERROR, VERSION};

/// The protocol versions this server speaks (the tools are the same in all).
pub const PROTOCOL_VERSIONS: &[&str] = &["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];
/// The version answered to a client that asks for one not in the list.
pub const LATEST: &str = "2025-06-18";

/// Tools under other names: (the old name, the operation).
pub const ALIASES: &[(&str, &str)] = &[("approve", "agent.approve")];

/// Which operations a server offers.
pub type Filter = fn(&OpSpec) -> bool;

/// Every operation (`sunderstone mcp`).
pub fn all(_: &OpSpec) -> bool {
    true
}

/// What may be asked from elsewhere ([`OpSpec::remote`]).
pub fn remote(op: &OpSpec) -> bool {
    op.remote
}

/// The MCP tool of an operation: `pane.pin` is `pane_pin`.
pub fn tool_name(op: &OpSpec) -> String {
    op.name.replace('.', "_")
}

/// The operation tool `name` does, if `filter` offers it.
pub fn tool_op(name: &str, filter: Filter) -> Option<&'static OpSpec> {
    let op = match ALIASES.iter().find(|(alias, _)| *alias == name) {
        Some((_, op)) => crate::find(op),
        None => OPS.iter().find(|o| tool_name(o) == name),
    };
    op.filter(|o| filter(o))
}

/// A parameter's JSON schema.
fn schema_of(p: &crate::ParamSpec) -> Value {
    let kind = match p.kind {
        Kind::Str | Kind::Path | Kind::Text => "string",
        Kind::Int => "integer",
        Kind::Num => "number",
        Kind::Bool => "boolean",
        Kind::Json => "object",
    };
    let mut s = json!({ "type": kind, "description": p.help });
    if let Some(values) = p.values {
        s["enum"] = json!(values);
    }
    s
}

/// An operation's input schema.
pub fn input_schema(op: &OpSpec) -> Value {
    let properties: Map<String, Value> = op.params.iter().map(|p| (p.name.to_string(), schema_of(p))).collect();
    let required: Vec<&str> = op.params.iter().filter(|p| p.required).map(|p| p.name).collect();
    json!({ "type": "object", "properties": properties, "required": required, "additionalProperties": false })
}

fn tool(name: &str, op: &OpSpec, description: String) -> Value {
    json!({
        "name": name,
        "title": op.summary,
        "description": description,
        "inputSchema": input_schema(op),
        "annotations": {
            "title": op.summary,
            "readOnlyHint": op.read_only,
            "destructiveHint": op.destructive,
            "openWorldHint": false,
        },
    })
}

/// The answer to `tools/list`: a tool per operation `filter` offers, then
/// the aliases of those.
pub fn tools_list(filter: Filter) -> Value {
    let mut tools: Vec<Value> = OPS
        .iter()
        .filter(|o| filter(o))
        .map(|o| {
            let description = if o.details.is_empty() { format!("{}.", o.summary) } else { format!("{}. {}", o.summary, o.details) };
            tool(&tool_name(o), o, description)
        })
        .collect();
    for (alias, name) in ALIASES {
        if let Some(op) = crate::find(name).filter(|o| filter(o)) {
            tools.push(tool(alias, op, format!("The old name of {} (agent commands set up with it still work): {}.", tool_name(op), op.summary)));
        }
    }
    json!({ "tools": tools })
}

/// The answer to `initialize`.
pub fn initialize(params: &Value, filter: Filter) -> Value {
    let asked = params.get("protocolVersion").and_then(Value::as_str).unwrap_or(LATEST);
    let version = if PROTOCOL_VERSIONS.contains(&asked) { asked } else { LATEST };
    json!({
        "protocolVersion": version,
        "capabilities": { "tools": { "listChanged": false } },
        "serverInfo": { "name": "sunderstone", "title": "Sunderstone", "version": VERSION },
        "instructions": crate::instructions(filter),
    })
}

/// A tool's answer: its JSON as text (compact for `agent.approve`, which
/// Claude Code parses; readable for the rest), or the error.
pub fn tool_result(op: &OpSpec, answer: Result<Value, ApiError>) -> Value {
    match answer {
        Ok(v) => {
            let text = if op.waits { v.to_string() } else { serde_json::to_string_pretty(&v).unwrap_or_default() };
            json!({ "content": [{ "type": "text", "text": text }], "isError": false })
        }
        Err(e) => json!({ "content": [{ "type": "text", "text": e.to_json().to_string() }], "isError": true }),
    }
}

// ----- calls -----------------------------------------------------------------------------

/// Does operations (for `sunderstone mcp`: through the app's socket).
pub trait Caller: Send + Sync + 'static {
    /// Does `op` with `params` (an object, as the client sent it). Should
    /// stop soon when `cancel` is cancelled (its answer is dropped then).
    fn call(&self, op: &str, params: Value, cancel: &Cancel) -> Result<Value, ApiError>;
}

type Hook = Box<dyn FnOnce() + Send>;

#[derive(Default)]
struct CancelState {
    cancelled: bool,
    hooks: Vec<Hook>,
}

/// A call's cancellation: the server cancels, the caller listens.
#[derive(Clone, Default)]
pub struct Cancel(Arc<Mutex<CancelState>>);

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Cancel {
    pub fn new() -> Cancel {
        Cancel::default()
    }

    /// Cancels: the hooks run (once).
    pub fn cancel(&self) {
        let hooks = {
            let mut s = lock(&self.0);
            s.cancelled = true;
            std::mem::take(&mut s.hooks)
        };
        for h in hooks {
            h();
        }
    }

    pub fn is_cancelled(&self) -> bool {
        lock(&self.0).cancelled
    }

    /// Runs `hook` when cancelled (now, if it is already).
    pub fn on_cancel(&self, hook: impl FnOnce() + Send + 'static) {
        let mut s = lock(&self.0);
        if s.cancelled {
            drop(s);
            hook();
        } else {
            s.hooks.push(Box::new(hook));
        }
    }
}

/// A call under way.
struct Running {
    cancel: Cancel,
    /// It may wait long for the user ([`OpSpec::waits`]).
    waits: bool,
    /// The client cancelled it: no answer.
    cancelled: bool,
}

type Send_ = Arc<dyn Fn(Value) + Send + Sync>;

/// An MCP server: the client's messages in ([`McpServer::handle`]), its
/// own out through `send`.
pub struct McpServer {
    caller: Arc<dyn Caller>,
    filter: Filter,
    send: Send_,
    calls: Arc<Mutex<HashMap<String, Running>>>,
    threads: Vec<JoinHandle<()>>,
}

fn error(id: &Value, code: i64, message: &str) -> Value {
    json!({ "jsonrpc": "2.0", "id": id, "error": { "code": code, "message": message } })
}

fn result(id: &Value, result: Value) -> Value {
    json!({ "jsonrpc": "2.0", "id": id, "result": result })
}

impl McpServer {
    /// A server offering every operation; `send` writes a message to the client.
    pub fn new(caller: Arc<dyn Caller>, send: impl Fn(Value) + Send + Sync + 'static) -> McpServer {
        McpServer { caller, filter: all, send: Arc::new(send), calls: Arc::default(), threads: Vec::new() }
    }

    /// Offers only the operations `filter` lets through.
    pub fn with_filter(self, filter: Filter) -> McpServer {
        McpServer { filter, ..self }
    }

    /// A message as the client sent it (a line, say): JSON or a parse error.
    pub fn handle_bytes(&mut self, bytes: &[u8]) {
        if bytes.iter().all(u8::is_ascii_whitespace) {
            return;
        }
        match serde_json::from_slice::<Value>(bytes) {
            Ok(message) => self.handle(message),
            Err(_) => (self.send)(error(&Value::Null, PARSE_ERROR, "Parse error")),
        }
    }

    /// One message from the client.
    pub fn handle(&mut self, message: Value) {
        self.threads.retain(|t| !t.is_finished());
        if !message.is_object() {
            return (self.send)(error(&Value::Null, INVALID_REQUEST, "Invalid request (batches aren’t supported)"));
        }
        let id = message.get("id").filter(|v| !v.is_null()).cloned();
        let params = message.get("params").cloned().unwrap_or_else(|| json!({}));
        let Some(method) = message.get("method").and_then(Value::as_str) else {
            // An answer to a request of ours (there are none), or nonsense.
            if let Some(id) = id.filter(|_| message.get("result").is_none() && message.get("error").is_none()) {
                (self.send)(error(&id, INVALID_REQUEST, "Invalid request"));
            }
            return;
        };
        let Some(id) = id else {
            // A notification: no answer.
            if method == "notifications/cancelled"
                && let Some(request) = params.get("requestId")
            {
                let cancel = lock(&self.calls).get_mut(&request.to_string()).map(|c| {
                    c.cancelled = true;
                    c.cancel.clone()
                });
                if let Some(c) = cancel {
                    c.cancel();
                }
            }
            return;
        };
        match method {
            "initialize" => (self.send)(result(&id, initialize(&params, self.filter))),
            "ping" => (self.send)(result(&id, json!({}))),
            "tools/list" => (self.send)(result(&id, tools_list(self.filter))),
            "tools/call" => self.call(id, &params),
            _ => (self.send)(error(&id, METHOD_NOT_FOUND, &format!("Method not found: {method}"))),
        }
    }

    fn call(&mut self, id: Value, params: &Value) {
        let Some(name) = params.get("name").and_then(Value::as_str) else {
            return (self.send)(error(&id, INVALID_PARAMS, "tools/call needs a tool name"));
        };
        let Some(op) = tool_op(name, self.filter) else {
            return (self.send)(error(&id, INVALID_PARAMS, &format!("Unknown tool: {name}")));
        };
        let args = params.get("arguments").cloned().unwrap_or_else(|| json!({}));
        let key = id.to_string();
        let cancel = Cancel::new();
        lock(&self.calls).insert(key.clone(), Running { cancel: cancel.clone(), waits: op.waits, cancelled: false });
        let (caller, send, calls) = (self.caller.clone(), self.send.clone(), self.calls.clone());
        let thread_id = id.clone();
        let spawned = std::thread::Builder::new().name("sunderstone-mcp-call".into()).spawn(move || {
            let answer = caller.call(op.name, args, &cancel);
            let cancelled = lock(&calls).remove(&key).is_none_or(|c| c.cancelled);
            if !cancelled {
                send(result(&thread_id, tool_result(op, answer)));
            }
        });
        match spawned {
            Ok(t) => self.threads.push(t),
            Err(e) => {
                lock(&self.calls).remove(&id.to_string());
                (self.send)(error(&id, INTERNAL_ERROR, &format!("couldn’t start a thread for the call: {e}")));
            }
        }
    }

    /// The client went away: the calls that wait for the user stop (their
    /// answers go nowhere); the others finish. Returns when all are done.
    pub fn finish(self) {
        let waiting: Vec<Cancel> = lock(&self.calls).values().filter(|c| c.waits).map(|c| c.cancel.clone()).collect();
        for c in waiting {
            c.cancel();
        }
        for t in self.threads {
            let _ = t.join();
        }
    }
}

/// Serves MCP on `input` and `output`, a message per line, until `input`
/// ends; then [`McpServer::finish`].
pub fn serve_lines(caller: Arc<dyn Caller>, filter: Filter, mut input: impl BufRead, output: impl Write + Send + 'static) {
    let output = Mutex::new(output);
    let mut server = McpServer::new(caller, move |message| {
        let mut out = lock(&output);
        let _ = writeln!(out, "{message}").and_then(|()| out.flush());
    })
    .with_filter(filter);
    let mut line = Vec::new();
    loop {
        line.clear();
        match input.read_until(b'\n', &mut line) {
            Ok(0) | Err(_) => break,
            Ok(_) => server.handle_bytes(&line),
        }
    }
    server.finish();
}
