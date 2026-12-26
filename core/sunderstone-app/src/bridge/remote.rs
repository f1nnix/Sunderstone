//! Remote access: Sunderstone's MCP tools over HTTP, for agents on other
//! machines (through Tailscale or an SSH tunnel) or in containers
//! (Settings ▸ Agents ▸ Remote Access). The runtime serves it beside the
//! socket (`sunderstone_runtime::remote`); the core keeps its settings
//! (`remote_mcp` in settings.json, off by default) and tells the runtime
//! where to listen whenever they change ([`sync`]: `BridgeOp::Remote`),
//! and the runtime says how that went ([`RemoteStatus`]: where it listens,
//! why it can't, the token clients send), which Settings shows; a failure
//! is also a notice.
//!
//! Its requests reach the core as the socket's do, marked
//! `BridgeRequest::remote`: operations that aren't `OpSpec::remote`
//! (`agent.ask`, `agent.approve`, `script.run`) are refused, and so is
//! `app.run` of a command that starts an agent or a script
//! ([`refused_command`]).

use std::sync::Arc;

use crux_core::Command;
use serde_json::json;

use crate::capabilities::{BridgeOp, RemoteListen};
use crate::model::Model;
use crate::{Out, notices};

/// What the runtime says of remote access.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct RemoteStatus {
    /// Where it listens now (`127.0.0.1:7337`), if it does.
    pub listening: Option<String>,
    /// Why it doesn't, though the settings say it should (the port is in
    /// use, the address isn't this Mac's).
    pub error: Option<String>,
    /// The token clients send (`Authorization: Bearer …`); `None` until
    /// remote access is first turned on.
    pub token: Option<String>,
}

/// The core's side of remote access.
#[derive(Debug, Default)]
pub struct Remote {
    /// What the runtime was last told (`None`: nothing yet).
    sent: Option<Option<RemoteListen>>,
    /// What it said last.
    pub status: Arc<RemoteStatus>,
}

/// Tells the runtime where to listen when the settings say something new
/// (after every event). Not before the settings are read, and not without
/// a bridge (iOS, a runtime without the socket).
pub fn sync(model: &mut Model, out: &mut Out) {
    if !model.ready || model.quitting || model.bridge.info.is_none() {
        return;
    }
    let s = &model.settings.remote_mcp;
    let told = match &model.bridge.remote.sent {
        Some(Some(l)) => s.enabled && l.address == s.address && l.port == s.port,
        Some(None) => !s.enabled,
        None => false,
    };
    if told {
        return;
    }
    let want = s.enabled.then(|| RemoteListen { address: s.address.clone(), port: s.port });
    model.bridge.remote.sent = Some(want.clone());
    out.push(Command::notify_shell(BridgeOp::Remote(want)).into());
}

/// Regenerate (Settings): a new token from the runtime.
pub fn new_token(model: &mut Model, out: &mut Out) {
    if model.bridge.info.is_none() {
        return;
    }
    out.push(Command::notify_shell(BridgeOp::NewToken).into());
}

/// The runtime's news. A new failure is a notice.
pub fn status(model: &mut Model, status: RemoteStatus, out: &mut Out) {
    if let Some(error) = status.error.as_ref().filter(|e| model.bridge.remote.status.error.as_ref() != Some(*e)) {
        notices::show(model, &format!("Remote access is off: {error}"), out);
    }
    if *model.bridge.remote.status != status {
        model.bridge.remote.status = Arc::new(status);
    }
}

/// A command `app.run` doesn't run over remote access: one that starts an
/// agent (`agent.ask`, `agent.run-skill`, `agent.skill:<name>`…) or a
/// script (`script.run:<name>`), which only local callers may.
pub fn refused_command(id: &str) -> bool {
    let id = id.trim();
    id.starts_with("agent.") || id.starts_with("script.")
}

/// The URL clients reach remote access at, listening at `address` and
/// `port`: an IPv6 address in brackets; `0.0.0.0` (every interface) as
/// this Mac's own `127.0.0.1` (from elsewhere: the Mac's Tailscale
/// address, or the far end of an SSH tunnel).
pub fn client_url(address: &str, port: u16) -> String {
    let host = match address.trim() {
        "" | "0.0.0.0" => "127.0.0.1".to_string(),
        "::" | "[::]" => "[::1]".to_string(),
        a if a.contains(':') && !a.starts_with('[') => format!("[{a}]"),
        a => a.to_string(),
    };
    format!("http://{host}:{port}/mcp")
}

/// An MCP client's setup for remote access (Copy Client Setup): the
/// server `sunderstone` over HTTP at `url` with the token, as Claude Code's
/// `.mcp.json` and most clients take it.
pub fn client_setup(url: &str, token: &str) -> String {
    let setup = json!({
        "mcpServers": {
            "sunderstone": {
                "type": "http",
                "url": url,
                "headers": { "Authorization": format!("Bearer {token}") },
            }
        }
    });
    serde_json::to_string_pretty(&setup).unwrap_or_default()
}

/// Where remote access is reached now: where it listens, else where the
/// settings say.
pub fn url(settings: &crate::settings::RemoteMcp, status: &RemoteStatus) -> String {
    let listening = status.listening.as_deref().and_then(|l| l.rsplit_once(':')).and_then(|(host, port)| Some((host, port.parse().ok()?)));
    match listening {
        Some((host, port)) => client_url(host, port),
        None => client_url(&settings.address, settings.port),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn client_urls() {
        assert_eq!(client_url("127.0.0.1", 7337), "http://127.0.0.1:7337/mcp");
        assert_eq!(client_url("0.0.0.0", 7337), "http://127.0.0.1:7337/mcp");
        assert_eq!(client_url("100.101.102.103", 80), "http://100.101.102.103:80/mcp");
        assert_eq!(client_url("fd7a:115c::1", 7337), "http://[fd7a:115c::1]:7337/mcp");
        assert_eq!(client_url("::", 1), "http://[::1]:1/mcp");
        assert_eq!(client_url("localhost", 2), "http://localhost:2/mcp");
        let settings = crate::settings::RemoteMcp::default();
        let listening = RemoteStatus { listening: Some("[::1]:5000".into()), ..RemoteStatus::default() };
        assert_eq!(url(&settings, &listening), "http://[::1]:5000/mcp");
        assert_eq!(url(&settings, &RemoteStatus::default()), "http://127.0.0.1:7337/mcp");
    }

    #[test]
    fn the_client_setup_names_the_url_and_the_token() {
        let setup: serde_json::Value = serde_json::from_str(&client_setup("http://127.0.0.1:7337/mcp", "abc")).unwrap();
        assert_eq!(
            setup,
            json!({ "mcpServers": { "sunderstone": { "type": "http", "url": "http://127.0.0.1:7337/mcp", "headers": { "Authorization": "Bearer abc" } } } })
        );
    }

    #[test]
    fn commands_that_start_agents_are_refused() {
        for id in ["agent.ask", "agent.run-skill", "agent.new-skill", "agent.skill:x", " agent.skill:day", "script.run:hello"] {
            assert!(refused_command(id), "{id}");
        }
        for id in ["view.toggle-sidebar", "file.new-note", "daily.today", "agents"] {
            assert!(!refused_command(id), "{id}");
        }
    }
}
