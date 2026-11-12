//! Safire — a calm Markdown notes app on GPUI.

extern crate gpui_kit as gpui;

mod debug;
mod disk;
mod editor;
mod merge;
mod macos;
mod settings;
mod settings_window;
mod sidebar;
mod state;
mod sync;
mod vault;
mod workspace;

use std::path::PathBuf;

use gpui::{
    App, AppContext, Bounds, KeyBinding, Menu, MenuItem, OsAction, SystemMenuType, TitlebarOptions, WindowBounds,
    WindowOptions, point, px, size,
};
use gpui_kit::component::theme::{Theme, ThemeMode};

use crate::editor::style::TextScale;
use crate::settings::Settings;
use crate::workspace::{MainWindow, Workspace};

gpui_kit::actions!(
    safire,
    [Quit, CloseWindow, Minimize, Zoom, About, OpenSettings, Hide, HideOthers, ShowAll, BringAllToFront, ToggleFullScreen, ZoomIn, ZoomOut, ActualSize, StopSpeaking, Help]
);

#[derive(Default, Clone)]
pub struct Args {
    pub vault: Option<PathBuf>,
    pub open: Option<PathBuf>,
    pub script: Option<String>,
    pub size: Option<(f32, f32)>,
    pub appearance: Option<ThemeMode>,
}

fn parse_args() -> Args {
    let mut args = Args::default();
    let mut it = std::env::args().skip(1);
    while let Some(a) = it.next() {
        match a.as_str() {
            "--open" => args.open = it.next().map(PathBuf::from),
            "--script" => args.script = it.next(),
            "--size" => {
                args.size = it.next().and_then(|s| {
                    let (w, h) = s.split_once('x')?;
                    Some((w.parse().ok()?, h.parse().ok()?))
                })
            }
            "--dark" => args.appearance = Some(ThemeMode::Dark),
            "--light" => args.appearance = Some(ThemeMode::Light),
            _ if !a.starts_with("--") => args.vault = Some(PathBuf::from(a)),
            _ => {}
        }
    }
    args
}

/// The menu bar. `reading` checks View ▸ Reading View.
fn menus(reading: bool) -> Vec<Menu> {
    use crate::editor as e;
    use crate::workspace as w;
    let menu = |name: &str, items: Vec<MenuItem>| Menu { name: name.to_string().into(), items, disabled: false };
    let sub = |name: &str, items: Vec<MenuItem>| MenuItem::submenu(Menu { name: name.to_string().into(), items, disabled: false });
    vec![
        menu(
            "Safire",
            vec![
                MenuItem::action("About Safire", About),
                MenuItem::separator(),
                MenuItem::action("Settings…", OpenSettings),
                MenuItem::separator(),
                MenuItem::os_submenu("Services", SystemMenuType::Services),
                MenuItem::separator(),
                MenuItem::action("Hide Safire", Hide),
                MenuItem::action("Hide Others", HideOthers),
                MenuItem::action("Show All", ShowAll),
                MenuItem::separator(),
                MenuItem::action("Quit Safire", Quit),
            ],
        ),
        menu(
            "File",
            vec![
                MenuItem::action("New Note", w::NewNote),
                MenuItem::action("New Folder", w::NewFolder),
                MenuItem::separator(),
                MenuItem::action("Open Note…", w::QuickOpen),
                MenuItem::action("Command Palette…", w::CommandPalette),
                MenuItem::action("Open Folder…", w::OpenFolder),
                MenuItem::separator(),
                MenuItem::action("Close Window", CloseWindow),
                MenuItem::action("Save", w::Save),
                MenuItem::separator(),
                MenuItem::action("Rename…", w::RenameNote),
                MenuItem::action("Reveal in Finder", w::RevealInFinder),
                MenuItem::action("Move to Trash", w::DeleteNote),
            ],
        ),
        menu(
            "Edit",
            vec![
                MenuItem::os_action("Undo", e::Undo, OsAction::Undo),
                MenuItem::os_action("Redo", e::Redo, OsAction::Redo),
                MenuItem::separator(),
                MenuItem::os_action("Cut", e::Cut, OsAction::Cut),
                MenuItem::os_action("Copy", e::Copy, OsAction::Copy),
                MenuItem::os_action("Paste", e::Paste, OsAction::Paste),
                MenuItem::action("Paste and Match Style", e::PasteAndMatchStyle),
                MenuItem::action("Delete", e::DeleteSelection),
                MenuItem::os_action("Select All", e::SelectAll, OsAction::SelectAll),
                MenuItem::separator(),
                sub(
                    "Find",
                    vec![
                        MenuItem::action("Find…", e::Find),
                        MenuItem::action("Find and Replace…", e::FindAndReplace),
                        MenuItem::action("Find Next", e::FindNext),
                        MenuItem::action("Find Previous", e::FindPrevious),
                        MenuItem::action("Use Selection for Find", e::UseSelectionForFind),
                        MenuItem::action("Jump to Selection", e::JumpToSelection),
                    ],
                ),
                sub(
                    "Transformations",
                    vec![
                        MenuItem::action("Make Upper Case", e::MakeUpperCase),
                        MenuItem::action("Make Lower Case", e::MakeLowerCase),
                        MenuItem::action("Capitalize", e::Capitalize),
                    ],
                ),
                sub(
                    "Speech",
                    vec![MenuItem::action("Start Speaking", e::StartSpeaking), MenuItem::action("Stop Speaking", StopSpeaking)],
                ),
                MenuItem::separator(),
                MenuItem::action("Move Line Up", e::MoveLineUp),
                MenuItem::action("Move Line Down", e::MoveLineDown),
                MenuItem::action("Duplicate Line", e::DuplicateLine),
                MenuItem::action("Delete Line", e::DeleteLine),
            ],
        ),
        menu(
            "Format",
            vec![
                MenuItem::action("Bold", e::Bold),
                MenuItem::action("Italic", e::Italic),
                MenuItem::action("Strikethrough", e::Strikethrough),
                MenuItem::action("Highlight", e::Highlight),
                MenuItem::action("Inline Code", e::InlineCode),
                MenuItem::action("Link", e::InsertLink),
                MenuItem::separator(),
                MenuItem::action("Toggle Checklist", e::ToggleTask),
                MenuItem::action("Insert Table", e::InsertTable),
                MenuItem::separator(),
                MenuItem::action("Body Text", e::Heading0),
                MenuItem::action("Heading 1", e::Heading1),
                MenuItem::action("Heading 2", e::Heading2),
                MenuItem::action("Heading 3", e::Heading3),
                MenuItem::action("Heading 4", e::Heading4),
                MenuItem::action("Heading 5", e::Heading5),
                MenuItem::action("Heading 6", e::Heading6),
            ],
        ),
        menu(
            "View",
            vec![
                MenuItem::action("Toggle Sidebar", w::ToggleSidebar),
                MenuItem::action("Reading View", w::ToggleReadingView).checked(reading),
                MenuItem::separator(),
                MenuItem::action("Actual Size", ActualSize),
                MenuItem::action("Zoom In", ZoomIn),
                MenuItem::action("Zoom Out", ZoomOut),
                // AppKit appends "Enter Full Screen" to this menu itself.
            ],
        ),
        menu("Go", vec![MenuItem::action("Back", w::GoBack), MenuItem::action("Forward", w::GoForward)]),
        menu(
            "Window",
            vec![
                MenuItem::action("Minimize", Minimize),
                MenuItem::action("Zoom", Zoom),
                MenuItem::separator(),
                MenuItem::action("Bring All to Front", BringAllToFront),
            ],
        ),
        menu("Help", vec![MenuItem::action("Safire Help", Help)]),
    ]
}

