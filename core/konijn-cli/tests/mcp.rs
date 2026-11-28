//! The calls behind `konijn` and `konijn mcp`, in process, without the
//! app: a stand-in bridge on a socket that records what it is asked, no
//! Konijn at all (errors with their codes, approvals denied), and a
//! Konijn started in the background by a stand-in launcher (never the
//! real app).

use std::io::{BufRead, BufReader, Cursor, Write};
use std::os::unix::net::UnixListener;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use konijn_api::mcp::{self, Cancel, Caller};
use konijn_api::{INVALID_PARAMS, METHOD_NOT_FOUND, NOT_RUNNING};
use konijn_cli::Env;
use konijn_cli::call::{AppCaller, Launcher};
use parking_lot::Mutex;
use serde_json::{Value, json};

type Asked = Arc<Mutex<Vec<(String, Value)>>>;

/// A bridge that answers every request (`agent.approve`: allowed) and
/// records it.
fn fake_bridge(socket: &Path) -> Asked {
    let listener = UnixListener::bind(socket).unwrap();
    let asked: Asked = Arc::default();
    let record = asked.clone();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(stream) = stream else { return };
            let record = record.clone();
            std::thread::spawn(move || {
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut writer = stream;
                let mut line = String::new();
                while reader.read_line(&mut line).unwrap_or(0) > 0 {
                    let request: Value = serde_json::from_str(&line).unwrap();
                    let method = request["method"].as_str().unwrap().to_string();
                    record.lock().push((method.clone(), request["params"].clone()));
                    let result = match method.as_str() {
                        "agent.approve" => json!({ "behavior": "allow", "updatedInput": request["params"]["input"] }),
                        _ => json!({ "method": method }),
                    };
                    let _ = writeln!(writer, "{}", json!({ "id": request["id"], "result": result }));
                    line.clear();
                }
            });
        }
    });
    asked
}

/// Fails the test if called.
struct NoLaunch;

impl Launcher for NoLaunch {
    fn launch(&self) -> Result<(), String> {
        panic!("Konijn was started")
    }
}

/// Counts its starts and does `then`.
struct FakeLaunch {
    starts: AtomicUsize,
    then: Box<dyn Fn() -> Result<(), String> + Send + Sync>,
}

impl Launcher for FakeLaunch {
    fn launch(&self) -> Result<(), String> {
        self.starts.fetch_add(1, Ordering::SeqCst);
        (self.then)()
    }
}

struct Place {
    _tmp: tempfile::TempDir,
    root: PathBuf,
    socket: PathBuf,
}

fn place() -> Place {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().canonicalize().unwrap();
    let socket = root.join("k.sock");
    Place { _tmp: tmp, root, socket }
}

fn env(p: &Place) -> Env {
    Env { socket: p.socket.clone(), socket_given: true, vault: Some(p.root.join("Vault")), cwd: p.root.join("Vault/job"), ..Env::default() }
}

fn call(caller: &AppCaller, op: &str, params: Value) -> Result<Value, konijn_api::ApiError> {
    caller.call(op, params, &Cancel::new())
}

