//! Agents in folders end to end against the in-memory shell: the rules and
//! skills a folder gets, the palette's skills, Ask Agent… (the Claude app's
//! link), and runs in the background fed by a fake agent stream (the shell
//! holds each run's `AgentOp::Start` and the test answers it).

use super::*;
use crate::agents::stream::tests::RUN;
use crate::agents::{AgentContext, RunState, claude_url};
use crate::switcher::{SwitcherInput, SwitcherKind};
use crate::view::RunView;

const DAY: &str = "daily/2026-11-23.md";
const SESSION: &str = "0b6c2f1e-1d2a-4c55-9a43-7f3e2c1d9b10";

fn skill(name: &str, description: &str) -> String {
    format!("---\nname: {name}\ndescription: {description}\n---\n# {name}\n\nSteps…\n")
}

fn agent_vault() -> Vec<(&'static str, String)> {
    vec![
        ("Welcome.md", "Hello\n".into()),
        (DAY, "# 2026-11-23\n- [ ] call Bob\n".into()),
        ("job/Spec.md", "Spec\n".into()),
        ("job/Weekly plan.md", "Plan\n".into()),
        ("job/deep/Inner.md", "Inner\n".into()),
        ("AGENTS.md", "Be brief.\n".into()),
        ("job/claude.md", "Job rules.\n".into()),
        (".claude/skills/day-picture/SKILL.md", skill("day-picture", "Builds the day's pane.")),
        (".claude/skills/tidy/SKILL.md", "no frontmatter\n".into()),
        ("job/.claude/skills/day-picture/SKILL.md", skill("day-picture", "The job's day picture.")),
        ("job/.claude/skills/review/SKILL.md", skill("review", "Reviews the spec.")),
        ("daily/.claude/skills/journal/SKILL.md", skill("journal", "Daily only.")),
        (".git/.claude/skills/no/SKILL.md", skill("no", "Hidden folder.")),
        (".claude/settings.json", "{}".into()),
    ]
}

fn start_shell() -> Shell {
    let files = agent_vault();
    let refs: Vec<(&str, &str)> = files.iter().map(|(p, t)| (*p, t.as_str())).collect();
    Shell::new(&refs)
}

impl Shell {
    fn context(&self) -> AgentContext {
        (*self.window().agent).clone()
    }

    fn skill_names(&self) -> Vec<(String, String)> {
        self.context().skills.into_iter().map(|s| (s.name, s.description)).collect()
    }

    fn go(&mut self, path: &str) {
        self.send(Event::Window(self.window().id, WindowInput::Open { path: path.into(), new_window: false }));
    }

    fn runs(&self) -> Vec<RunView> {
        self.view().runs.iter().cloned().collect()
    }

    fn last_run(&self) -> RunView {
        self.runs().into_iter().next().expect("a run")
    }

    /// The links opened so far (the Claude app's, here).
    fn opened(&self) -> Vec<String> {
        self.platform.iter().filter_map(|p| if let PlatformOp::OpenUrl(u) = p { Some(u.clone()) } else { None }).collect()
    }

    /// The notifications posted so far: (bold line, text, link of a click).
    fn notified(&self) -> Vec<(Option<String>, String, Option<String>)> {
        self.platform
            .iter()
            .filter_map(|p| if let PlatformOp::Notify { title, body, open } = p { Some((title.clone(), body.clone(), open.clone())) } else { None })
            .collect()
    }

    /// The fake agent writes `event` for run `run`.
    fn agent(&mut self, run: &RunView, event: AgentEvent) {
        let mut effects = Vec::new();
        if let Some((_, req)) = self.agent_runs.iter_mut().rev().find(|(r, _)| *r == run.id.0) {
            effects = self.core.resolve(req, event).unwrap();
        }
        self.run(effects);
    }

    /// The fake agent writes each line of `lines` to its standard output.
    fn agent_lines(&mut self, run: &RunView, lines: &str) {
        for line in lines.lines() {
            self.agent(run, AgentEvent::Line(line.into()));
        }
    }

    fn start_op(&self, run: &RunView) -> AgentOp {
        self.agent_runs.iter().rev().find(|(r, _)| *r == run.id.0).map(|(_, req)| req.operation.clone()).expect("started")
    }

    /// A run in the background (Shortcuts, `sunderstone agent ask`), in the
    /// active note's folder.
    fn start(&mut self, prompt: &str) {
        self.send(Event::Agent(AgentInput::Start { folder: None, skill: None, prompt: Some(prompt.into()), note: None, request: None }));
    }
}

// ----- discovery ------------------------------------------------------------------------

