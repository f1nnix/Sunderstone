//! Sunderstone's API registry: every operation agents and scripts can ask the
//! running app for, described once ([`OPS`]), and what is built from that
//! description:
//! * the `sunderstone` command line ([`cli`]): `sunderstone <group> <verb>
//!   [arguments] [--options]` parsed by the operations' parameters, and
//!   its help;
//! * the MCP server ([`mcp`]): a tool per operation (`pane.pin` is
//!   `pane_pin`), its input schema and hints from the parameters, the
//!   protocol itself over any transport that hands it messages;
//! * the text that tells agents of the tools ([`instructions`],
//!   [`system_hint`]).
//!
//! Nothing here does an operation: the app's core does
//! (`sunderstone_app::bridge`, which dispatches by [`OpSpec::name`]), reached
//! over its socket by the command line. Errors are [`ApiError`]s with
//! JSON-RPC style codes.

pub mod cli;
pub mod mcp;
mod ops;

use serde_json::{Map, Value, json};

pub use ops::OPS;

/// The version, `0.5.0` (the app's).
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

// ----- errors ----------------------------------------------------------------------------

/// A line that isn't JSON.
pub const PARSE_ERROR: i64 = -32700;
/// A message that isn't a request.
pub const INVALID_REQUEST: i64 = -32600;
/// No such operation.
pub const METHOD_NOT_FOUND: i64 = -32601;
/// The parameters are wrong (missing, of the wrong type, unknown).
pub const INVALID_PARAMS: i64 = -32602;
/// The server failed (not the operation).
pub const INTERNAL_ERROR: i64 = -32603;
/// The request was understood; doing it failed.
pub const FAILED: i64 = -32000;
/// No vault is open.
pub const NO_VAULT: i64 = -32001;
/// The caller works in another vault than the open one.
pub const OTHER_VAULT: i64 = -32002;
/// The app isn't running (and couldn't be started).
pub const NOT_RUNNING: i64 = -32003;

/// Why an operation failed: a code (above) and a message for people.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ApiError {
    pub code: i64,
    pub message: String,
}

impl ApiError {
    pub fn new(code: i64, message: impl Into<String>) -> ApiError {
        ApiError { code, message: message.into() }
    }

    pub fn invalid(message: impl Into<String>) -> ApiError {
        ApiError::new(INVALID_PARAMS, message)
    }

    pub fn failed(message: impl Into<String>) -> ApiError {
        ApiError::new(FAILED, message)
    }

    /// `{"error":{"code":…,"message":…}}`, as the command line prints it and
    /// MCP tools answer it.
    pub fn to_json(&self) -> Value {
        json!({ "error": { "code": self.code, "message": self.message } })
    }
}

impl std::fmt::Display for ApiError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{} ({})", self.message, self.code)
    }
}

impl std::error::Error for ApiError {}

// ----- operations ------------------------------------------------------------------------

/// What a parameter's value is.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    /// A string.
    Str,
    /// A path in the vault: vault-relative or absolute, or (from the
    /// command line and `sunderstone mcp`) `./` and `../` from the working
    /// folder. A request with one says which vault its caller works in.
    Path,
    /// A whole number.
    Int,
    /// A number.
    Num,
    /// true or false; on the command line a flag (`--new-tab`).
    Bool,
    /// A JSON object; on the command line its JSON text.
    Json,
    /// A text, maybe long (a pane's body): on the command line `--<name>
    /// TEXT`, `--file PATH` or `-` (standard input).
    Text,
}

/// A parameter of an operation.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ParamSpec {
    /// Its name in requests and MCP (`new_tab`); the command line's option
    /// is `--new-tab`.
    pub name: &'static str,
    pub kind: Kind,
    pub required: bool,
    /// On the command line an argument (in the order of the parameters)
    /// rather than an option (it may still be given as `--<name>`).
    pub positional: bool,
    pub help: &'static str,
    /// The values it may have (a string's).
    pub values: Option<&'static [&'static str]>,
    /// A bool's option that sets it false (`--unpinned` for `pinned`).
    pub off: Option<&'static str>,
}

