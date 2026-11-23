//! What the shells draw.

use crate::Model;

#[derive(Clone, Debug, Default, PartialEq)]
pub struct ViewModel {}

pub fn view(_model: &Model) -> ViewModel {
    ViewModel {}
}
