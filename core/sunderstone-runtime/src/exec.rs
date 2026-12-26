//! The plumbing under the runtime: the channel into the runtime thread, the
//! worker pool that runs blocking file work, the timer thread, and the
//! activity count `Runtime::settle` waits on.

use std::cmp::Reverse;
use std::collections::{BinaryHeap, HashMap, VecDeque};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::Arc;
use std::sync::atomic::{AtomicIsize, Ordering};
use std::sync::mpsc;
use std::time::{Duration, Instant};

use parking_lot::{Condvar, Mutex};

use crate::{CoreApp, Rt};

/// Work for the runtime thread: applied to its state, in arrival order.
pub(crate) type Task<A> = Box<dyn FnOnce(&mut Rt<A>) + Send>;

pub(crate) enum Msg<A: CoreApp> {
    Event(A::Event),
    Task(Task<A>),
    /// Finish what the core asked for, then stop and say so here.
    Shutdown(mpsc::Sender<()>),
}

/// How much is still going on: messages queued for the runtime thread,
/// worker tasks, timers that will deliver something, settings writes and
/// watcher batches being gathered. Idle watchers are not counted.
#[derive(Clone, Default)]
pub(crate) struct Activity(Arc<AtomicIsize>);

impl Activity {
    pub fn inc(&self) {
        self.0.fetch_add(1, Ordering::SeqCst);
    }

    pub fn dec(&self) {
        self.0.fetch_sub(1, Ordering::SeqCst);
    }

    pub fn is_idle(&self) -> bool {
        self.0.load(Ordering::SeqCst) <= 0
    }
}

/// The way into the runtime thread. Sending never fails loudly: once the
/// runtime has stopped, messages are dropped.
pub(crate) struct Inbox<A: CoreApp> {
    tx: mpsc::Sender<Msg<A>>,
    activity: Activity,
}

impl<A: CoreApp> Clone for Inbox<A> {
    fn clone(&self) -> Self {
        Inbox {
            tx: self.tx.clone(),
            activity: self.activity.clone(),
        }
    }
}

impl<A: CoreApp> Inbox<A> {
    pub fn new(activity: Activity) -> (Inbox<A>, mpsc::Receiver<Msg<A>>) {
        let (tx, rx) = mpsc::channel();
        (Inbox { tx, activity }, rx)
    }

    pub fn send(&self, msg: Msg<A>) -> bool {
        self.activity.inc();
        if self.tx.send(msg).is_err() {
            self.activity.dec();
            return false;
        }
        true
    }

    pub fn task(&self, task: impl FnOnce(&mut Rt<A>) + Send + 'static) -> bool {
        self.send(Msg::Task(Box::new(task)))
    }

    pub fn activity(&self) -> &Activity {
        &self.activity
    }
}

// ----- worker pool -------------------------------------------------------------

type Job = Box<dyn FnOnce() + Send>;

/// How long an idle worker waits for more work before its thread ends.
const IDLE: Duration = Duration::from_secs(30);

/// A cached thread pool: a task goes to an idle worker if there is one, and
/// to a new thread otherwise. Threads are reused, but the pool is never
/// full: a read stuck on a slow network volume cannot hold up a save behind
/// it, which a fixed-size pool would allow.
#[derive(Clone)]
pub(crate) struct Pool {
    shared: Arc<PoolShared>,
    activity: Activity,
}

struct PoolShared {
    state: Mutex<PoolState>,
    wake: Condvar,
}

#[derive(Default)]
struct PoolState {
    queue: VecDeque<Job>,
    idle: usize,
    closed: bool,
}

impl Pool {
    pub fn new(activity: Activity) -> Pool {
        Pool {
            shared: Arc::new(PoolShared {
                state: Mutex::new(PoolState::default()),
                wake: Condvar::new(),
            }),
            activity,
        }
    }

    /// Runs `job` on a worker thread. It counts as activity until it returns.
    pub fn execute(&self, job: impl FnOnce() + Send + 'static) {
        self.activity.inc();
        let activity = self.activity.clone();
        let job: Job = Box::new(move || {
            if catch_unwind(AssertUnwindSafe(job)).is_err() {
                log::error!("a worker task panicked");
            }
            activity.dec();
        });
        let mut state = self.shared.state.lock();
        state.queue.push_back(job);
        if state.queue.len() > state.idle {
            drop(state);
            let shared = self.shared.clone();
            if let Err(err) = std::thread::Builder::new()
                .name("sunderstone-worker".into())
                .spawn(move || worker(&shared))
            {
                // The task stays queued for the next worker that frees up.
                log::error!("cannot start a worker thread: {err}");
            }
        } else {
            self.shared.wake.notify_one();
        }
    }

