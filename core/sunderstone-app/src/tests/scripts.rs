//! Folders' scripts end to end against the in-memory shell: discovery up the
//! folder chain (the nearest of a name winning) and with the watcher, the
//! palette's rows, runs started from the folder's menu and the palette (the
//! shell holds each run's `AgentOp::Start` and the test answers it), the
//! notices of those that fail, and `script.list`, `script.run`,
//! `script.cancel` through the bridge.

use serde_json::{Value, json};

use super::bridge::info;
use super::*;
use crate::bridge::{self, BridgeEvent, BridgeRequest};
use crate::scripts::{ScriptInput, available};
use crate::switcher::{SwitcherInput, SwitcherKind};

const HELPERS: &str = "/Applications/Sunderstone.app/Contents/Helpers";

fn script_vault() -> Vec<(&'static str, String)> {
    vec![
        ("Welcome.md", "Hello\n".into()),
        ("job/Spec.md", "Spec\n".into()),
        ("job/deep/Inner.md", "Inner\n".into()),
        (".sunderstone/scripts/hello.sh", "#!/bin/sh\n# description: Says hello\necho hi\n".into()),
        (".sunderstone/scripts/sync.py", "#!/usr/bin/env python3 -u\n# description: Syncs the vault\nprint()\n".into()),
        (".sunderstone/scripts/plain", "echo no shebang\n".into()),
        (".sunderstone/scripts/.hidden.sh", "echo\n".into()),
        (".sunderstone/panes/day.md", "Today\n".into()),
        ("job/.sunderstone/scripts/hello.zsh", "#!/bin/zsh\n// description: The job's hello\necho job\n".into()),
        ("job/.sunderstone/scripts/build.sh", "#!/bin/sh\nmake\n".into()),
        ("job/.sunderstone/scripts/huge.sh", format!("#!/bin/sh\n# description: Too big\n{}", "#".repeat(1024 * 1024))),
        (".git/.sunderstone/scripts/no.sh", "echo\n".into()),
    ]
}

fn files() -> Vec<(&'static str, String)> {
    script_vault()
}

