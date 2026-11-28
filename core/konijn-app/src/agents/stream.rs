//! Reading what an agent writes: Claude Code's `--output-format
//! stream-json --verbose` lines, one JSON object per line, turned into
//! [`StreamEvent`]s. Pure, so other runners can be mapped here later.
//!
//! The lines it reads (other types and fields are ignored, and so are lines
//! that aren't JSON objects):
//! * `{"type":"system","subtype":"init","session_id":…,"model":…}`;
//! * `{"type":"assistant","message":{"content":[…]},"parent_tool_use_id":…}`
//!   with `text` blocks (what it says), `thinking` blocks (what it thought,
//!   when thinking is on) and `tool_use` blocks (`id`, `name`, `input`); a
//!   non-null `parent_tool_use_id` marks a subagent's message;
//! * `{"type":"user","message":{"content":[…]}}` with `tool_result` blocks
//!   (`tool_use_id`, `is_error`);
//! * `{"type":"result","subtype":…,"is_error":…,"result":…,"duration_ms":…,
//!   "total_cost_usd":…,"num_turns":…,"session_id":…}`, the last line.

use serde_json::Value;

/// What one line said.
#[derive(Clone, Debug, PartialEq)]
pub enum StreamEvent {
    /// The session began.
    Init { session: Option<String>, model: Option<String> },
    /// Text the agent wrote (`nested`: a subagent's).
    Text { text: String, nested: bool },
    /// What the agent thought before it went on (`nested`: a subagent's).
    Thinking { text: String, nested: bool },
    /// The agent called a tool.
    ToolUse { id: Option<String>, name: String, input: Value, nested: bool },
    /// A tool call's answer: failed or not.
    ToolResult { id: Option<String>, is_error: bool },
    /// The run's outcome.
    Result(Outcome),
}

/// The `result` line.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Outcome {
    /// The final text (absent on some errors).
    pub text: Option<String>,
    pub is_error: bool,
    /// `success`, `error_max_turns`, `error_during_execution`…
    pub subtype: Option<String>,
    pub duration_ms: Option<u64>,
    pub cost_usd: Option<f64>,
    pub turns: Option<u32>,
    pub session: Option<String>,
}

fn text(v: &Value, key: &str) -> Option<String> {
    v.get(key).and_then(Value::as_str).map(str::to_string)
}

/// The events of one line of output (none for lines it doesn't know).
pub fn parse(line: &str) -> Vec<StreamEvent> {
    let line = line.trim();
    if !line.starts_with('{') {
        return Vec::new();
    }
    let Ok(v) = serde_json::from_str::<Value>(line) else { return Vec::new() };
    let nested = v.get("parent_tool_use_id").is_some_and(|p| !p.is_null());
    let blocks = || v.get("message").and_then(|m| m.get("content")).and_then(Value::as_array).into_iter().flatten();
    match v.get("type").and_then(Value::as_str) {
        Some("system") if v.get("subtype").and_then(Value::as_str) == Some("init") => {
            vec![StreamEvent::Init { session: text(&v, "session_id"), model: text(&v, "model") }]
        }
        Some("assistant") => blocks()
            .filter_map(|b| match b.get("type").and_then(Value::as_str)? {
                "text" => {
                    let t = b.get("text").and_then(Value::as_str)?;
                    (!t.trim().is_empty()).then(|| StreamEvent::Text { text: t.to_string(), nested })
                }
                "thinking" => {
                    let t = b.get("thinking").and_then(Value::as_str)?;
                    (!t.trim().is_empty()).then(|| StreamEvent::Thinking { text: t.to_string(), nested })
                }
                "tool_use" => Some(StreamEvent::ToolUse {
                    id: text(b, "id"),
                    name: text(b, "name").unwrap_or_else(|| "Tool".into()),
                    input: b.get("input").cloned().unwrap_or(Value::Null),
                    nested,
                }),
                _ => None,
            })
            .collect(),
        Some("user") => blocks()
            .filter(|b| b.get("type").and_then(Value::as_str) == Some("tool_result"))
            .map(|b| StreamEvent::ToolResult {
                id: text(b, "tool_use_id"),
                is_error: b.get("is_error").and_then(Value::as_bool).unwrap_or(false),
            })
            .collect(),
        Some("result") => vec![StreamEvent::Result(Outcome {
            text: text(&v, "result"),
            is_error: v.get("is_error").and_then(Value::as_bool).unwrap_or(false),
            subtype: text(&v, "subtype"),
            duration_ms: v.get("duration_ms").and_then(Value::as_u64),
            cost_usd: v.get("total_cost_usd").and_then(Value::as_f64).filter(|c| c.is_finite()),
            turns: v.get("num_turns").and_then(Value::as_u64).and_then(|n| u32::try_from(n).ok()),
            session: text(&v, "session_id"),
        })],
        _ => Vec::new(),
    }
}