#[test]
fn a_folder_gets_the_rules_and_skills_of_its_chain() {
    let mut shell = start_shell();
    shell.go("Welcome.md");
    let top = shell.context();
    assert_eq!(top.folder, "");
    assert_eq!(top.folders.len(), 1);
    assert_eq!(top.folders[0].rules, ["AGENTS.md"]);
    assert_eq!(
        shell.skill_names(),
        [("day-picture".into(), "Builds the day's pane.".into()), ("tidy".into(), String::new())],
        "the vault's skills; one without frontmatter is named by its folder"
    );

    // Deeper: every folder up the chain, the nearest skill of a name wins.
    shell.go("job/deep/Inner.md");
    let deep = shell.context();
    assert_eq!(deep.folder, "job/deep");
    let rules: Vec<(&str, Vec<String>)> = deep.folders.iter().map(|f| (f.path.as_str(), f.rules.clone())).collect();
    assert_eq!(
        rules,
        [("", vec!["AGENTS.md".to_string()]), ("job", vec!["job/claude.md".to_string()]), ("job/deep", vec![])],
        "rules files in any case, as the vault spells them"
    );
    assert_eq!(
        shell.skill_names(),
        [
            ("day-picture".into(), "The job's day picture.".into()),
            ("review".into(), "Reviews the spec.".into()),
            ("tidy".into(), String::new()),
        ]
    );
    let day = deep.skills.iter().find(|s| s.name == "day-picture").unwrap();
    assert_eq!((day.folder.as_str(), day.path.as_str()), ("job", "job/.claude/skills/day-picture/SKILL.md"));
    // Another branch doesn't see the job's.
    shell.go(DAY);
    let names: Vec<String> = shell.context().skills.into_iter().map(|s| s.name).collect();
    assert_eq!(names, ["day-picture", "journal", "tidy"]);
    // Skill files aren't notes of the tree.
    assert!(!shell.rows().iter().any(|r| r.contains("SKILL")));
}

#[test]
fn skills_and_rules_follow_the_watcher() {
    let mut shell = start_shell();
    shell.go("job/Spec.md");
    let before = shell.window().agent.clone();
    // Nothing that matters changed: the same context.
    shell.advance(1000);
    assert!(Arc::ptr_eq(&before, &shell.window().agent));

    // A new skill.
    shell.put("/v/job/.claude/skills/ship/SKILL.md", &skill("ship", "Ships it."));
    shell.watch(true, &["job/.claude/skills/ship/SKILL.md"]);
    assert!(shell.skill_names().contains(&("ship".into(), "Ships it.".into())));
    assert!(!Arc::ptr_eq(&before, &shell.window().agent));
    // Its description changes.
    shell.put("/v/job/.claude/skills/ship/SKILL.md", &skill("ship", "Ships it, carefully."));
    shell.watch(false, &["job/.claude/skills/ship/SKILL.md"]);
    assert!(shell.skill_names().contains(&("ship".into(), "Ships it, carefully.".into())));
    // A skill folder removed (only the folder is reported).
    shell.remove_tree("/v/job/.claude/skills/review");
    shell.watch(true, &["job/.claude/skills/review"]);
    assert!(!shell.skill_names().iter().any(|(n, _)| n == "review"));
    // The job's day-picture goes: the vault's shows through.
    shell.remove_tree("/v/job/.claude");
    shell.watch(true, &["job/.claude"]);
    assert!(shell.skill_names().contains(&("day-picture".into(), "Builds the day's pane.".into())));
    // Rules come and go with the vault's tree.
    shell.put("/v/job/AGENTS.md", "More rules.\n");
    shell.watch(true, &["job/AGENTS.md"]);
    assert_eq!(shell.context().folders[1].rules, ["job/AGENTS.md", "job/claude.md"]);
    // Hidden things that aren't skills don't rescan.
    let scans = shell.ops.iter().filter(|o| matches!(o, FsOp::ScanPanes { .. })).count();
    shell.put("/v/.claude/settings.json", "{\"x\": 1}");
    shell.watch(false, &[".claude/settings.json"]);
    assert_eq!(shell.ops.iter().filter(|o| matches!(o, FsOp::ScanPanes { .. })).count(), scans);
}

// ----- the palette and Ask Agent… ------------------------------------------------------------

