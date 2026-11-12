//! Safire — a calm Markdown notes app on GPUI.

extern crate gpui_kit as gpui;

mod debug;
mod editor;
mod sidebar;
mod state;
mod vault;
mod workspace;

use std::path::PathBuf;

use gpui::{
    App, AppContext, Bounds, KeyBinding, Menu, MenuItem, OsAction, TitlebarOptions, WindowBounds, WindowOptions,
    point, px, size,
};
use gpui_kit::component::theme::{Theme, ThemeMode};

use crate::state::AppState;
use crate::workspace::Workspace;

gpui_kit::actions!(safire, [Quit, CloseWindow, Minimize, Zoom]);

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

fn menus() -> Vec<Menu> {
    use crate::editor as e;
    use crate::workspace as w;
    vec![
        Menu {
            name: "Safire".into(),
            items: vec![MenuItem::action("Quit Safire", Quit)],
            disabled: false,
        },
        Menu {
            name: "File".into(),
            items: vec![
                MenuItem::action("New Note", w::NewNote),
                MenuItem::action("New Folder", w::NewFolder),
                MenuItem::separator(),
                MenuItem::action("Quick Open…", w::QuickOpen),
                MenuItem::action("Open Folder…", w::OpenFolder),
                MenuItem::separator(),
                MenuItem::action("Rename Note", w::RenameNote),
                MenuItem::action("Reveal in Finder", w::RevealInFinder),
                MenuItem::action("Move Note to Trash", w::DeleteNote),
                MenuItem::separator(),
                MenuItem::action("Close Window", CloseWindow),
            ],
            disabled: false,
        },
        Menu {
            name: "Edit".into(),
            items: vec![
                MenuItem::os_action("Undo", e::Undo, OsAction::Undo),
                MenuItem::os_action("Redo", e::Redo, OsAction::Redo),
                MenuItem::separator(),
                MenuItem::os_action("Cut", e::Cut, OsAction::Cut),
                MenuItem::os_action("Copy", e::Copy, OsAction::Copy),
                MenuItem::os_action("Paste", e::Paste, OsAction::Paste),
                MenuItem::os_action("Select All", e::SelectAll, OsAction::SelectAll),
                MenuItem::separator(),
                MenuItem::action("Move Line Up", e::MoveLineUp),
                MenuItem::action("Move Line Down", e::MoveLineDown),
                MenuItem::action("Duplicate Line", e::DuplicateLine),
                MenuItem::action("Delete Line", e::DeleteLine),
            ],
            disabled: false,
        },
        Menu {
            name: "Format".into(),
            items: vec![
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
            ],
            disabled: false,
        },
        Menu {
            name: "View".into(),
            items: vec![
                MenuItem::action("Toggle Sidebar", w::ToggleSidebar),
                MenuItem::action("Toggle Source Mode", e::ToggleSourceMode),
            ],
            disabled: false,
        },
        Menu {
            name: "Go".into(),
            items: vec![MenuItem::action("Back", w::GoBack), MenuItem::action("Forward", w::GoForward)],
            disabled: false,
        },
        Menu {
            name: "Window".into(),
            items: vec![MenuItem::action("Minimize", Minimize), MenuItem::action("Zoom", Zoom)],
            disabled: false,
        },
    ]
}

fn main() {
    let args = parse_args();
    gpui_kit::application().with_assets(gpui_kit::assets::Assets).run(move |cx: &mut App| {
        gpui_kit::init(cx);
        editor::init(cx);
        workspace::init(cx);
        cx.bind_keys([
            KeyBinding::new("cmd-q", Quit, None),
            KeyBinding::new("cmd-w", CloseWindow, None),
            KeyBinding::new("cmd-m", Minimize, None),
        ]);
        cx.on_action(|_: &Quit, cx| cx.quit());
        cx.set_menus(menus());
        match args.appearance {
            Some(mode) => Theme::change(mode, None, cx),
            None => Theme::sync_system_appearance(None, cx),
        }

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
        let follow_system = args.appearance.is_none();
        let opened = gpui_kit::open_window(options, cx, |window, cx| {
            if follow_system {
                window
                    .observe_window_appearance(|window, cx| Theme::sync_system_appearance(Some(window), cx))
                    .detach();
            }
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
        cx.on_action(|_: &CloseWindow, cx| cx.quit());
        cx.on_action(|_: &Minimize, cx| {
            if let Some(w) = cx.active_window() {
                let _ = w.update(cx, |_, window, _| window.minimize_window());
            }
        });
        cx.on_action(|_: &Zoom, cx| {
            if let Some(w) = cx.active_window() {
                let _ = w.update(cx, |_, window, _| window.zoom_window());
            }
        });
        // Save before quitting.
        let ws = workspace.clone();
        cx.on_app_quit(move |cx| {
            ws.update(cx, |ws, cx| ws.editor().update(cx, |e, cx| e.save(cx)));
            async {}
        })
        .detach();

        let vault = args.vault.clone().or_else(|| AppState::load().last_vault).filter(|p| p.is_dir());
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
