//! `konijn mcp` in process, without the app: the handshake, the tools'
//! schemas, protocol errors, tool errors, and panes written on the files.

use std::io::{Cursor, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use konijn_cli::{Env, mcp};
use parking_lot::Mutex;
use serde_json::{Value, json};

#[derive(Clone, Default)]
struct Sink(Arc<Mutex<Vec<u8>>>);

impl Write for Sink {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.0.lock().extend_from_slice(buf);
        Ok(buf.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

/// Serves `messages` (one per line; strings go as they are) and returns
/// the answers, by id (notifications get none).
fn session(env: Env, messages: &[Value]) -> Vec<Value> {
    let input: String = messages.iter().map(|m| format!("{}\n", m.as_str().map(str::to_string).unwrap_or_else(|| m.to_string()))).collect();
    let sink = Sink::default();
    mcp::serve(env, Cursor::new(input.into_bytes()), sink.clone());
    let out = String::from_utf8(sink.0.lock().clone()).unwrap();
    let mut answers: Vec<Value> = out.lines().map(|l| serde_json::from_str(l).unwrap_or_else(|e| panic!("{l}: {e}"))).collect();
    // Tool calls answer as they finish: in id order for the tests.
    answers.sort_by_key(|a| a["id"].as_i64().unwrap_or(-1));
    answers
}

fn request(id: i64, method: &str, params: Value) -> Value {
    json!({ "jsonrpc": "2.0", "id": id, "method": method, "params": params })
}

fn call(id: i64, name: &str, arguments: Value) -> Value {
    request(id, "tools/call", json!({ "name": name, "arguments": arguments }))
}

/// No app (a socket nobody listens on), and a vault of files.
struct Offline {
    _tmp: tempfile::TempDir,
    vault: PathBuf,
    env: Env,
}

fn offline() -> Offline {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().canonicalize().unwrap();
    let vault = root.join("Notes");
    std::fs::create_dir_all(vault.join(".obsidian")).unwrap();
    std::fs::create_dir_all(vault.join("job")).unwrap();
    std::fs::write(vault.join("job/Spec.md"), "Spec\n").unwrap();
    let env = Env { socket: root.join("nobody.sock"), vault: Some(vault.clone()), cwd: vault.join("job"), ..Env::default() };
    Offline { _tmp: tmp, vault, env }
}

fn text_of(answer: &Value) -> Value {
    let text = answer["result"]["content"][0]["text"].as_str().unwrap_or_else(|| panic!("no text: {answer}"));
    serde_json::from_str(text).unwrap_or_else(|_| json!(text))
}

#[test]
fn the_handshake_negotiates_a_version() {
    let o = offline();
    let answers = session(
        o.env.clone(),
        &[
            request(1, "initialize", json!({ "protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": { "name": "claude-code", "version": "2.0" } })),
            json!({ "jsonrpc": "2.0", "method": "notifications/initialized" }),
            request(2, "ping", json!({})),
            request(3, "initialize", json!({ "protocolVersion": "2024-11-05" })),
            request(4, "initialize", json!({ "protocolVersion": "2099-01-01" })),
            request(5, "initialize", json!({})),
        ],
    );
    assert_eq!(answers.len(), 5, "the notification gets no answer: {answers:?}");
    let init = &answers[0];
    assert_eq!(init["jsonrpc"], "2.0");
    assert_eq!(init["result"]["protocolVersion"], "2025-06-18");
    assert_eq!(init["result"]["capabilities"], json!({ "tools": { "listChanged": false } }));
    assert_eq!(init["result"]["serverInfo"]["name"], "konijn");
    assert!(init["result"]["instructions"].as_str().unwrap().contains("ui_state"));
    assert_eq!(answers[1], json!({ "jsonrpc": "2.0", "id": 2, "result": {} }));
    assert_eq!(answers[2]["result"]["protocolVersion"], "2024-11-05");
    assert_eq!(answers[3]["result"]["protocolVersion"], mcp::LATEST);
    assert_eq!(answers[4]["result"]["protocolVersion"], mcp::LATEST);
}

#[test]
fn tools_list_has_every_tool_with_its_schema() {
    let o = offline();
    let answers = session(o.env.clone(), &[request(1, "tools/list", json!({}))]);
    let tools = answers[0]["result"]["tools"].as_array().unwrap();
    let names: Vec<&str> = tools.iter().map(|t| t["name"].as_str().unwrap()).collect();
    assert_eq!(
        names,
        ["ui_state", "ui_open", "ui_reveal", "ui_notify", "panes_list", "panes_put", "panes_remove", "panes_pin", "approve", "blocks_get", "blocks_add", "blocks_convert", "refs"]
    );
    for t in tools {
        assert_eq!(t["inputSchema"]["type"], "object", "{t}");
        assert!(!t["description"].as_str().unwrap().is_empty());
    }
    let put = &tools[5]["inputSchema"];
    assert_eq!(put["required"], json!(["name", "body"]));
    assert_eq!(put["properties"]["pinned"]["type"], "boolean");
    assert_eq!(tools[8]["inputSchema"]["required"], json!(["tool_name", "input"]));
    assert_eq!(tools[0]["annotations"]["readOnlyHint"], true);
    assert_eq!(tools[6]["annotations"]["destructiveHint"], true);
}

#[test]
fn protocol_errors() {
    let o = offline();
    let answers = session(
        o.env.clone(),
        &[
            json!("{ not json"),
            json!("[1, 2]"),
            request(1, "resources/list", json!({})),
            call(2, "dance", json!({})),
            request(3, "tools/call", json!({})),
            json!({ "jsonrpc": "2.0", "id": 4 }),
            // A string id comes back as it was.
            json!({ "jsonrpc": "2.0", "id": "x", "method": "ping" }),
        ],
    );
    let by_id = |id: Value| answers.iter().find(|a| a["id"] == id).cloned().unwrap_or_else(|| panic!("no answer {id}: {answers:?}"));
    let nulls: Vec<i64> = answers.iter().filter(|a| a["id"].is_null()).map(|a| a["error"]["code"].as_i64().unwrap()).collect();
    assert_eq!(nulls, [-32700, -32600]);
    assert_eq!(by_id(json!(1))["error"]["code"], -32601);
    assert_eq!(by_id(json!(2))["error"]["code"], -32602);
    assert!(by_id(json!(2))["error"]["message"].as_str().unwrap().contains("dance"));
    assert_eq!(by_id(json!(3))["error"]["code"], -32602);
    assert_eq!(by_id(json!(4))["error"]["code"], -32600);
    assert_eq!(by_id(json!("x"))["result"], json!({}));
}

#[test]
fn without_the_app_ui_tools_fail_and_approvals_are_denied() {
    let o = offline();
    let answers = session(
        o.env.clone(),
        &[
            call(1, "ui_state", json!({})),
            call(2, "ui_notify", json!({ "text": "hi" })),
            call(3, "approve", json!({ "tool_name": "Bash", "input": { "command": "ls" }, "tool_use_id": "t1" })),
            call(4, "approve", json!({ "input": {} })),
        ],
    );
    for a in &answers[..2] {
        assert_eq!(a["result"]["isError"], true, "{a}");
        assert!(a["result"]["content"][0]["text"].as_str().unwrap().contains("isn’t running"));
    }
    // What Claude Code reads: compact JSON text, a denial.
    assert_eq!(answers[2]["result"]["isError"], false);
    let text = answers[2]["result"]["content"][0]["text"].as_str().unwrap();
    assert!(text.starts_with(r#"{"behavior":"deny","message":"#), "{text}");
    assert_eq!(text_of(&answers[3])["behavior"], "deny");
}

fn read(vault: &Path, rel: &str) -> String {
    std::fs::read_to_string(vault.join(rel)).unwrap_or_else(|e| panic!("{rel}: {e}"))
}

#[test]
fn without_the_app_panes_are_written_on_the_files() {
    let o = offline();
    let answers = session(
        o.env.clone(),
        &[
            call(1, "panes_put", json!({ "name": "Today", "body": "# Today\n![[Spec]]\n", "title": "Day: 1", "icon": "sun.max" })),
            // `./` is the working folder (job).
            call(2, "panes_put", json!({ "name": "Job", "body": "Job pane", "folder": "." })),
        ],
    );
    let put = text_of(&answers[0]);
    assert_eq!(put["path"], ".konijn/panes/Today.md");
    assert_eq!((put["created"].clone(), put["via"].clone()), (json!(true), json!("files")));
    assert_eq!(read(&o.vault, ".konijn/panes/Today.md"), "---\ntitle: \"Day: 1\"\nicon: sun.max\n---\n# Today\n![[Spec]]\n");
    assert_eq!(text_of(&answers[1])["path"], "job/.konijn/panes/Job.md");
    assert_eq!(read(&o.vault, "job/.konijn/panes/Job.md"), "Job pane\n");

    // Calls run side by side: what depends on another goes in a session after it.
    let answers = session(
        o.env.clone(),
        &[
            call(1, "panes_pin", json!({ "pane": "Today" })),
            call(2, "panes_put", json!({ "name": "../x", "body": "x" })),
            call(3, "panes_pin", json!({ "pane": "nope" })),
        ],
    );
    assert_eq!(text_of(&answers[0])["pinned"], true);
    assert!(read(&o.vault, ".konijn/panes/Today.md").contains("pinned: true\norder: 1\n"));
    assert_eq!(answers[1]["result"]["isError"], true);
    assert_eq!(answers[2]["result"]["isError"], true);
    let answers = session(o.env.clone(), &[call(1, "panes_pin", json!({ "pane": "Job" }))]);
    assert!(read(&o.vault, "job/.konijn/panes/Job.md").contains("pinned: true\norder: 2\n"), "pinned last");
    assert_eq!(text_of(&answers[0])["via"], "files");
    let answers = session(o.env.clone(), &[call(1, "panes_list", json!({}))]);
    let list = text_of(&answers[0]);
    let panes = list["panes"].as_array().unwrap();
    assert_eq!(panes.len(), 2);
    let today = panes.iter().find(|p| p["name"] == "Today").unwrap();
    assert_eq!((today["title"].clone(), today["pinned"].clone(), today["icon"].clone(), today["folder"].clone()), (json!("Day: 1"), json!(true), json!("sun.max"), json!("")));

    // A new body keeps the pin; removing deletes the file here (tests).
    let answers = session(
        o.env.clone(),
        &[call(1, "panes_put", json!({ "name": "Today", "body": "New" })), call(2, "panes_remove", json!({ "pane": "Job", "folder": "job" }))],
    );
    assert_eq!(text_of(&answers[0])["changed"], true);
    assert!(read(&o.vault, ".konijn/panes/Today.md").ends_with("pinned: true\norder: 1\n---\nNew\n"));
    assert_eq!(text_of(&answers[1])["removed"], true);
    assert!(!o.vault.join("job/.konijn/panes/Job.md").exists());

    // No vault known and no app: the reason, as an error.
    let env = Env { vault: None, ..o.env.clone() };
    let answers = session(env, &[call(1, "panes_list", json!({}))]);
    assert_eq!(answers[0]["result"]["isError"], true);
}