    /// Lets idle workers end; tasks already queued still run.
    pub fn close(&self) {
        self.shared.state.lock().closed = true;
        self.shared.wake.notify_all();
    }
}

fn worker(shared: &PoolShared) {
    let mut state = shared.state.lock();
    loop {
        if let Some(job) = state.queue.pop_front() {
            drop(state);
            job();
            state = shared.state.lock();
            continue;
        }
        if state.closed {
            return;
        }
        state.idle += 1;
        let timed_out = shared.wake.wait_for(&mut state, IDLE).timed_out();
        state.idle -= 1;
        if timed_out && state.queue.is_empty() {
            return;
        }
    }
}

// ----- timer -----------------------------------------------------------------------

enum TimerMsg<A: CoreApp> {
    At { at: Instant, task: Task<A>, tracked: bool },
    Stop,
}

/// The longest delay honoured; longer sleeps end after this.
const MAX_DELAY: Duration = Duration::from_secs(365 * 24 * 3600);

/// One thread for every `TimeOp::Sleep`: a due task is sent to the runtime
/// thread. Timers due at the same moment fire in the order they were set.
pub(crate) struct Timer<A: CoreApp> {
    tx: mpsc::Sender<TimerMsg<A>>,
    activity: Activity,
}

impl<A: CoreApp> Timer<A> {
    pub fn start(inbox: Inbox<A>) -> Timer<A> {
        let (tx, rx) = mpsc::channel();
        let activity = inbox.activity().clone();
        let thread_activity = activity.clone();
        let spawned = std::thread::Builder::new()
            .name("sunderstone-timer".into())
            .spawn(move || timer_thread(rx, inbox, thread_activity));
        if let Err(err) = spawned {
            log::error!("cannot start the timer thread: {err}");
        }
        Timer { tx, activity }
    }

    /// Runs `task` on the runtime thread after `delay`. A `tracked` timer
    /// counts as activity until it fires (`Runtime::settle` waits for it);
    /// background ones (polls, long timeouts) don't, or a runtime with a
    /// vault open would never settle. `false` if the timer has stopped.
    pub fn after(&self, delay: Duration, tracked: bool, task: impl FnOnce(&mut Rt<A>) + Send + 'static) -> bool {
        if tracked {
            self.activity.inc();
        }
        let now = Instant::now();
        let at = now.checked_add(delay.min(MAX_DELAY)).unwrap_or(now);
        let msg = TimerMsg::At {
            at,
            task: Box::new(task),
            tracked,
        };
        if self.tx.send(msg).is_err() {
            if tracked {
                self.activity.dec();
            }
            return false;
        }
        true
    }

    /// Drops every timer not yet due; later ones are refused.
    pub fn stop(&self) {
        let _ = self.tx.send(TimerMsg::Stop);
    }
}

fn timer_thread<A: CoreApp>(rx: mpsc::Receiver<TimerMsg<A>>, inbox: Inbox<A>, activity: Activity) {
    let mut heap: BinaryHeap<Reverse<(Instant, u64)>> = BinaryHeap::new();
    let mut tasks: HashMap<u64, (Task<A>, bool)> = HashMap::new();
    let mut seq = 0u64;
    loop {
        let now = Instant::now();
        while let Some(Reverse((at, id))) = heap.peek().copied() {
            if at > now {
                break;
            }
            heap.pop();
            if let Some((task, tracked)) = tasks.remove(&id) {
                // The queued task counts on its own; a tracked timer lets
                // go of its count only after it is queued.
                inbox.send(Msg::Task(task));
                if tracked {
                    activity.dec();
                }
            }
        }
        let msg = match heap.peek() {
            Some(Reverse((at, _))) => match rx.recv_timeout(at.saturating_duration_since(Instant::now())) {
                Ok(msg) => msg,
                Err(mpsc::RecvTimeoutError::Timeout) => continue,
                Err(mpsc::RecvTimeoutError::Disconnected) => TimerMsg::Stop,
            },
            None => rx.recv().unwrap_or(TimerMsg::Stop),
        };
        match msg {
            TimerMsg::At { at, task, tracked } => {
                seq += 1;
                heap.push(Reverse((at, seq)));
                tasks.insert(seq, (task, tracked));
            }
            TimerMsg::Stop => {
                for (_, (_, tracked)) in tasks.drain() {
                    if tracked {
                        activity.dec();
                    }
                }
                while let Ok(msg) = rx.try_recv() {
                    if let TimerMsg::At { tracked: true, .. } = msg {
                        activity.dec();
                    }
                }
                // Timers set after this are refused (the receiver is gone).
                drop(rx);
                return;
            }
        }
    }
}
