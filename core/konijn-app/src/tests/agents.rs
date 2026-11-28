//! Agents in folders end to end against the in-memory shell: the rules and
//! skills a folder gets, the palette's skills, Ask Agent…, and runs fed by
//! a fake agent stream (the shell holds each run's `AgentOp::Start` and the
//! test answers it).

use super::*;
use crate::agents::stream::tests::RUN;
use crate::agents::{AgentContext, RunState};
use crate::panes::PaneInput;
use crate::switcher::{SwitcherInput, SwitcherKind};
use crate::view::{PaneView, RunView};

const DAY: &str = "daily/2026-11-23/2026-11-23.md";

fn skill(name: &str, description: &str) -> String {
    format!("---\nname: {name}\ndescription: {description}\n---\n# {name}\n\nSteps…\n")
}

fn agent_vault() -> Vec<(&'static str, String)> {
    vec![
        ("Welcome.md", "Hello\n".into()),
        (DAY, "# 2026-11-23\n- [ ] call Bob\n".into()),
        ("job/Spec.md", "Spec\n".into()),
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

    fn run_pane(&self, run: &RunView) -> PaneView {
        self.view().panes.iter().find(|p| p.run == Some(run.id)).cloned().expect("the run's pane")
    }

    fn run_text(&self) -> String {
        let run = self.last_run();
        (*self.run_pane(&run).text.unwrap()).clone()
    }

    /// The fake agent writes `event` for run `run`.
    fn agent(&mut self, run: &RunView, event: AgentEvent) {
        let mut effects = Vec::new();
        // The latest start of the run (a reply starts it again).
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

    /// Ask Agent…, then the prompt sent from the draft's composer.
    fn ask(&mut self, prompt: &str) {
        self.cmd("agent.ask");
        let draft = self.last_run();
        assert_eq!(draft.state, RunState::Draft);
        self.send(Event::Agent(AgentInput::Reply { run: draft.id, text: prompt.into() }));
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
    // Choosing one runs it here.
    shell.send(Event::Switcher(SwitcherInput::Query("review".into())));
    assert_eq!(shell.view().switcher.unwrap().rows[0].id, "agent.skill:review");
    shell.send(Event::Switcher(SwitcherInput::Confirm { new_window: false }));
    let run = shell.last_run();
    assert_eq!((run.skill.as_deref(), run.prompt.as_deref(), run.folder.as_str()), (Some("review"), None, "job"));
    assert_eq!(run.title, "Run: review");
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
fn ask_agent_opens_a_draft_whose_prompt_starts_the_run() {
    let mut shell = start_shell();
    shell.go("job/Spec.md");
    let ask = shell.command_view("agent.ask");
    assert_eq!((ask.category.as_str(), ask.shortcut.as_deref(), ask.menu.map(|m| m.menu)), ("Agents", Some("⌘J"), Some("Go")));
    assert!(shell.command_view("edit.jump-to-selection").keys.is_empty(), "⌘J moved to Ask Agent…");

    // A draft in the inspector, chosen, for the note and its folder: no panel.
    shell.cmd("agent.ask");
    assert!(shell.view().switcher.is_none());
    let draft = shell.last_run();
    assert_eq!((draft.title.as_str(), draft.state.clone(), draft.can_reply), ("Ask Agent", RunState::Draft, true));
    assert_eq!((draft.folder.as_str(), draft.note.as_deref(), draft.prompt.as_deref()), ("job", Some("job/Spec.md"), None));
    assert!(draft.turns.is_empty());
    let pane = shell.run_pane(&draft);
    assert_eq!((pane.title.as_str(), pane.running), ("Ask Agent", false));
    assert_eq!(shell.window().panes.first(), Some(&pane.id));
    assert_eq!(shell.window().pane_request, Some(pane.id));
    assert!(!shell.agent_runs.iter().any(|(r, _)| *r == draft.id.0), "nothing runs yet");
    // Nothing typed: a beep, still a draft.
    shell.send(Event::Agent(AgentInput::Reply { run: draft.id, text: "  ".into() }));
    assert_eq!(shell.last_run().state, RunState::Draft);

    // Asked again from another note: the same draft, pointed at it.
    shell.go("Welcome.md");
    let requests = shell.window().pane_requests;
    shell.cmd("agent.ask");
    assert_eq!(shell.runs().len(), 1, "one draft at a time");
    let again = shell.last_run();
    assert_eq!((again.id, again.folder.as_str(), again.note.as_deref()), (draft.id, "", Some("Welcome.md")));
    assert_eq!(shell.window().pane_requests, requests + 1, "chosen again");
    shell.go("job/Spec.md");
    shell.cmd("agent.ask");

    // The composer sends the prompt: the run starts in the draft's pane.
    shell.send(Event::Agent(AgentInput::Reply { run: draft.id, text: "Summarize the spec for the team".into() }));
    let run = shell.last_run();
    assert_eq!(run.id, draft.id);
    assert_eq!(run.title, "Run: Summarize the spec for the team");
    assert_eq!((run.folder.as_str(), run.cwd.as_str(), run.note.as_deref()), ("job", "/v/job", Some("job/Spec.md")));
    assert_eq!(run.state, RunState::Starting);
    let AgentOp::Start { run: id, cwd, program, args, env, path_first } = shell.start_op(&run) else { panic!() };
    assert_eq!((id, cwd.as_str(), program.as_str()), (run.id.0, "/v/job", "claude"));
    assert!(path_first.is_empty(), "an agent's PATH is the login shell's");
    assert_eq!(args[..2], ["-p".to_string(), "Summarize the spec for the team".to_string()]);
    assert_eq!(args[2..5], ["--output-format", "stream-json", "--verbose"]);
    assert_eq!(args[5], "--append-system-prompt");
    assert!(args[6].contains("/v") && args[6].contains("/v/job/Spec.md") && args[6].contains(".konijn/panes"), "{}", args[6]);
    assert_eq!(args[7..], ["--permission-mode", "acceptEdits"]);
    assert!(env.contains(&("KONIJN_VAULT".into(), "/v".into())) && env.contains(&("KONIJN_NOTE".into(), "/v/job/Spec.md".into())));
    // The clock says when it started.
    assert_eq!(run.started_ms, Some(0));
    // The pane is there, first, in every window, with the prompt.
    let pane = shell.run_pane(&run);
    assert_eq!((pane.title.as_str(), pane.icon.as_deref(), pane.read_only, pane.running), (run.title.as_str(), Some("sparkles"), true, true));
    assert_eq!(shell.window().panes.first(), Some(&pane.id));
    assert_eq!(shell.run_text(), "> Summarize the spec for the team\n\nin `job` · Starting…\n");
    assert_eq!(run.turns.len(), 1);
    assert_eq!(run.turns[0].prompt.as_deref(), Some("Summarize the spec for the team"));
}

#[test]
fn runs_start_in_the_permission_mode_chosen() {
    let mut shell = start_shell();
    shell.go("job/Spec.md");
    assert_eq!(shell.view().settings.agent_permission_mode, "acceptEdits");
    shell.send(Event::Settings(SettingsEdit::AgentPermissionMode("manual".into())));
    shell.ask("Look around");
    let AgentOp::Start { args, .. } = shell.start_op(&shell.last_run()) else { panic!() };
    assert_eq!(args[7..], ["--permission-mode", "manual"]);
    // One it doesn't know: the default.
    shell.send(Event::Settings(SettingsEdit::AgentPermissionMode("yolo".into())));
    assert_eq!(shell.view().settings.agent_permission_mode, "acceptEdits");
    // A command of the user's own: as they wrote it.
    shell.send(Event::Settings(SettingsEdit::AgentPermissionMode("plan".into())));
    shell.send(Event::Settings(SettingsEdit::AgentCommand(Some(vec!["my-agent".into(), "--mode={permission_mode}".into(), "{prompt}".into()]))));
    shell.ask("Plan it");
    let AgentOp::Start { program, args, .. } = shell.start_op(&shell.last_run()) else { panic!() };
    assert_eq!((program.as_str(), args), ("my-agent", vec!["--mode=plan".to_string(), "Plan it".into()]));
}

// ----- runs -----------------------------------------------------------------------------

#[test]
fn a_run_shows_its_steps_changes_and_result() {
    let mut shell = start_shell();
    shell.go("job/Spec.md");
    shell.ask("Tick Bob off");
    let run = shell.last_run();
    shell.agent(&run, AgentEvent::Started { pid: 4242 });
    assert_eq!(shell.last_run().state, RunState::Running);
    let v0 = shell.run_pane(&run).version;
    shell.agent_lines(&run, RUN);
    assert!(shell.run_pane(&run).version > v0, "the document moved");
    assert_eq!(shell.last_run().state, RunState::Running, "until the program ends");
    shell.agent(&run, AgentEvent::Stderr("a warning".into()));
    shell.agent(&run, AgentEvent::Exited { code: Some(0) });

    let done = shell.last_run();
    assert_eq!(done.state, RunState::Done { ok: true });
    assert_eq!(done.session.as_deref(), Some("0b6c2f1e-1d2a-4c55-9a43-7f3e2c1d9b10"));
    assert_eq!(done.changed, [DAY, ".konijn/panes/day.md"], "from the edit tools that worked");
    assert_eq!((done.cost_usd, done.duration_ms, done.exit_code), (Some(0.0421), Some(12345), Some(0)));
    let steps: Vec<(Option<&str>, &str, bool)> = done.steps.iter().map(|s| (s.tool.as_deref(), s.text.as_str(), s.failed)).collect();
    assert_eq!(
        steps,
        [
            (None, "I'll look at today's note first.", false),
            (Some("Read"), "Read daily/…/2026-11-23.md", false),
            (None, "Thought: Tick it.", false),
            (Some("Edit"), "Edit daily/…/2026-11-23.md", false),
            (Some("Bash"), "Bash: git status --short…", true),
            (Some("Write"), "Write .konijn/…/day.md", false),
            (None, "Ticked “call Bob” and made a day pane.", false),
        ]
    );
    // Its result last, without a heading; the files it changed after it;
    // no cost (a subscription doesn't pay what Claude Code says).
    assert_eq!(
        shell.run_text(),
        "> Tick Bob off\n\nin `job` · Done\n\n\
- I'll look at today's note first.\n\
- Read `daily/…/2026-11-23.md`\n\
- Thought: Tick it.\n\
- Edit `daily/…/2026-11-23.md`\n\
- Bash: `git status --short…` — failed\n\
- Write `.konijn/…/day.md`\n\
\nTicked “call Bob” and made a day pane.\n\
\n**Changed**\n\
- [[daily/2026-11-23/2026-11-23]]\n\
- `.konijn/panes/day.md`\n\
\n_12.3 s · 6 turns_\n"
    );
    // The Mac shows the turn itself: the steps summed up, the result
    // apart from them.
    let turn = &done.turns[0];
    assert_eq!(turn.activity, "Read a file, thought, edited 2 files, ran a command");
    assert_eq!(turn.steps.len(), 6, "not the result again");
    assert_eq!((turn.steps[2].kind, turn.steps[2].detail.as_deref()), (crate::view::StepKind::Thinking, Some("Tick it.")));
    assert_eq!((turn.steps[4].label.as_str(), turn.steps[4].detail.as_deref()), ("Bash:", Some("git status --short…")));
    assert_eq!((turn.result.as_deref(), turn.stats.as_str()), (Some("Ticked “call Bob” and made a day pane."), "12.3 s · 6 turns"));
    let pane = shell.run_pane(&done);
    assert!(!pane.running);
    // Lines after the end change nothing.
    let v = pane.version;
    shell.agent(&run, AgentEvent::Line(r#"{"type":"assistant","message":{"content":[{"type":"text","text":"late"}]}}"#.into()));
    assert_eq!(shell.run_pane(&done).version, v);
}

#[test]
fn runs_that_fail_say_why() {
    let mut shell = start_shell();
    // It couldn't start.
    shell.ask("one");
    let run = shell.last_run();
    shell.agent(&run, AgentEvent::Failed("Couldn’t find “claude”".into()));
    assert_eq!(shell.last_run().state, RunState::Failed { message: "Couldn’t find “claude”".into() });
    assert!(shell.run_text().contains("in `v` · Failed: Couldn’t find “claude”"), "{}", shell.run_text());
    // It exited badly: the last thing it wrote on standard error.
    shell.ask("two");
    let run = shell.last_run();
    shell.agent(&run, AgentEvent::Started { pid: 1 });
    shell.agent(&run, AgentEvent::Stderr("Error: Invalid API key".into()));
    shell.agent(&run, AgentEvent::Stderr("".into()));
    shell.agent(&run, AgentEvent::Exited { code: Some(1) });
    assert_eq!(shell.last_run().state, RunState::Failed { message: "Error: Invalid API key".into() });
    // Its result says it failed.
    shell.ask("three");
    let run = shell.last_run();
    shell.agent(&run, AgentEvent::Started { pid: 2 });
    shell.agent(&run, AgentEvent::Line(r#"{"type":"result","subtype":"error_max_turns","is_error":true,"num_turns":10}"#.into()));
    shell.agent(&run, AgentEvent::Exited { code: Some(0) });
    assert_eq!(shell.last_run().state, RunState::Done { ok: false });
    shell.ask("four");
    let run = shell.last_run();
    shell.agent(&run, AgentEvent::Started { pid: 3 });
    shell.agent(&run, AgentEvent::Line(r#"{"type":"result","subtype":"success","is_error":true,"result":"API Error: 529 Overloaded"}"#.into()));
    shell.agent(&run, AgentEvent::Exited { code: Some(1) });
    assert_eq!(shell.last_run().state, RunState::Failed { message: "API Error: 529 Overloaded".into() });
    // Not a word of JSON, exit 0: done (another runner).
    shell.ask("five");
    let run = shell.last_run();
    shell.agent(&run, AgentEvent::Line("plain output".into()));
    shell.agent(&run, AgentEvent::Exited { code: Some(0) });
    assert_eq!(shell.last_run().state, RunState::Done { ok: true });
    // Killed by a signal.
    shell.ask("six");
    let run = shell.last_run();
    shell.agent(&run, AgentEvent::Exited { code: None });
    assert_eq!(shell.last_run().state, RunState::Failed { message: "it was stopped by a signal".into() });
}

#[test]
fn closing_a_run_cancels_it_then_dismisses_it() {
    let mut shell = start_shell();
    shell.ask("Long job");
    let run = shell.last_run();
    shell.agent(&run, AgentEvent::Started { pid: 7 });
    let pane = shell.run_pane(&run).id;
    // Edits, pins, moves are turned down.
    let v = shell.run_pane(&run).version;
    shell.send(Event::Pane(pane, PaneInput::TextChanged { text: "mine".into(), seen: v }));
    shell.send(Event::Pane(pane, PaneInput::Pin(true)));
    assert!(shell.run_pane(&run).version > v, "the shell takes the document again");
    assert_eq!(shell.platform.iter().filter(|p| **p == PlatformOp::Beep).count(), 2);
    // Collapsed in memory.
    shell.send(Event::Pane(pane, PaneInput::SetCollapsed(true)));
    assert!(shell.run_pane(&run).collapsed);
    // Close while it runs: cancel (once).
    shell.send(Event::Pane(pane, PaneInput::Close));
    shell.send(Event::Pane(pane, PaneInput::Cancel));
    assert_eq!(shell.agent_cancels, [run.id.0]);
    assert!(shell.last_run().cancelling);
    assert!(shell.run_text().contains("Cancelling…"));
    shell.agent(&run, AgentEvent::Exited { code: None });
    assert_eq!(shell.last_run().state, RunState::Cancelled);
    assert!(shell.run_text().contains("· Cancelled"));
    // Close once it ended: the pane goes.
    shell.send(Event::Pane(pane, PaneInput::Close));
    assert!(shell.runs().is_empty());
    assert!(!shell.view().panes.iter().any(|p| p.id == pane));
    assert!(!shell.window().panes.contains(&pane));

    // Dismissing one under way cancels it and drops it at once.
    shell.ask("Another");
    let run = shell.last_run();
    shell.send(Event::Agent(AgentInput::Dismiss(run.id)));
    assert_eq!(shell.agent_cancels, [run.id.0 - 2, run.id.0]);
    assert!(shell.runs().is_empty());
    // Its stream's end changes nothing.
    shell.agent(&run, AgentEvent::Exited { code: None });
    assert!(shell.runs().is_empty());
    // Cancel through the input; one that ended can't be.
    shell.ask("Third");
    let run = shell.last_run();
    shell.send(Event::Agent(AgentInput::Cancel(run.id)));
    shell.agent(&run, AgentEvent::Failed("killed before it started".into()));
    assert_eq!(shell.last_run().state, RunState::Cancelled);
    shell.send(Event::Agent(AgentInput::Cancel(run.id)));
    assert_eq!(shell.agent_cancels.len(), 3);
}

#[test]
fn five_finished_runs_are_kept_and_running_ones_always() {
    let mut shell = start_shell();
    shell.ask("still running");
    let first = shell.last_run();
    for i in 0..7 {
        shell.ask(&format!("run {i}"));
        let run = shell.last_run();
        shell.agent(&run, AgentEvent::Exited { code: Some(0) });
    }
    let titles: Vec<String> = shell.runs().iter().map(|r| r.title.clone()).collect();
    assert_eq!(titles, ["Run: run 6", "Run: run 5", "Run: run 4", "Run: run 3", "Run: run 2", "Run: still running"]);
    assert!(shell.runs().iter().any(|r| r.id == first.id));
    // Panes in the same order, before the files'.
    let panes: Vec<String> = shell.view().panes.iter().map(|p| p.title.clone()).collect();
    assert_eq!(panes, titles);
}

#[test]
fn changes_on_disk_during_a_run_count_as_its_own_loosely() {
    let mut shell = start_shell();
    shell.go("job/Spec.md");
    shell.ask("Do things");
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
    shell.watch(false, &["job/Spec.md", ".konijn/panes/x.md"]);
    assert_eq!(shell.last_run().changed, ["job/New note.md", "job/Spec.md"]);
    // A moment after it ended, the watcher's news still counts…
    shell.agent(&run, AgentEvent::Exited { code: Some(0) });
    shell.put("/v/Welcome.md", "Hi\n");
    shell.watch(false, &["Welcome.md"]);
    assert_eq!(shell.last_run().changed.last().map(String::as_str), Some("Welcome.md"));
    assert!(shell.run_text().contains("- [[job/New note]]\n- [[job/Spec]]\n- [[Welcome]]\n"), "{}", shell.run_text());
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
    shell.ask("Do things");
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
fn agent_links_and_skill_commands_start_runs_in_the_notes_folder() {
    let mut shell = start_shell();
    shell.go("job/deep/Inner.md");
    shell.send(Event::OpenUrl("konijn://agent?skill=day-picture&prompt=For%20tomorrow".into()));
    let run = shell.last_run();
    assert_eq!((run.skill.as_deref(), run.prompt.as_deref(), run.folder.as_str()), (Some("day-picture"), Some("For tomorrow"), "job/deep"));
    let AgentOp::Start { args, .. } = shell.start_op(&run) else { panic!() };
    // The skill's file: the nearest folder's of that name.
    assert_eq!(args[1], "Use the “day-picture” skill (/v/job/.claude/skills/day-picture/SKILL.md).\n\nFor tomorrow");
    assert_eq!(run.title, "Run: day-picture");
    assert!(shell.run_text().starts_with("> For tomorrow\n\nSkill `day-picture` · in `job/deep` · Starting…\n"));
    // A link that asks for nothing: a beep.
    shell.send(Event::OpenUrl("konijn://agent".into()));
    assert_eq!(shell.runs().len(), 1);
    assert!(shell.platform.contains(&PlatformOp::Beep));
    // A skill's command, and a start with its own folder and note.
    shell.cmd("agent.skill:tidy");
    assert_eq!(shell.last_run().skill.as_deref(), Some("tidy"));
    shell.send(Event::Agent(AgentInput::Start { folder: Some("/v/daily".into()), skill: None, prompt: Some("x".into()), note: Some(DAY.into()), request: None }));
    let run = shell.last_run();
    assert_eq!((run.folder.as_str(), run.cwd.as_str(), run.note.as_deref()), ("daily", "/v/daily", Some(DAY)));
    shell.send(Event::Agent(AgentInput::Start { folder: Some("nowhere".into()), skill: None, prompt: Some("x".into()), note: None, request: None }));
    assert_eq!(shell.runs().len(), 3);
    assert!(shell.notices().iter().any(|n| n.contains("nowhere")));
}

#[test]
fn the_agent_command_setting_names_the_program() {
    let settings = r#"{"vault": "/v", "agent_command": ["/opt/bin/runner", "--cwd={cwd}", "{prompt}", "{skill}", "{note}"]}"#;
    let files = agent_vault();
    let refs: Vec<(&str, &str)> = files.iter().map(|(p, t)| (*p, t.as_str())).collect();
    let mut shell = Shell::with(&refs, &[("settings.json", settings)]);
    shell.go("job/Spec.md");
    shell.ask("hello {cwd}");
    let AgentOp::Start { program, args, .. } = shell.start_op(&shell.last_run()) else { panic!() };
    assert_eq!(program, "/opt/bin/runner");
    assert_eq!(args, ["--cwd=/v/job", "hello {cwd}", "", "/v/job/Spec.md"]);
    // Kept as written; back to Claude Code.
    assert_eq!(shell.view().settings.agent_command.as_ref().map(Vec::len), Some(5));
    shell.send(Event::Settings(SettingsEdit::AgentCommand(None)));
    shell.ask("again");
    let AgentOp::Start { program, .. } = shell.start_op(&shell.last_run()) else { panic!() };
    assert_eq!(program, "claude");
    shell.advance(1000);
    assert!(!shell.store["settings.json"].contains("agent_command"));
    // A string is split at spaces.
    let s = settings::Settings::from_json(r#"{"agent_command": "codex exec {prompt}"}"#).unwrap();
    assert_eq!(s.agent_command(), ["codex", "exec", "{prompt}"]);
    assert_eq!(settings::Settings::from_json(r#"{"agent_command": [1]}"#).unwrap().agent_command()[0], "claude");
}

#[test]
fn another_vault_drops_the_runs() {
    let mut shell = start_shell();
    shell.ask("running");
    let run = shell.last_run();
    shell.folders.insert("/w".into());
    shell.put("/w/a.md", "a\n");
    shell.send(Event::OpenVault { path: "/w".into(), note: None });
    assert!(shell.runs().is_empty());
    assert_eq!(shell.agent_cancels, [run.id.0]);
    assert!(shell.context().skills.is_empty());
}

// ----- replies -----------------------------------------------------------------------------

#[test]
fn a_reply_resumes_the_session_in_the_same_pane() {
    let mut shell = start_shell();
    shell.go("job/Spec.md");
    shell.ask("Tick Bob off");
    let run = shell.last_run();
    let pane = shell.run_pane(&run).id;
    // Not while it runs.
    assert!(!shell.last_run().can_reply);
    shell.send(Event::Agent(AgentInput::Reply { run: run.id, text: "and Ann".into() }));
    assert!(shell.platform.contains(&PlatformOp::Beep));
    shell.agent(&run, AgentEvent::Started { pid: 1 });
    shell.agent_lines(&run, RUN);
    shell.agent(&run, AgentEvent::Exited { code: Some(0) });
    assert!(shell.last_run().can_reply && shell.run_pane(&run).can_reply);
    let first = shell.run_text();

    shell.send(Event::Agent(AgentInput::Reply { run: run.id, text: "  Now tick Ann off too  ".into() }));
    let again = shell.last_run();
    assert_eq!((again.id, again.state.clone(), again.prompt.as_deref()), (run.id, RunState::Starting, Some("Now tick Ann off too")));
    assert!(again.steps.is_empty() && again.changed.is_empty() && !again.can_reply);
    assert_eq!(shell.run_pane(&again).id, pane, "the same pane");
    let AgentOp::Start { args, cwd, .. } = shell.start_op(&again) else { panic!() };
    assert_eq!(cwd, "/v/job");
    assert_eq!(args[..4], ["--resume", "0b6c2f1e-1d2a-4c55-9a43-7f3e2c1d9b10", "-p", "Now tick Ann off too"]);
    assert_eq!(shell.run_text(), format!("{first}\n---\n\n> Now tick Ann off too\n\nin `job` · Starting…\n"));
    shell.agent(&again, AgentEvent::Started { pid: 2 });
    shell.agent_lines(&again, r#"{"type":"result","subtype":"success","is_error":false,"duration_ms":1000,"num_turns":1,"result":"Ann is ticked off.","session_id":"0b6c2f1e-1d2a-4c55-9a43-7f3e2c1d9b10","total_cost_usd":0.01}"#);
    shell.agent(&again, AgentEvent::Exited { code: Some(0) });
    let text = shell.run_text();
    assert!(text.starts_with(&first) && text.ends_with("in `job` · Done\n\nAnn is ticked off.\n\n_1.0 s · 1 turn_\n"), "{text}");
    assert_eq!(shell.last_run().title, "Run: Tick Bob off", "the title stays");
    let turns = shell.last_run().turns;
    assert_eq!(turns.iter().map(|t| t.prompt.as_deref()).collect::<Vec<_>>(), [Some("Tick Bob off"), Some("Now tick Ann off too")]);
    assert_eq!((turns[0].state.clone(), turns[1].result.as_deref()), (RunState::Done { ok: true }, Some("Ann is ticked off.")));
}

#[test]
fn a_run_without_a_session_cant_be_answered() {
    let mut shell = start_shell();
    shell.ask("one");
    let run = shell.last_run();
    shell.agent(&run, AgentEvent::Started { pid: 1 });
    shell.agent(&run, AgentEvent::Exited { code: Some(0) });
    assert!(!shell.last_run().can_reply);
    shell.send(Event::Agent(AgentInput::Reply { run: run.id, text: "more".into() }));
    assert!(shell.notices().iter().any(|n| n.contains("can’t be continued")), "{:?}", shell.notices());
    assert_eq!(shell.last_run().state, RunState::Done { ok: true });
}

// ----- Run Skill… and New Skill… -------------------------------------------------------------

#[test]
fn run_skill_lists_the_folders_skills_and_runs_one_there() {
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
    let run = shell.last_run();
    assert_eq!((run.skill.as_deref(), run.folder.as_str(), run.note.as_deref()), (Some("review"), "job/deep", Some("job/deep/Inner.md")));
    let AgentOp::Start { args, .. } = shell.start_op(&run) else { panic!() };
    assert_eq!(args[1], "Use the “review” skill (/v/job/.claude/skills/review/SKILL.md).");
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
    let run = shell.last_run();
    assert_eq!((run.skill.as_deref(), run.folder.as_str(), run.cwd.as_str()), (Some("day-picture"), "daily", "/v/daily"));
    // Ask Agent… for the vault itself: a draft there, about the note shown.
    shell.send(Event::Agent(AgentInput::Draft { folder: Some(String::new()) }));
    let draft = shell.last_run();
    assert_eq!((draft.state.clone(), draft.folder.as_str(), draft.cwd.as_str(), draft.note.as_deref()), (RunState::Draft, "", "/v", Some("job/Spec.md")));
    shell.send(Event::Agent(AgentInput::Reply { run: draft.id, text: "Tidy the vault".into() }));
    let run = shell.last_run();
    assert_eq!((run.prompt.as_deref(), run.folder.as_str(), run.cwd.as_str()), (Some("Tidy the vault"), "", "/v"));
    // A folder that isn't there: a notice, no draft.
    shell.send(Event::Agent(AgentInput::Draft { folder: Some("nowhere".into()) }));
    assert!(shell.runs().iter().all(|r| r.state != RunState::Draft));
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
    shell.go("daily/2026-11-23/2026-11-23.md");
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