#[test]
fn calls_resolve_paths_say_the_vault_and_check_their_parameters() {
    let p = place();
    let asked = fake_bridge(&p.socket);
    let vault = p.root.join("Vault");
    let caller = AppCaller::new(Env { run: Some("7".into()), approve_timeout_ms: Some(500), ..env(&p) }, Arc::new(NoLaunch));
    assert_eq!(call(&caller, "pane.put", json!({ "name": "x", "body": "b", "folder": "." })).unwrap(), json!({ "method": "pane.put" }));
    call(&caller, "note.open", json!({ "path": "../Spec.md", "line": 2 })).unwrap();
    call(&caller, "sidebar.reveal", json!({ "path": "job/Spec.md" })).unwrap();
    call(&caller, "app.state", json!({})).unwrap();
    let decision = call(&caller, "agent.approve", json!({ "tool_name": "Bash", "input": { "command": "ls" }, "future_field": 1 })).unwrap();
    assert_eq!(decision, json!({ "behavior": "allow", "updatedInput": { "command": "ls" } }));
    let v = vault.to_str().unwrap();
    assert_eq!(
        *asked.lock(),
        [
            ("pane.put".to_string(), json!({ "name": "x", "body": "b", "folder": vault.join("job"), "vault": v })),
            ("note.open".to_string(), json!({ "path": vault.join("Spec.md"), "line": 2, "vault": v })),
            ("sidebar.reveal".to_string(), json!({ "path": "job/Spec.md", "vault": v })),
            ("app.state".to_string(), json!({})),
            ("agent.approve".to_string(), json!({ "tool_name": "Bash", "input": { "command": "ls" }, "run": "7", "timeout_ms": 500 })),
        ]
    );
    // Wrong parameters don't reach the app.
    let wrong = call(&caller, "pane.put", json!({ "name": "x", "body": "b", "colour": "red" })).unwrap_err();
    assert_eq!(wrong.code, INVALID_PARAMS);
    assert_eq!(call(&caller, "note.open", json!({ "line": 2 })).unwrap_err().code, INVALID_PARAMS);
    assert_eq!(call(&caller, "pane.dance", json!({})).unwrap_err().code, METHOD_NOT_FOUND);
    assert_eq!(asked.lock().len(), 5);
    // A permission request without a tool: denied, unasked.
    assert_eq!(call(&caller, "agent.approve", json!({ "input": {} })).unwrap()["behavior"], "deny");
    assert_eq!(asked.lock().len(), 5);
}

/// `konijn mcp` on `messages`; the answers by id.
fn session(caller: AppCaller, messages: &[Value]) -> Vec<Value> {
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
    let input: String = messages.iter().map(|m| format!("{m}\n")).collect();
    let sink = Sink::default();
    mcp::serve_lines(Arc::new(caller), mcp::all, Cursor::new(input.into_bytes()), sink.clone());
    let out = String::from_utf8(sink.0.lock().clone()).unwrap();
    let mut answers: Vec<Value> = out.lines().map(|l| serde_json::from_str(l).unwrap()).collect();
    answers.sort_by_key(|a| a["id"].as_i64().unwrap_or(-1));
    answers
}

fn tool(id: i64, name: &str, arguments: Value) -> Value {
    json!({ "jsonrpc": "2.0", "id": id, "method": "tools/call", "params": { "name": name, "arguments": arguments } })
}

fn text(answer: &Value) -> Value {
    let t = answer["result"]["content"][0]["text"].as_str().unwrap_or_else(|| panic!("no text: {answer}"));
    serde_json::from_str(t).unwrap()
}

#[test]
fn the_mcp_server_calls_through_the_socket() {
    let p = place();
    let asked = fake_bridge(&p.socket);
    let answers = session(
        AppCaller::new(env(&p), Arc::new(NoLaunch)),
        &[
            json!({ "jsonrpc": "2.0", "id": 1, "method": "tools/list" }),
            tool(2, "app_state", json!({})),
            tool(3, "pane_pin", json!({ "pane": "Today" })),
            tool(4, "pane_put", json!({ "name": "x" })),
        ],
    );
    let names: Vec<&str> = answers[0]["result"]["tools"].as_array().unwrap().iter().map(|t| t["name"].as_str().unwrap()).collect();
    // Every operation, in the registry's order, then the old name of agent_approve.
    let mut expected: Vec<String> = konijn_api::OPS.iter().map(konijn_api::mcp::tool_name).collect();
    expected.push("approve".into());
    assert_eq!(names, expected);
    assert!(names.starts_with(&["app_state", "app_commands", "app_run"]) && names.contains(&"editor_insert") && names.contains(&"pane_add"));
    assert_eq!(text(&answers[1]), json!({ "method": "app.state" }));
    assert_eq!(text(&answers[2]), json!({ "method": "pane.pin" }));
    assert_eq!(answers[3]["result"]["isError"], true);
    assert_eq!(text(&answers[3])["error"]["code"], INVALID_PARAMS);
    // (An approval in a session whose input ends at once is cancelled: the
    // app's end-to-end test asks under both names.)
    let methods: Vec<String> = asked.lock().iter().map(|(m, _)| m.clone()).collect();
    assert_eq!(methods.len(), 2);
    for m in ["app.state", "pane.pin"] {
        assert!(methods.contains(&m.to_string()), "{methods:?}");
    }
}