#[test]
fn the_palette_lists_the_skills_of_the_notes_folder() {
    let mut shell = start_shell();
    shell.go("job/Spec.md");
    shell.cmd("file.command-palette");
    shell.send(Event::Switcher(SwitcherInput::Query("skill".into())));
    let s = shell.view().switcher.unwrap();
    let mut skills: Vec<(String, String, Option<String>, Option<String>)> = s
        .rows
        .iter()
        .filter(|r| r.title.starts_with("Skill: "))
        .map(|r| (r.id.clone(), r.title.clone(), r.subtitle.clone(), r.detail.clone()))
        .collect();
    skills.sort();
    assert_eq!(
        skills,
        [
            ("agent.skill:day-picture".into(), "Skill: day-picture".into(), Some("Agents".into()), Some("job".into())),
            ("agent.skill:review".into(), "Skill: review".into(), Some("Agents".into()), Some("job".into())),
            ("agent.skill:tidy".into(), "Skill: tidy".into(), Some("Agents".into()), None),
        ]
    );
    // Choosing one asks the Claude app to use it here, about the note.
    shell.send(Event::Switcher(SwitcherInput::Query("review".into())));
    assert_eq!(shell.view().switcher.unwrap().rows[0].id, "agent.skill:review");
    shell.send(Event::Switcher(SwitcherInput::Confirm { new_window: false }));
    assert_eq!(
        shell.opened(),
        [claude_url("/v/job", "Use the “review” skill (/v/job/.claude/skills/review/SKILL.md).\n\n@Spec.md ")]
    );
    assert!(shell.runs().is_empty(), "nothing runs in Sunderstone");
    // Recently run: first next time.
    shell.cmd("file.command-palette");
    assert_eq!(shell.view().switcher.unwrap().rows[0].id, "agent.skill:review");
    shell.send(Event::Switcher(SwitcherInput::Close));
    // Without a note, the vault's skills.
    shell.cmd("file.new-tab");
    shell.cmd("file.command-palette");
    let ids: Vec<String> = shell.view().switcher.unwrap().rows.iter().filter(|r| r.id.starts_with("agent.skill:")).map(|r| r.id.clone()).collect();
    assert_eq!(ids, ["agent.skill:day-picture", "agent.skill:tidy"], "the job's review isn't here");
    assert!(shell.view().switcher.unwrap().rows.iter().any(|r| r.id == "agent.ask"), "Ask Agent… is a command");
}

#[test]
fn ask_agent_opens_a_new_session_in_the_claude_app() {
    let mut shell = start_shell();
    shell.go("job/Spec.md");
    let ask = shell.command_view("agent.ask");
    assert_eq!((ask.category.as_str(), ask.shortcut.as_deref(), ask.menu.map(|m| m.menu)), ("Agents", Some("⌘J"), Some("Go")));
    assert!(shell.command_view("edit.jump-to-selection").keys.is_empty(), "⌘J moved to Ask Agent…");

    // In the note's folder, the note in the composer; what was typed is on
    // disk first. No panel, no pane, no run.
    shell.type_text("Spec\nmore\n");
    shell.cmd("agent.ask");
    assert_eq!(shell.opened(), ["claude://code/new?folder=%2Fv%2Fjob&q=%40Spec.md%20"]);
    assert_eq!(shell.disk("job/Spec.md"), "Spec\nmore\n");
    assert!(shell.view().switcher.is_none() && shell.runs().is_empty() && shell.agent_runs.is_empty());
    assert_eq!(shell.window().pane_request, None);
    // A name with spaces, in quotes.
    shell.go("job/Weekly plan.md");
    shell.cmd("agent.ask");
    assert_eq!(shell.opened().last().unwrap(), &claude_url("/v/job", "@\"Weekly plan.md\" "));
    // Without a note: the vault, nothing in the composer.
    shell.cmd("file.new-tab");
    shell.cmd("agent.ask");
    assert_eq!(shell.opened().last().unwrap(), "claude://code/new?folder=%2Fv");
}

#[test]
fn runs_start_in_the_permission_mode_chosen() {
    let mut shell = start_shell();
    shell.go("job/Spec.md");
    assert_eq!(shell.view().settings.agent_permission_mode, "acceptEdits");
    shell.send(Event::Settings(SettingsEdit::AgentPermissionMode("manual".into())));
    shell.start("Look around");
    let AgentOp::Start { args, .. } = shell.start_op(&shell.last_run()) else { panic!() };
    assert_eq!(args[7..], ["--permission-mode", "manual"]);
    // One it doesn't know: the default.
    shell.send(Event::Settings(SettingsEdit::AgentPermissionMode("yolo".into())));
    assert_eq!(shell.view().settings.agent_permission_mode, "acceptEdits");
    // A command of the user's own: as they wrote it.
    shell.send(Event::Settings(SettingsEdit::AgentPermissionMode("plan".into())));
    shell.send(Event::Settings(SettingsEdit::AgentCommand(Some(vec!["my-agent".into(), "--mode={permission_mode}".into(), "{prompt}".into()]))));
    shell.start("Plan it");
    let AgentOp::Start { program, args, .. } = shell.start_op(&shell.last_run()) else { panic!() };
    assert_eq!((program.as_str(), args), ("my-agent", vec!["--mode=plan".to_string(), "Plan it".into()]));
}

