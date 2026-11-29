//! The bridge end to end: a real runtime and core on a temporary vault and
//! support folder, with its socket, and the `konijn` program (as built)
//! talking to it, as commands and as `konijn mcp`; and, in process, a call
//! that starts such a runtime when nothing listens (a stand-in for
//! starting Konijn in the background). A test `Ui` answers approvals as the
//! test says. Nothing here runs `claude` or the real app: an agent run
//! starts a fake one, and the program is told never to start Konijn.

use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::sync::mpsc;
use std::time::{Duration, Instant};

use konijn_app::view::ViewModel;
use konijn_app::{AgentInput, EditorState, Event, FsOp, FsOutput, ShellRequest};
use konijn_runtime::{BridgeConfig, Config, FileSystem, LocalFs, Runtime, Ui};
use parking_lot::Mutex;
use serde_json::{Value, json};

const BIN: &str = env!("CARGO_BIN_EXE_konijn");
const WAIT: Duration = Duration::from_secs(20);

/// What the user does with approvals.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Answer {
    Allow,
    Deny,
    Wait,
}

struct TestUi {
    runtime: Mutex<Option<Runtime>>,
    answer: Mutex<Answer>,
    notified: Mutex<Vec<(Option<String>, String)>>,
    revealed: Mutex<Vec<String>>,
    /// The shell's part: the run and shell requests done (their serials),
    /// the commands run, what it was asked.
    seen: Mutex<(u64, u64)>,
    ran: Mutex<Vec<String>>,
    asked: Mutex<Vec<ShellRequest>>,
}

impl TestUi {
    /// Does what the core asks of the shell, as the Mac's does (a fake
    /// editor that only tells its caret, at the start).
    fn shell(&self, rt: &Runtime, v: &ViewModel) {
        let mut seen = self.seen.lock();
        if let Some((command, serial)) = v.run_request.clone().filter(|(_, n)| *n != seen.0) {
            seen.0 = serial;
            self.ran.lock().push(command);
            rt.dispatch(Event::ShellAnswered { serial, result: Ok(None) });
        }
        if let Some((request, serial)) = v.shell_request.clone().filter(|(_, n)| *n != seen.1) {
            seen.1 = serial;
            self.asked.lock().push(request.clone());
            let result = match request {
                ShellRequest::Editor { window, .. } => {
                    let note = v.windows.iter().find(|w| w.id == window).and_then(|w| w.note.clone());
                    note.map(|n| Some(EditorState { note: n.id, start: 0, end: 0, line: 1, text: String::new() })).ok_or_else(|| "no note".to_string())
                }
                _ => Ok(None),
            };
            rt.dispatch(Event::ShellAnswered { serial, result });
        }
    }
}

impl Ui for TestUi {
    fn render(&self) {
        let Some(rt) = self.runtime.lock().clone() else { return };
        self.shell(&rt, &rt.view());
        let answer = *self.answer.lock();
        if answer == Answer::Wait {
            return;
        }
        for a in rt.view().approvals.iter() {
            rt.dispatch(Event::Approve { id: a.id, allow: answer == Answer::Allow });
        }
    }
    fn open_url(&self, _url: &str) {}
    fn reveal(&self, path: &str) {
        self.revealed.lock().push(path.to_string());
    }
    fn write_clipboard(&self, _text: String) {}
    fn beep(&self) {}
    fn quit(&self) {}
    fn notify(&self, title: Option<&str>, body: &str, _open: Option<&str>) {
        self.notified.lock().push((title.map(str::to_string), body.to_string()));
    }
}

/// The disk, but the Trash is a plain delete (tests don't fill the user's).
struct NoTrash;

impl FileSystem for NoTrash {
    fn execute(&self, op: FsOp) -> FsOutput {
        match op {
            FsOp::Trash { path } => match std::fs::remove_file(&path) {
                Ok(()) => FsOutput::Trashed,
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => FsOutput::NotFound,
                Err(e) => FsOutput::Failed(e.to_string()),
            },
            op => LocalFs.execute(op),
        }
    }
}

struct App {
    _tmp: Option<tempfile::TempDir>,
    vault: PathBuf,
    support: PathBuf,
    socket: PathBuf,
    runtime: Runtime,
    ui: Arc<TestUi>,
}

