//! The macOS look, read from AppKit rather than hard-coded: the semantic
//! system colours for the current appearance (light or dark, accent and
//! highlight colour, Increase Contrast), the sidebar size from System
//! Settings ▸ Appearance, and the sidebar's translucent material.
//!
//! The rest of the app takes its colours from here, so Safire follows System
//! Settings the way a native app does.

use gpui::{App, Global, Hsla, Rgba, px};
use gpui_kit::component::theme::Theme;

/// AppKit's semantic colours (`NSColor`), resolved for one appearance.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct SystemColors {
    pub dark: bool,
    /// `textColor`: document text.
    pub text: Hsla,
    pub label: Hsla,
    pub secondary_label: Hsla,
    pub tertiary_label: Hsla,
    pub quaternary_label: Hsla,
    /// `textBackgroundColor`: behind document text.
    pub text_background: Hsla,
    pub window_background: Hsla,
    pub separator: Hsla,
    pub link: Hsla,
    /// `controlAccentColor` (System Settings ▸ Appearance ▸ Theme colour).
    pub accent: Hsla,
    pub focus_ring: Hsla,
    /// Text selection (System Settings ▸ Appearance ▸ Text highlight colour).
    pub selected_text: Hsla,
    /// Text selection in a view that doesn't have focus.
    pub selected_text_inactive: Hsla,
    /// Selected rows of a focused list or menu; text on it is white.
    pub selected_content: Hsla,
    pub find_highlight: Hsla,
    pub fill: Hsla,
    pub secondary_fill: Hsla,
    pub tertiary_fill: Hsla,
    pub quaternary_fill: Hsla,
    pub red: Hsla,
    pub orange: Hsla,
    pub yellow: Hsla,
    pub green: Hsla,
    pub mint: Hsla,
    pub teal: Hsla,
    pub cyan: Hsla,
    pub blue: Hsla,
    pub indigo: Hsla,
    pub purple: Hsla,
    pub pink: Hsla,
    pub brown: Hsla,
    pub gray: Hsla,
}

impl Global for SystemColors {}

fn rgba(r: u8, g: u8, b: u8, a: f32) -> Hsla {
    Rgba { r: r as f32 / 255., g: g as f32 / 255., b: b as f32 / 255., a }.into()
}

impl SystemColors {
    /// Background of floating panels (the palette, popups). In dark mode
    /// raised surfaces are lighter than the window, as AppKit's menus and
    /// popovers are; in light mode they are the window background.
    pub fn elevated(&self) -> Hsla {
        let mut c = self.window_background;
        if self.dark {
            c.l = (c.l + 0.08).min(1.);
        }
        c
    }

    /// The colours in effect (read by [`apply`]).
    pub fn get(cx: &App) -> Self {
        cx.try_global::<Self>().copied().unwrap_or_else(|| Self::fallback(false))
    }

    /// The colours for light or dark mode, from AppKit.
    pub fn read(dark: bool) -> Self {
        #[cfg(target_os = "macos")]
        if let Some(colors) = appkit::colors(dark) {
            return colors;
        }
        Self::fallback(dark)
    }