fn refs<'a>(files: &'a [(&'static str, String)]) -> Vec<(&'static str, &'a str)> {
    files.iter().map(|(p, t)| (*p, t.as_str())).collect()
}

/// The Mac, with the bridge (its socket and the `sunderstone` helper).
fn start() -> Shell {
    let files = files();
    let mut shell = Shell::new(&refs(&files));
    shell.send(Event::Bridge(BridgeEvent::Ready(info(true, true))));
    shell
}

impl Shell {
    fn visit(&mut self, path: &str) {
        self.send(Event::Window(self.window().id, WindowInput::Open { path: path.into(), new_window: false }));
    }

    /// A folder's scripts as the menu lists them: name, description, path.
    fn scripts_of(&self, folder: &str) -> Vec<(String, String, String)> {
        available(&self.view().scripts, folder).into_iter().map(|s| (s.name, s.description, s.path)).collect()
    }

    fn script_names(&self, folder: &str) -> Vec<String> {
        self.scripts_of(folder).into_iter().map(|s| s.0).collect()
    }

    /// The folder's menu runs `name` for `folder`.
    fn run_script(&mut self, name: &str, folder: Option<&str>) {
        self.send(Event::Script(ScriptInput::Run { name: name.into(), folder: folder.map(str::to_string) }));
    }

    /// The last process started: its run and what it is.
    fn last_start(&self) -> (u64, AgentOp) {
        let (run, req) = self.agent_runs.last().expect("a start");
        (*run, req.operation.clone())
    }

    /// The program of run `run` does `event`.
    fn feed(&mut self, run: u64, event: AgentEvent) {
        let mut effects = Vec::new();
        if let Some((_, req)) = self.agent_runs.iter_mut().rev().find(|(r, _)| *r == run) {
            effects = self.core.resolve(req, event).unwrap();
        }
        self.run(effects);
    }

    fn script_request(&mut self, method: &str, params: Value) -> u64 {
        static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(5000);
        let id = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        self.send(Event::Bridge(BridgeEvent::Request(BridgeRequest { conn: 3, id, method: method.into(), params, remote: false })));
        id
    }

    fn reply(&self, id: u64) -> Option<Result<Value, BridgeError>> {
        self.bridge.iter().find(|(_, i, _)| *i == id).map(|(_, _, r)| r.clone().map(|t| serde_json::from_str(&t).unwrap()))
    }

    fn call(&mut self, method: &str, params: Value) -> Result<Value, BridgeError> {
        let id = self.script_request(method, params);
        self.reply(id).unwrap_or_else(|| panic!("{method} wasn't answered"))
    }
}

fn env_of(op: &AgentOp) -> Vec<(String, String)> {
    let AgentOp::Start { env, .. } = op else { panic!("{op:?}") };
    let mut env = env.clone();
    env.sort();
    env
}

fn pairs(pairs: &[(&str, &str)]) -> Vec<(String, String)> {
    let mut v: Vec<(String, String)> = pairs.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect();
    v.sort();
    v
}

// ----- discovery ---------------------------------------------------------------------------

#[test]
fn a_folder_has_its_scripts_and_those_above_it_the_nearest_winning() {
    let mut shell = start();
    assert_eq!(
        shell.scripts_of(""),
        [
            ("hello".into(), "Says hello".into(), ".sunderstone/scripts/hello.sh".into()),
            ("plain".into(), String::new(), ".sunderstone/scripts/plain".into()),
            ("sync".into(), "Syncs the vault".into(), ".sunderstone/scripts/sync.py".into()),
        ],
        "hidden files, hidden folders' and files over 1 MiB aren't scripts; no description is none"
    );
    assert_eq!(
        shell.scripts_of("job/deep"),
        [
            ("build".into(), String::new(), "job/.sunderstone/scripts/build.sh".into()),
            ("hello".into(), "The job's hello".into(), "job/.sunderstone/scripts/hello.zsh".into()),
            ("plain".into(), String::new(), ".sunderstone/scripts/plain".into()),
            ("sync".into(), "Syncs the vault".into(), ".sunderstone/scripts/sync.py".into()),
        ],
        "the job's hello hides the vault's"
    );

    // The watcher keeps them: one made, changed, gone.
    let deep = "job/deep/.sunderstone/scripts/tidy.rb";
    shell.put(&format!("{ROOT}/{deep}"), "#!/usr/bin/env ruby\n# description: Tidies\n");
    shell.watch(true, &[deep]);
    assert!(shell.scripts_of("job/deep").contains(&("tidy".into(), "Tidies".into(), deep.into())));
    assert!(!shell.script_names("job").contains(&"tidy".to_string()), "not above its folder");
    shell.put(&format!("{ROOT}/{deep}"), "#!/usr/bin/env ruby\n# description: Tidies up\n");
    shell.watch(false, &[deep]);
    assert!(shell.scripts_of("job/deep").contains(&("tidy".into(), "Tidies up".into(), deep.into())));
    shell.remove_tree(&format!("{ROOT}/{deep}"));
    shell.watch(true, &[deep]);
    assert_eq!(shell.script_names("job/deep"), ["build", "hello", "plain", "sync"]);
    // A whole scripts folder that goes.
    shell.remove_tree(&format!("{ROOT}/job/.sunderstone"));
    shell.watch(true, &["job/.sunderstone"]);
    assert_eq!(shell.script_names("job"), ["hello", "plain", "sync"]);
    // Nothing ran: scripts only run when asked.
    assert!(shell.agent_runs.is_empty());
}

#[test]
fn requests_wait_for_the_scripts_to_be_read() {
    let files = files();
    let mut shell = Shell::bare(&refs(&files), &[("settings.json", r#"{"vault": "/v"}"#)]);
    shell.hold = |op| matches!(op, FsOp::Read { path } if path.contains("/.sunderstone/scripts/"));
    shell.send(Event::Start { seed: 7, now: time(0) });
    shell.send(Event::Bridge(BridgeEvent::Ready(info(true, true))));
    let list = shell.script_request("script.list", json!({ "folder": "job" }));
    assert_eq!(shell.reply(list), None, "the scripts are being read");
    shell.release();
    let names: Vec<String> =
        shell.reply(list).unwrap().unwrap()["scripts"].as_array().unwrap().iter().map(|s| s["name"].as_str().unwrap().to_string()).collect();
    assert_eq!(names, ["build", "hello", "plain", "sync"]);
}

// ----- running ---------------------------------------------------------------------------------

#[test]
fn a_script_runs_with_its_interpreter_in_the_folder_it_was_run_for() {
    let mut shell = start();
    shell.visit("Welcome.md");
    // From job/deep's menu: the job's hello, in job/deep.
    shell.run_script("hello", Some("job/deep"));
    let (run, op) = shell.last_start();
    let AgentOp::Start { run: id, cwd, program, args, path_first, .. } = &op else { panic!() };
    assert_eq!(*id, run);
    assert_eq!((cwd.as_str(), program.as_str()), ("/v/job/deep", "/bin/zsh"));
    assert_eq!(args, &["/v/job/.sunderstone/scripts/hello.zsh"], "the file is the interpreter's argument: no +x needed");
    assert_eq!(path_first, &[HELPERS], "sunderstone finds itself");
    assert_eq!(
        env_of(&op),
        pairs(&[
            ("SUNDERSTONE_VAULT", "/v"),
            ("SUNDERSTONE_FOLDER", "/v/job/deep"),
            ("SUNDERSTONE_NOTE", "/v/Welcome.md"),
            ("SUNDERSTONE_SOCKET", "/support/sunderstone.sock"),
        ])
    );
    // The shebang's arguments come first; none: /bin/sh. The vault's own, for the vault.
    shell.run_script("sync", Some(""));
    let AgentOp::Start { program, args, cwd, .. } = shell.last_start().1 else { panic!() };
    assert_eq!((program.as_str(), cwd.as_str()), ("/usr/bin/env", "/v"));
    assert_eq!(args, ["python3", "-u", "/v/.sunderstone/scripts/sync.py"]);
    shell.run_script("plain", Some("/v/job"));
    let AgentOp::Start { program, args, cwd, .. } = shell.last_start().1 else { panic!() };
    assert_eq!((program.as_str(), args, cwd.as_str()), ("/bin/sh", vec!["/v/.sunderstone/scripts/plain".to_string()], "/v/job"));
    // The file as it is now, not as discovery last read it.
    shell.put(&format!("{ROOT}/job/.sunderstone/scripts/build.sh"), "#!/bin/bash -e\nmake\n");
    shell.run_script("build", Some("job"));
    let AgentOp::Start { program, args, .. } = shell.last_start().1 else { panic!() };
    assert_eq!((program.as_str(), args), ("/bin/bash", vec!["-e".to_string(), "/v/job/.sunderstone/scripts/build.sh".to_string()]));
    // No folder said: the active note's.
    shell.visit("job/Spec.md");
    let before = shell.agent_runs.len();
    shell.run_script("plain", None);
    assert_eq!(shell.agent_runs.len(), before, "plain runs for job already");
    assert_eq!(shell.notices(), ["“plain” is already running"]);
    shell.run_script("sync", None);
    let (_, op) = shell.last_start();
    let AgentOp::Start { cwd, .. } = &op else { panic!() };
    assert_eq!(cwd, "/v/job");
    assert!(env_of(&op).contains(&("SUNDERSTONE_NOTE".into(), "/v/job/Spec.md".into())));
}

#[test]
fn without_the_bridge_a_script_gets_no_socket_and_the_login_shells_path() {
    let files = files();
    let mut shell = Shell::new(&refs(&files));
    shell.run_script("hello", Some(""));
    let (_, op) = shell.last_start();
    let AgentOp::Start { path_first, .. } = &op else { panic!() };
    assert!(path_first.is_empty());
    let env = env_of(&op);
    assert!(env.iter().all(|(k, _)| k != "SUNDERSTONE_SOCKET"), "{env:?}");
    assert!(env.contains(&("SUNDERSTONE_FOLDER".into(), "/v".into())));
}

#[test]
fn a_script_that_fails_says_so_and_one_that_works_says_nothing() {
    let mut shell = start();
    shell.run_script("hello", Some("job"));
    let (run, _) = shell.last_start();
    shell.feed(run, AgentEvent::Started { pid: 77 });
    shell.feed(run, AgentEvent::Line("job".into()));
    shell.feed(run, AgentEvent::Exited { code: Some(0) });
    assert!(shell.notices().is_empty(), "{:?}", shell.notices());

    // Its last line of standard error that says something.
    shell.run_script("build", Some("job"));
    let (run, _) = shell.last_start();
    shell.feed(run, AgentEvent::Started { pid: 78 });
    shell.feed(run, AgentEvent::Stderr("make: *** No rule to make target.  Stop.".into()));
    shell.feed(run, AgentEvent::Stderr("   ".into()));
    shell.feed(run, AgentEvent::Exited { code: Some(2) });
    assert_eq!(shell.notices(), ["“build” failed: make: *** No rule to make target.  Stop."]);
    // Silent: how it ended.
    shell.run_script("plain", Some("job"));
    let (run, _) = shell.last_start();
    shell.feed(run, AgentEvent::Exited { code: Some(1) });
    assert_eq!(shell.notices().last().map(String::as_str), Some("“plain” failed: it exited with code 1"));
    shell.run_script("plain", Some(""));
    let (run, _) = shell.last_start();
    shell.feed(run, AgentEvent::Exited { code: None });
    assert_eq!(shell.notices().last().map(String::as_str), Some("“plain” failed: it was stopped by a signal"));
    // It couldn't start.
    shell.run_script("sync", Some(""));
    let (run, _) = shell.last_start();
    shell.feed(run, AgentEvent::Failed("couldn’t find “python3”".into()));
    assert_eq!(shell.notices().last().map(String::as_str), Some("“sync” failed: couldn’t find “python3”"));

    // Cancelled: TERM, and no notice when it ends.
    shell.advance(60_000);
    shell.run_script("hello", Some(""));
    let (run, _) = shell.last_start();
    shell.feed(run, AgentEvent::Started { pid: 79 });
    shell.send(Event::Script(ScriptInput::Cancel { name: "hello".into(), folder: Some(String::new()) }));
    assert_eq!(shell.agent_cancels, [run]);
    shell.feed(run, AgentEvent::Exited { code: None });
    assert!(shell.notices().is_empty(), "{:?}", shell.notices());

    // What isn't there says so.
    shell.run_script("nope", Some("job"));
    assert_eq!(shell.notices(), ["“job” has no script “nope” (its scripts: build, hello, plain, sync)"]);
    shell.run_script("hello", Some("nowhere"));
    assert_eq!(shell.notices().last().map(String::as_str), Some("There’s no folder “nowhere” in the vault"));
}

#[test]
fn a_script_runs_once_at_a_time_for_a_folder() {
    let mut shell = start();
    shell.run_script("hello", Some("job"));
    let (run, _) = shell.last_start();
    shell.feed(run, AgentEvent::Started { pid: 1 });
    let starts = shell.agent_runs.len();
    shell.run_script("hello", Some("job"));
    assert_eq!(shell.agent_runs.len(), starts, "not twice");
    assert_eq!(shell.notices(), ["“hello” is already running"]);
    // Another folder (the same file): it may.
    shell.run_script("hello", Some("job/deep"));
    assert_eq!(shell.agent_runs.len(), starts + 1);
    // Once it ended, again.
    shell.feed(run, AgentEvent::Exited { code: Some(0) });
    shell.run_script("hello", Some("job"));
    assert_eq!(shell.agent_runs.len(), starts + 2);
}

#[test]
fn the_palette_runs_the_scripts_of_the_active_notes_folder() {
    let mut shell = start();
    shell.visit("job/deep/Inner.md");
    shell.cmd("file.command-palette");
    shell.send(Event::Switcher(SwitcherInput::Query("script".into())));
    let s = shell.view().switcher.unwrap();
    assert_eq!(s.kind, SwitcherKind::Commands);
    let rows: Vec<(String, Option<String>, Option<String>)> =
        s.rows.iter().filter(|r| r.id.starts_with("script.run:")).map(|r| (r.title.clone(), r.subtitle.clone(), r.detail.clone())).collect();
    let script = |name: &str, folder: Option<&str>| (format!("Script: {name}"), Some("Scripts".to_string()), folder.map(str::to_string));
    for row in [script("build", Some("job")), script("hello", Some("job")), script("plain", None), script("sync", None)] {
        assert!(rows.contains(&row), "{row:?} in {rows:?}");
    }
    shell.send(Event::Switcher(SwitcherInput::Query("Script: hello".into())));
    let first = shell.view().switcher.unwrap().rows[0].clone();
    assert_eq!(first.id, "script.run:hello");
    shell.send(Event::Switcher(SwitcherInput::Confirm { new_window: false }));
    assert!(shell.view().switcher.is_none());
    let (_, op) = shell.last_start();
    let AgentOp::Start { cwd, args, .. } = &op else { panic!() };
    assert_eq!((cwd.as_str(), args[0].as_str()), ("/v/job/deep", "/v/job/.sunderstone/scripts/hello.zsh"));
    assert!(env_of(&op).contains(&("SUNDERSTONE_NOTE".into(), "/v/job/deep/Inner.md".into())));
    // Not a command: neither in the menus' list nor run by app.run.
    assert!(shell.view().commands.iter().all(|c| !c.id.starts_with("script.")));
    let e = shell.call("app.run", json!({ "command": "script.run:hello" })).unwrap_err();
    assert_eq!(e.code, bridge::INVALID_PARAMS, "{e:?}");
}

#[test]
fn scripts_dont_run_where_processes_dont() {
    let files = files();
    let mut shell = Shell::bare(&refs(&files), &[("settings.json", r#"{"vault": "/v"}"#)]);
    shell.send(Event::Configure(ShellInfo { agents: false, missing: Vec::new(), restore_vault: false, ..ShellInfo::default() }));
    shell.send(Event::Start { seed: 7, now: time(0) });
    shell.send(Event::OpenVault { path: "/v".into(), note: Some("job/Spec.md".into()) });
    assert!(shell.view().scripts.is_empty());
    let read: Vec<&FsOp> = shell.ops.iter().filter(|op| matches!(op, FsOp::Read { path } if path.contains("/.sunderstone/scripts/"))).collect();
    assert!(read.is_empty(), "not even read: {read:?}");
    shell.cmd("file.command-palette");
    assert!(shell.view().switcher.unwrap().rows.iter().all(|r| !r.id.starts_with("script.")));
    shell.send(Event::Switcher(SwitcherInput::Close));
    shell.run_script("hello", Some(""));
    assert_eq!(shell.notices(), ["Scripts run in Sunderstone on the Mac"]);
    assert!(shell.agent_runs.is_empty());
}

#[test]
fn a_script_cancelled_before_it_starts_never_does() {
    let mut shell = start();
    shell.hold = |op| matches!(op, FsOp::Read { path } if path.ends_with("/.sunderstone/scripts/hello.sh"));
    let call = shell.script_request("script.run", json!({ "name": "hello", "folder": "", "wait": true }));
    shell.call("script.cancel", json!({ "name": "hello", "folder": "" })).unwrap();
    shell.release();
    assert!(shell.agent_runs.is_empty() && shell.agent_cancels.is_empty(), "never started");
    let done = shell.reply(call).unwrap().unwrap();
    assert_eq!((done["cancelled"].clone(), done["exit_code"].clone()), (json!(true), Value::Null));
    assert!(shell.notices().is_empty());
}

// ----- the bridge ------------------------------------------------------------------------------

#[test]
fn script_list_says_what_a_folder_can_run() {
    let mut shell = start();
    shell.visit("Welcome.md");
    let top = shell.call("script.list", json!({})).unwrap();
    assert_eq!(top["folder"], "");
    assert_eq!(
        top["scripts"][0],
        json!({
            "name": "hello",
            "path": ".sunderstone/scripts/hello.sh",
            "abs_path": "/v/.sunderstone/scripts/hello.sh",
            "folder": "",
            "description": "Says hello",
            "running": false,
        })
    );
    let job = shell.call("script.list", json!({ "folder": "/v/job/deep" })).unwrap();
    assert_eq!(job["folder"], "job/deep");
    let names: Vec<(&str, &str)> =
        job["scripts"].as_array().unwrap().iter().map(|s| (s["name"].as_str().unwrap(), s["folder"].as_str().unwrap())).collect();
    assert_eq!(names, [("build", "job"), ("hello", "job"), ("plain", ""), ("sync", "")]);
    // Running for that folder.
    shell.run_script("plain", Some("job/deep"));
    let job = shell.call("script.list", json!({ "folder": "job/deep" })).unwrap();
    assert_eq!(job["scripts"][2]["running"], true);
    assert_eq!(shell.call("script.list", json!({ "folder": "job" })).unwrap()["scripts"][2]["running"], false);
    assert_eq!(shell.call("script.list", json!({ "folder": "nowhere" })).unwrap_err().code, bridge::INVALID_PARAMS);
}

#[test]
fn script_run_waits_for_its_end_when_asked_and_script_cancel_stops_it() {
    let mut shell = start();
    shell.visit("job/Spec.md");
    // Without wait: answered at once.
    let started = shell.call("script.run", json!({ "name": "build" })).unwrap();
    assert_eq!((started["name"].clone(), started["folder"].clone(), started["running"].clone()), (json!("build"), json!("job"), json!(true)));
    assert_eq!(started["path"], "job/.sunderstone/scripts/build.sh");
    let build = started["run"].as_u64().unwrap();
    assert_eq!(shell.last_start().0, build);
    let again = shell.call("script.run", json!({ "name": "build", "folder": "job" })).unwrap_err();
    assert_eq!((again.code, again.message.as_str()), (bridge::FAILED, "“build” is already running"));
    // Cancel it.
    let cancelled = shell.call("script.cancel", json!({ "name": "build" })).unwrap();
    assert_eq!(cancelled, json!({ "run": build, "name": "build", "folder": "job", "cancelling": true }));
    assert_eq!(shell.agent_cancels, [build]);
    shell.feed(build, AgentEvent::Exited { code: None });
    let e = shell.call("script.cancel", json!({ "name": "build" })).unwrap_err();
    assert!(e.message.contains("isn’t running"), "{e:?}");

    // With wait: its exit code and output, once it ends.
    let call = shell.script_request("script.run", json!({ "name": "hello", "folder": "/v", "wait": true }));
    assert_eq!(shell.reply(call), None);
    let (run, op) = shell.last_start();
    assert!(matches!(&op, AgentOp::Start { cwd, .. } if cwd == "/v"));
    shell.feed(run, AgentEvent::Started { pid: 5 });
    shell.feed(run, AgentEvent::Line("hi".into()));
    shell.feed(run, AgentEvent::Line("there".into()));
    shell.feed(run, AgentEvent::Stderr("careful".into()));
    assert_eq!(shell.reply(call), None, "not before it ends");
    shell.feed(run, AgentEvent::Exited { code: Some(0) });
    let done = shell.reply(call).unwrap().unwrap();
    assert_eq!(
        done,
        json!({
            "run": run,
            "name": "hello",
            "path": ".sunderstone/scripts/hello.sh",
            "abs_path": "/v/.sunderstone/scripts/hello.sh",
            "folder": "",
            "running": false,
            "exit_code": 0,
            "cancelled": false,
            "stdout": "hi\nthere\n",
            "stderr": "careful\n",
            "truncated": false,
        })
    );
    // A failure is still an answer (and a notice).
    let call = shell.script_request("script.run", json!({ "name": "plain", "folder": "job", "wait": true }));
    let (run, _) = shell.last_start();
    shell.feed(run, AgentEvent::Stderr("nope".into()));
    shell.feed(run, AgentEvent::Exited { code: Some(3) });
    let failed = shell.reply(call).unwrap().unwrap();
    assert_eq!((failed["exit_code"].clone(), failed["stderr"].clone()), (json!(3), json!("nope\n")));
    assert_eq!(shell.notices(), ["“plain” failed: nope"]);
    // One that can't start is an error.
    let call = shell.script_request("script.run", json!({ "name": "sync", "wait": true }));
    let (run, _) = shell.last_start();
    shell.feed(run, AgentEvent::Failed("couldn’t find “python3”".into()));
    let e = shell.reply(call).unwrap().unwrap_err();
    assert_eq!((e.code, e.message.as_str()), (bridge::FAILED, "“sync” failed: couldn’t find “python3”"));
    // Too long: an error; it goes on.
    let call = shell.script_request("script.run", json!({ "name": "hello", "wait": true, "timeout": 5 }));
    shell.advance(5000);
    let e = shell.reply(call).unwrap().unwrap_err();
    assert!(e.message.contains("“hello” is still running after 5 s") && e.message.contains("sunderstone script cancel hello --folder 'job'"), "{e:?}");
    assert_eq!(shell.call("script.list", json!({})).unwrap()["scripts"][1]["running"], true);

    // What can't run says why.
    assert_eq!(shell.call("script.run", json!({})).unwrap_err().code, bridge::INVALID_PARAMS);
    let e = shell.call("script.run", json!({ "name": "nope" })).unwrap_err();
    assert_eq!(e.code, bridge::INVALID_PARAMS);
    assert!(e.message.contains("“job” has no script “nope”"), "{e:?}");
    assert_eq!(shell.call("script.run", json!({ "name": "hello", "folder": "nowhere" })).unwrap_err().code, bridge::INVALID_PARAMS);
    assert_eq!(shell.call("script.cancel", json!({})).unwrap_err().code, bridge::INVALID_PARAMS);
}