// ----- runs in the background ------------------------------------------------------------------

#[test]
fn a_run_in_the_background_ends_in_a_notification() {
    let mut shell = start_shell();
    shell.go("job/Spec.md");
    shell.start("Tick Bob off");
    let run = shell.last_run();
    assert_eq!(run.title, "Run: Tick Bob off");
    assert_eq!((run.folder.as_str(), run.cwd.as_str(), run.note.as_deref()), ("job", "/v/job", Some("job/Spec.md")));
    assert_eq!(run.state, RunState::Starting);
    let AgentOp::Start { run: id, cwd, program, args, env, path_first } = shell.start_op(&run) else { panic!() };
    assert_eq!((id, cwd.as_str(), program.as_str()), (run.id.0, "/v/job", "claude"));
    assert!(path_first.is_empty(), "an agent's PATH is the login shell's");
    assert_eq!(args[..2], ["-p".to_string(), "Tick Bob off".to_string()]);
    assert_eq!(args[2..5], ["--output-format", "stream-json", "--verbose"]);
    assert_eq!(args[5], "--append-system-prompt");
    assert!(args[6].contains("/v") && args[6].contains("/v/job/Spec.md") && args[6].contains(".sunderstone/panes"), "{}", args[6]);
    assert_eq!(args[7..], ["--permission-mode", "acceptEdits"]);
    assert!(env.contains(&("SUNDERSTONE_VAULT".into(), "/v".into())) && env.contains(&("SUNDERSTONE_NOTE".into(), "/v/job/Spec.md".into())));
    // The clock says when it started; nothing shows: no pane.
    assert_eq!(run.started_ms, Some(0));
    assert!(shell.view().panes.is_empty() && shell.window().panes.is_empty());

    shell.agent(&run, AgentEvent::Started { pid: 4242 });
    assert_eq!(shell.last_run().state, RunState::Running);
    shell.agent_lines(&run, RUN);
    assert_eq!(shell.last_run().state, RunState::Running, "until the program ends");
    assert!(shell.notified().is_empty());
    shell.agent(&run, AgentEvent::Stderr("a warning".into()));
    shell.agent(&run, AgentEvent::Exited { code: Some(0) });

    let done = shell.last_run();
    assert_eq!(done.state, RunState::Done { ok: true });
    assert_eq!(done.session.as_deref(), Some(SESSION));
    assert_eq!(done.changed, [DAY, ".sunderstone/panes/day.md"], "from the edit tools that worked");
    assert_eq!((done.duration_ms, done.exit_code), (Some(12345), Some(0)));
    assert_eq!(done.result.as_deref(), Some("Ticked “call Bob” and made a day pane."));
    // How it went: a notification whose click opens the session in the
    // Claude app, and a notice.
    let open = format!("claude://resume?session={SESSION}");
    assert_eq!(shell.notified(), [(Some("Tick Bob off".into()), "Ticked “call Bob” and made a day pane.".into(), Some(open))]);
    assert!(shell.notices().contains(&"Tick Bob off: Ticked “call Bob” and made a day pane.".to_string()), "{:?}", shell.notices());
    // Lines after the end change nothing.
    shell.agent(&run, AgentEvent::Line(r#"{"type":"assistant","message":{"content":[{"type":"text","text":"late"}]}}"#.into()));
    assert_eq!(shell.last_run(), done);
    assert_eq!(shell.notified().len(), 1);
}

#[test]
fn runs_that_fail_say_why() {
    let mut shell = start_shell();
    // It couldn't start.
    shell.start("one");
    let run = shell.last_run();
    shell.agent(&run, AgentEvent::Failed("Couldn’t find “claude”".into()));
    assert_eq!(shell.last_run().state, RunState::Failed { message: "Couldn’t find “claude”".into() });
    assert_eq!(shell.notified(), [(Some("one".into()), "Failed: Couldn’t find “claude”".into(), None)], "no session to open");
    // It exited badly: the last thing it wrote on standard error.
    shell.start("two");
    let run = shell.last_run();
    shell.agent(&run, AgentEvent::Started { pid: 1 });
    shell.agent(&run, AgentEvent::Stderr("Error: Invalid API key".into()));
    shell.agent(&run, AgentEvent::Stderr("".into()));
    shell.agent(&run, AgentEvent::Exited { code: Some(1) });
    assert_eq!(shell.last_run().state, RunState::Failed { message: "Error: Invalid API key".into() });
    // Its result says it failed.
    shell.start("three");
    let run = shell.last_run();
    shell.agent(&run, AgentEvent::Started { pid: 2 });
    shell.agent(&run, AgentEvent::Line(r#"{"type":"result","subtype":"error_max_turns","is_error":true,"num_turns":10}"#.into()));
    shell.agent(&run, AgentEvent::Exited { code: Some(0) });
    assert_eq!(shell.last_run().state, RunState::Done { ok: false });
    assert_eq!(shell.notified().last().unwrap().1, "Finished with an error");
    shell.start("four");
    let run = shell.last_run();
    shell.agent(&run, AgentEvent::Started { pid: 3 });
    shell.agent(&run, AgentEvent::Line(r#"{"type":"result","subtype":"success","is_error":true,"result":"API Error: 529 Overloaded"}"#.into()));
    shell.agent(&run, AgentEvent::Exited { code: Some(1) });
    assert_eq!(shell.last_run().state, RunState::Failed { message: "API Error: 529 Overloaded".into() });
    // Not a word of JSON, exit 0: done (another runner).
    shell.start("five");
    let run = shell.last_run();
    shell.agent(&run, AgentEvent::Line("plain output".into()));
    shell.agent(&run, AgentEvent::Exited { code: Some(0) });
    assert_eq!(shell.last_run().state, RunState::Done { ok: true });
    assert_eq!(shell.notified().last().unwrap().1, "Done");
    // Killed by a signal.
    shell.start("six");
    let run = shell.last_run();
    shell.agent(&run, AgentEvent::Exited { code: None });
    assert_eq!(shell.last_run().state, RunState::Failed { message: "it was stopped by a signal".into() });
    assert_eq!(shell.notified().len(), 6);
}

#[test]
fn a_cancelled_run_says_nothing() {
    let mut shell = start_shell();
    shell.start("Long job");
    let run = shell.last_run();
    shell.agent(&run, AgentEvent::Started { pid: 7 });
    // Cancelled once, however often asked.
    shell.send(Event::Agent(AgentInput::Cancel(run.id)));
    shell.send(Event::Agent(AgentInput::Cancel(run.id)));
    assert_eq!(shell.agent_cancels, [run.id.0]);
    assert!(shell.last_run().cancelling);
    shell.agent(&run, AgentEvent::Exited { code: None });
    assert_eq!(shell.last_run().state, RunState::Cancelled);
    assert!(shell.notified().is_empty(), "whoever cancelled it knows");
    // One that ended can't be.
    shell.send(Event::Agent(AgentInput::Cancel(run.id)));
    assert_eq!(shell.agent_cancels.len(), 1);
    // Cancelled before it started.
    shell.start("Third");
    let run = shell.last_run();
    shell.send(Event::Agent(AgentInput::Cancel(run.id)));
    shell.agent(&run, AgentEvent::Failed("killed before it started".into()));
    assert_eq!(shell.last_run().state, RunState::Cancelled);
    assert!(shell.notified().is_empty());
}

#[test]
fn five_finished_runs_are_kept_and_running_ones_always() {
    let mut shell = start_shell();
    shell.start("still running");
    let first = shell.last_run();
    for i in 0..7 {
        shell.start(&format!("run {i}"));
        let run = shell.last_run();
        shell.agent(&run, AgentEvent::Exited { code: Some(0) });
    }
    let titles: Vec<String> = shell.runs().iter().map(|r| r.title.clone()).collect();
    assert_eq!(titles, ["Run: run 6", "Run: run 5", "Run: run 4", "Run: run 3", "Run: run 2", "Run: still running"]);
    assert!(shell.runs().iter().any(|r| r.id == first.id));
}

#[test]
fn changes_on_disk_during_a_run_count_as_its_own_loosely() {
    let mut shell = start_shell();
    shell.go("job/Spec.md");
    shell.start("Do things");
    let run = shell.last_run();
    shell.agent(&run, AgentEvent::Started { pid: 9 });
    // A file no window has, written by the agent.
    shell.put("/v/job/New note.md", "new\n");
    shell.watch(true, &["job/New note.md"]);
    // The open note, changed under the editor.
    shell.put("/v/job/Spec.md", "Spec\nmore\n");
    shell.watch(false, &["job/Spec.md"]);
    assert_eq!(*shell.note().text, "Spec\nmore\n");
    // Our own save of the open note isn't the agent's, nor hidden files.
    shell.type_text("Spec\nmore\nmine\n");
    shell.watch(false, &["job/Spec.md", ".sunderstone/panes/x.md"]);
    assert_eq!(shell.last_run().changed, ["job/New note.md", "job/Spec.md"]);
    // A moment after it ended, the watcher's news still counts…
    shell.agent(&run, AgentEvent::Exited { code: Some(0) });
    shell.put("/v/Welcome.md", "Hi\n");
    shell.watch(false, &["Welcome.md"]);
    assert_eq!(shell.last_run().changed, ["job/New note.md", "job/Spec.md", "Welcome.md"]);
    // …and then no more.
    shell.advance(2000);
    shell.put("/v/daily/x.md", "x\n");
    shell.watch(true, &["daily/x.md"]);
    assert_eq!(shell.last_run().changed.len(), 3);
}

#[test]
fn a_late_report_of_a_change_from_before_the_run_isnt_its_own() {
    let mut shell = start_shell();
    shell.go("job/Spec.md");
    // Written just before the run starts; the watcher (and the open note's
    // check) only tell once it runs.
    shell.put("/v/job/Rules.md", "rules\n");
    shell.put("/v/job/Spec.md", "Spec\nedited elsewhere\n");
    shell.advance(50);
    shell.start("Do things");
    let run = shell.last_run();
    shell.agent(&run, AgentEvent::Started { pid: 9 });
    shell.watch(true, &["job/Rules.md"]);
    shell.watch(false, &["job/Spec.md"]);
    assert_eq!(*shell.note().text, "Spec\nedited elsewhere\n", "the note took it all the same");
    assert!(shell.last_run().changed.is_empty(), "{:?}", shell.last_run().changed);
    // What changes once it runs is its own, a file whose modification time
    // was put back (mv, rsync -t) too: its change time moved.
    shell.advance(10);
    shell.put_keeping_mtime("/v/job/Rules.md", "rules\nmore\n");
    shell.watch(false, &["job/Rules.md"]);
    shell.put("/v/job/Spec.md", "Spec\nby the agent\n");
    shell.watch(false, &["job/Spec.md"]);
    // A file gone by the time it is looked at: when it went can't be told.
    shell.watch(true, &["job/Gone.md"]);
    assert_eq!(shell.last_run().changed, ["job/Rules.md", "job/Spec.md", "job/Gone.md"]);
}

#[test]
fn agent_links_and_skill_commands_open_the_claude_app_in_the_notes_folder() {
    let mut shell = start_shell();
    shell.go("job/deep/Inner.md");
    shell.send(Event::OpenUrl("sunderstone://agent?skill=day-picture&prompt=For%20tomorrow".into()));
    // The skill's file: the nearest folder's of that name.
    let text = "Use the “day-picture” skill (/v/job/.claude/skills/day-picture/SKILL.md).\n\nFor tomorrow\n\n@Inner.md ";
    assert_eq!(shell.opened(), [claude_url("/v/job/deep", text)]);
    // A link that asks for nothing: the note alone.
    shell.send(Event::OpenUrl("sunderstone://agent".into()));
    assert_eq!(shell.opened().last().unwrap(), &claude_url("/v/job/deep", "@Inner.md "));
    // A skill's command.
    shell.cmd("agent.skill:tidy");
    assert_eq!(shell.opened().last().unwrap(), &claude_url("/v/job/deep", "Use the “tidy” skill (/v/.claude/skills/tidy/SKILL.md).\n\n@Inner.md "));
    assert!(shell.runs().is_empty());
    // A run in the background with its own folder and note.
    shell.send(Event::Agent(AgentInput::Start { folder: Some("/v/daily".into()), skill: None, prompt: Some("x".into()), note: Some(DAY.into()), request: None }));
    let run = shell.last_run();
    assert_eq!((run.folder.as_str(), run.cwd.as_str(), run.note.as_deref()), ("daily", "/v/daily", Some(DAY)));
    shell.send(Event::Agent(AgentInput::Start { folder: Some("nowhere".into()), skill: None, prompt: Some("x".into()), note: None, request: None }));
    assert_eq!(shell.runs().len(), 1);
    assert!(shell.notices().iter().any(|n| n.contains("nowhere")));
    // One that asks for nothing: a beep.
    shell.send(Event::Agent(AgentInput::Start { folder: None, skill: None, prompt: None, note: None, request: None }));
    assert_eq!(shell.runs().len(), 1);
    assert!(shell.platform.contains(&PlatformOp::Beep));
}

#[test]
fn the_agent_command_setting_names_the_program() {
    let settings = r#"{"vault": "/v", "agent_command": ["/opt/bin/runner", "--cwd={cwd}", "{prompt}", "{skill}", "{note}"]}"#;
    let files = agent_vault();
    let refs: Vec<(&str, &str)> = files.iter().map(|(p, t)| (*p, t.as_str())).collect();
    let mut shell = Shell::with(&refs, &[("settings.json", settings)]);
    shell.go("job/Spec.md");
    shell.start("hello {cwd}");
    let AgentOp::Start { program, args, .. } = shell.start_op(&shell.last_run()) else { panic!() };
    assert_eq!(program, "/opt/bin/runner");
    assert_eq!(args, ["--cwd=/v/job", "hello {cwd}", "", "/v/job/Spec.md"]);
    // Kept as written; back to Claude Code.
    assert_eq!(shell.view().settings.agent_command.as_ref().map(Vec::len), Some(5));
    shell.send(Event::Settings(SettingsEdit::AgentCommand(None)));
    shell.start("again");
    let AgentOp::Start { program, .. } = shell.start_op(&shell.last_run()) else { panic!() };
    assert_eq!(program, "claude");
    shell.advance(1000);
    assert!(!shell.store["settings.json"].contains("agent_command"));
    // A string is split at spaces.
    let s = settings::Settings::from_json(r#"{"agent_command": "helper exec {prompt}"}"#).unwrap();
    assert_eq!(s.agent_command(), ["helper", "exec", "{prompt}"]);
    assert_eq!(settings::Settings::from_json(r#"{"agent_command": [1]}"#).unwrap().agent_command()[0], "claude");
}

#[test]
fn another_vault_drops_the_runs() {
    let mut shell = start_shell();
    shell.start("running");
    let run = shell.last_run();
    shell.folders.insert("/w".into());
    shell.put("/w/a.md", "a\n");
    shell.send(Event::OpenVault { path: "/w".into(), note: None });
    assert!(shell.runs().is_empty());
    assert_eq!(shell.agent_cancels, [run.id.0]);
    assert!(shell.context().skills.is_empty());
}

// ----- Run Skill… and New Skill… -------------------------------------------------------------

#[test]
fn run_skill_lists_the_folders_skills_and_asks_for_one_there() {
    let mut shell = start_shell();
    shell.go("job/deep/Inner.md");
    let rs = shell.command_view("agent.run-skill");
    assert_eq!((rs.name.as_str(), rs.category.as_str(), rs.menu.map(|m| m.menu)), ("Run Skill…", "Agents", Some("Go")));
    shell.cmd("agent.run-skill");
    let s = shell.view().switcher.unwrap();
    assert_eq!((s.kind, s.placeholder), (SwitcherKind::Skills, "Run a skill…"));
    let rows: Vec<(String, Option<String>, Option<String>)> = s.rows.iter().map(|r| (r.title.clone(), r.subtitle.clone(), r.detail.clone())).collect();
    assert_eq!(
        rows,
        [
            ("day-picture".into(), Some("The job's day picture.".into()), Some("job".into())),
            ("review".into(), Some("Reviews the spec.".into()), Some("job".into())),
            ("tidy".into(), None, Some("v".into())),
            ("New Skill…".into(), None, Some("job/deep".into())),
        ]
    );
    // Typing filters; what matches nothing can be made.
    shell.send(Event::Switcher(SwitcherInput::Query("spec".into())));
    let titles: Vec<String> = shell.view().switcher.unwrap().rows.iter().map(|r| r.title.clone()).collect();
    assert_eq!(titles, ["review", "New Skill “spec”"]);
    shell.send(Event::Switcher(SwitcherInput::Confirm { new_window: false }));
    assert_eq!(
        shell.opened(),
        [claude_url("/v/job/deep", "Use the “review” skill (/v/job/.claude/skills/review/SKILL.md).\n\n@Inner.md ")]
    );
    // ⌘↩ opens the skill's file.
    shell.cmd("agent.run-skill");
    shell.send(Event::Switcher(SwitcherInput::Confirm { new_window: true }));
    assert_eq!(shell.note_path().as_deref(), Some("job/.claude/skills/day-picture/SKILL.md"));
    assert!(shell.note().text.contains("The job's day picture."));
}

#[test]
fn the_sidebar_opens_the_agents_panels_for_a_folder() {
    let mut shell = start_shell();
    shell.go("job/Spec.md");
    // Another folder's skills: daily's own and the vault's.
    shell.send(Event::Switcher(SwitcherInput::OpenIn { kind: SwitcherKind::Skills, folder: "daily".into() }));
    let titles: Vec<String> = shell.view().switcher.unwrap().rows.iter().map(|r| r.title.clone()).collect();
    assert_eq!(titles, ["day-picture", "journal", "tidy", "New Skill…"]);
    shell.send(Event::Switcher(SwitcherInput::Confirm { new_window: false }));
    // In that folder: not about the note shown.
    assert_eq!(shell.opened(), [claude_url("/v/daily", "Use the “day-picture” skill (/v/.claude/skills/day-picture/SKILL.md).")]);
    // Ask Agent Here… for the vault itself: nothing in the composer.
    shell.send(Event::Agent(AgentInput::Ask { folder: Some(String::new()), skill: None }));
    assert_eq!(shell.opened().last().unwrap(), "claude://code/new?folder=%2Fv");
    // Run Skill ▸ on a folder.
    shell.send(Event::Agent(AgentInput::Ask { folder: Some("job".into()), skill: Some("review".into()) }));
    assert_eq!(shell.opened().last().unwrap(), &claude_url("/v/job", "Use the “review” skill (/v/job/.claude/skills/review/SKILL.md)."));
    // A folder that isn't there: a notice.
    shell.send(Event::Agent(AgentInput::Ask { folder: Some("nowhere".into()), skill: None }));
    assert_eq!(shell.opened().len(), 3);
    assert!(shell.notices().iter().any(|n| n.contains("nowhere")));
    assert!(shell.runs().is_empty());
    // A folder that isn't there.
    shell.send(Event::Switcher(SwitcherInput::OpenIn { kind: SwitcherKind::Skills, folder: "nowhere".into() }));
    assert!(shell.view().switcher.is_none());
    assert!(shell.notices().iter().any(|n| n.contains("nowhere")));
}

#[test]
fn new_skill_makes_its_file_and_opens_it() {
    let mut shell = start_shell();
    shell.go("job/Spec.md");
    shell.send(Event::Switcher(SwitcherInput::OpenIn { kind: SwitcherKind::NewSkill, folder: "daily".into() }));
    let s = shell.view().switcher.unwrap();
    assert_eq!((s.placeholder, s.empty), ("Name the new skill", Some("Name the skill, then press Return")));
    shell.send(Event::Switcher(SwitcherInput::Query("Разбор дня".into())));
    let row = shell.view().switcher.unwrap().rows[0].clone();
    assert_eq!((row.title.as_str(), row.detail.as_deref()), ("razbor-dnya", Some("daily")));
    shell.send(Event::Switcher(SwitcherInput::Confirm { new_window: false }));
    let path = "daily/.claude/skills/razbor-dnya/SKILL.md";
    assert_eq!(shell.note_path().as_deref(), Some(path));
    assert_eq!(*shell.note().text, "---\nname: razbor-dnya\ndescription: \n---\n# Разбор дня\n\nWhat to do, step by step.\n");
    assert_eq!(shell.note().caret, Some("---\nname: razbor-dnya\ndescription: ".encode_utf16().count() as u32));
    // Discovery hears of it from the watcher; then the folder has it.
    shell.watch(true, &[path]);
    shell.go("daily/2026-11-23.md");
    assert!(shell.skill_names().iter().any(|(n, _)| n == "razbor-dnya"), "{:?}", shell.skill_names());
    // Its name again: it opens.
    shell.go("job/Spec.md");
    shell.send(Event::Switcher(SwitcherInput::OpenIn { kind: SwitcherKind::NewSkill, folder: "daily".into() }));
    shell.send(Event::Switcher(SwitcherInput::Query("razbor dnya".into())));
    shell.send(Event::Switcher(SwitcherInput::Confirm { new_window: false }));
    assert_eq!(shell.note_path().as_deref(), Some(path));
    // From Run Skill…'s last row, with nothing typed: the name comes first.
    shell.cmd("agent.run-skill");
    let last = shell.view().switcher.unwrap().rows.len() - 1;
    shell.send(Event::Switcher(SwitcherInput::Choose { index: last as u32 as usize, new_window: false }));
    assert_eq!(shell.view().switcher.unwrap().kind, SwitcherKind::NewSkill);
}

#[test]
fn skill_names_are_plain_ascii() {
    use crate::agents::skill_slug;
    assert_eq!(skill_slug("Sort the Day"), "sort-the-day");
    assert_eq!(skill_slug("  Разбор   дня! "), "razbor-dnya");
    assert_eq!(skill_slug("Щука и ёж"), "shchuka-i-yozh");
    assert_eq!(skill_slug("v2 — notes_and_more"), "v2-notes-and-more");
    assert_eq!(skill_slug("日本"), "");
    assert_eq!(skill_slug("!!!"), "");
    assert_eq!(skill_slug(&"a".repeat(70)).len(), 64);
}
