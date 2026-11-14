//! Safire — a calm Markdown notes app on GPUI.

extern crate gpui_kit as gpui;

mod commands;
mod dataview;
mod debug;
mod disk;
mod editor;
mod keyboard_settings;
mod merge;
mod macos;
#[cfg(target_os = "macos")]
mod native_scroll;
mod planner;
mod plugins;
mod settings;
mod settings_window;
mod sidebar;
mod state;
mod sync;
mod system;
mod tasks;
mod vault;
mod workspace;

use std::path::PathBuf;

use gpui::{
    App, AppContext, Bounds, Menu, MenuItem, OsAction, SystemMenuType, TitlebarOptions, WindowBounds, WindowOptions, px,
    size,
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
    /// Run the Reminders self-test, write its log here and quit.
    pub reminders_selftest: Option<PathBuf>,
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
            "--reminders-selftest" => args.reminders_selftest = it.next().map(PathBuf::from),
            "--dark" => args.appearance = Some(ThemeMode::Dark),
            "--light" => args.appearance = Some(ThemeMode::Light),
            _ if !a.starts_with("--") => args.vault = Some(PathBuf::from(a)),
            _ => {}
        }
    }
    args
}

/// The menu bar. `reading` checks View ▸ Reading View, `checklist`
/// File ▸ Mark as Checklist. Plugin commands go at the end of the menu they
/// ask for, and all of them in the Plugins menu.
fn menus(reading: bool, checklist: bool, cx: &App) -> Vec<Menu> {
    use crate::editor as e;
    use crate::workspace as w;
    let menu = |name: &str, mut items: Vec<MenuItem>| {
        items.extend(commands::menu_items(name, cx));
        Menu { name: name.to_string().into(), items, disabled: false }
    };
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
                MenuItem::action("Mark as Checklist", e::ToggleChecklistNote).checked(checklist),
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
                MenuItem::action("Planner", w::TogglePlanner),
                MenuItem::action("Reading View", w::ToggleReadingView).checked(reading),
                MenuItem::separator(),
                MenuItem::action("Actual Size", ActualSize),
                MenuItem::action("Zoom In", ZoomIn),
                MenuItem::action("Zoom Out", ZoomOut),
                // AppKit appends "Enter Full Screen" to this menu itself.
            ],
        ),
        menu("Go", vec![MenuItem::action("Back", w::GoBack), MenuItem::action("Forward", w::GoForward)]),
    ]
    .into_iter()
    .chain(commands::plugins_menu(cx))
    .chain([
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
    ])
    .collect()
}

fn set_text_scale(scale: f32, cx: &mut App) {
    Settings::update(cx, |s| s.text_scale = scale);
}

/// State shown in the menu bar (checkmarks).
#[derive(Default)]
struct MenuState {
    reading: bool,
    checklist: bool,
}

impl gpui::Global for MenuState {}

fn menu_state(cx: &App) -> (bool, bool) {
    cx.try_global::<MenuState>().map(|s| (s.reading, s.checklist)).unwrap_or_default()
}

/// Rebuild the menu bar after the view mode changes.
pub fn rebuild_menus(reading: bool, cx: &mut App) {
    let checklist = menu_state(cx).1;
    cx.set_global(MenuState { reading, checklist });
    refresh_menus(cx);
}

/// Check or uncheck File ▸ Mark as Checklist for the open note.
pub fn set_menu_checklist(checklist: bool, cx: &mut App) {
    let (reading, current) = menu_state(cx);
    if current != checklist {
        cx.set_global(MenuState { reading, checklist });
        refresh_menus(cx);
    }
}

/// Rebuild the menu bar (its shortcuts come from the keymap as it is now).
pub fn refresh_menus(cx: &mut App) {
    let (reading, checklist) = menu_state(cx);
    let menus = menus(reading, checklist, cx);
    cx.set_menus(menus);
    macos::register_help_menu();
}

/// Run `f` in the main window, after the current update (so it can be
/// called from anywhere, a window's own handlers included).
pub fn with_main_window(cx: &mut App, f: impl FnOnce(&mut gpui::Window, &mut App) + 'static) {
    cx.defer(move |cx| {
        if let Some(main) = cx.try_global::<MainWindow>() {
            let window = main.window;
            let _ = window.update(cx, |_, window, cx| f(window, cx));
        }
    });
}

/// gpui-kit's icons plus Safire's own, drawn like AppKit's: the sidebar's
/// disclosure chevrons (8 pt tall with a 1.6 pt rounded stroke) and the
/// sidebar button's glyph (SF Symbols' `sidebar.left` at 15 pt, measured).
struct Assets;