    /// macOS 27's defaults (blue accent), for other platforms.
    fn fallback(dark: bool) -> Self {
        let (ink, ink_a) = if dark { (255, [1.0, 0.847, 0.549, 0.247, 0.098]) } else { (0, [1.0, 0.847, 0.498, 0.259, 0.098]) };
        let ink = |a: f32| rgba(ink, ink, ink, a);
        if dark {
            Self {
                dark,
                text: ink(ink_a[0]),
                label: ink(ink_a[1]),
                secondary_label: ink(ink_a[2]),
                tertiary_label: ink(ink_a[3]),
                quaternary_label: ink(ink_a[4]),
                text_background: rgba(30, 30, 30, 1.),
                window_background: rgba(30, 30, 30, 1.),
                separator: ink(0.098),
                link: rgba(65, 156, 255, 1.),
                accent: rgba(0, 122, 255, 1.),
                focus_ring: rgba(26, 169, 255, 0.5),
                selected_text: rgba(63, 99, 139, 1.),
                selected_text_inactive: rgba(70, 70, 70, 1.),
                selected_content: rgba(0, 89, 209, 1.),
                find_highlight: rgba(255, 255, 0, 1.),
                fill: ink(0.098),
                secondary_fill: ink(0.078),
                tertiary_fill: ink(0.047),
                quaternary_fill: ink(0.027),
                red: rgba(255, 66, 69, 1.),
                orange: rgba(255, 146, 48, 1.),
                yellow: rgba(255, 214, 0, 1.),
                green: rgba(48, 209, 88, 1.),
                mint: rgba(99, 230, 226, 1.),
                teal: rgba(64, 200, 224, 1.),
                cyan: rgba(100, 210, 255, 1.),
                blue: rgba(0, 145, 255, 1.),
                indigo: rgba(94, 92, 230, 1.),
                purple: rgba(219, 52, 242, 1.),
                pink: rgba(255, 55, 95, 1.),
                brown: rgba(172, 142, 104, 1.),
                gray: rgba(152, 152, 157, 1.),
            }
        } else {
            Self {
                dark,
                text: ink(ink_a[0]),
                label: ink(ink_a[1]),
                secondary_label: ink(ink_a[2]),
                tertiary_label: ink(ink_a[3]),
                quaternary_label: ink(ink_a[4]),
                text_background: rgba(255, 255, 255, 1.),
                window_background: rgba(255, 255, 255, 1.),
                separator: ink(0.098),
                link: rgba(0, 104, 218, 1.),
                accent: rgba(0, 122, 255, 1.),
                focus_ring: rgba(0, 103, 244, 0.5),
                selected_text: rgba(179, 215, 255, 1.),
                selected_text_inactive: rgba(220, 220, 220, 1.),
                selected_content: rgba(0, 100, 225, 1.),
                find_highlight: rgba(255, 255, 0, 1.),
                fill: ink(0.098),
                secondary_fill: ink(0.078),
                tertiary_fill: ink(0.047),
                quaternary_fill: ink(0.027),
                red: rgba(255, 56, 60, 1.),
                orange: rgba(255, 141, 40, 1.),
                yellow: rgba(255, 204, 0, 1.),
                green: rgba(52, 199, 89, 1.),
                mint: rgba(0, 199, 190, 1.),
                teal: rgba(48, 176, 199, 1.),
                cyan: rgba(50, 173, 230, 1.),
                blue: rgba(0, 136, 255, 1.),
                indigo: rgba(88, 86, 214, 1.),
                purple: rgba(203, 48, 224, 1.),
                pink: rgba(255, 45, 85, 1.),
                brown: rgba(162, 132, 94, 1.),
                gray: rgba(142, 142, 147, 1.),
            }
        }
    }
}

/// Read the system colours for the theme's mode and dress the
/// gpui-component theme (sidebar, inputs, menus, buttons) in them.
pub fn apply(cx: &mut App) {
    let dark = Theme::global(cx).is_dark();
    let c = SystemColors::read(dark);
    cx.set_global(c);
    let clear = gpui::transparent_black();
    let white = gpui::white();
    Theme::update(cx, |t| {
        // NSFont.systemFontSize; SF Mono for code.
        t.font_size = px(13.);
        t.mono_font_family = crate::editor::style::MONO_FONT.into();
        t.mono_font_size = px(12.);

        t.background = c.text_background;
        t.foreground = c.label;
        t.muted_foreground = c.secondary_label;
        t.muted = c.quaternary_fill;
        t.border = c.separator;
        t.input = c.separator;
        t.ring = c.focus_ring;
        t.selection = c.selected_text;
        t.caret = c.accent;
        t.link = c.link;
        t.link_hover = c.link;
        t.link_active = c.link;

        // Menus and focused selections: accent fill, white text.
        t.accent = c.selected_content;
        t.accent_foreground = white;
        t.primary = c.accent;
        t.primary_hover = c.accent;
        t.primary_active = c.selected_content;
        t.primary_foreground = white;
        t.button_primary = c.accent;
        t.button_primary_hover = c.accent;
        t.button_primary_active = c.selected_content;
        t.button_primary_foreground = white;

        // Source-list rows: no hover; the selection of a sidebar without
        // focus, as AppKit draws it on the sidebar glass (measured).
        t.colors.list = clear;
        t.list_hover = clear;
        t.list_active = if dark { white.opacity(0.13) } else { gpui::black().opacity(0.088) };
        t.list_active_border = clear;

        // The sidebar shows the system's sidebar material through.
        t.sidebar = clear;
        t.sidebar_foreground = c.label;
        t.sidebar_border = c.separator;
        t.sidebar_accent = c.fill;
        t.sidebar_accent_foreground = c.label;

        t.popover = c.elevated();
        t.popover_foreground = c.label;
        t.window_border = c.separator;
        t.title_bar = clear;
        t.title_bar_border = clear;

        t.danger = c.red;
        t.warning = c.orange;
        t.success = c.green;
        t.info = c.blue;
        t.red = c.red;
        t.green = c.green;
        t.blue = c.blue;
        t.yellow = c.yellow;
        t.cyan = c.cyan;
        t.magenta = c.pink;
    });
    cx.refresh_windows();
}