fn set_text_scale(scale: f32, cx: &mut App) {
    Settings::update(cx, |s| s.text_scale = scale);
}

/// State shown in the menu bar (checkmarks).
#[derive(Default)]
struct MenuState {
    reading: bool,
}

impl gpui::Global for MenuState {}

fn is_reading(cx: &App) -> bool {
    cx.try_global::<MenuState>().is_some_and(|s| s.reading)
}

/// Rebuild the menu bar after the view mode changes.
pub fn rebuild_menus(reading: bool, cx: &mut App) {
    cx.set_global(MenuState { reading });
    cx.set_menus(menus(reading));
    macos::register_help_menu();
}

/// Every menu command, as "Menu: Item", for the command palette.
pub fn command_list(cx: &App) -> Vec<(gpui::SharedString, Box<dyn gpui::Action>)> {
    fn walk(prefix: &str, items: &[MenuItem], out: &mut Vec<(gpui::SharedString, Box<dyn gpui::Action>)>) {
        for item in items {
            match item {
                MenuItem::Action { name, action, .. } => out.push((format!("{prefix}: {name}").into(), action.boxed_clone())),
                MenuItem::Submenu(menu) => walk(&menu.name, &menu.items, out),
                _ => {}
            }
        }
    }
    let mut out = Vec::new();
    for menu in menus(is_reading(cx)) {
        let prefix = if menu.name.as_ref() == "Safire" { "App" } else { menu.name.as_ref() };
        walk(prefix, &menu.items, &mut out);
    }
    out
}

fn with_active_window(cx: &mut App, f: impl FnOnce(&mut gpui::Window) + 'static) {
    if let Some(w) = cx.active_window().or_else(|| cx.windows().first().copied()) {
        let _ = w.update(cx, |_, window, _| f(window));
    }
}

