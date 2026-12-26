//! Folders' scripts: `script.list`, `script.run` (as Run Script ▸ starts
//! one; with `wait`, answered when it ends), `script.cancel`.

use serde_json::{Value, json};

use super::waits::{self, Wait};
use super::{BridgeError, Call, FAILED, INVALID_PARAMS, NO_VAULT, error, flag, invalid, required, text, vault_root};
use crate::Out;
use crate::model::Model;
use crate::scripts::{self, Refusal, ScriptRun, ScriptState};

pub use sunderstone_api::{ASK_WAIT_MAX_S, ASK_WAIT_S};

/// Why a script didn't start, as the bridge says it.
fn refused(why: Refusal) -> BridgeError {
    let code = match why {
        Refusal::NoVault => NO_VAULT,
        Refusal::NoFolder(_) | Refusal::NoScript { .. } => INVALID_PARAMS,
        Refusal::Unavailable | Refusal::Running { .. } | Refusal::NotRunning { .. } => FAILED,
    };
    error(code, why.message())
}

/// A run, as `script.run` answers it.
fn run_json(model: &Model, r: &ScriptRun) -> Value {
    let abs = model.vault.as_ref().map(|v| v.abs(&r.path)).unwrap_or_default();
    json!({ "run": r.id.0, "name": r.name, "path": r.path, "abs_path": abs, "folder": r.folder, "running": r.running() })
}

/// A run that ended, with its exit code and what it wrote.
pub(super) fn ended_json(model: &Model, r: &ScriptRun) -> Result<Value, BridgeError> {
    if let ScriptState::Failed(why) = &r.state {
        return Err(error(FAILED, scripts::failed(&r.name, why)));
    }
    let mut v = run_json(model, r);
    v["exit_code"] = json!(r.exit_code());
    v["cancelled"] = json!(r.state == ScriptState::Cancelled);
    v["stdout"] = json!(r.stdout.text());
    v["stderr"] = json!(r.stderr.text());
    v["truncated"] = json!(r.stdout.truncated || r.stderr.truncated);
    Ok(v)
}

pub(super) fn list(model: &mut Model, call: Call, out: &mut Out) {
    let answer = (|| {
        vault_root(model, &call.params)?;
        if !model.shell.agents {
            return Err(error(FAILED, scripts::UNAVAILABLE));
        }
        let folder = match text(&call.params, "folder") {
            Some(f) => super::folder_rel(model, Some(f))?,
            // None said: the active note's.
            None => crate::agents::folder_of(model, model.active),
        };
        let Some(vault) = model.vault.as_ref() else { return Err(error(NO_VAULT, "Sunderstone has no vault open")) };
        let list: Vec<Value> = scripts::available(&model.scripts.list, &folder)
            .into_iter()
            .map(|s| {
                let running = model.scripts.running(&s.name, &folder).is_some();
                json!({
                    "name": s.name,
                    "path": s.path,
                    "abs_path": vault.abs(&s.path),
                    "folder": s.folder,
                    "description": s.description,
                    "running": running,
                })
            })
            .collect();
        Ok(json!({ "folder": folder, "scripts": list }))
    })();
    call.answer(out, answer);
}

pub(super) fn run(model: &mut Model, call: Call, out: &mut Out) {
    let prepared = (|| {
        vault_root(model, &call.params)?;
        let name = required(&call.params, "name")?.to_string();
        let wait = flag(&call.params, "wait")?.unwrap_or(false);
        let timeout = match call.params.get("timeout").filter(|v| !v.is_null()) {
            None => ASK_WAIT_S,
            Some(v) => v.as_u64().filter(|t| *t > 0).ok_or_else(|| invalid("“timeout” must be a number of seconds, from 1"))?.min(ASK_WAIT_MAX_S),
        };
        Ok::<_, BridgeError>((name, wait, timeout))
    })();
    let (name, wait, timeout) = match prepared {
        Ok(p) => p,
        Err(e) => return call.answer(out, Err(e)),
    };
    let folder = text(&call.params, "folder").map(str::to_string);
    let id = match scripts::start(model, &name, folder.as_deref(), None, out) {
        Ok(id) => id,
        Err(why) => return call.answer(out, Err(refused(why))),
    };
    let Some(r) = model.scripts.run(id) else { return call.answer(out, Err(error(FAILED, "The script didn’t start"))) };
    if !wait {
        let v = run_json(model, r);
        return call.answer(out, Ok(v));
    }
    waits::wait(model, &call, Wait::ScriptEnds { run: id, timeout_s: timeout }, Some(timeout * 1000), out);
}

pub(super) fn cancel(model: &mut Model, call: Call, out: &mut Out) {
    let answer = (|| {
        vault_root(model, &call.params)?;
        let name = required(&call.params, "name")?.to_string();
        let folder = text(&call.params, "folder").map(str::to_string);
        let id = scripts::cancel(model, &name, folder.as_deref(), out).map_err(refused)?;
        let r = model.scripts.run(id).ok_or_else(|| error(FAILED, "The script ended meanwhile"))?;
        Ok(json!({ "run": id.0, "name": r.name, "folder": r.folder, "cancelling": true }))
    })();
    call.answer(out, answer);
}