/// Re-read the colours (the accent or highlight colour, or Increase
/// Contrast, may have changed in System Settings) and re-apply if they did.
pub fn refresh(cx: &mut App) {
    let dark = Theme::global(cx).is_dark();
    if cx.try_global::<SystemColors>() != Some(&SystemColors::read(dark)) {
        apply(cx);
    }
}

/// Force light or dark (`None` follows the system) for the AppKit parts of
/// the app too: title bar, menus, the sidebar material.
pub fn set_app_appearance(dark: Option<bool>) {
    #[cfg(target_os = "macos")]
    appkit::set_app_appearance(dark);
    #[cfg(not(target_os = "macos"))]
    let _ = dark;
}

/// Sidebar text size and row height for System Settings ▸ Appearance ▸
/// Sidebar icon size, as AppKit's source lists use them.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct SidebarSize {
    pub font: f32,
    pub row: f32,
}

pub fn sidebar_size() -> SidebarSize {
    #[cfg(target_os = "macos")]
    let mode = appkit::sidebar_size_mode();
    #[cfg(not(target_os = "macos"))]
    let mode = 2;
    match mode {
        1 => SidebarSize { font: 11., row: 24. },
        3 => SidebarSize { font: 13., row: 40. },
        _ => SidebarSize { font: 13., row: 32. },
    }
}

/// The sidebar's backdrop, placed under GPUI's view where the sidebar is
/// (the window is transparent there): on macOS 26 and later the Liquid
/// Glass that `NSSplitViewController` gives its sidebars, before that the
/// translucent sidebar material.
pub struct SidebarMaterial {
    #[cfg(target_os = "macos")]
    view: objc2::rc::Retained<objc2_app_kit::NSView>,
    shown: Option<(f32, bool)>,
}

impl SidebarMaterial {
    pub fn install(window: &mut gpui::Window) -> Option<Self> {
        #[cfg(target_os = "macos")]
        {
            let view = appkit::install_sidebar_material(window)?;
            // GPUI draws with transparency so the backdrop shows through,
            // but the window itself stays opaque: the sidebar glass lenses
            // the window's own background, as in AppKit, not the desktop.
            window.set_background_appearance(gpui::WindowBackgroundAppearance::Transparent);
            appkit::keep_window_opaque(&view);
            Some(Self { view, shown: None })
        }
        #[cfg(not(target_os = "macos"))]
        {
            let _ = window;
            None
        }
    }

    /// Cover `width` points from the window's left edge, or nothing.
    pub fn update(&mut self, width: f32, visible: bool) {
        if self.shown == Some((width, visible)) {
            return;
        }
        self.shown = Some((width, visible));
        #[cfg(target_os = "macos")]
        appkit::place_sidebar_material(&self.view, width, visible);
    }
}

impl Drop for SidebarMaterial {
    fn drop(&mut self) {
        #[cfg(target_os = "macos")]
        self.view.removeFromSuperview();
    }
}

#[cfg(target_os = "macos")]
mod appkit {
    use std::cell::Cell;

