//! The Dataview thread: one JavaScriptCore context (not a plugin's: its own
//! group and heap) running `runtime.js`, and the vault's page index.
//!
//! Safire sends [`ToEngine`] messages: the vault, "files changed", and blocks
//! to run. Each run answers with [`FromEngine::Done`] and the block's output,
//! once the block's code has finished (it may `await`), or with what it
//! rendered so far and an error when it takes too long.

use std::cell::RefCell;
use std::cmp::Reverse;
use std::collections::{BinaryHeap, HashMap};
use std::ffi::c_void;
use std::path::PathBuf;
use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender};
use std::time::{Duration, Instant};

use super::index::Index;
use super::{Lang, Output};
use crate::plugins::jsc::{self, Ctx, JSContextRef, JSObjectRef, JSValueRef};

/// How long one stretch of a block's code may run before it is stopped.
const TIME_LIMIT_SECS: f64 = if cfg!(test) { 1.0 } else { 5.0 };
/// How long a block may wait (on timers) before it is given up.
const DEADLINE: Duration = Duration::from_secs(if cfg!(test) { 3 } else { 15 });

pub struct Job {
    pub id: u64,
    /// The note the block is in, vault-relative.
    pub path: String,
    pub lang: Lang,
    pub source: String,
}

pub enum ToEngine {
    Vault { root: Option<PathBuf>, locale: String },
    /// Files may have changed: list the vault again before the next run.
    Changed,
    Run(Job),
}

pub enum FromEngine {
    Done { id: u64, output: Output },
}

pub fn spawn(to_main: futures::channel::mpsc::UnboundedSender<FromEngine>) -> Sender<ToEngine> {
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::Builder::new()
        .name("safire-dataview".into())
        // JavaScriptCore runs on this thread's stack.
        .stack_size(16 * 1024 * 1024)
        .spawn(move || run(rx, to_main))
        .expect("dataview thread");
    tx
}

// -- State the native functions use ---------------------------------------------

struct Shared {
    index: Option<Index>,
    finished: Vec<(u64, String)>,
    timers: BinaryHeap<Reverse<(Instant, u64)>>,
    stopped: bool,
}

thread_local! {
    static SHARED: RefCell<Shared> = const { RefCell::new(Shared { index: None, finished: Vec::new(), timers: BinaryHeap::new(), stopped: false }) };
}

fn with_shared<R>(f: impl FnOnce(&mut Shared) -> R) -> R {
    SHARED.with(|s| f(&mut s.borrow_mut()))
}

fn args<'a>(argc: usize, argv: *const JSValueRef) -> &'a [JSValueRef] {
    if argc == 0 || argv.is_null() { &[] } else { unsafe { std::slice::from_raw_parts(argv, argc) } }
}

macro_rules! native {
    ($name:ident, |$ctx:ident, $a:ident| $body:expr) => {
        unsafe extern "C" fn $name(
            ctx: JSContextRef,
            _: JSObjectRef,
            _: JSObjectRef,
            argc: usize,
            argv: *const JSValueRef,
            _: *mut JSValueRef,
        ) -> JSValueRef {
            let $ctx = Ctx(ctx);
            let $a = args(argc, argv);
            $body
        }
    };
}

// `native.gen()`: the index generation.
native!(native_gen, |ctx, _a| {
    let generation = with_shared(|s| s.index.as_ref().map(|i| i.generation).unwrap_or(0));
    ctx.json(&generation.to_string())
});