impl ParamSpec {
    /// An optional option.
    pub const fn opt(name: &'static str, kind: Kind, help: &'static str) -> ParamSpec {
        ParamSpec { name, kind, required: false, positional: false, help, values: None, off: None }
    }

    /// A required argument.
    pub const fn arg(name: &'static str, kind: Kind, help: &'static str) -> ParamSpec {
        ParamSpec { required: true, positional: true, ..ParamSpec::opt(name, kind, help) }
    }

    pub const fn required(self) -> ParamSpec {
        ParamSpec { required: true, ..self }
    }

    pub const fn optional(self) -> ParamSpec {
        ParamSpec { required: false, ..self }
    }

    pub const fn values(self, values: &'static [&'static str]) -> ParamSpec {
        ParamSpec { values: Some(values), ..self }
    }

    pub const fn off(self, flag: &'static str) -> ParamSpec {
        ParamSpec { off: Some(flag), ..self }
    }

    /// Its option on the command line, without the dashes: `new-tab`.
    pub fn flag(&self) -> String {
        self.name.replace('_', "-")
    }
}

/// An operation of the app.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct OpSpec {
    /// `group.verb`: `pane.pin`. The command line's `sunderstone pane pin`, the
    /// MCP tool `pane_pin`, the bridge's method.
    pub name: &'static str,
    /// What it does, in a line (help, the agents' list of tools).
    pub summary: &'static str,
    /// More for whoever calls it (MCP's description, `sunderstone help`); may be empty.
    pub details: &'static str,
    pub params: &'static [ParamSpec],
    /// It changes nothing.
    pub read_only: bool,
    /// It removes something (a file goes to the Trash).
    pub destructive: bool,
    /// It may be offered over a transport from elsewhere (remote access,
    /// MCP over HTTP: `sunderstone_runtime::remote`): `false` for what only a
    /// local agent run may ask.
    pub remote: bool,
    /// It may wait long, for the user (an approval): an MCP client that
    /// goes away cancels it.
    pub waits: bool,
    /// The result's field `--plain` prints (dotted: `note.abs_path`).
    pub plain: Option<&'static str>,
}

impl OpSpec {
    /// `pane`.
    pub fn group(&self) -> &'static str {
        self.name.split_once('.').map_or(self.name, |(g, _)| g)
    }

    /// `pin`.
    pub fn verb(&self) -> &'static str {
        self.name.split_once('.').map_or("", |(_, v)| v)
    }

    pub fn param(&self, name: &str) -> Option<&'static ParamSpec> {
        self.params.iter().find(|p| p.name == name)
    }

    /// A parameter is a vault path: requests say which vault the caller works in.
    pub fn takes_path(&self) -> bool {
        self.params.iter().any(|p| p.kind == Kind::Path)
    }
}

/// The operation called `name`.
pub fn find(name: &str) -> Option<&'static OpSpec> {
    OPS.iter().find(|o| o.name == name)
}

/// The groups of `ops`, in order.
pub fn groups(ops: &[OpSpec]) -> Vec<&'static str> {
    let mut groups: Vec<&'static str> = Vec::new();
    for op in ops {
        if !groups.contains(&op.group()) {
            groups.push(op.group());
        }
    }
    groups
}

