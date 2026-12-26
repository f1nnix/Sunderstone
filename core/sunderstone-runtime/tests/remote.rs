//! Remote access end to end: a real runtime and Sunderstone core on a temporary
//! vault and support folder, with the agents' bridge and the settings
//! turning remote access on at 127.0.0.1 (port 0: one the system picks),
//! and HTTP requests to it as an MCP client (or a stranger) sends them.
//! Nothing here binds anything but 127.0.0.1.

use std::io::{Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};

use sunderstone_app::view::ViewModel;
use sunderstone_app::{Event, SettingsEdit};
use sunderstone_runtime::remote::{MAX_BODY, TOKEN_FILE};
use sunderstone_runtime::{BridgeConfig, Config, Runtime, Ui};
use serde_json::{Value, json};

const WAIT: Duration = Duration::from_secs(20);

struct NoUi;

impl Ui for NoUi {
    fn render(&self) {}
    fn open_url(&self, _url: &str) {}
    fn reveal(&self, _path: &str) {}
    fn write_clipboard(&self, _text: String) {}
    fn beep(&self) {}
    fn quit(&self) {}
}

struct App {
    _tmp: tempfile::TempDir,
    vault: PathBuf,
    support: PathBuf,
    runtime: Runtime,
}

/// An HTTP answer.
#[derive(Debug)]
struct Answer {
    status: u16,
    /// Names in lower case.
    headers: Vec<(String, String)>,
    body: String,
}

impl Answer {
    fn header(&self, name: &str) -> Option<&str> {
        self.headers.iter().find(|(n, _)| n == name).map(|(_, v)| v.as_str())
    }

    fn json(&self) -> Value {
        serde_json::from_str(&self.body).unwrap_or_else(|e| panic!("not JSON ({e}): {self:?}"))
    }
}

impl App {
    fn start(remote: Option<Value>) -> App {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let (vault, support) = (root.join("Vault"), root.join("support"));
        std::fs::create_dir_all(vault.join("job")).unwrap();
        std::fs::write(vault.join("Welcome.md"), "Hello\n").unwrap();
        std::fs::write(vault.join("job/Spec.md"), "Spec\n").unwrap();
        std::fs::create_dir_all(&support).unwrap();
        let mut settings = json!({ "vault": vault });
        if let Some(remote) = remote {
            settings["remote_mcp"] = remote;
        }
        std::fs::write(support.join("settings.json"), settings.to_string()).unwrap();
        let config = Config::at(&support).with_bridge(BridgeConfig { helper: None, approvals: false, shell: false });
        let runtime = Runtime::start(config, Arc::new(NoUi));
        let app = App { _tmp: tmp, vault, support, runtime };
        app.wait("the vault and its note", |v| v.vault.is_some() && v.windows.iter().any(|w| w.note.is_some()));
        app
    }

    /// Remote access on, listening at a port of the system's.
    fn listening() -> App {
        App::start(Some(json!({ "enabled": true, "address": "127.0.0.1", "port": 0 })))
    }

