//! Agent runs in the background: `agent.ask` (with `wait`, answered when
//! it ends), `agent.runs`, `agent.cancel`.

use serde_json::{Value, json};

use super::waits::{self, Wait};
use super::{BridgeError, Call, FAILED, OWN, error, flag, folder_rel, invalid, run_json, text, vault_root};
use crate::agents::{self, Run, RunState};
use crate::ids::RunId;
use crate::model::Model;
use crate::Out;

/// How long `agent.ask --wait` waits by default, and at most (seconds).
pub use sunderstone_api::{ASK_WAIT_MAX_S, ASK_WAIT_S};

/// A run that ended, with what it answered.
pub(super) fn ended_json(r: &Run) -> Value {
    let mut v = run_json(r);
    v["result"] = json!(r.result.as_ref().and_then(|o| o.text.clone()));
    v["exit_code"] = json!(r.exit_code);
    v["cost_usd"] = json!(r.result.as_ref().and_then(|o| o.cost_usd));
    v
}

pub(super) fn ask(model: &mut Model, call: Call, out: &mut Out) {
    let prepared = (|| {
        vault_root(model, &call.params)?;
        if !model.shell.agents {
            return Err(error(FAILED, agents::UNAVAILABLE));
        }
        let prompt = text(&call.params, "prompt").map(str::to_string);
        let skill = text(&call.params, "skill").map(str::to_string);
        if prompt.is_none() && skill.is_none() {
            return Err(invalid("Say what to ask (a prompt) or which skill to run (--skill)"));
        }
        let folder = match text(&call.params, "folder") {
            Some(f) => Some(folder_rel(model, Some(f))?),
            None => None,
        };
        if let (Some(k), Some(v)) = (&skill, model.vault.as_ref()) {
            let here = folder.clone().unwrap_or_else(|| agents::folder_of(model, model.active));
            let skills = agents::context(&v.index, &model.agents.skills, &here).skills;
            if !skills.iter().any(|s| s.name == *k) {
                let names: Vec<&str> = skills.iter().map(|s| s.name.as_str()).collect();
                let has = if names.is_empty() { "none".to_string() } else { names.join(", ") };
                let place = if here.is_empty() { "the vault".to_string() } else { format!("“{here}”") };
                return Err(invalid(format!("{place} has no skill “{k}” (its skills: {has})")));
            }
        }
        let wait = flag(&call.params, "wait")?.unwrap_or(false);
        let timeout = match call.params.get("timeout").filter(|v| !v.is_null()) {
            None => ASK_WAIT_S,
            Some(v) => v.as_u64().filter(|t| *t > 0).ok_or_else(|| invalid("“timeout” must be a number of seconds, from 1"))?.min(ASK_WAIT_MAX_S),
        };
        Ok::<_, BridgeError>((prompt, skill, folder, wait, timeout))
    })();
    let (prompt, skill, folder, wait, timeout) = match prepared {
        Ok(p) => p,
        Err(e) => return call.answer(out, Err(e)),
    };
    let request = OWN | model.ids.serial();
    agents::start_for(model, Some(request), folder, skill, prompt, None, out);
    let Some(r) = model.agents.runs.iter().find(|r| r.request == Some(request)) else {
        return call.answer(out, Err(error(FAILED, "The run didn’t start")));
    };
    if let RunState::Failed { message } = &r.state {
        let msg = format!("Run {} failed: {message}", r.id.0);
        return call.answer(out, Err(error(FAILED, msg)));
    }
    if !wait {
        let v = run_json(r);
        return call.answer(out, Ok(v));
    }
    let run = r.id;
    waits::wait(model, &call, Wait::RunEnds { run, timeout_s: timeout }, Some(timeout * 1000), out);
}

pub(super) fn list(model: &mut Model, call: Call, out: &mut Out) {
    let runs: Vec<Value> = model.agents.runs.iter().map(run_json).collect();
    call.answer(out, Ok(json!({ "runs": runs })));
}

pub(super) fn cancel(model: &mut Model, call: Call, out: &mut Out) {
    let Some(id) = call.params.get("run").and_then(|v| v.as_u64().or_else(|| v.as_str().and_then(|s| s.trim().parse().ok()))) else {
        return call.answer(out, Err(invalid("“run” is missing (the run’s id: sunderstone agent runs)")));
    };
    let run = RunId(id);
    let answer = match model.agents.run(run) {
        None => Err(error(FAILED, format!("There’s no run {id} (sunderstone agent runs lists them)"))),
        Some(r) if !r.running() => Err(error(FAILED, format!("Run {id} isn’t running: it ended"))),
        Some(_) => {
            agents::cancel(model, run, out);
            Ok(json!({ "run": id, "cancelling": true }))
        }
    };
    call.answer(out, answer);
}