fn main() {
    let args = parse_args();
    gpui_kit::application().with_assets(gpui_kit::assets::Assets).run(move |cx: &mut App| {
        gpui_kit::init(cx);
        editor::init(cx);
        workspace::init(cx);
        cx.bind_keys([
            KeyBinding::new("cmd-q", Quit, None),
            KeyBinding::new("cmd-,", OpenSettings, None),
            KeyBinding::new("cmd-w", CloseWindow, None),
            KeyBinding::new("cmd-m", Minimize, None),
            KeyBinding::new("cmd-h", Hide, None),
            KeyBinding::new("alt-cmd-h", HideOthers, None),
            KeyBinding::new("ctrl-cmd-f", ToggleFullScreen, None),
            KeyBinding::new("cmd-0", ActualSize, None),
            KeyBinding::new("cmd-+", ZoomIn, None),
            KeyBinding::new("cmd-=", ZoomIn, None),
            KeyBinding::new("cmd--", ZoomOut, None),
        ]);
        cx.on_action(|_: &Quit, cx| cx.quit());
        cx.on_action(|_: &About, _| macos::show_about_panel());
        cx.on_action(|_: &OpenSettings, cx| settings_window::open(cx));
        cx.on_action(|_: &Hide, cx| cx.hide());
        cx.on_action(|_: &HideOthers, cx| cx.hide_other_apps());
        cx.on_action(|_: &ShowAll, cx| cx.unhide_other_apps());
        cx.on_action(|_: &BringAllToFront, cx| cx.activate(true));
        cx.on_action(|_: &ToggleFullScreen, cx| with_active_window(cx, |w| w.toggle_fullscreen()));
        cx.on_action(|_: &StopSpeaking, _| macos::stop_speaking());
        cx.on_action(|_: &Help, cx| {
            if let Some(path) = macos::help_file() {
                cx.open_with_system(&path);
            }
        });
        cx.on_action(|_: &ActualSize, cx| set_text_scale(1.0, cx));
        cx.on_action(|_: &ZoomIn, cx| set_text_scale(TextScale::step(TextScale::current(cx), true), cx));
        cx.on_action(|_: &ZoomOut, cx| set_text_scale(TextScale::step(TextScale::current(cx), false), cx));
        let mut settings = Settings::load();
        settings.text_scale = settings.text_scale.clamp(0.5, 2.0);
        if let Some(mode) = args.appearance {
            // Debug override for this run only.
            settings.theme = if mode == ThemeMode::Dark { "dark".into() } else { "light".into() };
        }
        cx.set_global(settings);
        settings::apply_theme(cx);
        settings::apply_text_rendering();
        cx.set_menus(menus(false));
        macos::register_help_menu();

        let (w, h) = args.size.unwrap_or((1180., 780.));
        let options = WindowOptions {
            window_bounds: Some(WindowBounds::Windowed(Bounds::centered(None, size(px(w), px(h)), cx))),
            titlebar: Some(TitlebarOptions {
                title: Some("Safire".into()),
                appears_transparent: true,
                traffic_light_position: Some(point(px(16.), px(17.))),
            }),
            window_min_size: Some(size(px(520.), px(360.))),
            ..Default::default()
        };
        let opened = gpui_kit::open_window(options, cx, |window, cx| {
            window
                .observe_window_appearance(|window, cx| {
                    if Settings::get(cx).theme == "system" {
                        Theme::sync_system_appearance(Some(window), cx);
                    }
                })
                .detach();
            window.on_window_should_close(cx, |_, cx| {
                cx.quit();
                true
            });
            cx.new(|cx| Workspace::new(window, cx))
        });
        let Ok((handle, workspace)) = opened else {
            eprintln!("safire: failed to open window");
            cx.quit();
            return;
        };
        cx.set_global(MainWindow { window: handle, workspace: workspace.downgrade() });
        let reading = workspace.read(cx).editor().read(cx).mode() == editor::Mode::Reading;
        rebuild_menus(reading, cx);
        // ⌘W closes the window in front; closing the main window quits.
        cx.on_action(move |_: &CloseWindow, cx| {
            match cx.active_window() {
                Some(w) if w != handle => {
                    let _ = w.update(cx, |_, window, _| window.remove_window());
                }
                _ => cx.quit(),
            }
        });
        cx.on_action(|_: &Minimize, cx| with_active_window(cx, |w| w.minimize_window()));
        cx.on_action(|_: &Zoom, cx| with_active_window(cx, |w| w.zoom_window()));
        // Save before quitting.
        let ws = workspace.clone();
        cx.on_app_quit(move |cx| {
            macos::stop_speaking();
            ws.update(cx, |ws, cx| ws.editor().update(cx, |e, cx| e.save(cx)));
            async {}
        })
        .detach();

        let vault = args.vault.clone().or_else(|| Settings::get(cx).vault.clone()).filter(|p| p.is_dir());
        let open = args.open.clone();
        let _ = handle.update(cx, |_, window, cx| {
            if let Some(vault) = vault {
                workspace.update(cx, |ws, cx| ws.open_vault(vault, open, window, cx));
            }
            cx.activate(true);
        });
        if let Some(script) = args.script.clone() {
            debug::run_script(script, handle, workspace, cx);
        }
    });
}
