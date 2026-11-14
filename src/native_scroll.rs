//! Scrolling with AppKit's own `NSScrollView` (the editor; GPUI's scroll
//! areas get it through gpui-base's `ScrollBounce`, see
//! `vendor/gpui-base/src/native_scroll.rs`).

use objc2::rc::Retained;
use objc2_app_kit::NSEvent;

pub use gpui_kit::base::native_scroll::NativeScroll;

/// A trackpad scroll event as the system would send it: `phase` and
/// `momentum` are CoreGraphics' kCGScrollPhase… and kCGMomentumScrollPhase…
/// values, `dy` points (positive moves the content down). For testing only:
/// the real ones come from the trackpad.
pub fn synthetic_scroll(phase: u32, momentum: u32, dy: f64) -> Option<Retained<NSEvent>> {
    use objc2_core_graphics::{CGEvent, CGEventField, CGScrollEventUnit};
    let event = CGEvent::new_scroll_wheel_event2(None, CGScrollEventUnit::Pixel, 1, dy.round() as i32, 0, 0)?;
    CGEvent::set_integer_value_field(Some(&event), CGEventField::ScrollWheelEventIsContinuous, 1);
    CGEvent::set_integer_value_field(Some(&event), CGEventField::ScrollWheelEventScrollPhase, phase as i64);
    CGEvent::set_integer_value_field(Some(&event), CGEventField::ScrollWheelEventMomentumPhase, momentum as i64);
    CGEvent::set_integer_value_field(Some(&event), CGEventField::ScrollWheelEventPointDeltaAxis1, dy.round() as i64);
    CGEvent::set_double_value_field(Some(&event), CGEventField::ScrollWheelEventFixedPtDeltaAxis1, dy);
    NSEvent::eventWithCGEvent(&event)
}
