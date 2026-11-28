//! The agents' bridge against the in-memory shell: every operation of the
//! registry handled, what `app.state` says, opening, revealing and
//! notifying, panes written, pinned and closed, requests waiting for the
//! vault, approvals answered, denied and timed out, and agent runs started
//! with Konijn's MCP server.

use serde_json::{Value, json};

use super::*;
use crate::bridge::{self, BridgeEvent, BridgeInfo, BridgeRequest};
use crate::view::ApprovalView;

pub(super) const DAY: &str = "daily/2026-11-23/2026-11-23.md";

pub(super) fn bridge_vault() -> Vec<(&'static str, &'static str)> {
    vec![
        ("Welcome.md", "Hello\n"),
        (DAY, "# 2026-11-23\n- [ ] call Bob\n- [ ] write 😀 more\n"),
        ("job/Spec.md", "Spec\nline two\nline three\n"),
        (".konijn/panes/day.md", "---\ntitle: Day\n---\nToday\n"),
        ("job/.konijn/panes/job.md", "---\ntitle: Job\n---\nJob things\n"),
    ]
}

pub(super) fn info(approvals: bool, helper: bool) -> BridgeInfo {
    BridgeInfo {
        socket: "/support/konijn.sock".into(),
        mcp_config: "/support/mcp.json".into(),
        helper: helper.then(|| "/Applications/Konijn.app/Contents/Helpers/konijn".into()),
        approvals,
        shell: true,
    }
}

pub(super) fn shell() -> Shell {
    let mut shell = Shell::new(&bridge_vault());
    shell.fake = Some(super::api::FakeShell::default());
    shell.send(Event::Bridge(BridgeEvent::Ready(info(true, true))));
    shell
}

impl Shell {
    /// Sends a request on connection `conn`; its id.
    pub(super) fn request_on(&mut self, conn: u64, method: &str, params: Value) -> u64 {
        self.request_as(conn, method, params, false)
    }

    /// Sends a request on connection `conn`, over remote access if `remote`; its id.
    pub(super) fn request_as(&mut self, conn: u64, method: &str, params: Value, remote: bool) -> u64 {
        static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(100);
        let id = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        self.send(Event::Bridge(BridgeEvent::Request(BridgeRequest { conn, id, method: method.into(), params, remote })));
        id
    }

    /// The answer to request `id`, if there is one.
    pub(super) fn answer(&self, id: u64) -> Option<Result<Value, BridgeError>> {
        self.bridge.iter().find(|(_, i, _)| *i == id).map(|(_, _, r)| r.clone().map(|t| serde_json::from_str(&t).unwrap()))
    }

    /// A request answered at once.
    pub(super) fn ask_core(&mut self, method: &str, params: Value) -> Result<Value, BridgeError> {
        let id = self.request_on(1, method, params);
        self.answer(id).unwrap_or_else(|| panic!("{method} wasn't answered"))
    }

    pub(super) fn ok(&mut self, method: &str, params: Value) -> Value {
        self.ask_core(method, params).unwrap_or_else(|e| panic!("{method}: {e:?}"))
    }

    fn approvals(&self) -> Vec<ApprovalView> {
        self.view().approvals.iter().cloned().collect()
    }

    pub(super) fn show_note(&mut self, path: &str) {
        self.send(Event::Window(self.window().id, WindowInput::Open { path: path.into(), new_window: false }));
    }
}

// ----- what the user sees ------------------------------------------------------------------

