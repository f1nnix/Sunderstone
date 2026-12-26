//! The registry, the command line read by it, its help, and MCP over it
//! with a stand-in [`Caller`].

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde_json::{Value, json};

use crate::cli::{Command, Parsed, TextFrom, TextInput, help, help_in, parse, parse_in, plain_text, synopsis};
use crate::mcp::{self, ALIASES, Cancel, Caller, McpServer, serve_lines, tool_name, tools_list};
use crate::*;

// ----- the registry ------------------------------------------------------------------------

#[test]
fn names_are_unique_and_well_formed() {
    let mut names = std::collections::HashSet::new();
    let mut tools = std::collections::HashSet::new();
    for op in OPS {
        assert!(names.insert(op.name), "{} twice", op.name);
        assert!(tools.insert(tool_name(op)), "{} twice as a tool", op.name);
        let (group, verb) = op.name.split_once('.').unwrap_or_else(|| panic!("{}: group.verb", op.name));
        assert!(!group.is_empty() && !verb.is_empty() && !verb.contains('.'), "{}", op.name);
        assert!(op.name.chars().all(|c| c.is_ascii_lowercase() || c == '.' || c == '_'), "{}", op.name);
        assert!(!op.summary.is_empty() && !op.summary.ends_with('.'), "{}: a summary, without a full stop", op.name);
        let mut params = std::collections::HashSet::new();
        let mut optional_positional = false;
        for p in op.params {
            assert!(params.insert(p.name), "{}: {} twice", op.name, p.name);
            assert!(!p.help.is_empty(), "{}: {}", op.name, p.name);
            assert!(p.name != "file" && p.name != "plain" && p.name != "help", "{}: {} is the command line's", op.name, p.name);
            assert!(p.off.is_none() || p.kind == Kind::Bool, "{}: only a bool has an off flag", op.name);
            if p.positional {
                assert!(p.required || p.positional, "{}", op.name);
                assert!(!(optional_positional && p.required), "{}: a required argument after an optional one", op.name);
                optional_positional |= !p.required;
            }
        }
        assert!(op.params.iter().filter(|p| p.kind == Kind::Text).count() <= 1, "{}: one text at most", op.name);
        assert!(!(op.read_only && op.destructive), "{}", op.name);
    }
    for (alias, op) in ALIASES {
        assert!(find(op).is_some(), "{alias} is {op}");
        assert!(!tools.contains(*alias), "{alias} is a tool already");
    }
    assert!(find("pane.pin").is_some() && find("nope").is_none());
    assert_eq!(find("pane.close").map(|o| (o.group(), o.verb())), Some(("pane", "close")));
}

#[test]
fn runs_waited_for_get_their_time() {
    let params = |v: Value| v.as_object().unwrap().clone();
    for name in ["agent.ask", "script.run"] {
        let op = find(name).unwrap();
        assert_eq!(waits_for_s(op, &params(json!({ "wait": true }))), Some(ASK_WAIT_S), "{name}");
        assert_eq!(waits_for_s(op, &params(json!({ "wait": true, "timeout": 5 }))), Some(5), "{name}");
        assert_eq!(waits_for_s(op, &params(json!({ "wait": true, "timeout": 99999 }))), Some(ASK_WAIT_MAX_S), "{name}");
        assert_eq!(waits_for_s(op, &params(json!({}))), None, "{name}");
        assert!(!op.remote, "{name} is a local agent's or script's");
    }
    assert_eq!(waits_for_s(find("app.state").unwrap(), &params(json!({ "wait": true }))), None);
    assert!(find("script.list").unwrap().read_only && find("script.list").unwrap().remote);
}