impl gpui::AssetSource for Assets {
    fn load(&self, path: &str) -> gpui::Result<Option<std::borrow::Cow<'static, [u8]>>> {
        let own: Option<&'static [u8]> = match path {
            "safire/disclosure-right.svg" => Some(include_bytes!("../assets/disclosure-right.svg")),
            "safire/disclosure-down.svg" => Some(include_bytes!("../assets/disclosure-down.svg")),
            "safire/sidebar-left.svg" => Some(include_bytes!("../assets/sidebar-left.svg")),
            _ => None,
        };
        match own {
            Some(bytes) => Ok(Some(std::borrow::Cow::Borrowed(bytes))),
            None => gpui_kit::assets::Assets.load(path),
        }
    }

    fn list(&self, path: &str) -> gpui::Result<Vec<gpui::SharedString>> {
        gpui_kit::assets::Assets.list(path)
    }
}

fn with_active_window(cx: &mut App, f: impl FnOnce(&mut gpui::Window) + 'static) {
    if let Some(w) = cx.active_window().or_else(|| cx.windows().first().copied()) {
        let _ = w.update(cx, |_, window, _| f(window));
    }
}

fn main() {
    let args = parse_args();
    if args.script.is_some() {
        settings::set_ephemeral();
    }
    let app = gpui_kit::application().with_assets(Assets);
    // `safire://task/<id>` links (each reminder carries one back to its task).
    let (url_tx, mut url_rx) = futures::channel::mpsc::unbounded::<Vec<String>>();
    app.on_open_urls(move |urls| {
        let _ = url_tx.unbounded_send(urls);
    });
    app.run(move |cx: &mut App| {
        if let Some(log) = args.reminders_selftest.clone() {
            // No window, no vault: just the test, then quit.
            let done = cx.background_executor().spawn(async move { tasks::selftest::run(&log) });
            cx.spawn(async move |cx| {
                done.await;
                cx.update(|cx| cx.quit());
            })
            .detach();
            return;
        }
        gpui_kit::init(cx);
        editor::init(cx);
        workspace::init(cx);
        planner::init(cx);
        // After every module's own keys: the registry keeps those as they are.
        commands::init(cx);
        plugins::init(cx);
        dataview::init(cx);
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
        // Scripted test runs never touch the real Reminders.
        tasks::start(args.script.is_some(), cx);
        settings::apply_theme(cx);
        settings::apply_text_rendering();
        refresh_menus(cx);

        let (w, h) = args.size.unwrap_or((1180., 780.));
        let options = WindowOptions {
            window_bounds: Some(WindowBounds::Windowed(Bounds::centered(None, size(px(w), px(h)), cx))),
            titlebar: Some(TitlebarOptions {
                title: Some("Safire".into()),
                appears_transparent: true,
                // The window buttons (14 pt) centred on `workspace::LIGHTS`.
                traffic_light_position: Some(gpui::point(px(workspace::LIGHTS - 7.), px(workspace::LIGHTS - 7.))),
            }),
            window_min_size: Some(size(px(520.), px(360.))),
            ..Default::default()
        };
        let mut built = None;
        let opened = cx.open_window(options, |window, cx| {
            window
                .observe_window_appearance(|window, cx| {
                    if Settings::get(cx).theme == "system" {
                        Theme::sync_system_appearance(Some(window), cx);
                    }
                    system::apply(cx);
                    plugins::appearance_changed(cx);
                })
                .detach();
            window.on_window_should_close(cx, |_, cx| {
                cx.quit();
                true
            });
            let workspace = cx.new(|cx| Workspace::new(window, cx));
            built = Some(workspace.clone());
            // A transparent root, so the system sidebar material behind the
            // window shows through; the workspace paints everything else.
            cx.new(|cx| gpui::Styled::bg(gpui_kit::base::Root::new(workspace, window, cx), gpui::transparent_black()))
        });
        let (Ok(handle), Some(workspace)) = (opened.map(gpui::AnyWindowHandle::from), built) else {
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
        let ws = workspace.clone();
        cx.spawn(async move |cx| {
            use futures::StreamExt as _;
            while let Some(urls) = url_rx.next().await {
                let ws = ws.clone();
                let _ = handle.update(cx, |_, window, cx| {
                    window.activate_window();
                    for url in urls {
                        if !plugins::open_url(&url, cx) {
                            ws.update(cx, |ws, cx| ws.open_task_url(&url, window, cx));
                        }
                    }
                });
            }
        })
        .detach();
        if let Some(script) = args.script.clone() {
            debug::run_script(script, handle, workspace, cx);
        }
    });
}