#[test]
fn app_state_says_the_note_the_selection_and_the_panes() {
    let mut shell = shell();
    shell.show_note(DAY);
    // The editor selects "write 😀" (UTF-16: the emoji is two units).
    let text = shell.note().text.clone();
    let start = paths::utf16_len(&text[..text.find("write").unwrap()]) as u32;
    let note = shell.note().id;
    shell.send(Event::Editor(note, EditorInput::Select { anchor: start + 8, head: start }));
    let state = shell.ok("app.state", json!({}));
    assert_eq!(state["vault"], json!({ "root": "/v", "name": "v" }));
    assert_eq!(state["note"]["path"], DAY);
    assert_eq!(state["note"]["abs_path"], format!("/v/{DAY}"));
    assert_eq!(state["note"]["title"], "2026-11-23");
    assert_eq!(state["note"]["folder"], "daily/2026-11-23");
    assert_eq!(state["selection"], json!({ "start": start, "end": start + 8, "line": 3, "text": "write 😀", "truncated": false }));
    // The vault's pane shows in every window; the job's only with a job note.
    let titles = |s: &Value| s["panes"].as_array().unwrap().iter().map(|p| p["title"].as_str().unwrap().to_string()).collect::<Vec<_>>();
    assert_eq!(titles(&state), ["Day"]);
    assert_eq!(state["panes"][0]["path"], ".konijn/panes/day.md");
    assert_eq!(state["windows"], json!([{ "id": shell.window().id.0, "title": "2026-11-23", "note": DAY, "active": true }]));
    assert_eq!(state["runs"], json!([]));
    shell.show_note("job/Spec.md");
    let state = shell.ok("app.state", json!({}));
    assert_eq!(titles(&state), ["Job", "Day"]);
    assert_eq!(state["selection"], Value::Null, "the new note's editor hasn't said yet");
    // Version and ping.
    assert_eq!(shell.ok("ping", json!({}))["version"], bridge::VERSION);
}

#[test]
fn note_open_opens_a_note_at_a_line_and_in_a_new_tab() {
    let mut shell = shell();
    shell.show_note("Welcome.md");
    let opened = shell.ok("note.open", json!({ "path": "/v/job/Spec.md", "line": 3 }));
    assert_eq!(opened, json!({ "path": "job/Spec.md", "abs_path": "/v/job/Spec.md" }));
    assert_eq!(shell.note_path().as_deref(), Some("job/Spec.md"));
    assert_eq!(shell.note().caret, Some(paths::utf16_len("Spec\nline two\n") as u32));
    // A note's name, in a new tab.
    shell.ok("note.open", json!({ "path": "Welcome", "new_tab": true }));
    assert_eq!(shell.titles(), ["Spec", "Welcome"]);
    assert_eq!(shell.note_path().as_deref(), Some("Welcome.md"));
    let missing = shell.ask_core("note.open", json!({ "path": "nope.png" })).unwrap_err();
    assert_eq!(missing.code, bridge::FAILED);
    assert_eq!(shell.ask_core("note.open", json!({ "path": "job" })).unwrap_err().code, bridge::FAILED, "a folder isn’t a note");
    // `konijn://open` reads paths the same way; what isn't a note it lets be.
    shell.send(Event::OpenUrl("konijn://open?path=job".into()));
    shell.send(Event::OpenUrl("konijn://open?path=nope.png".into()));
    assert_eq!(shell.note_path().as_deref(), Some("Welcome.md"));
    shell.send(Event::OpenUrl("konijn://open?path=job%2FSpec&line=2".into()));
    assert_eq!(shell.note_path().as_deref(), Some("job/Spec.md"));
    assert_eq!(shell.note().caret, Some(paths::utf16_len("Spec\n") as u32));
    assert_eq!(shell.ask_core("note.open", json!({})).unwrap_err().code, bridge::INVALID_PARAMS);
    assert_eq!(shell.ask_core("note.open", json!({ "path": "Welcome", "line": 0 })).unwrap_err().code, bridge::INVALID_PARAMS);
}