#[test]
fn parameters_are_checked_by_their_kinds() {
    let put = find("pane.put").unwrap();
    let ok = check(put, json!({ "name": "Today", "body": "x", "pinned": true, "order": 2.5, "folder": null })).unwrap();
    assert_eq!(Value::Object(ok), json!({ "name": "Today", "body": "x", "pinned": true, "order": 2.5 }), "nulls go");
    let code = |op: &str, params: Value| check(find(op).unwrap(), params).unwrap_err();
    assert!(code("pane.put", json!({ "name": "x" })).message.contains("“body” is missing"));
    assert!(code("pane.put", json!({ "name": "x", "body": "b", "pinned": "yes" })).message.contains("true or false"));
    assert!(code("pane.put", json!({ "name": "x", "body": "b", "nope": 1 })).message.contains("no parameter “nope”"));
    assert_eq!(code("pane.put", json!([1])).code, INVALID_PARAMS);
    assert_eq!(check(find("note.open").unwrap(), json!({ "path": "a", "line": 3.0 })).unwrap()["line"], json!(3));
    assert!(code("note.open", json!({ "path": "a", "line": 2.5 })).message.contains("whole number"));
    assert!(code("agent.approve", json!({ "tool_name": "Bash", "input": "ls" })).message.contains("JSON object"));
    assert!(check(find("app.state").unwrap(), Value::Null).unwrap().is_empty());
    assert!(code("app.state", json!({ "x": 1 })).message.contains("(it has: none)"));
}

#[test]
fn errors_print_as_json() {
    let e = ApiError::new(NOT_RUNNING, "Sunderstone isn’t running");
    assert_eq!(e.to_json(), json!({ "error": { "code": -32003, "message": "Sunderstone isn’t running" } }));
    assert_eq!(e.to_string(), "Sunderstone isn’t running (-32003)");
    assert_eq!(decision(true, &json!({ "a": 1 }), ""), json!({ "behavior": "allow", "updatedInput": { "a": 1 } }));
    assert_eq!(decision(false, &json!({}), "no"), json!({ "behavior": "deny", "message": "no" }));
}

#[test]
fn agents_are_told_of_every_tool() {
    let hint = system_hint();
    let all = instructions(mcp::all);
    for op in OPS {
        let line = format!("\n- {}: {}.", tool_name(op), op.summary);
        assert!(hint.contains(&line) && all.contains(&line), "{}", op.name);
    }
    assert!(!instructions(mcp::remote).contains("agent_approve"), "not offered from elsewhere");
}

// ----- the command line ---------------------------------------------------------------------

fn words(line: &str) -> Vec<String> {
    line.split(' ').filter(|w| !w.is_empty()).map(String::from).collect()
}

fn op(line: &str) -> Parsed {
    match parse(&words(line)) {
        Ok(Command::Op(p)) => p,
        other => panic!("{line}: {other:?}"),
    }
}

fn params(line: &str) -> (&'static str, Value) {
    let p = op(line);
    (p.op.name, Value::Object(p.params))
}

fn refused(line: &str) -> String {
    match parse(&words(line)) {
        Err(u) => u.message,
        Ok(c) => panic!("{line} parsed: {c:?}"),
    }
}