/// `params` checked against `op`: an object (absent or null: none), with
/// every required parameter, each of its kind and among its values, and
/// nothing else. Nulls read as absent and go; a whole number written as
/// `3.0` is `3`.
pub fn check(op: &OpSpec, params: Value) -> Result<Map<String, Value>, ApiError> {
    let mut params = match params {
        Value::Object(m) => m,
        Value::Null => Map::new(),
        _ => return Err(ApiError::invalid(format!("{}: the parameters must be an object", op.name))),
    };
    params.retain(|_, v| !v.is_null());
    if let Some(unknown) = params.keys().find(|k| op.param(k).is_none()) {
        let known: Vec<&str> = op.params.iter().map(|p| p.name).collect();
        let known = if known.is_empty() { "none".to_string() } else { known.join(", ") };
        return Err(ApiError::invalid(format!("{} has no parameter “{unknown}” (it has: {known})", op.name)));
    }
    for p in op.params {
        // 3.0 is 3.
        if p.kind == Kind::Int
            && let Some(n) = params.get(p.name).and_then(Value::as_f64).filter(|n| n.fract() == 0.0 && n.abs() < 9.0e15)
            && !params[p.name].is_i64()
            && !params[p.name].is_u64()
        {
            params.insert(p.name.to_string(), json!(n as i64));
        }
        let Some(v) = params.get(p.name) else {
            if p.required {
                return Err(ApiError::invalid(format!("“{}” is missing", p.name)));
            }
            continue;
        };
        let fits = match p.kind {
            Kind::Str | Kind::Path | Kind::Text => v.is_string(),
            Kind::Int => v.is_i64() || v.is_u64(),
            Kind::Num => v.as_f64().is_some_and(f64::is_finite),
            Kind::Bool => v.is_boolean(),
            Kind::Json => v.is_object(),
        };
        if !fits {
            return Err(ApiError::invalid(format!("“{}” must be {}", p.name, kind_words(p.kind))));
        }
        if let (Some(values), Some(s)) = (p.values, v.as_str())
            && !values.contains(&s)
        {
            return Err(ApiError::invalid(format!("“{}” must be one of {}", p.name, values.join(", "))));
        }
    }
    Ok(params)
}

fn kind_words(kind: Kind) -> &'static str {
    match kind {
        Kind::Str | Kind::Path | Kind::Text => "a string",
        Kind::Int => "a whole number",
        Kind::Num => "a number",
        Kind::Bool => "true or false",
        Kind::Json => "a JSON object",
    }
}

// ----- waiting -----------------------------------------------------------------------------

/// How long `agent.ask --wait` (and `script.run --wait`) waits for its run
/// by default, and at most (seconds).
pub const ASK_WAIT_S: u64 = 600;
pub const ASK_WAIT_MAX_S: u64 = 3600;

/// How long the app may take to answer `op` with `params` beyond an
/// ordinary request, in seconds: `agent.ask` and `script.run` with `wait`
/// wait for their run (`timeout`, else [`ASK_WAIT_S`]). A caller waits
/// that long and a minute more.
pub fn waits_for_s(op: &OpSpec, params: &Map<String, Value>) -> Option<u64> {
    if !matches!(op.name, "agent.ask" | "script.run") || params.get("wait").and_then(Value::as_bool) != Some(true) {
        return None;
    }
    Some(params.get("timeout").and_then(Value::as_u64).unwrap_or(ASK_WAIT_S).min(ASK_WAIT_MAX_S))
}

// ----- approvals -------------------------------------------------------------------------

/// How long an approval waits for the user before it is denied.
pub const APPROVE_TIMEOUT_MS: u64 = 10 * 60 * 1000;

/// What Claude Code reads from its permission prompt tool (`agent.approve`).
pub fn decision(allow: bool, input: &Value, message: &str) -> Value {
    if allow {
        json!({ "behavior": "allow", "updatedInput": input })
    } else {
        json!({ "behavior": "deny", "message": message })
    }
}

// ----- what agents are told ----------------------------------------------------------------

/// A line per operation: `- pane_put: Writes a pane…`.
fn tool_lines(ops: &[OpSpec], filter: mcp::Filter) -> String {
    ops.iter().filter(|o| filter(o)).map(|o| format!("\n- {}: {}.", mcp::tool_name(o), o.summary)).collect()
}

/// The MCP server's `instructions`.
pub fn instructions(filter: mcp::Filter) -> String {
    format!(
        "Sunderstone is the app the user views and edits their notes in (a vault of Markdown files). Do the work in the files; \
use these tools for what files can't tell you or show:{}",
        tool_lines(OPS, filter)
    )
}

/// What an agent run's system prompt adds when it has Sunderstone's tools.
pub fn system_hint() -> String {
    format!(" You have Sunderstone's tools (the MCP server sunderstone):{}", tool_lines(OPS, mcp::all))
}

#[cfg(test)]
mod tests;