    fn wait(&self, what: &str, done: impl Fn(&ViewModel) -> bool) -> ViewModel {
        let deadline = Instant::now() + WAIT;
        loop {
            let v = self.runtime.view();
            if done(&v) {
                return v;
            }
            assert!(Instant::now() < deadline, "timed out waiting for {what}: {:?}", v.remote_mcp);
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    fn addr(&self) -> SocketAddr {
        let v = self.wait("remote access to listen", |v| v.remote_mcp.listening.is_some());
        v.remote_mcp.listening.as_deref().unwrap().parse().unwrap()
    }

    fn token(&self) -> String {
        self.wait("the token", |v| v.remote_mcp.token.is_some()).remote_mcp.token.clone().unwrap()
    }

    fn edit(&self, edit: SettingsEdit) {
        self.runtime.dispatch(Event::Settings(edit));
    }

    /// A JSON-RPC message to `/mcp` with the token.
    fn post(&self, message: &Value) -> Answer {
        let auth = format!("Bearer {}", self.token());
        request(self.addr(), "POST", "/mcp", &[("Authorization", &auth), ("Content-Type", "application/json")], &message.to_string())
    }

    /// `tools/call` of `tool`: its result.
    fn call(&self, tool: &str, arguments: Value) -> Value {
        let answer = self.post(&json!({ "jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": { "name": tool, "arguments": arguments } }));
        assert_eq!(answer.status, 200, "{answer:?}");
        let message = answer.json();
        assert_eq!(message["id"], 7);
        message["result"].clone()
    }
}

impl Drop for App {
    fn drop(&mut self) {
        self.runtime.shutdown();
    }
}

/// One request on a connection of its own (closed after it).
fn request(addr: SocketAddr, method: &str, path: &str, headers: &[(&str, &str)], body: &str) -> Answer {
    let mut raw = format!("{method} {path} HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\n");
    for (name, value) in headers {
        raw.push_str(&format!("{name}: {value}\r\n"));
    }
    if method == "POST" {
        raw.push_str(&format!("Content-Length: {}\r\n", body.len()));
    }
    raw.push_str("\r\n");
    raw.push_str(body);
    exchange(addr, raw.as_bytes())
}

/// Sends `raw` and reads the answer to the end.
fn exchange(addr: SocketAddr, raw: &[u8]) -> Answer {
    let mut stream = TcpStream::connect(addr).unwrap();
    stream.set_read_timeout(Some(WAIT)).unwrap();
    stream.write_all(raw).unwrap();
    let mut out = Vec::new();
    let _ = stream.read_to_end(&mut out);
    let out = String::from_utf8(out).unwrap();
    let (head, body) = out.split_once("\r\n\r\n").unwrap_or_else(|| panic!("no answer: {out:?}"));
    let mut lines = head.split("\r\n");
    let status = lines.next().unwrap().split(' ').nth(1).unwrap().parse().unwrap();
    let headers = lines.filter_map(|l| l.split_once(':')).map(|(n, v)| (n.to_ascii_lowercase(), v.trim().to_string())).collect();
    Answer { status, headers, body: body.to_string() }
}

fn tool_names(list: &Value) -> Vec<String> {
    list["result"]["tools"].as_array().unwrap().iter().map(|t| t["name"].as_str().unwrap().to_string()).collect()
}

/// The text of a tool's result, as JSON.
fn content(result: &Value) -> Value {
    serde_json::from_str(result["content"][0]["text"].as_str().unwrap()).unwrap()
}

#[test]
fn an_mcp_client_lists_the_remote_tools_and_calls_them() {
    let app = App::listening();
    assert_eq!(app.addr().ip().to_string(), "127.0.0.1");
    // Initialize: the protocol, Sunderstone.
    let init = app.post(&json!({ "jsonrpc": "2.0", "id": 1, "method": "initialize", "params": { "protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": { "name": "test", "version": "1" } } }));
    assert_eq!((init.status, init.header("content-type")), (200, Some("application/json")), "{init:?}");
    let init = init.json();
    assert_eq!(init["result"]["protocolVersion"], "2025-06-18");
    assert_eq!(init["result"]["serverInfo"]["name"], "sunderstone");
    // Notifications are accepted, with no body.
    let note = app.post(&json!({ "jsonrpc": "2.0", "method": "notifications/initialized" }));
    assert_eq!((note.status, note.body.as_str()), (202, ""), "{note:?}");
    // Only what may be asked from elsewhere.
    let list = app.post(&json!({ "jsonrpc": "2.0", "id": 2, "method": "tools/list" })).json();
    let names = tool_names(&list);
    for local in ["agent_ask", "agent_approve", "approve", "script_run"] {
        assert!(!names.iter().any(|n| n == local), "{local} isn't offered: {names:?}");
    }
    for remote in ["app_state", "app_run", "note_read", "pane_put", "script_list", "agent_runs"] {
        assert!(names.iter().any(|n| n == remote), "{remote} is offered: {names:?}");
    }
    // A call reaches the core.
    let state = app.call("app_state", json!({}));
    assert_eq!(state["isError"], false, "{state}");
    assert_eq!(content(&state)["vault"]["root"], json!(app.vault));
    let read = content(&app.call("note_read", json!({ "path": "job/Spec.md" })));
    assert_eq!(read["text"], "Spec\n", "{read}");
    // A local agent's tool isn't there to call.
    let ask = app.post(&json!({ "jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": { "name": "agent_ask", "arguments": { "prompt": "hi" } } })).json();
    assert_eq!(ask["error"]["code"], sunderstone_api::INVALID_PARAMS, "{ask}");
    // Counted as the bridge's activity.
    assert!(app.runtime.bridge_activity().requests >= 5, "{:?}", app.runtime.bridge_activity());
    assert_eq!(app.runtime.bridge_activity().connections, 0, "none under way");
}

#[test]
fn app_run_over_http_starts_no_agent() {
    let app = App::listening();
    for command in ["agent.ask", "agent.skill:x", "agent.run-skill"] {
        let result = app.call("app_run", json!({ "command": command }));
        assert_eq!(result["isError"], true, "{command}: {result}");
        let error = content(&result)["error"].clone();
        assert_eq!(error["code"], sunderstone_api::FAILED, "{command}: {error}");
        assert!(error["message"].as_str().unwrap().contains("remote access can’t do"), "{command}: {error}");
    }
    assert!(app.runtime.view().runs.is_empty(), "no run started");
    // Other commands run.
    assert!(app.runtime.view().sidebar.visible);
    let result = app.call("app_run", json!({ "command": "view.sidebar" }));
    assert_eq!(content(&result), json!({ "command": "view.sidebar", "ran": true }), "{result}");
    app.wait("the sidebar hidden", |v| !v.sidebar.visible);
}

#[test]
fn strangers_web_pages_and_other_requests_are_turned_away() {
    let app = App::listening();
    let addr = app.addr();
    let token = app.token();
    let ping = json!({ "jsonrpc": "2.0", "id": 1, "method": "ping" }).to_string();
    // No token, another token.
    let none = request(addr, "POST", "/mcp", &[], &ping);
    assert_eq!((none.status, none.header("www-authenticate")), (401, Some("Bearer realm=\"Sunderstone\"")), "{none:?}");
    let wrong = request(addr, "POST", "/mcp", &[("Authorization", "Bearer 0123456789abcdef0123456789abcdef")], &ping);
    assert_eq!(wrong.status, 401);
    let basic = request(addr, "POST", "/mcp", &[("Authorization", &format!("Basic {token}"))], &ping);
    assert_eq!(basic.status, 401, "not a bearer token");
    let auth = format!("Bearer {token}");
    assert_eq!(request(addr, "POST", "/mcp", &[("Authorization", &auth)], &ping).status, 200);
    // A web page (it says where it comes from): even with the token.
    let page = request(addr, "POST", "/mcp", &[("Authorization", &auth), ("Origin", "http://127.0.0.1:7337")], &ping);
    assert_eq!(page.status, 403, "{page:?}");
    assert_eq!(request(addr, "POST", "/mcp", &[("Origin", "https://evil.example")], &ping).status, 403);
    // No event stream to GET; only /mcp.
    let get = request(addr, "GET", "/mcp", &[("Authorization", &auth), ("Accept", "text/event-stream")], "");
    assert_eq!((get.status, get.header("allow")), (405, Some("POST")), "{get:?}");
    assert_eq!(request(addr, "DELETE", "/mcp", &[("Authorization", &auth)], "").status, 405);
    assert_eq!(request(addr, "POST", "/", &[("Authorization", &auth)], &ping).status, 404);
    // Too large: turned down before it is read.
    let raw = format!("POST /mcp HTTP/1.1\r\nAuthorization: {auth}\r\nContent-Length: {}\r\n\r\n{{", MAX_BODY + 1);
    let large = exchange(addr, raw.as_bytes());
    assert_eq!((large.status, large.header("connection")), (413, Some("close")), "{large:?}");
    // Not JSON, a batch: JSON-RPC errors.
    let bad = request(addr, "POST", "/mcp", &[("Authorization", &auth)], "{nope");
    assert_eq!((bad.status, bad.json()["error"]["code"].clone()), (400, json!(sunderstone_api::PARSE_ERROR)), "{bad:?}");
    let batch = request(addr, "POST", "/mcp", &[("Authorization", &auth)], &format!("[{ping}]"));
    assert_eq!((batch.status, batch.json()["error"]["code"].clone()), (400, json!(sunderstone_api::INVALID_REQUEST)), "{batch:?}");
    // Unknown methods are answered as JSON-RPC does.
    let unknown = app.post(&json!({ "jsonrpc": "2.0", "id": 9, "method": "resources/list" }));
    assert_eq!((unknown.status, unknown.json()["error"]["code"].clone()), (200, json!(sunderstone_api::METHOD_NOT_FOUND)));
}

#[test]
fn the_token_is_the_owners_and_regenerate_replaces_it() {
    let app = App::listening();
    let addr = app.addr();
    let old = app.token();
    assert_eq!(old.len(), 64);
    let file = app.support.join(TOKEN_FILE);
    assert_eq!(std::fs::read_to_string(&file).unwrap().trim(), old);
    assert_eq!(std::fs::metadata(&file).unwrap().permissions().mode() & 0o777, 0o600);
    app.edit(SettingsEdit::RemoteMcpNewToken);
    let new = app.wait("a new token", |v| v.remote_mcp.token.as_deref().is_some_and(|t| t != old)).remote_mcp.token.clone().unwrap();
    assert_eq!(std::fs::read_to_string(&file).unwrap().trim(), new);
    let ping = json!({ "jsonrpc": "2.0", "id": 1, "method": "ping" }).to_string();
    assert_eq!(request(addr, "POST", "/mcp", &[("Authorization", &format!("Bearer {old}"))], &ping).status, 401, "the old one is done");
    assert_eq!(request(addr, "POST", "/mcp", &[("Authorization", &format!("Bearer {new}"))], &ping).status, 200);
    assert_eq!(app.addr(), addr, "still listening where it did");
}

#[test]
fn settings_turn_it_off_and_move_it() {
    // Off by default: nothing listens, no token is made.
    let off = App::start(None);
    std::thread::sleep(Duration::from_millis(200));
    let v = off.runtime.view();
    assert_eq!((v.remote_mcp.listening.clone(), v.remote_mcp.error.clone()), (None, None));
    assert!(!off.support.join(TOKEN_FILE).exists());
    drop(off);

    let app = App::listening();
    let first = app.addr();
    let token = app.token();
    let auth = format!("Bearer {token}");
    let ping = json!({ "jsonrpc": "2.0", "id": 1, "method": "ping" }).to_string();
    // Another port: it moves there.
    let port = TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
    app.edit(SettingsEdit::RemoteMcpPort(port));
    let moved = format!("127.0.0.1:{port}");
    app.wait("the new port", |v| v.remote_mcp.listening.as_deref() == Some(moved.as_str()));
    assert!(TcpStream::connect(first).is_err(), "nothing at the old port");
    assert_eq!(request(app.addr(), "POST", "/mcp", &[("Authorization", &auth)], &ping).status, 200, "the same token");
    // Off: nothing listens.
    app.edit(SettingsEdit::RemoteMcpEnabled(false));
    app.wait("it to stop", |v| v.remote_mcp.listening.is_none());
    assert!(TcpStream::connect(("127.0.0.1", port)).is_err(), "nothing listens");
    assert_eq!(app.runtime.view().remote_mcp.token.as_deref(), Some(token.as_str()), "the token stays");
    // A port in use: an error to show, and a notice.
    let taken = TcpListener::bind("127.0.0.1:0").unwrap();
    app.edit(SettingsEdit::RemoteMcpPort(taken.local_addr().unwrap().port()));
    app.edit(SettingsEdit::RemoteMcpEnabled(true));
    let v = app.wait("the error", |v| v.remote_mcp.error.is_some());
    assert!(v.remote_mcp.error.as_deref().unwrap().contains("is in use"), "{:?}", v.remote_mcp);
    assert!(v.notices.iter().any(|n| n.text.starts_with("Remote access is off:")), "{:?}", v.notices);
    // Not an IP address.
    app.edit(SettingsEdit::RemoteMcpAddress("not an address".into()));
    let v = app.wait("the address error", |v| v.remote_mcp.error.as_deref().is_some_and(|e| e.contains("isn’t an IP address")));
    assert_eq!(v.remote_mcp.listening, None);
}