// ----- tool calls ------------------------------------------------------------------

/// The file a tool call writes, as the tool was given it.
pub fn edited_file(name: &str, input: &Value) -> Option<String> {
    let key = match name {
        "Edit" | "MultiEdit" | "Write" => "file_path",
        "NotebookEdit" => "notebook_path",
        _ => return None,
    };
    text(input, key).filter(|p| !p.trim().is_empty())
}

/// A tool call in one line: what it is (`Edit`, `Bash:`) and what it is
/// about (a path, a command, a pattern), if anything.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Summary {
    pub label: String,
    pub detail: Option<String>,
}

impl Summary {
    /// `Edit daily/…/x.md`, `Bash: git status`.
    pub fn plain(&self) -> String {
        match &self.detail {
            Some(d) => format!("{} {d}", self.label),
            None => self.label.clone(),
        }
    }
}

/// The first line of `s`, at most `max` characters (`…` if cut).
pub fn first_line(s: &str, max: usize) -> String {
    let mut lines = s.trim().lines();
    let line = lines.next().unwrap_or("").trim();
    let more = lines.next().is_some();
    let mut out: String = line.chars().take(max).collect();
    if more || line.chars().count() > max {
        out = out.trim_end().to_string();
        out.push('…');
    }
    out
}

/// A path shortened for a step: relative to `root` (the vault) or `cwd`
/// when inside them, and with more than two parts as `first/…/last`.
pub fn short_path(path: &str, root: &str, cwd: &str) -> String {
    let inside = |dir: &str| {
        let dir = dir.trim_end_matches('/');
        (!dir.is_empty()).then(|| path.strip_prefix(dir).and_then(|r| r.strip_prefix('/'))).flatten()
    };
    let rel = inside(root).or_else(|| inside(cwd)).unwrap_or(path);
    let parts: Vec<&str> = rel.split('/').filter(|p| !p.is_empty()).collect();
    if parts.len() > 2 && !rel.starts_with('/') {
        format!("{}/…/{}", parts[0], parts[parts.len() - 1])
    } else {
        rel.to_string()
    }
}