#[test]
fn sidebar_reveal_shows_a_file_in_the_sidebar_or_the_finder() {
    let mut shell = shell();
    shell.send(Event::Sidebar(SidebarInput::SetVisible(false)));
    let shown = shell.ok("sidebar.reveal", json!({ "path": "job/Spec.md" }));
    assert_eq!(shown["shown_in"], "sidebar");
    let v = shell.view();
    assert!(v.sidebar.visible);
    assert_eq!(v.sidebar.reveal.as_ref().map(|(p, _)| p.as_str()), Some("job/Spec.md"));
    assert!(shell.rows().contains(&"  Spec".to_string()), "its folder opened: {:?}", shell.rows());
    // Hidden files aren't in the tree: the Finder shows them.
    assert_eq!(shell.ok("sidebar.reveal", json!({ "path": ".konijn/panes/day.md" }))["shown_in"], "finder");
    assert!(shell.platform.contains(&PlatformOp::Reveal("/v/.konijn/panes/day.md".into())));
    assert_eq!(shell.ok("sidebar.reveal", json!({ "path": "Welcome.md", "finder": true }))["shown_in"], "finder");
    assert!(shell.platform.contains(&PlatformOp::Reveal("/v/Welcome.md".into())));
}

#[test]
fn app_notify_posts_a_notification_and_a_notice() {
    let mut shell = shell();
    assert_eq!(shell.ok("app.notify", json!({ "text": "The week is summarized.", "title": "Weekly" })), json!({ "notified": true }));
    assert!(shell.platform.contains(&PlatformOp::Notify { title: Some("Weekly".into()), body: "The week is summarized.".into() }));
    assert!(shell.notices().contains(&"Weekly: The week is summarized.".to_string()));
    shell.ok("app.notify", json!({ "text": "Done" }));
    assert!(shell.platform.contains(&PlatformOp::Notify { title: None, body: "Done".into() }));
    assert_eq!(shell.ask_core("app.notify", json!({ "text": "  " })).unwrap_err().code, bridge::INVALID_PARAMS);
}

#[test]
fn unknown_methods_and_other_vaults_are_errors() {
    let mut shell = shell();
    assert_eq!(shell.ask_core("ui_dance", json!({})).unwrap_err().code, bridge::METHOD_NOT_FOUND);
    let other = shell.ask_core("pane.list", json!({ "vault": "/elsewhere" })).unwrap_err();
    assert_eq!(other.code, bridge::OTHER_VAULT);
    // A folder of the open vault is the open vault.
    assert!(shell.ask_core("pane.list", json!({ "vault": "/v/job" })).is_ok());
    // The old names are gone.
    assert_eq!(shell.ask_core("ui_state", json!({})).unwrap_err().code, bridge::METHOD_NOT_FOUND);
    // No vault open (the settings have none).
    let mut bare = Shell::with(&bridge_vault(), &[]);
    assert_eq!(bare.ask_core("pane.list", json!({})).unwrap_err().code, bridge::NO_VAULT);
    assert_eq!(bare.ok("app.state", json!({}))["vault"], Value::Null);
}

#[test]
fn every_operation_of_the_registry_has_a_handler() {
    let mut shell = shell();
    for op in konijn_api::OPS {
        let answer = shell.ask_core(op.name, json!({}));
        assert_ne!(answer.err().map(|e| e.code), Some(bridge::METHOD_NOT_FOUND), "{} has no handler", op.name);
    }
    let ops: Vec<&str> = konijn_api::OPS.iter().map(|o| o.name).collect();
    let handled: Vec<&str> = bridge::HANDLERS.iter().map(|(n, _)| *n).collect();
    assert_eq!(handled, ops, "the bridge handles what the registry has, nothing else");
}