fn vault_files() -> Vec<(&'static str, &'static str)> {
    vec![
        ("Welcome.md", "Hello\n"),
        ("job/Spec.md", "Spec\nline two\nline three\n"),
        (".konijn/panes/day.md", "---\ntitle: Day\n---\nToday\n"),
        (".obsidian/app.json", "{}"),
    ]
}

impl App {
    fn start(settings: Option<Value>) -> App {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let mut app = App::start_in(&root, settings);
        app._tmp = Some(tmp);
        app
    }

    /// The app on `root/Vault`, its support folder `root/support`.
    fn start_in(root: &Path, settings: Option<Value>) -> App {
        let (vault, support) = (root.join("Vault"), root.join("support"));
        for (rel, text) in vault_files() {
            let p = vault.join(rel);
            std::fs::create_dir_all(p.parent().unwrap()).unwrap();
            std::fs::write(p, text).unwrap();
        }
        std::fs::create_dir_all(&support).unwrap();
        let mut settings = settings.unwrap_or_else(|| json!({}));
        settings["vault"] = json!(vault);
        std::fs::write(support.join("settings.json"), settings.to_string()).unwrap();
        let ui = Arc::new(TestUi {
            runtime: Mutex::new(None),
            answer: Mutex::new(Answer::Allow),
            notified: Mutex::default(),
            revealed: Mutex::default(),
            seen: Mutex::default(),
            ran: Mutex::default(),
            asked: Mutex::default(),
        });
        let config = Config::at(&support)
            .with_file_system(Arc::new(NoTrash))
            .with_bridge(BridgeConfig { helper: Some(PathBuf::from(BIN)), approvals: true, shell: true });
        let runtime = Runtime::start(config, ui.clone());
        *ui.runtime.lock() = Some(runtime.clone());
        let socket = support.join("konijn.sock");
        let app = App { _tmp: None, vault, support, socket, runtime, ui };
        app.wait("the vault, its note and its pane", |v| {
            v.vault.is_some() && v.windows.iter().any(|w| w.note.is_some()) && v.panes.iter().any(|p| p.title == "Day")
        });
        assert!(app.socket.exists(), "the socket listens");
        app
    }

