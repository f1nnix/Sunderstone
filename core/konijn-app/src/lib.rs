//! Konijn's Crux core.
//!
//! Every piece of application state lives in [`Model`], and every change to
//! it happens in [`Konijn::update`], in answer to an [`Event`]: a command
//! the user chose, a note they typed into, a file the runtime read. The core
//! never touches a file or a clock itself: it asks through [`Effect`]s
//! ([`capabilities`]), and the answers come back as `Event::Shell`. What the
//! shells draw is [`ViewModel`], built by [`Konijn::view`].
//!
//! Conventions: `core/README.md`. Pattern: the Translocator core (`tl-app`).

pub mod capabilities;
pub mod model;
pub mod view;

use crux_core::macros::effect;
use crux_core::render::{RenderOperation, render};
use crux_core::{App, Command};

pub use crate::capabilities::*;
pub use crate::model::Model;
pub use crate::view::ViewModel;

pub use konijn_markdown;

#[effect]
pub enum Effect {
    Render(RenderOperation),
    Fs(FsOp),
    Watch(WatchOp),
    Store(StoreOp),
    Time(TimeOp),
    Platform(PlatformOp),
}

/// A command returned from `update`.
pub type Cmd = Command<Effect, Event>;

/// Something the user did or the runtime finished.
///
/// Events stay in process (the shells reach the core through `konijn-ffi`,
/// which mirrors them), so they are not serialized.
#[derive(Debug)]
pub enum Event {
    // ----- lifecycle -----
    /// The shell is up. `seed` makes generated names unique; `now` is the
    /// moment of launch.
    Start { seed: u64, now: LocalTime },
    /// The app is about to quit: write what is pending.
    Quitting,

    // ----- answers from the runtime -----
    Shell(Box<model::Reply>),
}

#[derive(Default)]
pub struct Konijn;

impl App for Konijn {
    type Event = Event;
    type Model = Model;
    type ViewModel = ViewModel;
    type Effect = Effect;

    fn update(&self, event: Event, model: &mut Model) -> Cmd {
        let mut out = Out::default();
        model::update(event, model, &mut out);
        out.push(render());
        Command::all(out.cmds)
    }

    fn view(&self, model: &Model) -> ViewModel {
        view::view(model)
    }
}

/// The commands an update collects; they run concurrently.
#[derive(Default)]
pub struct Out {
    cmds: Vec<Cmd>,
}

impl Out {
    pub fn push(&mut self, cmd: Cmd) {
        self.cmds.push(cmd);
    }

    pub fn platform(&mut self, op: PlatformOp) {
        self.push(Command::notify_shell(op).into());
    }

    /// Asks the file system something; the answer comes back as `reply(output)`.
    pub fn fs(&mut self, op: FsOp, reply: impl FnOnce(FsOutput) -> model::Reply + Send + 'static) {
        self.push(Command::request_from_shell(op).then_send(move |out| Event::Shell(Box::new(reply(out)))));
    }

    pub fn store(&mut self, op: StoreOp, reply: impl FnOnce(StoreOutput) -> model::Reply + Send + 'static) {
        self.push(Command::request_from_shell(op).then_send(move |out| Event::Shell(Box::new(reply(out)))));
    }

    pub fn time(&mut self, op: TimeOp, reply: impl FnOnce(TimeOutput) -> model::Reply + Send + 'static) {
        self.push(Command::request_from_shell(op).then_send(move |out| Event::Shell(Box::new(reply(out)))));
    }

    pub fn is_empty(&self) -> bool {
        self.cmds.is_empty()
    }
}