    use block2::StackBlock;
    use gpui::{Hsla, Rgba};
    use objc2::rc::{Allocated, Retained};
    use objc2::runtime::AnyClass;
    use objc2::{MainThreadMarker, msg_send, sel};
    use objc2_app_kit::{
        NSAppearance, NSAppearanceNameAqua, NSAppearanceNameDarkAqua, NSApplication,
        NSAutoresizingMaskOptions, NSColor, NSColorSpace, NSView, NSVisualEffectBlendingMode, NSVisualEffectMaterial,
        NSVisualEffectState, NSVisualEffectView, NSWindowOrderingMode,
    };
    use objc2_foundation::{NSArray, NSObjectProtocol as _, NSPoint, NSRect, NSSize, NSString, NSUserDefaults};
    use raw_window_handle::{HasWindowHandle, RawWindowHandle};

    use super::SystemColors;

    fn appearance_named(dark: bool) -> Option<Retained<NSAppearance>> {
        // SAFETY: AppKit's appearance-name constants.
        NSAppearance::appearanceNamed(unsafe { if dark { NSAppearanceNameDarkAqua } else { NSAppearanceNameAqua } })
    }

    pub fn set_app_appearance(dark: Option<bool>) {
        let Some(mtm) = MainThreadMarker::new() else { return };
        let app = NSApplication::sharedApplication(mtm);
        app.setAppearance(dark.and_then(appearance_named).as_deref());
    }

    pub fn colors(dark: bool) -> Option<SystemColors> {
        let mtm = MainThreadMarker::new()?;
        let app = NSApplication::sharedApplication(mtm);
        // The app's effective appearance also carries Increase Contrast, so
        // use it whenever it is the mode asked for.
        let effective = app.effectiveAppearance();
        // SAFETY: AppKit's appearance-name constants.
        let (aqua, dark_aqua) = unsafe { (NSAppearanceNameAqua, NSAppearanceNameDarkAqua) };
        let names = NSArray::from_slice(&[aqua, dark_aqua]);
        let effective_dark = effective.bestMatchFromAppearancesWithNames(&names).is_some_and(|n| &*n == dark_aqua);
        let appearance = if effective_dark == dark { effective } else { appearance_named(dark)? };

        let srgb = NSColorSpace::sRGBColorSpace();
        let out = Cell::new(None);
        let resolve = StackBlock::new(|| {
            let c = |color: Retained<NSColor>| -> Hsla {
                color
                    .colorUsingColorSpace(&srgb)
                    .map(|c| {
                        Rgba {
                            r: c.redComponent() as f32,
                            g: c.greenComponent() as f32,
                            b: c.blueComponent() as f32,
                            a: c.alphaComponent() as f32,
                        }
                        .into()
                    })
                    .unwrap_or_default()
            };
            out.set(Some(SystemColors {
                dark,
                text: c(NSColor::textColor()),
                label: c(NSColor::labelColor()),
                secondary_label: c(NSColor::secondaryLabelColor()),
                tertiary_label: c(NSColor::tertiaryLabelColor()),
                quaternary_label: c(NSColor::quaternaryLabelColor()),
                text_background: c(NSColor::textBackgroundColor()),
                window_background: c(NSColor::windowBackgroundColor()),
                separator: c(NSColor::separatorColor()),
                link: c(NSColor::linkColor()),
                accent: c(NSColor::controlAccentColor()),
                focus_ring: c(NSColor::keyboardFocusIndicatorColor()),
                selected_text: c(NSColor::selectedTextBackgroundColor()),
                selected_text_inactive: c(NSColor::unemphasizedSelectedTextBackgroundColor()),
                selected_content: c(NSColor::selectedContentBackgroundColor()),
                find_highlight: c(NSColor::findHighlightColor()),
                fill: c(NSColor::systemFillColor()),
                secondary_fill: c(NSColor::secondarySystemFillColor()),
                tertiary_fill: c(NSColor::tertiarySystemFillColor()),
                quaternary_fill: c(NSColor::quaternarySystemFillColor()),
                red: c(NSColor::systemRedColor()),
                orange: c(NSColor::systemOrangeColor()),
                yellow: c(NSColor::systemYellowColor()),
                green: c(NSColor::systemGreenColor()),
                mint: c(NSColor::systemMintColor()),
                teal: c(NSColor::systemTealColor()),
                cyan: c(NSColor::systemCyanColor()),
                blue: c(NSColor::systemBlueColor()),
                indigo: c(NSColor::systemIndigoColor()),
                purple: c(NSColor::systemPurpleColor()),
                pink: c(NSColor::systemPinkColor()),
                brown: c(NSColor::systemBrownColor()),
                gray: c(NSColor::systemGrayColor()),
            }));
        });
        appearance.performAsCurrentDrawingAppearance(&resolve);
        out.into_inner()
    }