#[test]
fn without_the_app_tools_fail_with_their_code_and_approvals_are_denied() {
    let p = place();
    let answers = session(
        AppCaller::new(env(&p), Arc::new(NoLaunch)),
        &[
            tool(1, "app_state", json!({})),
            tool(2, "pane_put", json!({ "name": "x", "body": "y" })),
            tool(3, "agent_approve", json!({ "tool_name": "Bash", "input": { "command": "ls" }, "tool_use_id": "t1" })),
        ],
    );
    for a in &answers[..2] {
        assert_eq!(a["result"]["isError"], true, "{a}");
        assert_eq!(text(a), json!({ "error": { "code": NOT_RUNNING, "message": "Konijn isn’t running" } }));
    }
    let t = answers[2]["result"]["content"][0]["text"].as_str().unwrap();
    assert_eq!(answers[2]["result"]["isError"], false);
    assert_eq!(t, r#"{"behavior":"deny","message":"Konijn isn’t running, so nobody can allow this."}"#);
    // Told not to start it.
    let caller = AppCaller::new(Env { socket_given: false, no_launch: true, ..env(&p) }, Arc::new(NoLaunch));
    let e = call(&caller, "app.state", json!({})).unwrap_err();
    assert_eq!(e.code, NOT_RUNNING);
    assert!(e.message.contains("KONIJN_NO_LAUNCH"), "{e:?}");
}

#[test]
fn a_call_starts_konijn_in_the_background_once_and_waits_for_it() {
    let p = place();
    let socket = p.socket.clone();
    let asked: Arc<Mutex<Option<Asked>>> = Arc::default();
    let started = asked.clone();
    let launcher = Arc::new(FakeLaunch {
        starts: AtomicUsize::new(0),
        then: Box::new(move || {
            // It takes a moment to listen.
            let (socket, started) = (socket.clone(), started.clone());
            std::thread::spawn(move || {
                std::thread::sleep(Duration::from_millis(200));
                *started.lock() = Some(fake_bridge(&socket));
            });
            Ok(())
        }),
    });
    let caller = Arc::new(AppCaller::new(Env { socket_given: false, ..env(&p) }, launcher.clone()));
    let calls: Vec<_> = (0..3)
        .map(|_| {
            let caller = caller.clone();
            std::thread::spawn(move || call(&caller, "app.state", json!({})))
        })
        .collect();
    for c in calls {
        assert_eq!(c.join().unwrap().unwrap(), json!({ "method": "app.state" }));
    }
    assert_eq!(launcher.starts.load(Ordering::SeqCst), 1, "started once for calls at once");
    assert_eq!(asked.lock().as_ref().unwrap().lock().len(), 3);
    // Running now: not started again.
    call(&caller, "pane.list", json!({})).unwrap();
    assert_eq!(launcher.starts.load(Ordering::SeqCst), 1);
}

#[test]
fn a_konijn_that_doesnt_come_isnt_running() {
    let p = place();
    let quiet = Arc::new(FakeLaunch { starts: AtomicUsize::new(0), then: Box::new(|| Ok(())) });
    let caller = AppCaller::new(Env { socket_given: false, ..env(&p) }, quiet.clone()).with_wait(Duration::from_millis(300));
    let started = Instant::now();
    let e = call(&caller, "app.state", json!({})).unwrap_err();
    assert_eq!(e.code, NOT_RUNNING);
    assert!(e.message.contains("didn’t answer"), "{e:?}");
    assert!(started.elapsed() >= Duration::from_millis(300));
    assert_eq!(quiet.starts.load(Ordering::SeqCst), 1);
    let failing = Arc::new(FakeLaunch { starts: AtomicUsize::new(0), then: Box::new(|| Err("no Konijn.app".into())) });
    let caller = AppCaller::new(Env { socket_given: false, ..env(&p) }, failing);
    let e = call(&caller, "app.state", json!({})).unwrap_err();
    assert_eq!((e.code, e.message.as_str()), (NOT_RUNNING, "Konijn isn’t running and couldn’t be started: no Konijn.app"));
    // An approval nobody can answer: denied.
    assert_eq!(call(&caller, "agent.approve", json!({ "tool_name": "Bash" })).unwrap()["behavior"], "deny");
}