// `native.index(since)`: records changed after `since`, as JSON.
native!(native_index, |ctx, a| {
    let since = a.first().map(|v| ctx.to_number(*v)).filter(|n| n.is_finite() && *n >= 0.).unwrap_or(0.) as u64;
    let text = with_shared(|s| s.index.as_ref().map(|i| i.since(since)));
    match text {
        Some(t) => ctx.json(&t),
        None => ctx.json(r#"{"gen":0,"full":true,"pages":[],"removed":[],"folders":[],"files":[]}"#),
    }
});

// `native.read(path)`: a file's text, or undefined.
native!(native_read, |ctx, a| {
    let path = a.first().map(|v| ctx.to_string(*v)).unwrap_or_default();
    match with_shared(|s| s.index.as_ref().and_then(|i| i.read(&path))) {
        Some(t) => ctx.string(&t),
        None => ctx.undefined(),
    }
});

// `native.resolve(link, from)`: the path a link points to, or undefined.
native!(native_resolve, |ctx, a| {
    let link = a.first().map(|v| ctx.to_string(*v)).unwrap_or_default();
    let from = a.get(1).filter(|v| ctx.is_string(**v)).map(|v| ctx.to_string(*v));
    let found = with_shared(|s| s.index.as_ref().and_then(|i| crate::plugins::meta::resolve_link(&i.files, &link, from.as_deref())));
    match found {
        Some(p) => ctx.string(&p),
        None => ctx.undefined(),
    }
});

// `native.done(job, json)`: a block finished.
native!(native_done, |ctx, a| {
    let id = a.first().map(|v| ctx.to_number(*v)).unwrap_or(0.) as u64;
    let text = a.get(1).map(|v| ctx.to_string(*v)).unwrap_or_default();
    with_shared(|s| s.finished.push((id, text)));
    ctx.undefined()
});

// `native.timer(id, ms)`: call `fire(id)` after `ms`.
native!(native_timer, |ctx, a| {
    let id = a.first().map(|v| ctx.to_number(*v)).unwrap_or(0.) as u64;
    let ms = a.get(1).map(|v| ctx.to_number(*v)).filter(|n| n.is_finite()).unwrap_or(0.).clamp(0., 60_000.);
    with_shared(|s| s.timers.push(Reverse((Instant::now() + Duration::from_millis(ms as u64), id))));
    ctx.undefined()
});

// `native.log(level, text)`: `console.log` from a block (debug builds print it).
native!(native_log, |ctx, a| {
    if cfg!(debug_assertions) || std::env::var_os("SAFIRE_PLUGIN_LOG").is_some() {
        let level = a.first().map(|v| ctx.to_string(*v)).unwrap_or_default();
        let text = a.get(1).map(|v| ctx.to_string(*v)).unwrap_or_default();
        eprintln!("[dataview] {level} {text}");
    }
    ctx.undefined()
});

/// `native.compile(code, url)`: evaluate `code` as a script named `url`
/// (so errors in it name their file and line); throws what it throws.
unsafe extern "C" fn native_compile(
    ctx: JSContextRef,
    _: JSObjectRef,
    _: JSObjectRef,
    argc: usize,
    argv: *const JSValueRef,
    exception: *mut JSValueRef,
) -> JSValueRef {
    let ctx = Ctx(ctx);
    let a = args(argc, argv);
    let code = a.first().map(|v| ctx.to_string(*v)).unwrap_or_default();
    let url = a.get(1).map(|v| ctx.to_string(*v)).unwrap_or_default();
    match ctx.eval_raw(&code, &url) {
        Ok(v) => v,
        Err(e) => {
            if !exception.is_null() {
                unsafe { *exception = e };
            }
            ctx.undefined()
        }
    }
}

unsafe extern "C" fn time_limit(_: JSContextRef, _: *mut c_void) -> bool {
    with_shared(|s| s.stopped = true);
    true
}

// -- The loop ----------------------------------------------------------------------

struct Runtime {
    context: jsc::Context,
    api: JSObjectRef,
    run: JSObjectRef,
    fire: JSObjectRef,
    abort: JSObjectRef,
}

impl Runtime {
    fn new(locale: &str) -> Result<Self, String> {
        let context = jsc::Context::new("Safire Dataview", TIME_LIMIT_SECS, time_limit);
        let ctx = context.ctx();
        let native = ctx.new_object();
        for (name, f) in [
            ("gen", native_gen as jsc::JSObjectCallAsFunctionCallback),
            ("index", native_index),
            ("read", native_read),
            ("resolve", native_resolve),
            ("done", native_done),
            ("timer", native_timer),
            ("log", native_log),
            ("compile", native_compile),
        ] {
            ctx.set(native, name, ctx.function(name, f) as JSValueRef);
        }
        ctx.set(native, "locale", ctx.string(locale));
        let api = context
            .eval(include_str!("runtime.js"), "safire://dataview/runtime.js")
            .and_then(|f| ctx.object(f).ok_or_else(|| "runtime".to_string()))
            .and_then(|f| ctx.call(f, &[native as JSValueRef]))
            .and_then(|o| ctx.object(o).ok_or_else(|| "runtime".to_string()))?;
        ctx.protect(api as JSValueRef);
        let get = |name: &str| ctx.object(ctx.get(api, name)).ok_or_else(|| format!("runtime.{name}"));
        let (run, fire, abort) = (get("run")?, get("fire")?, get("abort")?);
        Ok(Self { context, api, run, fire, abort })
    }
}

impl Drop for Runtime {
    fn drop(&mut self) {
        self.context.ctx().unprotect(self.api as JSValueRef);
    }
}

fn run(rx: Receiver<ToEngine>, to_main: futures::channel::mpsc::UnboundedSender<FromEngine>) {
    let mut runtime: Option<Runtime> = None;
    let mut locale = String::from("en-US");
    // Blocks still waiting (on timers), with when they're given up.
    let mut waiting: HashMap<u64, Instant> = HashMap::new();
    let send = |id: u64, output: Output| {
        let _ = to_main.unbounded_send(FromEngine::Done { id, output });
    };
    loop {
        let next_timer = with_shared(|s| s.timers.peek().map(|Reverse((at, _))| *at));
        let next_deadline = waiting.values().min().copied();
        let next = [next_timer, next_deadline].into_iter().flatten().min();
        let msg = match next {
            Some(at) => match rx.recv_timeout(at.saturating_duration_since(Instant::now())) {
                Ok(m) => Some(m),
                Err(RecvTimeoutError::Timeout) => None,
                Err(RecvTimeoutError::Disconnected) => break,
            },
            None => match rx.recv() {
                Ok(m) => Some(m),
                Err(_) => break,
            },
        };
        match msg {
            Some(ToEngine::Vault { root, locale: l }) => {
                locale = l;
                runtime = None;
                waiting.clear();
                with_shared(|s| {
                    s.index = root.map(Index::new);
                    s.timers.clear();
                    s.finished.clear();
                });
            }
            Some(ToEngine::Changed) => with_shared(|s| {
                if let Some(i) = &mut s.index {
                    i.dirty = true;
                }
            }),
            Some(ToEngine::Run(job)) => {
                let has_vault = with_shared(|s| {
                    let Some(index) = &mut s.index else { return false };
                    index.touch(&job.path);
                    index.refresh();
                    true
                });
                if !has_vault {
                    send(job.id, Output::error("No vault is open"));
                    continue;
                }
                if runtime.is_none() {
                    match Runtime::new(&locale) {
                        Ok(r) => runtime = Some(r),
                        Err(e) => {
                            send(job.id, Output::error(&format!("Safire's Dataview runtime failed to start: {e}")));
                            continue;
                        }
                    }
                }
                let r = runtime.as_ref().expect("just made");
                let ctx = r.context.ctx();
                let lang = match job.lang {
                    Lang::Js => "dataviewjs",
                    Lang::Query => "dataview",
                };
                let started = ctx.call(r.run, &[ctx.json(&job.id.to_string()), ctx.string(&job.path), ctx.string(lang), ctx.string(&job.source)]);
                if stopped() {
                    send(job.id, Output::error(&format!("Stopped: the code ran for more than {TIME_LIMIT_SECS:.0} seconds")));
                    continue;
                }
                if let Err(e) = started {
                    send(job.id, Output::error(&e));
                    continue;
                }
                waiting.insert(job.id, Instant::now() + DEADLINE);
            }
            None => {}
        }
        // Timers that are due.
        if let Some(r) = &runtime {
            loop {
                let due = with_shared(|s| match s.timers.peek() {
                    Some(Reverse((at, _))) if *at <= Instant::now() => s.timers.pop().map(|Reverse((_, id))| id),
                    _ => None,
                });
                let Some(id) = due else { break };
                let ctx = r.context.ctx();
                let _ = ctx.call(r.fire, &[ctx.json(&id.to_string())]);
                let _ = stopped();
            }
        }
        // Blocks that finished, and those that waited too long.
        for (id, text) in with_shared(|s| std::mem::take(&mut s.finished)) {
            waiting.remove(&id);
            send(id, Output::parse(&text));
        }
        let now = Instant::now();
        let late: Vec<u64> = waiting.iter().filter(|(_, at)| **at <= now).map(|(id, _)| *id).collect();
        for id in late {
            waiting.remove(&id);
            let Some(r) = &runtime else { continue };
            let ctx = r.context.ctx();
            let partial = ctx.call(r.abort, &[ctx.json(&id.to_string()), ctx.string(&format!("The block didn't finish within {} seconds", DEADLINE.as_secs()))]);
            let text = partial.map(|v| ctx.to_string(v)).unwrap_or_default();
            send(id, Output::parse(&text));
        }
    }
}

fn stopped() -> bool {
    with_shared(|s| std::mem::take(&mut s.stopped))
}

/// Run one block in a vault and wait for its output (tests).
#[cfg(test)]
pub fn run_once(root: &std::path::Path, path: &str, lang: Lang, source: &str) -> Output {
    use futures::StreamExt as _;
    let (tx, mut rx) = futures::channel::mpsc::unbounded();
    let engine = spawn(tx);
    engine.send(ToEngine::Vault { root: Some(root.to_path_buf()), locale: "en-US".into() }).unwrap();
    engine.send(ToEngine::Run(Job { id: 1, path: path.into(), lang, source: source.into() })).unwrap();
    let FromEngine::Done { output, .. } = futures::executor::block_on(rx.next()).expect("an answer");
    output
}
