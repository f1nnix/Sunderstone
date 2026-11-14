//! Scrolling the editor with AppKit's own scroll physics (an experiment).
//!
//! GPUI moves content by the deltas of the trackpad's scroll events and
//! stops at the edges. The Mac's stretch past an edge and the bounce back
//! are not in those events: `NSScrollView` produces them itself. So instead
//! of imitating them, the editor keeps a real, invisible `NSScrollView`
//! exactly over its viewport, with an empty document view as tall as the
//! note, hands it the trackpad's own `NSEvent`s, and draws the text at the
//! offset the scroll view is at, overscroll included. Tracking, inertia,
//! rubber-banding and the bounce back are AppKit's, not ours: there is no
//! animation or physics in this file.
//!
//! The scroll view sits under GPUI's view (it draws nothing) and is given
//! only the events GPUI routed to the editor, so overlays, the sidebar and
//! the planner keep their own scrolling. As in any Mac app, the scroll view
//! takes the rest of a gesture (and its inertia) from the event stream by
//! itself once it has the first event (responsive scrolling).

use std::ptr::NonNull;

use block2::RcBlock;
use gpui::{Bounds, Pixels};
use objc2::rc::Retained;
use objc2::runtime::ProtocolObject;
use objc2::{MainThreadMarker, MainThreadOnly, define_class, msg_send};
use objc2_app_kit::{
    NSApplication, NSEvent, NSEventType, NSScrollElasticity, NSScrollView, NSView, NSViewBoundsDidChangeNotification,
    NSWindowOrderingMode,
};
use objc2_foundation::{NSNotification, NSNotificationCenter, NSObjectProtocol, NSPoint, NSRect, NSSize};
use raw_window_handle::{HasWindowHandle, RawWindowHandle};

define_class!(
    /// The scroll view's (empty) document: flipped, so the scroll offset is
    /// measured from the top as the editor measures it.
    #[unsafe(super(NSView))]
    #[thread_kind = MainThreadOnly]
    #[name = "SafireScrollDocument"]
    struct Document;

    impl Document {
        #[unsafe(method(isFlipped))]
        fn is_flipped(&self) -> bool {
            true
        }
    }
);

define_class!(
    /// AppKit's scroll view without responsive (concurrent) scrolling: it
    /// takes each event as it is handed over instead of following the rest of
    /// a gesture from the event stream by itself. The same physics, but only
    /// for the debug harness, whose synthetic events never reach that stream
    /// (`SAFIRE_RESPONSIVE_SCROLL=0`).
    #[unsafe(super(NSScrollView))]
    #[thread_kind = MainThreadOnly]
    #[name = "SafireScrollView"]
    struct ScrollView;

    impl ScrollView {
        #[unsafe(method(isCompatibleWithResponsiveScrolling))]
        fn responsive() -> bool {
            false
        }
    }
);

pub struct NativeScroll {
    scroll: Retained<NSScrollView>,
    document: Retained<Document>,
    observer: Retained<ProtocolObject<dyn NSObjectProtocol>>,
    /// Frame and document height last given to AppKit.
    geometry: Option<(f64, f64, f64, f64, f64)>,
}

