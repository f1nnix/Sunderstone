//! User settings, persisted as JSON and kept in a GPUI global.

use std::path::PathBuf;

use gpui::{App, Global};
use gpui_kit::component::theme::{Theme, ThemeMode};
use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Settings {
    /// The vault opened at launch.
    pub vault: Option<PathBuf>,
    /// "system" | "light" | "dark"
    pub theme: String,
    /// Text zoom, 1.0 = actual size.
    pub text_scale: f32,
    /// Limit the text column to a comfortable reading width.
    pub readable_line_length: bool,
    /// "editing" | "reading" — the view notes open in at launch.
    pub default_view: String,
    pub auto_pair: bool,
    /// "tab" | "2" | "4"
    pub indent: String,
    /// "current" (folder of the open note) | "root"
    pub new_note_location: String,
    /// Folder (relative to the vault) for pasted and dropped files.
    pub attachments_folder: String,
    /// Mirror tasks that have a day into Apple Reminders, both ways.
    pub reminders_sync: bool,
    /// Show calendar events in the planner.
    pub planner_calendar: bool,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            vault: None,
            theme: "system".into(),
            text_scale: 1.0,
            readable_line_length: true,
            default_view: "editing".into(),
            auto_pair: true,
            indent: "tab".into(),
            new_note_location: "current".into(),
            attachments_folder: "Attachments".into(),
            reminders_sync: true,
            planner_calendar: true,
        }
    }
}

impl Global for Settings {}

static EPHEMERAL: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// Scripted test runs keep their settings, state and shortcuts to
/// themselves: nothing is saved over the user's.
pub fn set_ephemeral() {
    EPHEMERAL.store(true, std::sync::atomic::Ordering::Relaxed);
}

pub fn ephemeral() -> bool {
    EPHEMERAL.load(std::sync::atomic::Ordering::Relaxed)
}

fn file() -> Option<PathBuf> {
    let dir = dirs::config_dir()?.join("Safire");
    std::fs::create_dir_all(&dir).ok()?;
    Some(dir.join("settings.json"))
}

impl Settings {
    pub fn load() -> Self {
        if let Some(settings) = file()
            .and_then(|f| std::fs::read_to_string(f).ok())
            .and_then(|s| serde_json::from_str::<Settings>(&s).ok())
        {
            return settings;
        }
        // First run with settings: carry over what older builds kept in state.json.
        let legacy = crate::state::AppState::load();
        Self { vault: legacy.last_vault, text_scale: legacy.text_scale, ..Self::default() }
    }

    pub fn save(&self) {
        if ephemeral() {
            return;
        }
        if let (Some(f), Ok(s)) = (file(), serde_json::to_string_pretty(self)) {
            let _ = std::fs::write(f, s);
        }
    }

    pub fn get(cx: &App) -> &Settings {
        cx.global::<Settings>()
    }

    /// Change settings, persist them and refresh every window.
    pub fn update(cx: &mut App, f: impl FnOnce(&mut Settings)) {
        let mut next = cx.global::<Settings>().clone();
        f(&mut next);
        if next == *cx.global::<Settings>() {
            return;
        }
        let theme_changed = next.theme != cx.global::<Settings>().theme;
        next.save();
        cx.set_global(next);
        if theme_changed {
            apply_theme(cx);
        }
        crate::tasks::configure(cx);
        cx.refresh_windows();
    }

    pub fn indent_unit(&self) -> &'static str {
        match self.indent.as_str() {
            "2" => "  ",
            "4" => "    ",
            _ => "\t",
        }
    }

    pub fn opens_in_reading(&self) -> bool {
        self.default_view == "reading"
    }
}

/// CoreGraphics font-smoothing level used for every text colour.
///
/// Stock macOS (and GPUI, which mirrors it) only smooths light text; dark text
/// on a light background is drawn without any stem darkening and looks thin.
/// Level 2 asks CoreGraphics for the same smoothing it applies to mid-grey
/// text, which makes dark text noticeably more solid while staying native.
const TEXT_SMOOTHING: u8 = 2;

/// Push the smoothing level into GPUI's (patched) macOS text backend.
pub fn apply_text_rendering() {
    #[cfg(target_os = "macos")]
    gpui_apple::MIN_GLYPH_DILATION.store(TEXT_SMOOTHING, std::sync::atomic::Ordering::Relaxed);
}

/// Apply the theme setting ("system" follows macOS), then dress the theme
/// in the system colours for that mode.
pub fn apply_theme(cx: &mut App) {
    match Settings::get(cx).theme.as_str() {
        "light" => {
            crate::system::set_app_appearance(Some(false));
            Theme::change(ThemeMode::Light, None, cx);
        }
        "dark" => {
            crate::system::set_app_appearance(Some(true));
            Theme::change(ThemeMode::Dark, None, cx);
        }
        _ => {
            crate::system::set_app_appearance(None);
            Theme::sync_system_appearance(None, cx);
        }
    }
    crate::system::apply(cx);
}
