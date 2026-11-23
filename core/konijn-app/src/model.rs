//! All of the app's state, and the update that changes it.

use crate::{Event, Out};

/// Everything the core knows.
#[derive(Default)]
pub struct Model {
    /// Ids and generated names: one counter, plus the seed from `Start`.
    pub next_id: u64,
    pub seed: u64,
}

/// An answer from the runtime, with what is needed to apply it.
#[derive(Debug)]
pub enum Reply {}

pub fn update(event: Event, model: &mut Model, _out: &mut Out) {
    match event {
        Event::Start { seed, .. } => model.seed = seed,
        Event::Quitting => {}
        Event::Shell(reply) => match *reply {},
    }
}