#[test]
fn requests_wait_for_the_vault_on_its_way() {
    // A Konijn just started for a request: the settings aren't read yet.
    let mut shell = Shell::bare(&bridge_vault(), &[("settings.json", r#"{"vault": "/v"}"#)]);
    let early = shell.request_on(9, "pane.list", json!({}));
    let state = shell.request_on(9, "app.state", json!({}));
    let gone = shell.request_on(10, "pane.list", json!({}));
    let ping = shell.request_on(9, "ping", json!({}));
    assert!(shell.answer(ping).is_some(), "ping doesn't wait");
    assert_eq!((shell.answer(early), shell.answer(state)), (None, None));
    shell.send(Event::Bridge(BridgeEvent::Closed(10)));
    shell.send(Event::Start { seed: 7, now: time(0) });
    let panes = shell.answer(early).expect("answered once the vault is open").unwrap();
    assert!(panes["panes"].as_array().unwrap().iter().any(|p| p["name"] == "day"), "{panes}");
    assert_eq!(shell.answer(state).unwrap().unwrap()["vault"]["root"], "/v");
    assert_eq!(shell.answer(gone), None, "its connection closed: dropped");
}

// ----- panes ------------------------------------------------------------------------------------

#[test]
fn pane_put_writes_a_pane_and_keeps_what_the_user_set() {
    let mut shell = shell();
    shell.show_note("job/Spec.md");
    let put = shell.ok("pane.put", json!({ "name": "Inbox", "body": "- 3 new mails\n", "title": "Inbox: 3", "icon": "tray", "folder": "job" }));
    assert_eq!(put, json!({ "path": "job/.konijn/panes/Inbox.md", "abs_path": "/v/job/.konijn/panes/Inbox.md", "created": true, "changed": true }));
    assert_eq!(shell.disk("job/.konijn/panes/Inbox.md"), "---\ntitle: \"Inbox: 3\"\nicon: tray\n---\n- 3 new mails\n");
    // The rescan finds it, and the window shows it.
    let list = shell.ok("pane.list", json!({}));
    let inbox = list["panes"].as_array().unwrap().iter().find(|p| p["name"] == "Inbox").cloned().unwrap();
    assert_eq!((inbox["title"].clone(), inbox["folder"].clone(), inbox["shown"].clone()), (json!("Inbox: 3"), json!("job"), json!(true)));
    // The user pins it; a new body keeps that.
    shell.ok("pane.pin", json!({ "pane": "Inbox", "folder": "job" }));
    assert!(shell.disk("job/.konijn/panes/Inbox.md").contains("pinned: true"));
    let again = shell.ok("pane.put", json!({ "name": "Inbox.md", "body": "- nothing new\n", "folder": "/v/job" }));
    assert_eq!((again["created"].clone(), again["changed"].clone()), (json!(false), json!(true)));
    let text = shell.disk("job/.konijn/panes/Inbox.md");
    assert!(text.contains("pinned: true") && text.contains("title: \"Inbox: 3\"") && text.ends_with("---\n- nothing new\n"), "{text}");
    // The same again changes nothing.
    let same = shell.ok("pane.put", json!({ "name": "Inbox", "body": "- nothing new\n", "folder": "job" }));
    assert_eq!(same["changed"], json!(false));
    // The vault's panes folder is made when missing.
    shell.files.retain(|p, _| !p.starts_with("/v/.konijn"));
    shell.folders.retain(|p| !p.starts_with("/v/.konijn"));
    shell.ok("pane.put", json!({ "name": "Week", "body": "W", "pinned": true, "order": 2 }));
    assert_eq!(shell.disk(".konijn/panes/Week.md"), "---\npinned: true\norder: 2\n---\nW\n");
}

#[test]
fn pane_put_turns_down_what_it_cant_write() {
    let mut shell = shell();
    let code = |shell: &mut Shell, params: Value| shell.ask_core("pane.put", params).unwrap_err().code;
    assert_eq!(code(&mut shell, json!({ "body": "x" })), bridge::INVALID_PARAMS);
    assert_eq!(code(&mut shell, json!({ "name": "x" })), bridge::INVALID_PARAMS);
    assert_eq!(code(&mut shell, json!({ "name": "../x", "body": "x" })), bridge::INVALID_PARAMS);
    assert_eq!(code(&mut shell, json!({ "name": ".x", "body": "x" })), bridge::INVALID_PARAMS);
    assert_eq!(code(&mut shell, json!({ "name": "x", "body": "x", "folder": "nowhere" })), bridge::INVALID_PARAMS);
    assert_eq!(code(&mut shell, json!({ "name": "x", "body": "x", "pinned": "yes" })), bridge::INVALID_PARAMS);
    shell.read_only_dirs.push("/v/.konijn".into());
    let failed = shell.ask_core("pane.put", json!({ "name": "x", "body": "x" })).unwrap_err();
    assert_eq!(failed.code, bridge::FAILED);
    assert!(failed.message.contains("Permission denied"), "{failed:?}");
}

#[test]
fn pane_pin_and_close_find_panes_by_name_or_path() {
    let mut shell = shell();
    shell.show_note("job/Spec.md");
    let pinned = shell.ok("pane.pin", json!({ "pane": "day" }));
    assert_eq!(pinned, json!({ "path": ".konijn/panes/day.md", "abs_path": "/v/.konijn/panes/day.md", "pinned": true }));
    shell.advance(10);
    assert!(shell.disk(".konijn/panes/day.md").contains("pinned: true\norder: 1"), "{}", shell.disk(".konijn/panes/day.md"));
    shell.ok("pane.unpin", json!({ "pane": "/v/.konijn/panes/day.md" }));
    assert!(shell.disk(".konijn/panes/day.md").contains("pinned: false"));
    // A name in a folder; an unknown one; a path that isn't a pane.
    assert_eq!(shell.ok("pane.close", json!({ "pane": "job", "folder": "job" }))["removed"], json!(true));
    assert!(shell.trashed.contains(&"/v/job/.konijn/panes/job.md".to_string()));
    assert!(!shell.exists("job/.konijn/panes/job.md"));
    assert_eq!(shell.ask_core("pane.close", json!({ "pane": "nope" })).unwrap_err().code, bridge::FAILED);
    assert_eq!(shell.ask_core("pane.pin", json!({ "pane": "job/Spec.md" })).unwrap_err().code, bridge::INVALID_PARAMS);
    assert_eq!(shell.ask_core("pane.close", json!({})).unwrap_err().code, bridge::INVALID_PARAMS);
    // Written a moment ago, before a scan found it: pinned all the same.
    shell.files.insert("/v/.konijn/panes/new.md".into(), File { raw: "Fresh\n".into(), lossy: false, ino: 999, mtime: 1, ctime: 1, birth: 1 });
    shell.ok("pane.pin", json!({ "pane": "new" }));
    assert_eq!(shell.disk(".konijn/panes/new.md"), "---\npinned: true\n---\nFresh\n");
}

#[test]
fn a_pinned_pane_isnt_closed() {
    let mut shell = shell();
    shell.ok("pane.pin", json!({ "pane": "day" }));
    shell.advance(10);
    let refused = shell.ask_core("pane.close", json!({ "pane": "day" })).unwrap_err();
    assert_eq!(refused.code, bridge::FAILED);
    assert!(refused.message.contains("pinned") && refused.message.contains("unpin it first"), "{refused:?}");
    assert!(shell.exists(".konijn/panes/day.md") && shell.trashed.is_empty());
    // Not scanned yet: its file says.
    shell.files.insert("/v/.konijn/panes/new.md".into(), File { raw: "---\npinned: true\n---\nx\n".into(), lossy: false, ino: 998, mtime: 1, ctime: 1, birth: 1 });
    assert!(shell.ask_core("pane.close", json!({ "pane": "new" })).unwrap_err().message.contains("pinned"));
    // Unpinned, it goes.
    shell.ok("pane.unpin", json!({ "pane": "day" }));
    shell.advance(10);
    assert_eq!(shell.ok("pane.close", json!({ "pane": "day" }))["removed"], json!(true));
    assert!(shell.trashed.contains(&"/v/.konijn/panes/day.md".to_string()));
}

#[test]
fn pane_list_takes_a_folder() {
    let mut shell = shell();
    let names = |v: &Value| v["panes"].as_array().unwrap().iter().map(|p| p["name"].as_str().unwrap().to_string()).collect::<Vec<_>>();
    assert_eq!(names(&shell.ok("pane.list", json!({}))).len(), 2);
    assert_eq!(names(&shell.ok("pane.list", json!({ "folder": "job" }))), ["job"]);
    assert_eq!(names(&shell.ok("pane.list", json!({ "folder": "/v" }))), ["day"]);
    assert_eq!(shell.ask_core("pane.list", json!({ "folder": "nowhere" })).unwrap_err().code, bridge::INVALID_PARAMS);
    assert_eq!(shell.ask_core("pane.list", json!({ "folder": "job", "vault": "/elsewhere" })).unwrap_err().code, bridge::OTHER_VAULT);
}

// ----- approvals --------------------------------------------------------------------------------

fn approve_params(command: &str) -> Value {
    json!({ "tool_name": "Bash", "input": { "command": command, "description": "Push it" }, "tool_use_id": "toolu_9" })
}

#[test]
fn an_approval_waits_for_the_user() {
    let mut shell = shell();
    let id = shell.request_on(3, "agent.approve", approve_params("git push"));
    assert_eq!(shell.answer(id), None, "it waits");
    let a = shell.approvals();
    assert_eq!(a.len(), 1);
    assert_eq!((a[0].tool.as_str(), a[0].summary.as_str(), a[0].details.as_str()), ("Bash", "Bash: git push", "git push\n\nPush it"));
    assert_eq!(a[0].run, None);
    assert_eq!(shell.ok("app.state", json!({}))["approvals_waiting"], json!(1));
    // Allowed: the input goes back as it was.
    shell.send(Event::Approve { id: a[0].id, allow: true });
    assert_eq!(shell.answer(id), Some(Ok(json!({ "behavior": "allow", "updatedInput": { "command": "git push", "description": "Push it" } }))));
    assert!(shell.approvals().is_empty());
    // Denied.
    let id = shell.request_on(3, "agent.approve", approve_params("rm -rf /"));
    let a = shell.approvals()[0].id;
    shell.send(Event::Approve { id: a, allow: false });
    assert_eq!(shell.answer(id), Some(Ok(json!({ "behavior": "deny", "message": bridge::DENIED }))));
    // An answer twice does nothing.
    let answers = shell.bridge.len();
    shell.send(Event::Approve { id: a, allow: true });
    assert_eq!(shell.bridge.len(), answers);
}

#[test]
fn an_approval_times_out_or_goes_with_its_connection() {
    let mut shell = shell();
    let mut params = approve_params("make");
    params["timeout_ms"] = json!(5000);
    let id = shell.request_on(4, "agent.approve", params);
    shell.advance(4999);
    assert_eq!(shell.answer(id), None);
    shell.advance(1);
    assert_eq!(shell.answer(id), Some(Ok(json!({ "behavior": "deny", "message": bridge::TIMED_OUT }))));
    assert!(shell.approvals().is_empty());
    // The default is ten minutes.
    let id = shell.request_on(4, "agent.approve", approve_params("make"));
    shell.advance(bridge::APPROVE_TIMEOUT_MS - 1);
    assert_eq!(shell.answer(id), None);
    shell.advance(1);
    assert!(shell.answer(id).is_some());
    // The agent went away: its question goes, unanswered.
    let id = shell.request_on(5, "agent.approve", approve_params("make"));
    shell.send(Event::Bridge(BridgeEvent::Closed(5)));
    assert!(shell.approvals().is_empty());
    assert_eq!(shell.answer(id), None);
}

#[test]
fn without_a_shell_that_asks_approvals_are_denied_at_once() {
    let mut shell = Shell::new(&bridge_vault());
    // The bridge hasn't said anything: no approvals.
    assert_eq!(shell.ok("agent.approve", approve_params("ls")), json!({ "behavior": "deny", "message": bridge::NO_APPROVALS }));
    shell.send(Event::Bridge(BridgeEvent::Ready(info(false, true))));
    assert_eq!(shell.ok("agent.approve", approve_params("ls"))["behavior"], "deny");
    assert!(shell.approvals().is_empty());
    assert_eq!(shell.ask_core("agent.approve", json!({ "input": {} })).unwrap_err().code, bridge::INVALID_PARAMS);
}

// ----- agent runs -----------------------------------------------------------------------------

fn start_run(shell: &mut Shell, prompt: &str) -> view::RunView {
    shell.send(Event::Agent(AgentInput::Start { folder: Some("job".into()), skill: None, prompt: Some(prompt.into()), note: None, request: None }));
    shell.view().runs[0].clone()
}

fn start_args(shell: &Shell, run: &view::RunView) -> (Vec<String>, Vec<(String, String)>) {
    let (_, req) = shell.agent_runs.iter().find(|(r, _)| *r == run.id.0).expect("started");
    let AgentOp::Start { args, env, .. } = req.operation.clone() else { panic!() };
    (args, env)
}

#[test]
fn runs_get_konijns_mcp_server_and_its_permission_prompt() {
    let mut shell = shell();
    let run = start_run(&mut shell, "Tidy up");
    // mcp.json first, then the program.
    let mcp: Value = serde_json::from_str(&shell.store["mcp.json"]).unwrap();
    assert_eq!(
        mcp,
        json!({ "mcpServers": { "konijn": {
            "command": "/Applications/Konijn.app/Contents/Helpers/konijn",
            "args": ["mcp"],
            "env": { "KONIJN_SOCKET": "/support/konijn.sock", "KONIJN_VAULT": "/v" },
        } } })
    );
    let (args, env) = start_args(&shell, &run);
    assert_eq!(args[7..], ["--permission-mode", "acceptEdits", "--mcp-config", "/support/mcp.json", "--permission-prompt-tool", "mcp__konijn__agent_approve"]);
    for op in konijn_api::OPS {
        assert!(args[6].contains(&format!("\n- {}: ", konijn_api::mcp::tool_name(op))), "the system prompt tells of {}", op.name);
    }
    assert!(env.contains(&("KONIJN_SOCKET".into(), "/support/konijn.sock".into())));
    assert!(env.contains(&("KONIJN_RUN".into(), run.id.0.to_string())));
    // `konijn` is on its PATH, for the command line.
    let (_, req) = shell.agent_runs.iter().find(|(r, _)| *r == run.id.0).unwrap();
    let AgentOp::Start { path_first, .. } = req.operation.clone() else { panic!() };
    assert_eq!(path_first, ["/Applications/Konijn.app/Contents/Helpers"]);

    // Its approvals show its title and its pane says it waits.
    shell.agent_running(&run);
    let mut params = approve_params("git push");
    params["run"] = json!(run.id.0.to_string());
    let id = shell.request_on(7, "agent.approve", params);
    let a = shell.approvals();
    assert_eq!((a[0].run, a[0].run_title.as_deref()), (Some(run.id), Some("Run: Tidy up")));
    assert!(shell.run_pane_text(&run).contains("Waiting for you to allow `Bash: git push`"), "{}", shell.run_pane_text(&run));
    // A second question waits behind the first: the pane names the one the
    // sheet shows now, the oldest.
    let mut second = approve_params("rm -rf build");
    second["run"] = json!(run.id.0.to_string());
    let id2 = shell.request_on(8, "agent.approve", second);
    assert_eq!(shell.approvals().len(), 2);
    assert!(shell.run_pane_text(&run).contains("`Bash: git push`"), "{}", shell.run_pane_text(&run));
    // The run ends: what it asked is denied.
    shell.agent_event(&run, AgentEvent::Exited { code: Some(0) });
    assert_eq!(shell.answer(id).unwrap().unwrap()["behavior"], "deny");
    assert_eq!(shell.answer(id2).unwrap().unwrap()["behavior"], "deny");
    assert!(shell.approvals().is_empty());
    assert!(!shell.run_pane_text(&run).contains("Waiting"));
}

#[test]
fn an_approval_finds_its_run_by_the_tool_call() {
    let mut shell = shell();
    let run = start_run(&mut shell, "Push");
    shell.agent_running(&run);
    let line = r#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_9","name":"Bash","input":{"command":"git push"}}]}}"#;
    shell.agent_event(&run, AgentEvent::Line(line.into()));
    shell.request_on(7, "agent.approve", approve_params("git push"));
    assert_eq!(shell.approvals()[0].run, Some(run.id));
}

#[test]
fn runs_go_without_what_isnt_there() {
    // A shell that doesn't ask: the server, not the permission prompt.
    let mut shell = Shell::new(&bridge_vault());
    shell.send(Event::Bridge(BridgeEvent::Ready(info(false, true))));
    let run = start_run(&mut shell, "a");
    let (args, _) = start_args(&shell, &run);
    assert_eq!(args[7..], ["--permission-mode", "acceptEdits", "--mcp-config", "/support/mcp.json"]);
    // No `konijn` program: no server either, but the socket for scripts.
    let mut shell = Shell::new(&bridge_vault());
    shell.send(Event::Bridge(BridgeEvent::Ready(info(true, false))));
    let run = start_run(&mut shell, "b");
    let (args, env) = start_args(&shell, &run);
    assert_eq!(args[7..], ["--permission-mode", "acceptEdits"]);
    assert!(!shell.store.contains_key("mcp.json"));
    assert!(env.iter().any(|(k, _)| k == "KONIJN_SOCKET"));
    // No bridge at all: as before.
    let mut shell = Shell::new(&bridge_vault());
    let run = start_run(&mut shell, "c");
    let (args, env) = start_args(&shell, &run);
    assert_eq!(args[7..], ["--permission-mode", "acceptEdits"]);
    assert!(!env.iter().any(|(k, _)| k == "KONIJN_SOCKET"));
    assert_eq!(crate::agents::without_unavailable(vec!["x".into(), "--mcp-config".into()], false, false), ["x", "--mcp-config"]);
    assert_eq!(
        crate::agents::without_bridge(
            ["a", "--mcp-config", "/s/mcp.json", "--mcp-config", "/mine.json", "--permission-prompt-tool", "mcp__konijn__approve"]
                .map(String::from)
                .to_vec(),
            "/s/mcp.json"
        ),
        ["a", "--mcp-config", "/mine.json"]
    );
}

#[test]
fn a_run_cancelled_before_it_started_never_starts() {
    let mut shell = shell();
    shell.hold_mcp = true;
    let run = start_run(&mut shell, "x");
    assert!(shell.agent_runs.is_empty(), "it waits for mcp.json");
    assert_eq!(shell.view().runs[0].state, crate::agents::RunState::Starting);
    shell.send(Event::Agent(AgentInput::Cancel(run.id)));
    let mut req = shell.held_store.remove(0);
    let effects = shell.core.resolve(&mut req, StoreOutput::Saved).unwrap();
    shell.run(effects);
    assert!(shell.agent_runs.is_empty());
    assert_eq!(shell.view().runs[0].state, crate::agents::RunState::Cancelled);
    // mcp.json can't be written: the run starts without Konijn's server.
    let run = start_run(&mut shell, "y");
    let mut req = shell.held_store.remove(0);
    let effects = shell.core.resolve(&mut req, StoreOutput::Failed("disk full".into())).unwrap();
    shell.run(effects);
    let (args, _) = start_args(&shell, &run);
    assert_eq!(args[7..], ["--permission-mode", "acceptEdits"]);
}

impl Shell {
    pub(super) fn agent_event(&mut self, run: &view::RunView, event: AgentEvent) {
        let mut effects = Vec::new();
        if let Some((_, req)) = self.agent_runs.iter_mut().find(|(r, _)| *r == run.id.0) {
            effects = self.core.resolve(req, event).unwrap();
        }
        self.run(effects);
    }

    pub(super) fn agent_running(&mut self, run: &view::RunView) {
        self.agent_event(run, AgentEvent::Started { pid: 42 });
    }

    fn run_pane_text(&self, run: &view::RunView) -> String {
        let v = self.view();
        let pane = v.panes.iter().find(|p| p.run == Some(run.id)).expect("its pane");
        (*pane.text.clone().unwrap()).clone()
    }
}
