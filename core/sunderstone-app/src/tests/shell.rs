//! A shell other than the Mac's (iOS, `Event::Configure`): it opens vaults
//! itself, and what it can't do (the Mac's window and app commands,
//! agents) is never offered or run.

use super::*;
use crate::switcher::SwitcherInput;

fn ios() -> ShellInfo {
    ShellInfo {
        agents: false,
        missing: vec!["file.new-tab".into(), "window.".into(), "app.quit".into()],
        restore_vault: false,
        ..ShellInfo::default()
    }
}

fn ios_shell(files: &[(&str, &str)]) -> Shell {
    let mut shell = Shell::bare(files, &[("settings.json", r#"{"vault": "/v"}"#)]);
    shell.send(Event::Configure(ios()));
    shell.send(Event::Start { seed: 7, now: time(0) });
    shell
}

fn palette_ids(shell: &mut Shell) -> Vec<String> {
    shell.cmd("file.command-palette");
    let ids = shell.view().switcher.unwrap().rows.iter().map(|r| r.id.clone()).collect();
    shell.send(Event::Switcher(SwitcherInput::Close));
    ids
}

#[test]
fn a_shell_that_opens_vaults_itself_gets_none_at_launch() {
    let mut shell = ios_shell(&vault());
    assert!(shell.view().ready);
    assert!(shell.view().vault.is_none(), "the settings' vault waits for the shell");
    shell.send(Event::OpenVault { path: "/v".into(), note: None });
    assert_eq!(shell.view().vault.unwrap().root, "/v");
    assert!(shell.note_path().is_some());
}

#[test]
fn the_shells_missing_commands_are_never_offered_or_run() {
    let mut shell = ios_shell(&vault());
    shell.send(Event::OpenVault { path: "/v".into(), note: None });
    let windows = shell.view().windows.len();
    shell.cmd("file.new-tab");
    assert_eq!(shell.view().windows.len(), windows, "New Tab is the Mac's");
    for id in ["file.new-tab", "window.next-tab", "window.tab-1", "app.quit"] {
        assert!(!shell.command_view(id).enabled, "{id}");
    }
    let ids = palette_ids(&mut shell);
    assert!(ids.iter().all(|i| i != "file.new-tab" && i != "app.quit" && !i.starts_with("window.")), "{ids:?}");
    assert!(ids.iter().any(|i| i == "file.new-note") && ids.iter().any(|i| i == "daily.today"));
}

#[test]
fn without_agents_there_is_no_ask_agent_no_skills_and_no_runs() {
    let mut shell = ios_shell(&[
        ("Welcome.md", "Hello\n"),
        (".claude/skills/tidy/SKILL.md", "---\nname: tidy\ndescription: Tidies.\n---\n"),
    ]);
    shell.send(Event::OpenVault { path: "/v".into(), note: None });
    let ids = palette_ids(&mut shell);
    assert!(ids.iter().all(|i| i != "agent.ask" && !i.starts_with("agent.skill:")), "{ids:?}");
    assert!(!shell.command_view("agent.ask").enabled);
    shell.cmd("agent.ask");
    assert!(shell.view().switcher.is_none());
    shell.cmd("agent.skill:tidy");
    shell.send(Event::OpenUrl("sunderstone://agent?prompt=Tidy%20up".into()));
    assert!(shell.view().runs.is_empty() && shell.agent_runs.is_empty());
    assert_eq!(shell.notices(), ["Agents run in Sunderstone on the Mac"]);
}

#[test]
fn the_mac_is_the_default() {
    let shell = Shell::new(&vault());
    assert_eq!(shell.view().vault.unwrap().root, "/v");
    assert!(shell.command_view("file.new-tab").enabled);
    assert!(ShellInfo::default().agents && ShellInfo::default().restore_vault);
    assert!(ios().lacks("window.zoom") && ios().lacks("app.quit") && !ios().lacks("app.quit-now") && !ios().lacks("file.new-note"));
}

#[test]
fn new_notes_are_called_as_the_language_has_it() {
    let mut shell = ios_shell(&vault());
    shell.send(Event::OpenVault { path: "/v".into(), note: None });
    shell.send(Event::Names { note: "Naamloos".into(), folder: "Nieuwe map".into() });
    shell.send(Event::Files(FileInput::NewNote { folder: None }));
    assert!(shell.exists("Naamloos.md"));
    shell.send(Event::Names { note: "Sans titre".into(), folder: "Nouveau dossier".into() });
    shell.send(Event::Files(FileInput::NewNote { folder: None }));
    assert!(shell.exists("Sans titre.md"));
}