impl NativeScroll {
    /// Put an invisible scroll view under GPUI's view. `on_change` runs
    /// whenever its offset changes (AppKit's tracking and animations
    /// included), so the editor can redraw.
    pub fn install(window: &gpui::Window, on_change: impl Fn() + 'static) -> Option<Self> {
        let mtm = MainThreadMarker::new()?;
        let handle = HasWindowHandle::window_handle(window).ok()?;
        let RawWindowHandle::AppKit(handle) = handle.as_raw() else { return None };
        // SAFETY: GPUI's AppKit handle points at its live NSView.
        let gpui_view: &NSView = unsafe { handle.ns_view.cast::<NSView>().as_ref() };
        // SAFETY: on the main thread, the view is alive.
        let container = unsafe { gpui_view.superview() }?;
        let frame = NSRect::new(NSPoint::new(0., 0.), NSSize::new(1., 1.));
        // AppKit's default, responsive scrolling: given the first event of a
        // gesture, the scroll view follows the rest by itself, as in any Mac app.
        let scroll: Retained<NSScrollView> = if std::env::var("SAFIRE_RESPONSIVE_SCROLL").is_ok_and(|v| v == "0") {
            // SAFETY: NSScrollView's initialiser on a fresh instance.
            let scroll: Retained<ScrollView> = unsafe { msg_send![ScrollView::alloc(mtm), initWithFrame: frame] };
            Retained::into_super(scroll)
        } else {
            NSScrollView::initWithFrame(NSScrollView::alloc(mtm), frame)
        };
        scroll.setDrawsBackground(false);
        // The editor leaves room for the title bar itself: no automatic inset.
        scroll.setAutomaticallyAdjustsContentInsets(false);
        scroll.setHasVerticalScroller(false);
        scroll.setHasHorizontalScroller(false);
        // As a text view's: it stretches vertically even when the note fits.
        scroll.setVerticalScrollElasticity(NSScrollElasticity::Allowed);
        scroll.setHorizontalScrollElasticity(NSScrollElasticity::None);
        // SAFETY: a plain NSView initialiser on a fresh instance.
        let document: Retained<Document> = unsafe { msg_send![Document::alloc(mtm), initWithFrame: frame] };
        scroll.setDocumentView(Some(&document));
        let clip = scroll.contentView();
        clip.setDrawsBackground(false);
        clip.setPostsBoundsChangedNotifications(true);
        container.addSubview_positioned_relativeTo(&scroll, NSWindowOrderingMode::Below, Some(gpui_view));
        let block = RcBlock::new(move |_: NonNull<NSNotification>| on_change());
        // SAFETY: the notification name is AppKit's, the block outlives the
        // registration (the centre copies it), and we remove the observer on drop.
        let observer = unsafe {
            NSNotificationCenter::defaultCenter().addObserverForName_object_queue_usingBlock(
                Some(NSViewBoundsDidChangeNotification),
                Some(&clip),
                None,
                &block,
            )
        };
        Some(Self { scroll, document, observer, geometry: None })
    }

    /// Match the editor's viewport (window coordinates, from the top left)
    /// and the height of what it scrolls through.
    pub fn set_geometry(&mut self, viewport: Bounds<Pixels>, content_height: Pixels) {
        // SAFETY: on the main thread, the view is alive.
        let Some(container) = (unsafe { self.scroll.superview() }) else { return };
        let (x, w, h) = (f32::from(viewport.origin.x) as f64, f32::from(viewport.size.width) as f64, f32::from(viewport.size.height) as f64);
        let top = f32::from(viewport.origin.y) as f64;
        let y = if container.isFlipped() { top } else { container.bounds().size.height - top - h };
        let doc_h = (f32::from(content_height) as f64).max(h);
        let geometry = (x, y, w, h, doc_h);
        if self.geometry == Some(geometry) {
            return;
        }
        self.geometry = Some(geometry);
        self.scroll.setFrame(NSRect::new(NSPoint::new(x, y), NSSize::new(w, h)));
        self.document.setFrameSize(NSSize::new(w, doc_h));
    }

    /// The offset from the top: below 0 or past the end while stretched.
    pub fn offset(&self) -> f32 {
        self.scroll.contentView().bounds().origin.y as f32
    }

    /// Scroll to an offset the editor chose (to the caret, a search match…).
    pub fn scroll_to(&self, y: f32) {
        let clip = self.scroll.contentView();
        clip.scrollToPoint(NSPoint::new(0., y as f64));
        self.scroll.reflectScrolledClipView(&clip);
    }

    /// Hand AppKit the scroll event being dispatched now (the one GPUI just
    /// gave the editor). `false` if there is none.
    pub fn forward_current_event(&self) -> bool {
        let Some(mtm) = MainThreadMarker::new() else { return false };
        let Some(event) = NSApplication::sharedApplication(mtm).currentEvent() else { return false };
        if event.r#type() != NSEventType::ScrollWheel {
            return false;
        }
        self.scroll.scrollWheel(&event);
        true
    }

    /// Give AppKit a scroll event directly (the debug harness).
    pub fn send(&self, event: &NSEvent) {
        self.scroll.scrollWheel(event);
    }
}

impl Drop for NativeScroll {
    fn drop(&mut self) {
        // SAFETY: the observer came from this centre.
        unsafe { NSNotificationCenter::defaultCenter().removeObserver(self.observer.as_ref()) };
        self.scroll.removeFromSuperview();
    }
}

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