    fn wait(&self, what: &str, done: impl Fn(&ViewModel) -> bool) -> ViewModel {
        let deadline = Instant::now() + WAIT;
        loop {
            let v = self.runtime.view();
            if done(&v) {
                return v;
            }
            assert!(Instant::now() < deadline, "timed out waiting for {what}");
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    fn answer(&self, a: Answer) {
        *self.ui.answer.lock() = a;
    }

    fn command(&self, args: &[&str]) -> Command {
        let mut c = Command::new(BIN);
        c.args(args)
            .env("KONIJN_SOCKET", &self.socket)
            .env("KONIJN_NO_LAUNCH", "1")
            .env("KONIJN_VAULT", &self.vault)
            .env_remove("KONIJN_RUN")
            .env_remove("KONIJN_APPROVE_TIMEOUT_MS")
            .current_dir(self.vault.join("job"));
        c
    }

    /// `konijn <args>`: its exit code and the JSON it printed.
    fn konijn(&self, args: &[&str]) -> (i32, Value) {
        run(self.command(args))
    }

    fn disk(&self, rel: &str) -> String {
        std::fs::read_to_string(self.vault.join(rel)).unwrap_or_default()
    }

    fn active_note(&self) -> Option<String> {
        let v = self.runtime.view();
        v.windows.iter().find(|w| Some(w.id) == v.active_window).and_then(|w| w.note.as_ref()).map(|n| n.path.clone())
    }
}

impl Drop for App {
    fn drop(&mut self) {
        self.ui.runtime.lock().take();
        self.runtime.shutdown();
    }
}

fn run(mut c: Command) -> (i32, Value) {
    let out = c.output().expect("konijn runs");
    let stdout = String::from_utf8_lossy(&out.stdout);
    let json = serde_json::from_str(&stdout).unwrap_or_else(|e| panic!("not JSON ({e}): {stdout}\nstderr: {}", String::from_utf8_lossy(&out.stderr)));
    (out.status.code().unwrap_or(-1), json)
}

// ----- the command line ----------------------------------------------------------------------

#[test]
fn commands_ask_the_app_what_the_user_sees_and_show_things() {
    let app = App::start(None);
    let (code, state) = app.konijn(&["app", "state"]);
    assert_eq!(code, 0);
    assert_eq!(state["vault"]["root"], json!(app.vault));
    assert!(state["note"]["path"].is_string(), "{state}");
    assert_eq!(state["panes"][0]["title"], "Day");
    assert_eq!(state["windows"].as_array().unwrap().len(), 1);

    // Open, at a line; `./` is the working folder (job).
    let (code, opened) = app.konijn(&["note", "open", "./Spec.md", "--line", "2"]);
    assert_eq!((code, opened["path"].clone()), (0, json!("job/Spec.md")));
    app.wait("the note", |_| app.active_note().as_deref() == Some("job/Spec.md"));
    let (code, missing) = app.konijn(&["note.open", "Nope.png"]);
    assert_eq!(code, 1);
    assert!(missing["error"]["message"].as_str().unwrap().contains("no note"), "{missing}");
    assert_eq!(missing["error"]["code"], konijn_api::FAILED);
    // Only the main field.
    let out = app.command(&["app", "state", "--plain"]).output().unwrap();
    assert_eq!(String::from_utf8_lossy(&out.stdout), format!("{}\n", app.vault.join("job/Spec.md").display()));

    // Notify: the platform's notification and a notice.
    let (code, _) = app.konijn(&["app", "notify", "The week is summarized.", "--title", "Weekly"]);
    assert_eq!(code, 0);
    app.wait("the notice", |v| v.notices.iter().any(|n| n.text == "Weekly: The week is summarized."));
    assert_eq!(app.ui.notified.lock()[0], (Some("Weekly".into()), "The week is summarized.".into()));

    // Reveal in the Finder.
    let (code, shown) = app.konijn(&["sidebar", "reveal", "Welcome.md", "--finder"]);
    assert_eq!((code, shown["shown_in"].clone()), (0, json!("finder")));
    app.wait("the reveal", |_| !app.ui.revealed.lock().is_empty());
    assert_eq!(app.ui.revealed.lock()[0], app.vault.join("Welcome.md").to_str().unwrap());
    let (code, shown) = app.konijn(&["sidebar", "reveal", "job/Spec.md"]);
    assert_eq!((code, shown["shown_in"].clone()), (0, json!("sidebar")));
    app.wait("the sidebar", |v| v.sidebar.reveal.as_ref().is_some_and(|(p, _)| p == "job/Spec.md"));
}

#[test]
fn panes_go_through_the_app() {
    let app = App::start(None);
    let (code, put) = app.konijn(&["pane", "put", "Inbox", "--body", "- 3 new\n", "--title", "Inbox", "--icon", "tray", "--folder", "job"]);
    assert_eq!(code, 0, "{put}");
    assert_eq!(put, json!({ "path": "job/.konijn/panes/Inbox.md", "abs_path": app.vault.join("job/.konijn/panes/Inbox.md"), "created": true, "changed": true }));
    assert_eq!(app.disk("job/.konijn/panes/Inbox.md"), "---\ntitle: Inbox\nicon: tray\n---\n- 3 new\n");
    app.wait("the pane", |v| v.panes.iter().any(|p| p.title == "Inbox"));

    // From standard input.
    let mut c = app.command(&["pane", "put", "Week", "-", "--pinned"]);
    c.stdin(Stdio::piped()).stdout(Stdio::piped());
    let mut child = c.spawn().unwrap();
    child.stdin.take().unwrap().write_all(b"# Week\n").unwrap();
    let out = child.wait_with_output().unwrap();
    assert!(out.status.success());
    assert_eq!(app.disk(".konijn/panes/Week.md"), "---\npinned: true\n---\n# Week\n");
    app.wait("the week", |v| v.panes.iter().any(|p| p.title == "Week" && p.pinned));

    // From a file, relative to the working folder (job).
    std::fs::write(app.vault.join("job/draft.md"), "Drafted\n").unwrap();
    let out = app.command(&["pane", "put", "Draft", "--file", "draft.md", "--folder=.", "--plain"]).output().unwrap();
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    assert_eq!(String::from_utf8_lossy(&out.stdout), format!("{}\n", app.vault.join("job/.konijn/panes/Draft.md").display()));
    assert_eq!(app.disk("job/.konijn/panes/Draft.md"), "Drafted\n");
    app.wait("the draft", |v| v.panes.iter().any(|p| p.title == "Draft"));

    let (code, list) = app.konijn(&["pane", "list"]);
    assert_eq!(code, 0);
    let names: Vec<&str> = list["panes"].as_array().unwrap().iter().map(|p| p["name"].as_str().unwrap()).collect();
    assert_eq!(names, ["Week", "Draft", "Inbox", "day"], "pinned first, then the newest: {list}");
    let (_, job) = app.konijn(&["pane", "list", "--folder", "."]);
    assert_eq!(job["panes"].as_array().unwrap().len(), 2, "the job folder's: {job}");

    let (code, _) = app.konijn(&["pane", "pin", "day"]);
    assert_eq!(code, 0);
    app.wait("pinned", |_| app.disk(".konijn/panes/day.md").contains("pinned: true"));
    // Pinned: not closed.
    let (code, refused) = app.konijn(&["pane", "close", "day"]);
    assert_eq!((code, refused["error"]["code"].clone()), (1, json!(konijn_api::FAILED)), "{refused}");
    assert!(app.vault.join(".konijn/panes/day.md").exists());
    let (code, _) = app.konijn(&["pane", "unpin", app.vault.join(".konijn/panes/day.md").to_str().unwrap()]);
    assert_eq!(code, 0);
    app.wait("unpinned", |_| app.disk(".konijn/panes/day.md").contains("pinned: false"));

    let (code, removed) = app.konijn(&["pane", "close", "Inbox", "--folder", "job"]);
    assert_eq!((code, removed["removed"].clone()), (0, json!(true)));
    app.wait("the pane gone", |v| !v.panes.iter().any(|p| p.title == "Inbox"));
    assert!(!app.vault.join("job/.konijn/panes/Inbox.md").exists());
    let (code, err) = app.konijn(&["pane", "put", ".hidden", "--body", "x"]);
    assert_eq!(code, 1);
    assert_eq!(err["error"]["code"], -32602);
}

#[test]
fn notes_panes_and_commands_go_through_the_app() {
    let app = App::start(None);
    let (code, _) = app.konijn(&["note", "open", "Welcome"]);
    assert_eq!(code, 0);
    app.wait("the note", |_| app.active_note().as_deref() == Some("Welcome.md"));
    // The active note's text, as the editor has it: the shell is asked first.
    let out = app.command(&["note", "read", "--plain"]).output().unwrap();
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    assert_eq!(String::from_utf8_lossy(&out.stdout), "Hello\n");
    assert!(app.ui.asked.lock().contains(&ShellRequest::Flush));
    let (code, read) = app.konijn(&["note", "read", "./Spec.md"]);
    assert_eq!((code, read["text"].clone(), read["unsaved"].clone()), (0, json!("Spec\nline two\nline three\n"), json!(false)));

    // Written and appended to from the command line, and from standard input.
    let (code, made) = app.konijn(&["note", "write", "Ideas/Plan", "--text", "Plan\n"]);
    assert_eq!((code, made["created"].clone()), (0, json!(true)), "{made}");
    assert_eq!(app.disk("Ideas/Plan.md"), "Plan\n");
    let mut c = app.command(&["note", "append", "Ideas/Plan.md", "-"]);
    c.stdin(Stdio::piped()).stdout(Stdio::piped());
    let mut child = c.spawn().unwrap();
    child.stdin.take().unwrap().write_all(b"- next\n").unwrap();
    assert!(child.wait_with_output().unwrap().status.success());
    assert_eq!(app.disk("Ideas/Plan.md"), "Plan\n\n- next\n");

    // Add to Panes: answered once the window shows the pane.
    let (code, added) = app.konijn(&["pane", "add", "Welcome.md"]);
    assert_eq!((code, added["path"].clone()), (0, json!(".konijn/panes/Welcome.md")), "{added}");
    assert_eq!(app.disk(".konijn/panes/Welcome.md"), "![[Welcome]]\n");
    let v = app.runtime.view();
    let w = v.windows.iter().find(|w| Some(w.id) == v.active_window).unwrap();
    assert!(w.pane_request.is_some_and(|p| v.panes.iter().any(|x| x.id == p && x.path == ".konijn/panes/Welcome.md")));

    // The commands; one of the window's own, run by the shell.
    let (code, list) = app.konijn(&["app", "commands"]);
    assert_eq!(code, 0);
    assert!(list["commands"].as_array().unwrap().iter().any(|c| c["id"] == "file.new-note" && c["title"] == "File: New Note"), "{list}");
    let (code, ran) = app.konijn(&["app", "run", "window.minimize"]);
    assert_eq!((code, ran), (0, json!({ "command": "window.minimize", "ran": true })));
    assert_eq!(*app.ui.ran.lock(), ["window.minimize"]);
    let (code, unknown) = app.konijn(&["app", "run", "file.dance"]);
    assert_eq!((code, unknown["error"]["code"].clone()), (1, json!(konijn_api::INVALID_PARAMS)));
    // The editor, asked through the shell.
    let (code, sel) = app.konijn(&["editor", "selection"]);
    assert_eq!((code, sel["path"].clone(), sel["line"].clone()), (0, json!("Welcome.md"), json!(1)), "{sel}");
}

#[test]
fn command_lines_that_arent_say_why() {
    let app = App::start(None);
    let out = app.command(&["pane", "dance"]).output().unwrap();
    assert_eq!(out.status.code(), Some(2));
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(stderr.contains("no command “pane dance”") && stderr.contains("konijn pane put <name>"), "{stderr}");
    assert!(out.stdout.is_empty());
    let out = app.command(&["pane", "put", "x", "--file", "missing.md"]).output().unwrap();
    assert_eq!(out.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&out.stderr).contains("missing.md"));
    let out = app.command(&["help"]).output().unwrap();
    assert!(out.status.success());
    for op in konijn_api::OPS {
        assert!(String::from_utf8_lossy(&out.stdout).contains(&konijn_api::cli::synopsis(op)), "{}", op.name);
    }
}

#[test]
fn without_the_app_everything_fails_but_approvals_are_denied() {
    let tmp = tempfile::tempdir().unwrap();
    let vault = tmp.path().canonicalize().unwrap().join("Vault");
    std::fs::create_dir_all(vault.join(".obsidian")).unwrap();
    let command = |args: &[&str]| {
        let mut c = Command::new(BIN);
        // No KONIJN_VAULT: the vault above the working folder.
        c.args(args)
            .env("KONIJN_SOCKET", tmp.path().join("none.sock"))
            .env("KONIJN_NO_LAUNCH", "1")
            .env_remove("KONIJN_VAULT")
            .current_dir(&vault);
        c
    };
    // No files written without the app any more.
    let (code, put) = run(command(&["pane", "put", "Today", "--body", "Hi"]));
    assert_eq!((code, put["error"]["code"].clone()), (1, json!(-32003)), "{put}");
    assert!(!vault.join(".konijn").exists());
    let (code, state) = run(command(&["app", "state"]));
    assert_eq!(code, 1);
    assert_eq!(state["error"]["code"], -32003);
    let (code, decision) = run(command(&["agent", "approve", "Bash", r#"{"command":"ls"}"#]));
    assert_eq!((code, decision["behavior"].clone()), (0, json!("deny")));
    let (code, version) = run(command(&["version"]));
    assert_eq!((code, version["konijn"].clone()), (0, json!(konijn_cli::VERSION)));
}

// ----- approvals -------------------------------------------------------------------------------

#[test]
fn approvals_wait_for_the_user() {
    let app = App::start(None);
    let (code, allowed) = app.konijn(&["agent", "approve", "Bash", r#"{"command":"git push","description":"Push"}"#, "--tool-use-id", "t1"]);
    assert_eq!(code, 0);
    assert_eq!(allowed, json!({ "behavior": "allow", "updatedInput": { "command": "git push", "description": "Push" } }));

    app.answer(Answer::Deny);
    let (_, denied) = app.konijn(&["agent", "approve", "WebFetch", r#"{"url":"https://example.com"}"#]);
    assert_eq!(denied, json!({ "behavior": "deny", "message": konijn_app::bridge::DENIED }));

    // Nobody answers: denied when its time is up.
    app.answer(Answer::Wait);
    let mut c = app.command(&["agent", "approve", "Bash", r#"{"command":"make"}"#]);
    c.env("KONIJN_APPROVE_TIMEOUT_MS", "300");
    let started = Instant::now();
    let (_, timed_out) = run(c);
    assert_eq!(timed_out, json!({ "behavior": "deny", "message": konijn_app::bridge::TIMED_OUT }));
    assert!(started.elapsed() < Duration::from_secs(10));
    assert!(app.runtime.view().approvals.is_empty());
}

// ----- konijn mcp ------------------------------------------------------------------------------

/// `konijn mcp` running: lines in, answers out by id.
struct Mcp {
    child: std::process::Child,
    stdin: std::process::ChildStdin,
    answers: mpsc::Receiver<Value>,
    seen: Vec<Value>,
}

impl Mcp {
    fn start(app: &App) -> Mcp {
        let mut c = app.command(&["mcp"]);
        c.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null());
        let mut child = c.spawn().unwrap();
        let stdin = child.stdin.take().unwrap();
        let stdout = child.stdout.take().unwrap();
        let (tx, answers) = mpsc::channel();
        std::thread::spawn(move || {
            for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                let _ = tx.send(serde_json::from_str::<Value>(&line).unwrap());
            }
        });
        Mcp { child, stdin, answers, seen: Vec::new() }
    }

    fn send(&mut self, message: Value) {
        writeln!(self.stdin, "{message}").unwrap();
    }

    fn answer(&mut self, id: i64) -> Value {
        let deadline = Instant::now() + WAIT;
        loop {
            if let Some(at) = self.seen.iter().position(|a| a["id"] == id) {
                return self.seen.remove(at);
            }
            let left = deadline.saturating_duration_since(Instant::now());
            match self.answers.recv_timeout(left) {
                Ok(a) => self.seen.push(a),
                Err(_) => panic!("no answer to {id}; got {:?}", self.seen),
            }
        }
    }

    fn call(&mut self, id: i64, name: &str, arguments: Value) -> Value {
        self.send(json!({ "jsonrpc": "2.0", "id": id, "method": "tools/call", "params": { "name": name, "arguments": arguments } }));
        self.answer(id)
    }
}

fn text(answer: &Value) -> Value {
    assert_eq!(answer["result"]["isError"], false, "{answer}");
    serde_json::from_str(answer["result"]["content"][0]["text"].as_str().unwrap()).unwrap()
}

#[test]
fn the_mcp_server_talks_to_the_app() {
    let app = App::start(None);
    let mut mcp = Mcp::start(&app);
    mcp.send(json!({ "jsonrpc": "2.0", "id": 1, "method": "initialize", "params": { "protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": { "name": "test", "version": "1" } } }));
    assert_eq!(mcp.answer(1)["result"]["protocolVersion"], "2025-06-18");
    mcp.send(json!({ "jsonrpc": "2.0", "method": "notifications/initialized" }));

    let state = text(&mcp.call(2, "app_state", json!({})));
    assert_eq!(state["vault"]["root"], json!(app.vault));
    // The new operations are tools too.
    let commands = text(&mcp.call(21, "app_commands", json!({})));
    assert!(commands["commands"].as_array().unwrap().iter().any(|c| c["id"] == "daily.today"));
    let read = text(&mcp.call(22, "note_read", json!({ "path": "job/Spec.md" })));
    assert_eq!(read["text"], "Spec\nline two\nline three\n");
    let added = text(&mcp.call(23, "pane_add", json!({ "note": "job/Spec.md" })));
    assert_eq!(added["path"], ".konijn/panes/Spec.md");
    let put = text(&mcp.call(3, "pane_put", json!({ "name": "FromMcp", "body": "Hello" })));
    assert_eq!(put["created"], json!(true));
    app.wait("the pane", |v| v.panes.iter().any(|p| p.title == "FromMcp"));
    // An error keeps its code.
    let missing = mcp.call(31, "note_open", json!({ "path": "Nope.png" }));
    assert_eq!(missing["result"]["isError"], true);
    let error: Value = serde_json::from_str(missing["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
    assert_eq!(error["error"]["code"], konijn_api::FAILED);

    // The permission prompt: compact JSON text, as Claude Code reads it;
    // under its old name too.
    let answer = mcp.call(4, "agent_approve", json!({ "tool_name": "Bash", "input": { "command": "ls" }, "tool_use_id": "t" }));
    assert_eq!(answer["result"]["content"][0]["text"], r#"{"behavior":"allow","updatedInput":{"command":"ls"}}"#);
    let answer = mcp.call(41, "approve", json!({ "tool_name": "Bash", "input": { "command": "pwd" } }));
    assert_eq!(answer["result"]["content"][0]["text"], r#"{"behavior":"allow","updatedInput":{"command":"pwd"}}"#);

    // A question nobody answers yet, while other calls go on; cancelled,
    // it leaves the app and gets no answer.
    app.answer(Answer::Wait);
    mcp.send(json!({ "jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": { "name": "agent_approve", "arguments": { "tool_name": "Bash", "input": { "command": "make" } } } }));
    app.wait("the question", |v| v.approvals.len() == 1);
    assert_eq!(mcp.call(6, "app_state", json!({}))["result"]["isError"], false, "not held up");
    mcp.send(json!({ "jsonrpc": "2.0", "method": "notifications/cancelled", "params": { "requestId": 5, "reason": "user" } }));
    app.wait("the question gone", |v| v.approvals.is_empty());
    mcp.send(json!({ "jsonrpc": "2.0", "id": 7, "method": "ping" }));
    assert_eq!(mcp.answer(7)["result"], json!({}));
    assert!(mcp.seen.iter().all(|a| a["id"] != 5), "a cancelled call gets no answer");

    // Its input ends: a question still waiting goes, and it exits.
    mcp.send(json!({ "jsonrpc": "2.0", "id": 8, "method": "tools/call", "params": { "name": "agent_approve", "arguments": { "tool_name": "Bash", "input": {} } } }));
    app.wait("another question", |v| v.approvals.len() == 1);
    let Mcp { mut child, stdin, .. } = mcp;
    drop(stdin);
    let deadline = Instant::now() + WAIT;
    while child.try_wait().unwrap().is_none() {
        assert!(Instant::now() < deadline, "konijn mcp didn’t exit");
        std::thread::sleep(Duration::from_millis(10));
    }
    app.wait("no question", |v| v.approvals.is_empty());
}

// ----- agent runs ------------------------------------------------------------------------------

fn fake_agent(dir: &Path) -> PathBuf {
    let script = dir.join("fake-claude");
    let out = dir.join("out");
    std::fs::create_dir_all(&out).unwrap();
    let body = format!(
        "#!/bin/sh\nprintf '%s\\n' \"$@\" > '{out}/args.txt'\nenv | grep '^KONIJN_' | sort > '{out}/env.txt'\n'{BIN}' pane put FromAgent --body 'Hello from the agent' > '{out}/put.json'\necho '{{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"ok\"}}'\n",
        out = out.display()
    );
    std::fs::write(&script, body).unwrap();
    let mut perms = std::fs::metadata(&script).unwrap().permissions();
    std::os::unix::fs::PermissionsExt::set_mode(&mut perms, 0o755);
    std::fs::set_permissions(&script, perms).unwrap();
    script
}

#[test]
fn agent_runs_reach_the_app_through_their_mcp_config() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().canonicalize().unwrap();
    let script = fake_agent(&dir);
    let command = json!([script, "-p", "{prompt}", "--mcp-config", "{mcp_config}", "--permission-prompt-tool", "mcp__konijn__agent_approve"]);
    let app = App::start(Some(json!({ "agent_command": command })));
    app.runtime.dispatch(Event::Agent(AgentInput::Start { folder: Some("job".into()), skill: None, prompt: Some("Make a pane".into()), note: None, request: None }));
    app.wait("the run", |v| v.runs.first().is_some_and(|r| !matches!(r.state, konijn_app::agents::RunState::Starting | konijn_app::agents::RunState::Running)));
    let run = app.runtime.view().runs[0].clone();
    assert_eq!(run.state, konijn_app::agents::RunState::Done { ok: true }, "{run:?}");

    let config = app.support.join("mcp.json");
    let args = std::fs::read_to_string(dir.join("out/args.txt")).unwrap();
    let args: Vec<&str> = args.lines().collect();
    assert_eq!(args, ["-p", "Make a pane", "--mcp-config", config.to_str().unwrap(), "--permission-prompt-tool", "mcp__konijn__agent_approve"]);
    let mcp: Value = serde_json::from_str(&std::fs::read_to_string(&config).unwrap()).unwrap();
    assert_eq!(
        mcp,
        json!({ "mcpServers": { "konijn": { "command": BIN, "args": ["mcp"], "env": { "KONIJN_SOCKET": app.socket, "KONIJN_VAULT": app.vault } } } })
    );
    let env = std::fs::read_to_string(dir.join("out/env.txt")).unwrap();
    assert!(env.contains(&format!("KONIJN_SOCKET={}", app.socket.display())), "{env}");
    assert!(env.contains(&format!("KONIJN_RUN={}", run.id.0)), "{env}");
    // What the agent did through the bridge.
    let put: Value = serde_json::from_str(&std::fs::read_to_string(dir.join("out/put.json")).unwrap()).unwrap();
    assert_eq!(put["created"], true, "{put}");
    assert_eq!(app.disk(".konijn/panes/FromAgent.md"), "Hello from the agent\n");
    app.wait("its pane", |v| v.panes.iter().any(|p| p.title == "FromAgent"));
}

// ----- folders' scripts ----------------------------------------------------------------------

#[test]
fn a_folders_script_runs_from_the_command_line_and_reaches_the_app() {
    let app = App::start(None);
    let scripts = app.vault.join("job/.konijn/scripts");
    std::fs::create_dir_all(&scripts).unwrap();
    // No execute bit, as iCloud leaves it; `konijn` is the app's (first on its PATH).
    let body = "#!/bin/sh\n# description: Says hello\necho \"in $(basename \"$PWD\")\"\nkonijn app notify \"Hello from $(basename \"$KONIJN_FOLDER\")\" > /dev/null\necho done >&2\n";
    std::fs::write(scripts.join("hello.sh"), body).unwrap();
    app.wait("the script", |v| !v.scripts.is_empty());
    let (code, list) = app.konijn(&["script", "list", "--folder", "."]);
    assert_eq!(code, 0, "{list}");
    assert_eq!((list["folder"].clone(), list["scripts"][0]["name"].clone()), (json!("job"), json!("hello")));
    assert_eq!(list["scripts"][0]["description"], "Says hello");

    let (code, ran) = app.konijn(&["script", "run", "hello", "--folder", ".", "--wait"]);
    assert_eq!(code, 0, "{ran}");
    assert_eq!((ran["exit_code"].clone(), ran["stdout"].clone(), ran["stderr"].clone()), (json!(0), json!("in job\n"), json!("done\n")));
    app.wait("its notice", |v| v.notices.iter().any(|n| n.text == "Hello from job"));
    let out = app.command(&["script", "run", "hello", "--folder", ".", "--wait", "--plain"]).output().unwrap();
    assert_eq!(String::from_utf8_lossy(&out.stdout), "in job\n", "its output");
    // What isn't there says so.
    let (code, missing) = app.konijn(&["script", "run", "nope"]);
    assert_eq!(code, 1);
    assert!(missing["error"]["message"].as_str().unwrap().contains("has no script “nope”"), "{missing}");
}

// ----- starting the app ---------------------------------------------------------------------

/// Starts an [`App`] in `root` when asked, as `open` starts Konijn.
struct StartApp {
    root: PathBuf,
    app: Mutex<Option<App>>,
}

impl konijn_cli::call::Launcher for StartApp {
    fn launch(&self) -> Result<(), String> {
        *self.app.lock() = Some(App::start_in(&self.root, None));
        Ok(())
    }
}

#[test]
fn a_call_starts_the_app_when_it_isnt_running() {
    use konijn_api::mcp::{Cancel, Caller};
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().canonicalize().unwrap();
    let launcher = Arc::new(StartApp { root: root.clone(), app: Mutex::new(None) });
    let env = konijn_cli::Env {
        socket: root.join("support/konijn.sock"),
        vault: Some(root.join("Vault")),
        cwd: root.join("Vault/job"),
        ..konijn_cli::Env::default()
    };
    assert!(env.may_launch());
    let caller = konijn_cli::call::AppCaller::new(env, launcher.clone());
    // It answers once the vault and its panes are in.
    let list = caller.call("pane.list", json!({}), &Cancel::new()).unwrap();
    assert_eq!(list["panes"][0]["title"], "Day", "{list}");
    let app = launcher.app.lock().take().expect("started");
    let put = caller.call("pane.put", json!({ "name": "Started", "body": "Hi", "folder": "." }), &Cancel::new()).unwrap();
    assert_eq!(put["path"], "job/.konijn/panes/Started.md");
    assert!(launcher.app.lock().is_none(), "not started twice");
    drop(app);
}

#[test]
fn shutdown_removes_the_socket() {
    let app = App::start(None);
    let socket = app.socket.clone();
    drop(app);
    assert!(!socket.exists());
}
