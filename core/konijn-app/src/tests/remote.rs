//! Remote access against the in-memory shell: what the runtime is told to
//! listen on as the settings change, what it says back (Settings, a
//! notice), and requests over it: the operations only local callers have
//! refused, and `app.run` starting no agent.

use serde_json::json;

use super::bridge::{info, shell};
use super::*;
use crate::bridge::{self, BridgeEvent, RemoteStatus};

fn listen(address: &str, port: u16) -> BridgeOp {
    BridgeOp::Remote(Some(RemoteListen { address: address.into(), port }))
}

#[test]
fn the_runtime_is_told_where_remote_access_listens_as_the_settings_change() {
    let mut shell = shell();
    assert_eq!(shell.remote_ops, [BridgeOp::Remote(None)], "off by default: told once");
    shell.send(Event::Settings(SettingsEdit::RemoteMcpEnabled(true)));
    assert_eq!(shell.remote_ops[1..], [listen("127.0.0.1", 7337)]);
    // Another port, another address: bound again; the same again: nothing.
    shell.send(Event::Settings(SettingsEdit::RemoteMcpPort(7400)));
    shell.send(Event::Settings(SettingsEdit::RemoteMcpPort(7400)));
    shell.send(Event::Settings(SettingsEdit::RemoteMcpAddress(" 100.64.0.7 ".into())));
    assert_eq!(shell.remote_ops[2..], [listen("127.0.0.1", 7400), listen("100.64.0.7", 7400)]);
    // Empty is the default address.
    shell.send(Event::Settings(SettingsEdit::RemoteMcpAddress("  ".into())));
    assert_eq!(shell.remote_ops.last(), Some(&listen("127.0.0.1", 7400)));
    assert_eq!(shell.view().settings.remote_mcp.address, "127.0.0.1");
    // A new token; off again.
    shell.send(Event::Settings(SettingsEdit::RemoteMcpNewToken));
    assert_eq!(shell.remote_ops.last(), Some(&BridgeOp::NewToken));
    shell.send(Event::Settings(SettingsEdit::RemoteMcpEnabled(false)));
    assert_eq!(shell.remote_ops.last(), Some(&BridgeOp::Remote(None)));
    // Written to settings.json.
    shell.advance(settings::SAVE_DELAY_MS);
    let saved: serde_json::Value = serde_json::from_str(&shell.saves.iter().rev().find(|(f, _)| *f == StoreFile::Settings).unwrap().1).unwrap();
    assert_eq!(saved["remote_mcp"], json!({ "address": "127.0.0.1", "enabled": false, "port": 7400 }));
}

#[test]
fn without_a_bridge_or_before_the_settings_nothing_is_said() {
    // No bridge (iOS): nothing.
    let mut shell = Shell::new(&super::bridge::bridge_vault());
    shell.send(Event::Settings(SettingsEdit::RemoteMcpEnabled(true)));
    shell.send(Event::Settings(SettingsEdit::RemoteMcpNewToken));
    assert!(shell.remote_ops.is_empty());
    // The bridge comes before the settings: told once they are read, as they say.
    let mut shell = Shell::bare(&super::bridge::bridge_vault(), &[("settings.json", r#"{"vault": "/v", "remote_mcp": {"enabled": true, "port": 0}}"#)]);
    shell.send(Event::Bridge(BridgeEvent::Ready(info(true, true))));
    assert!(shell.remote_ops.is_empty(), "not started yet");
    shell.send(Event::Start { seed: 7, now: time(0) });
    assert_eq!(shell.remote_ops, [listen("127.0.0.1", 0)]);
}

#[test]
fn what_the_runtime_says_shows_and_a_failure_is_a_notice() {
    let mut shell = shell();
    let listening = RemoteStatus { listening: Some("127.0.0.1:7337".into()), error: None, token: Some("t0k3n".into()) };
    shell.send(Event::Bridge(BridgeEvent::Remote(listening.clone())));
    assert_eq!(*shell.view().remote_mcp, listening);
    assert!(shell.notices().is_empty());
    let failed = RemoteStatus { listening: None, error: Some("127.0.0.1:7337 is in use".into()), token: Some("t0k3n".into()) };
    shell.send(Event::Bridge(BridgeEvent::Remote(failed.clone())));
    assert_eq!(shell.notices(), ["Remote access is off: 127.0.0.1:7337 is in use"]);
    assert_eq!(*shell.view().remote_mcp, failed);
    // The same failure again isn't a second notice.
    let before = shell.view().notices.clone();
    shell.send(Event::Bridge(BridgeEvent::Remote(failed)));
    assert_eq!(shell.view().notices, before);
}

#[test]
fn remote_access_offers_only_the_remote_operations() {
    let mut shell = shell();
    let remote = |shell: &mut Shell, method: &str, params: serde_json::Value| {
        let id = shell.request_as(9, method, params, true);
        shell.answer(id).unwrap_or_else(|| panic!("{method} wasn't answered"))
    };
    assert_eq!(remote(&mut shell, "app.state", json!({})).unwrap()["vault"]["root"], "/v");
    for op in ["agent.ask", "agent.approve", "script.run"] {
        let e = remote(&mut shell, op, json!({ "prompt": "hi", "tool_name": "Bash", "name": "x" })).unwrap_err();
        assert_eq!((e.code, e.message.as_str()), (bridge::METHOD_NOT_FOUND, format!("{op} isn’t offered over remote access").as_str()));
    }
    assert!(shell.agent_runs.is_empty() && shell.view().approvals.is_empty(), "nothing started, nobody asked");
}

#[test]
fn app_run_over_remote_access_starts_no_agent() {
    let mut shell = shell();
    shell.put("/v/job/.claude/skills/review/SKILL.md", "---\nname: review\ndescription: Reviews.\n---\nSteps\n");
    shell.watch(true, &["job/.claude/skills/review/SKILL.md"]);
    shell.show_note("job/Spec.md");
    for command in ["agent.skill:review", "agent.ask", "agent.run-skill", "script.run:hello"] {
        let id = shell.request_as(9, "app.run", json!({ "command": command }), true);
        let e = shell.answer(id).unwrap().unwrap_err();
        assert_eq!(e.code, bridge::FAILED, "{command}");
        assert!(e.message.contains("remote access can’t do"), "{command}: {}", e.message);
    }
    let claude = |s: &Shell| s.platform.iter().filter(|p| matches!(p, PlatformOp::OpenUrl(u) if u.starts_with("claude://"))).count();
    assert!(shell.agent_runs.is_empty(), "no run started");
    assert_eq!(claude(&shell), 0, "the Claude app didn't open");
    // Other commands run as they do locally.
    assert!(shell.view().sidebar.visible);
    let id = shell.request_as(9, "app.run", json!({ "command": "view.sidebar" }), true);
    assert_eq!(shell.answer(id).unwrap().unwrap(), json!({ "command": "view.sidebar", "ran": true }));
    assert!(!shell.view().sidebar.visible);
    // Locally the skill opens in the Claude app.
    let ran = shell.ok("app.run", json!({ "command": "agent.skill:review" }));
    assert_eq!(ran["ran"], true);
    assert_eq!(claude(&shell), 1);
}