    /// `NSTableViewDefaultSizeMode`: 1 small, 2 medium (the default), 3 large.
    pub fn sidebar_size_mode() -> isize {
        let mode = NSUserDefaults::standardUserDefaults().integerForKey(&NSString::from_str("NSTableViewDefaultSizeMode"));
        if mode == 0 { 2 } else { mode }
    }

    /// What `NSSplitViewItem(sidebarWithViewController:)` puts behind a
    /// sidebar on macOS 26+: an `NSGlassEffectView` in its sidebar variant.
    /// The variant is private, so it is only set where AppKit has it.
    fn sidebar_glass(frame: NSRect) -> Option<Retained<NSView>> {
        const SIDEBAR_VARIANT: isize = 17;
        let class = AnyClass::get(c"NSGlassEffectView")?;
        // SAFETY: NSGlassEffectView is an NSView; alloc/initWithFrame: as for any view.
        let glass: Retained<NSView> = unsafe {
            let allocated: Allocated<NSView> = msg_send![class, alloc];
            msg_send![allocated, initWithFrame: frame]
        };
        if !glass.respondsToSelector(sel!(set_variant:)) {
            return None;
        }
        // SAFETY: checked above; takes an NSInteger.
        unsafe {
            let _: () = msg_send![&glass, set_variant: SIDEBAR_VARIANT];
        }
        Some(glass)
    }

    fn sidebar_vibrancy(mtm: MainThreadMarker, frame: NSRect) -> Retained<NSView> {
        let material = NSVisualEffectView::initWithFrame(mtm.alloc(), frame);
        material.setMaterial(NSVisualEffectMaterial::Sidebar);
        material.setBlendingMode(NSVisualEffectBlendingMode::BehindWindow);
        material.setState(NSVisualEffectState::FollowsWindowActiveState);
        Retained::into_super(material)
    }

    pub fn install_sidebar_material(window: &gpui::Window) -> Option<Retained<NSView>> {
        let mtm = MainThreadMarker::new()?;
        let handle = HasWindowHandle::window_handle(window).ok()?;
        let RawWindowHandle::AppKit(handle) = handle.as_raw() else { return None };
        // SAFETY: GPUI's AppKit handle points at its live NSView.
        let gpui_view: &NSView = unsafe { handle.ns_view.cast::<NSView>().as_ref() };
        // SAFETY: called on the main thread, the view is alive.
        let content = unsafe { gpui_view.superview() }?;
        let frame = NSRect::new(NSPoint::new(0., 0.), NSSize::new(0., content.bounds().size.height));
        let backdrop = sidebar_glass(frame).unwrap_or_else(|| sidebar_vibrancy(mtm, frame));
        backdrop.setAutoresizingMask(NSAutoresizingMaskOptions::ViewHeightSizable | NSAutoresizingMaskOptions::ViewMaxXMargin);
        backdrop.setHidden(true);
        content.addSubview_positioned_relativeTo(&backdrop, NSWindowOrderingMode::Below, Some(gpui_view));
        Some(backdrop)
    }

    pub fn keep_window_opaque(view: &NSView) {
        if let Some(window) = view.window() {
            window.setOpaque(true);
            window.setBackgroundColor(Some(&NSColor::windowBackgroundColor()));
        }
    }

    pub fn place_sidebar_material(material: &NSView, width: f32, visible: bool) {
        // SAFETY: called on the main thread, the view is alive.
        let height = unsafe { material.superview() }.map(|s| s.bounds().size.height).unwrap_or(0.);
        material.setFrame(NSRect::new(NSPoint::new(0., 0.), NSSize::new(width as f64, height)));
        material.setHidden(!visible);
    }
}