#[test]
fn command_lines_become_operations() {
    assert_eq!(params("app state"), ("app.state", json!({})));
    assert_eq!(params("app.state"), ("app.state", json!({})), "the dotted name too");
    assert_eq!(params("note open job/Spec.md --line 12 --new-tab"), ("note.open", json!({ "path": "job/Spec.md", "line": 12, "new_tab": true })));
    assert_eq!(params("note open --line=3 ./Spec.md --new_tab=false"), ("note.open", json!({ "path": "./Spec.md", "line": 3, "new_tab": false })));
    assert_eq!(params("sidebar reveal a.md --finder"), ("sidebar.reveal", json!({ "path": "a.md", "finder": true })));
    assert_eq!(params("app notify Done --title=Weekly"), ("app.notify", json!({ "text": "Done", "title": "Weekly" })));
    assert_eq!(params("app notify -5"), ("app.notify", json!({ "text": "-5" })), "a dash and more is an argument");
    assert_eq!(params("app notify -- --title"), ("app.notify", json!({ "text": "--title" })));
    assert_eq!(params("pane list --folder job"), ("pane.list", json!({ "folder": "job" })));
    assert_eq!(
        params("pane put Today --body hi --pinned --order -2.5 --icon sun.max --folder job"),
        ("pane.put", json!({ "name": "Today", "body": "hi", "pinned": true, "order": -2.5, "icon": "sun.max", "folder": "job" }))
    );
    assert_eq!(params("pane put Today --body=hi --unpinned"), ("pane.put", json!({ "name": "Today", "body": "hi", "pinned": false })));
    assert_eq!(params("pane pin Today"), ("pane.pin", json!({ "pane": "Today" })));
    assert_eq!(params("pane unpin Today --folder job"), ("pane.unpin", json!({ "pane": "Today", "folder": "job" })));
    assert_eq!(params("pane close job/.sunderstone/panes/x.md"), ("pane.close", json!({ "pane": "job/.sunderstone/panes/x.md" })));
    let args: Vec<String> = ["agent", "approve", "Bash", r#"{"command":"ls -l"}"#, "--tool-use-id", "t1"].map(String::from).to_vec();
    let Ok(Command::Op(p)) = parse(&args) else { panic!() };
    assert_eq!(Value::Object(p.params), json!({ "tool_name": "Bash", "input": { "command": "ls -l" }, "tool_use_id": "t1" }));
    assert_eq!(params("agent approve --tool-name Bash"), ("agent.approve", json!({ "tool_name": "Bash" })), "an argument as an option");
}

#[test]
fn texts_come_from_an_option_a_file_or_standard_input() {
    let p = op("pane put Today --file notes/day.md");
    assert_eq!(p.text, Some(TextInput { param: "body", from: TextFrom::File("notes/day.md".into()) }));
    assert!(!p.params.contains_key("body"));
    for line in ["pane put Today -", "pane put - Today", "pane put Today --body -", "pane put Today --file -", "pane put Today --file=-"] {
        assert_eq!(op(line).text, Some(TextInput { param: "body", from: TextFrom::Stdin }), "{line}");
    }
    assert_eq!(op("pane put Today --body text").text, None);
    assert!(refused("pane put Today").contains("--body is missing (--body TEXT, --file PATH, or - for standard input)"));
    assert!(refused("pane put Today --body x --file y").contains("given twice"));
    assert!(refused("pane put Today - -").contains("given twice"));
    assert!(refused("pane put Today --file").contains("--file needs a path"));
    // Without a text, `-` is an argument like any other.
    assert_eq!(params("app notify -"), ("app.notify", json!({ "text": "-" })));
    assert!(refused("app notify hi --file x").contains("unknown option --file"));
}

#[test]
fn wrong_command_lines_say_why() {
    assert!(refused("").contains("which command"));
    assert!(refused("dance").contains("no command “dance”"));
    let u = parse(&words("pane dance")).unwrap_err();
    assert!(u.message.contains("no command “pane dance” (pane: list, put, add, pin, unpin, move, show, close)"), "{}", u.message);
    assert_eq!(u.group, Some("pane"));
    assert!(refused("pane").contains("pane what? (list, put, add, pin, unpin, move, show, close)"));
    assert!(refused("note open").contains("<path> is missing"));
    assert!(refused("note open a.md --line x").contains("--line x: not a whole number"));
    assert!(refused("pane put x --body b --order first").contains("not a number"));
    assert!(refused("app state --verbose").contains("unknown option --verbose"));
    assert!(refused("pane put Today --body x --pinned --unpinned").contains("given twice"));
    assert!(refused("pane put Today --body x --unpinned=yes").contains("takes no value"));
    assert!(refused("sidebar reveal a --finder=maybe").contains("true or false"));
    assert!(refused("agent approve Bash {nope").contains("isn’t JSON"));
    assert!(refused("agent approve Bash [1]").contains("a JSON object"));
    assert!(refused("note open a b").contains("unexpected “b”"));
    assert!(refused("note open a --title").contains("unknown option --title"));
    assert!(refused("note open a --line").contains("--line needs a value"));
    assert!(refused("app notify hi --plain").contains("no --plain"));
    assert!(refused("mcp now").contains("takes nothing more"));
}

#[test]
fn help_version_mcp_and_plain() {
    assert_eq!(parse(&words("help")), Ok(Command::Help(None)));
    assert_eq!(parse(&words("--help")), Ok(Command::Help(None)));
    assert_eq!(parse(&words("help pane")), Ok(Command::Help(Some("pane".into()))));
    assert_eq!(parse(&words("pane --help")), Ok(Command::Help(Some("pane".into()))));
    assert_eq!(parse(&words("pane put -h")), Ok(Command::Help(Some("pane".into()))));
    assert_eq!(parse(&words("version")), Ok(Command::Version));
    assert_eq!(parse(&words("mcp")), Ok(Command::Mcp));
    assert!(op("app state --plain").plain);
    assert!(!op("app state").plain);
    let state = json!({ "note": { "abs_path": "/v/a.md", "line": 3 }, "text": "line\n", "list": [1] });
    assert_eq!(plain_text(&state, "note.abs_path"), "/v/a.md\n");
    assert_eq!(plain_text(&state, "text"), "line\n", "a text as it is");
    assert_eq!(plain_text(&state, "note.line"), "3\n");
    assert_eq!(plain_text(&json!({ "note": null }), "note.abs_path"), "");
    assert_eq!(plain_text(&state, "list"), "[\n  1\n]\n");
}

#[test]
fn help_lists_every_operation() {
    let all = help(None).unwrap();
    for op in OPS {
        assert!(all.contains(&format!("sunderstone {}\n", synopsis(op))), "{}", op.name);
        assert!(all.contains(op.summary), "{}", op.name);
        let group = help(Some(op.group())).unwrap();
        assert!(group.contains(&synopsis(op)) && group.contains(op.details), "{}", op.name);
        for p in op.params {
            assert!(group.contains(p.help), "{}: {}", op.name, p.name);
        }
        assert_eq!(help(Some(op.name)), Some(group), "an operation's group");
    }
    assert_eq!(help(Some("dance")), None);
    assert_eq!(
        synopsis(find("pane.put").unwrap()),
        "pane put <name> (--body TEXT | --file PATH | -) [--title TITLE] [--pinned | --unpinned] [--order N] [--icon ICON] [--folder FOLDER] [--plain]"
    );
    assert_eq!(synopsis(find("agent.approve").unwrap()), "agent approve <tool_name> [<input>] [--tool-use-id ID] [--plain]");
    assert_eq!(synopsis(find("app.notify").unwrap()), "app notify <text> [--title TITLE]");
}

// A registry of its own: enums, texts as arguments, ints.
static TEST_OPS: &[OpSpec] = &[OpSpec {
    name: "pane.move",
    summary: "Moves a pane",
    details: "",
    params: &[
        ParamSpec::arg("pane", Kind::Path, "The pane."),
        ParamSpec::arg("side", Kind::Str, "Where.").values(&["left", "right"]),
        ParamSpec::arg("note", Kind::Text, "A note.").optional(),
        ParamSpec::opt("times", Kind::Int, "How often."),
    ],
    read_only: false,
    destructive: false,
    remote: true,
    waits: false,
    plain: None,
}];

#[test]
fn values_and_texts_as_arguments() {
    let parsed = |line: &str| match parse_in(TEST_OPS, &words(line)) {
        Ok(Command::Op(p)) => p,
        other => panic!("{line}: {other:?}"),
    };
    let p = parsed("pane move Today left Hello --times 2");
    assert_eq!(Value::Object(p.params), json!({ "pane": "Today", "side": "left", "note": "Hello", "times": 2 }));
    assert_eq!(parsed("pane move Today right -").text, Some(TextInput { param: "note", from: TextFrom::Stdin }));
    assert_eq!(parsed("pane move Today right --file n.md").text, Some(TextInput { param: "note", from: TextFrom::File("n.md".into()) }));
    let up = parse_in(TEST_OPS, &words("pane move Today up")).unwrap_err();
    assert!(up.message.contains("<side> up: one of left, right"), "{}", up.message);
    assert_eq!(synopsis(&TEST_OPS[0]), "pane move <pane> <side> [<note>|-] [--times N]");
    assert!(help_in(TEST_OPS, Some("pane")).unwrap().contains("<side>: Where."));
}

// ----- MCP --------------------------------------------------------------------------------

#[test]
fn tools_mirror_the_operations() {
    let list = tools_list(mcp::all);
    let tools = list["tools"].as_array().unwrap();
    assert_eq!(tools.len(), OPS.len() + ALIASES.len());
    for (op, t) in OPS.iter().zip(tools) {
        assert_eq!(t["name"], tool_name(op));
        let schema = &t["inputSchema"];
        assert_eq!(schema["type"], "object");
        assert_eq!(schema["additionalProperties"], false);
        assert_eq!(schema["properties"].as_object().unwrap().len(), op.params.len(), "{}", op.name);
        let required: Vec<&str> = op.params.iter().filter(|p| p.required).map(|p| p.name).collect();
        assert_eq!(schema["required"], json!(required), "{}", op.name);
        assert_eq!(t["annotations"]["readOnlyHint"], op.read_only);
        assert_eq!(t["annotations"]["destructiveHint"], op.destructive);
        assert!(t["description"].as_str().unwrap().starts_with(op.summary));
    }
    let put = tools.iter().find(|t| t["name"] == "pane_put").unwrap();
    assert_eq!(put["inputSchema"]["properties"]["pinned"]["type"], "boolean");
    assert_eq!(put["inputSchema"]["properties"]["order"]["type"], "number");
    assert_eq!(put["inputSchema"]["properties"]["body"]["type"], "string");
    let approve = tools.iter().find(|t| t["name"] == "approve").unwrap();
    assert!(approve["description"].as_str().unwrap().starts_with("The old name of agent_approve"));
    assert_eq!(approve["inputSchema"], tools.iter().find(|t| t["name"] == "agent_approve").unwrap()["inputSchema"]);
    assert_eq!(approve["inputSchema"]["properties"]["input"]["type"], "object");
    // From elsewhere: no approvals.
    let remote = tools_list(mcp::remote);
    let names: Vec<&str> = remote["tools"].as_array().unwrap().iter().map(|t| t["name"].as_str().unwrap()).collect();
    assert!(!names.contains(&"agent_approve") && !names.contains(&"approve") && names.contains(&"pane_put"));
    assert_eq!(mcp::tool_op("approve", mcp::all).map(|o| o.name), Some("agent.approve"));
    assert_eq!(mcp::tool_op("approve", mcp::remote), None);
    // Enums in the schema.
    assert_eq!(mcp::input_schema(&TEST_OPS[0])["properties"]["side"]["enum"], json!(["left", "right"]));
}

/// Answers as told; records what it was asked; `agent.approve` waits
/// until cancelled.
#[derive(Default)]
struct Fake {
    asked: Mutex<Vec<(String, Value)>>,
    waiting: AtomicUsize,
}

impl Caller for Fake {
    fn call(&self, op: &str, params: Value, cancel: &Cancel) -> Result<Value, ApiError> {
        self.asked.lock().unwrap().push((op.to_string(), params.clone()));
        match op {
            "app.state" => Ok(json!({ "vault": { "root": "/v" } })),
            "agent.approve" => {
                self.waiting.fetch_add(1, Ordering::SeqCst);
                let (tx, rx) = std::sync::mpsc::channel();
                cancel.on_cancel(move || {
                    let _ = tx.send(());
                });
                let _ = rx.recv_timeout(Duration::from_secs(20));
                Ok(decision(false, &Value::Null, "cancelled"))
            }
            _ => Err(ApiError::new(NOT_RUNNING, "Sunderstone isn’t running")),
        }
    }
}

fn session(caller: Arc<Fake>, messages: &[Value]) -> Vec<Value> {
    let input: String = messages.iter().map(|m| format!("{}\n", m.as_str().map(str::to_string).unwrap_or_else(|| m.to_string()))).collect();
    let out = Arc::new(Mutex::new(Vec::new()));
    let sink = out.clone();
    let mut server = McpServer::new(caller, move |m| sink.lock().unwrap().push(m));
    for line in input.lines() {
        server.handle_bytes(line.as_bytes());
    }
    server.finish();
    let mut answers = out.lock().unwrap().clone();
    answers.sort_by_key(|a| a["id"].as_i64().unwrap_or(-1));
    answers
}

fn request(id: i64, method: &str, params: Value) -> Value {
    json!({ "jsonrpc": "2.0", "id": id, "method": method, "params": params })
}

fn call(id: i64, name: &str, arguments: Value) -> Value {
    request(id, "tools/call", json!({ "name": name, "arguments": arguments }))
}

#[test]
fn the_handshake_negotiates_a_version() {
    let answers = session(
        Arc::default(),
        &[
            request(1, "initialize", json!({ "protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": { "name": "claude-code", "version": "2.0" } })),
            json!({ "jsonrpc": "2.0", "method": "notifications/initialized" }),
            request(2, "ping", json!({})),
            request(3, "initialize", json!({ "protocolVersion": "2024-11-05" })),
            request(4, "initialize", json!({ "protocolVersion": "2099-01-01" })),
            request(5, "initialize", json!({})),
            request(6, "initialize", json!({ "protocolVersion": "2025-11-25" })),
        ],
    );
    assert_eq!(answers.len(), 6, "the notification gets no answer: {answers:?}");
    let init = &answers[0];
    assert_eq!(init["jsonrpc"], "2.0");
    assert_eq!(init["result"]["protocolVersion"], "2025-06-18");
    assert_eq!(init["result"]["capabilities"], json!({ "tools": { "listChanged": false } }));
    assert_eq!(init["result"]["serverInfo"], json!({ "name": "sunderstone", "title": "Sunderstone", "version": VERSION }));
    assert!(init["result"]["instructions"].as_str().unwrap().contains("- app_state: "));
    assert_eq!(answers[1], json!({ "jsonrpc": "2.0", "id": 2, "result": {} }));
    assert_eq!(answers[2]["result"]["protocolVersion"], "2024-11-05");
    assert_eq!(answers[3]["result"]["protocolVersion"], mcp::LATEST);
    assert_eq!(answers[4]["result"]["protocolVersion"], mcp::LATEST);
    assert_eq!(answers[5]["result"]["protocolVersion"], "2025-11-25");
}

#[test]
fn protocol_errors() {
    let answers = session(
        Arc::default(),
        &[
            json!("{ not json"),
            json!("[1, 2]"),
            request(1, "resources/list", json!({})),
            call(2, "dance", json!({})),
            request(3, "tools/call", json!({})),
            json!({ "jsonrpc": "2.0", "id": 4 }),
            // A string id comes back as it was.
            json!({ "jsonrpc": "2.0", "id": "x", "method": "ping" }),
            // Answers to requests of ours (there are none) are let be.
            json!({ "jsonrpc": "2.0", "id": 5, "result": {} }),
        ],
    );
    let by_id = |id: Value| answers.iter().find(|a| a["id"] == id).cloned().unwrap_or_else(|| panic!("no answer {id}: {answers:?}"));
    let nulls: Vec<i64> = answers.iter().filter(|a| a["id"].is_null()).map(|a| a["error"]["code"].as_i64().unwrap()).collect();
    assert_eq!(nulls, [PARSE_ERROR, INVALID_REQUEST]);
    assert_eq!(by_id(json!(1))["error"]["code"], METHOD_NOT_FOUND);
    assert_eq!(by_id(json!(2))["error"]["code"], INVALID_PARAMS);
    assert!(by_id(json!(2))["error"]["message"].as_str().unwrap().contains("dance"));
    assert_eq!(by_id(json!(3))["error"]["code"], INVALID_PARAMS);
    assert_eq!(by_id(json!(4))["error"]["code"], INVALID_REQUEST);
    assert_eq!(by_id(json!("x"))["result"], json!({}));
    assert!(answers.iter().all(|a| a["id"] != 5));
}

#[test]
fn tools_call_the_operations_and_errors_keep_their_codes() {
    let fake = Arc::new(Fake::default());
    let answers = session(fake.clone(), &[call(1, "app_state", json!({})), call(2, "pane_put", json!({ "name": "x", "body": "y" })), call(3, "approve", json!({ "tool_name": "Bash" }))]);
    assert_eq!(answers[0]["result"]["isError"], false);
    let text = answers[0]["result"]["content"][0]["text"].as_str().unwrap();
    assert_eq!(text, "{\n  \"vault\": {\n    \"root\": \"/v\"\n  }\n}", "readable JSON");
    assert_eq!(answers[1]["result"]["isError"], true);
    let error: Value = serde_json::from_str(answers[1]["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
    assert_eq!(error, json!({ "error": { "code": NOT_RUNNING, "message": "Sunderstone isn’t running" } }));
    // The old name: the operation, its answer compact (Claude Code parses it).
    assert_eq!(answers[2]["result"]["content"][0]["text"], r#"{"behavior":"deny","message":"cancelled"}"#, "the client went away: answered all the same");
    let asked = fake.asked.lock().unwrap().clone();
    assert!(asked.contains(&("pane.put".into(), json!({ "name": "x", "body": "y" }))));
    assert!(asked.contains(&("agent.approve".into(), json!({ "tool_name": "Bash" }))));
}

#[test]
fn a_cancelled_call_gets_no_answer_and_holds_up_nothing() {
    let fake = Arc::new(Fake::default());
    let out = Arc::new(Mutex::new(Vec::<Value>::new()));
    let sink = out.clone();
    let mut server = McpServer::new(fake.clone(), move |m| sink.lock().unwrap().push(m));
    server.handle(call(1, "agent_approve", json!({ "tool_name": "Bash", "input": {} })));
    while fake.waiting.load(Ordering::SeqCst) == 0 {
        std::thread::sleep(Duration::from_millis(5));
    }
    server.handle(call(2, "app_state", json!({})));
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while !out.lock().unwrap().iter().any(|a| a["id"] == 2) {
        assert!(std::time::Instant::now() < deadline, "app_state is held up");
        std::thread::sleep(Duration::from_millis(5));
    }
    server.handle(json!({ "jsonrpc": "2.0", "method": "notifications/cancelled", "params": { "requestId": 1, "reason": "user" } }));
    server.finish();
    let answers = out.lock().unwrap().clone();
    assert!(answers.iter().all(|a| a["id"] != 1), "{answers:?}");
}

#[test]
fn a_filter_offers_only_some_operations() {
    let out = Arc::new(Mutex::new(Vec::<Value>::new()));
    let sink = out.clone();
    let mut server = McpServer::new(Arc::new(Fake::default()), move |m| sink.lock().unwrap().push(m)).with_filter(mcp::remote);
    server.handle(call(1, "agent_approve", json!({ "tool_name": "Bash" })));
    server.handle(call(2, "approve", json!({ "tool_name": "Bash" })));
    server.handle(request(3, "initialize", json!({})));
    server.finish();
    let answers = out.lock().unwrap().clone();
    assert_eq!(answers[0]["error"]["code"], INVALID_PARAMS);
    assert_eq!(answers[1]["error"]["code"], INVALID_PARAMS);
    assert!(!answers[2]["result"]["instructions"].as_str().unwrap().contains("agent_approve"));
}

#[test]
fn lines_in_lines_out() {
    #[derive(Clone, Default)]
    struct Sink(Arc<Mutex<Vec<u8>>>);
    impl std::io::Write for Sink {
        fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
            self.0.lock().unwrap().extend_from_slice(buf);
            Ok(buf.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }
    let sink = Sink::default();
    let input = format!("{}\n\n{}\n", request(1, "ping", json!({})), call(2, "app_state", json!({})));
    serve_lines(Arc::new(Fake::default()), mcp::all, std::io::Cursor::new(input), sink.clone());
    let out = String::from_utf8(sink.0.lock().unwrap().clone()).unwrap();
    let mut answers: Vec<Value> = out.lines().map(|l| serde_json::from_str(l).unwrap()).collect();
    answers.sort_by_key(|a| a["id"].as_i64());
    assert_eq!(answers.len(), 2, "{out}");
    assert_eq!(answers[1]["result"]["isError"], false);
}

#[test]
fn cancels_run_their_hooks_once() {
    let c = Cancel::new();
    let n = Arc::new(AtomicUsize::new(0));
    let m = n.clone();
    c.on_cancel(move || {
        m.fetch_add(1, Ordering::SeqCst);
    });
    assert!(!c.is_cancelled());
    c.cancel();
    c.cancel();
    assert_eq!(n.load(Ordering::SeqCst), 1);
    let m = n.clone();
    c.on_cancel(move || {
        m.fetch_add(1, Ordering::SeqCst);
    });
    assert_eq!(n.load(Ordering::SeqCst), 2, "at once when already cancelled");
}