/// What a tool call says in a run's steps.
pub fn summarize(name: &str, input: &Value, root: &str, cwd: &str) -> Summary {
    let field = |key: &str| text(input, key).filter(|s| !s.trim().is_empty());
    let path = |key: &str| field(key).map(|p| short_path(&p, root, cwd));
    let labeled = |label: &str, detail: Option<String>| Summary { label: label.to_string(), detail };
    match name {
        "Read" | "Edit" | "MultiEdit" | "Write" => labeled(name, path("file_path")),
        "NotebookEdit" | "NotebookRead" => labeled(name, path("notebook_path")),
        "Bash" => labeled("Bash:", field("command").map(|c| first_line(&c, 80))),
        "Grep" | "Glob" => labeled(&format!("{name}:"), field("pattern").map(|c| first_line(&c, 80))),
        "LS" => labeled("LS", path("path")),
        "WebFetch" => labeled("WebFetch:", field("url").map(|c| first_line(&c, 80))),
        "WebSearch" => labeled("WebSearch:", field("query").map(|c| first_line(&c, 80))),
        "Task" | "Agent" => labeled(&format!("{name}:"), field("description").or_else(|| field("prompt")).map(|c| first_line(&c, 80))),
        "TodoWrite" => labeled("Updated the to-do list", None),
        "Skill" => labeled("Skill:", field("skill").or_else(|| field("command")).or_else(|| field("name"))),
        _ => {
            // Another tool (an MCP server's): its name and the first short
            // text it was given.
            let label = match name.strip_prefix("mcp__").and_then(|r| r.split_once("__")) {
                Some((server, tool)) => format!("{server}: {tool}"),
                None => name.to_string(),
            };
            let detail = input
                .as_object()
                .and_then(|o| o.values().find_map(|v| v.as_str().filter(|s| !s.trim().is_empty() && s.chars().count() <= 120)))
                .map(|s| first_line(s, 60));
            Summary { label, detail }
        }
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use serde_json::json;

    /// A Claude Code run as `claude -p … --output-format stream-json
    /// --verbose` writes it (abridged: usage and other fields left out
    /// where the parser ignores them).
    pub const RUN: &str = r#"{"type":"system","subtype":"init","cwd":"/v/job","session_id":"0b6c2f1e-1d2a-4c55-9a43-7f3e2c1d9b10","tools":["Task","Bash","Glob","Grep","Read","Edit","Write","TodoWrite"],"mcp_servers":[],"model":"claude-sonnet-4-5-20250929","permissionMode":"acceptEdits","apiKeySource":"none","claude_code_version":"2.0.37","uuid":"4d1e"}
{"type":"assistant","message":{"model":"claude-sonnet-4-5-20250929","id":"msg_01","type":"message","role":"assistant","content":[{"type":"text","text":"I'll look at today's note first."}],"stop_reason":null,"usage":{"input_tokens":3,"output_tokens":9}},"parent_tool_use_id":null,"session_id":"0b6c2f1e-1d2a-4c55-9a43-7f3e2c1d9b10","uuid":"a1"}
{"type":"assistant","message":{"id":"msg_01","type":"message","role":"assistant","content":[{"type":"tool_use","id":"toolu_01Read","name":"Read","input":{"file_path":"/v/daily/2026-11-23/2026-11-23.md"}}]},"parent_tool_use_id":null,"session_id":"0b6c2f1e-1d2a-4c55-9a43-7f3e2c1d9b10","uuid":"a2"}
{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_01Read","type":"tool_result","content":"     1→# 2026-11-23\n     2→- [ ] call Bob"}]},"parent_tool_use_id":null,"session_id":"0b6c2f1e-1d2a-4c55-9a43-7f3e2c1d9b10","uuid":"u1","tool_use_result":{"type":"text"}}
{"type":"assistant","message":{"id":"msg_02","type":"message","role":"assistant","content":[{"type":"thinking","thinking":"Tick it.","signature":"x"},{"type":"tool_use","id":"toolu_02Edit","name":"Edit","input":{"file_path":"/v/daily/2026-11-23/2026-11-23.md","old_string":"- [ ] call Bob","new_string":"- [x] call Bob"}}]},"parent_tool_use_id":null,"session_id":"0b6c2f1e-1d2a-4c55-9a43-7f3e2c1d9b10","uuid":"a3"}
{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_02Edit","type":"tool_result","content":"The file /v/daily/2026-11-23/2026-11-23.md has been updated."}]},"parent_tool_use_id":null,"session_id":"0b6c2f1e-1d2a-4c55-9a43-7f3e2c1d9b10","uuid":"u2"}
{"type":"assistant","message":{"id":"msg_03","type":"message","role":"assistant","content":[{"type":"tool_use","id":"toolu_03Bash","name":"Bash","input":{"command":"git status --short\ngit diff","description":"Show changes"}}]},"parent_tool_use_id":null,"session_id":"0b6c2f1e-1d2a-4c55-9a43-7f3e2c1d9b10","uuid":"a4"}
{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"Claude requested permissions to use Bash, but you haven't granted it yet.","is_error":true,"tool_use_id":"toolu_03Bash"}]},"parent_tool_use_id":null,"session_id":"0b6c2f1e-1d2a-4c55-9a43-7f3e2c1d9b10","uuid":"u3"}
{"type":"assistant","message":{"id":"msg_04","type":"message","role":"assistant","content":[{"type":"tool_use","id":"toolu_04Write","name":"Write","input":{"file_path":"/v/.konijn/panes/day.md","content":"---\ntitle: Day\n---\n![[2026-11-23#^a1b2]]\n"}}]},"parent_tool_use_id":null,"session_id":"0b6c2f1e-1d2a-4c55-9a43-7f3e2c1d9b10","uuid":"a5"}
{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_04Write","type":"tool_result","content":"File created successfully at: /v/.konijn/panes/day.md"}]},"parent_tool_use_id":null,"session_id":"0b6c2f1e-1d2a-4c55-9a43-7f3e2c1d9b10","uuid":"u4"}
{"type":"assistant","message":{"id":"msg_05","type":"message","role":"assistant","content":[{"type":"text","text":"Ticked “call Bob” and made a day pane."}]},"parent_tool_use_id":null,"session_id":"0b6c2f1e-1d2a-4c55-9a43-7f3e2c1d9b10","uuid":"a6"}
{"type":"result","subtype":"success","is_error":false,"duration_ms":12345,"duration_api_ms":11020,"num_turns":6,"result":"Ticked “call Bob” and made a day pane.","session_id":"0b6c2f1e-1d2a-4c55-9a43-7f3e2c1d9b10","total_cost_usd":0.0421,"usage":{"input_tokens":20,"output_tokens":300},"permission_denials":[{"tool_name":"Bash","tool_use_id":"toolu_03Bash","tool_input":{"command":"git status --short"}}],"uuid":"r1"}"#;

    #[test]
    fn a_claude_code_run_reads_as_events() {
        let events: Vec<StreamEvent> = RUN.lines().flat_map(parse).collect();
        let session = Some("0b6c2f1e-1d2a-4c55-9a43-7f3e2c1d9b10".to_string());
        assert_eq!(events[0], StreamEvent::Init { session: session.clone(), model: Some("claude-sonnet-4-5-20250929".into()) });
        assert_eq!(events[1], StreamEvent::Text { text: "I'll look at today's note first.".into(), nested: false });
        assert!(matches!(&events[2], StreamEvent::ToolUse { id: Some(id), name, nested: false, .. } if id == "toolu_01Read" && name == "Read"));
        assert_eq!(events[3], StreamEvent::ToolResult { id: Some("toolu_01Read".into()), is_error: false });
        // A thinking block is what it thought, before the call it made.
        assert_eq!(events[4], StreamEvent::Thinking { text: "Tick it.".into(), nested: false });
        let StreamEvent::ToolUse { name, input, .. } = &events[5] else { panic!("{:?}", events[5]) };
        assert_eq!((name.as_str(), edited_file(name, input).as_deref()), ("Edit", Some("/v/daily/2026-11-23/2026-11-23.md")));
        assert_eq!(events[8], StreamEvent::ToolResult { id: Some("toolu_03Bash".into()), is_error: true });
        let StreamEvent::Result(outcome) = events.last().unwrap() else { panic!() };
        assert_eq!(
            *outcome,
            Outcome {
                text: Some("Ticked “call Bob” and made a day pane.".into()),
                is_error: false,
                subtype: Some("success".into()),
                duration_ms: Some(12345),
                cost_usd: Some(0.0421),
                turns: Some(6),
                session,
            }
        );
        assert_eq!(events.len(), 13);
    }

    #[test]
    fn errors_and_lines_it_doesnt_know() {
        let max = r#"{"type":"result","subtype":"error_max_turns","is_error":true,"duration_ms":900,"num_turns":10,"session_id":"s","total_cost_usd":0.5}"#;
        let [StreamEvent::Result(o)]: [StreamEvent; 1] = parse(max).try_into().unwrap() else { panic!() };
        assert!(o.is_error && o.text.is_none());
        assert_eq!(o.subtype.as_deref(), Some("error_max_turns"));
        let api = r#"{"type":"result","subtype":"success","is_error":true,"result":"API Error: 529 Overloaded","duration_ms":1,"num_turns":1}"#;
        let [StreamEvent::Result(o)]: [StreamEvent; 1] = parse(api).try_into().unwrap() else { panic!() };
        assert_eq!((o.is_error, o.text.as_deref(), o.cost_usd), (true, Some("API Error: 529 Overloaded"), None));
        for line in [
            "",
            "Welcome to Claude Code",
            "{not json",
            "[1, 2]",
            r#"{"type":"system","subtype":"compact_boundary"}"#,
            r#"{"type":"stream_event","event":{}}"#,
            r#"{"type":"user","message":{"role":"user","content":"a prompt"}}"#,
            r#"{"type":"assistant","message":{"content":[{"type":"text","text":"  "}]}}"#,
        ] {
            assert_eq!(parse(line), [], "{line}");
        }
        // A subagent's message.
        let sub = r#"{"type":"assistant","message":{"content":[{"type":"text","text":"Searching"},{"type":"tool_use","id":"t9","name":"Grep","input":{"pattern":"TODO"}}]},"parent_tool_use_id":"toolu_task"}"#;
        let events = parse(sub);
        assert_eq!(events[0], StreamEvent::Text { text: "Searching".into(), nested: true });
        assert!(matches!(&events[1], StreamEvent::ToolUse { nested: true, .. }));
    }

    #[test]
    fn tool_calls_in_one_line() {
        let s = |name: &str, input: Value| summarize(name, &input, "/v", "/v/job").plain();
        assert_eq!(s("Edit", json!({"file_path": "/v/daily/2026-11-23/x.md"})), "Edit daily/…/x.md");
        assert_eq!(s("Read", json!({"file_path": "/v/job/Spec.md"})), "Read job/Spec.md");
        assert_eq!(s("Write", json!({"file_path": "/elsewhere/a/b/c.md"})), "Write /elsewhere/a/b/c.md");
        assert_eq!(s("Bash", json!({"command": "git status\ngit diff"})), "Bash: git status…");
        assert_eq!(s("Grep", json!({"pattern": "TODO", "path": "/v"})), "Grep: TODO");
        assert_eq!(s("Task", json!({"description": "Find stale notes", "prompt": "…"})), "Task: Find stale notes");
        assert_eq!(s("TodoWrite", json!({"todos": []})), "Updated the to-do list");
        assert_eq!(s("mcp__konijn__open_note", json!({"path": "job/Spec.md", "n": 3})), "konijn: open_note job/Spec.md");
        assert_eq!(s("Mystery", Value::Null), "Mystery");
        assert_eq!(first_line(&"x".repeat(90), 80).chars().count(), 81);
        assert_eq!(short_path("/v/job/a.md", "/v", "/v/job"), "job/a.md");
        assert_eq!(short_path("notes/a.md", "/v", "/v/job"), "notes/a.md");
        assert_eq!(edited_file("Read", &json!({"file_path": "/v/a.md"})), None);
        assert_eq!(edited_file("NotebookEdit", &json!({"notebook_path": "/v/n.ipynb"})).as_deref(), Some("/v/n.ipynb"));
    }
}
