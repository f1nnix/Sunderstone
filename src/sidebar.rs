//! The file sidebar: folders and notes of the vault.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

use gpui::{
    App, AppContext, ClickEvent, Context, Entity, InteractiveElement, IntoElement, ParentElement, Render,
    ScrollStrategy, SharedString, Styled, Subscription, WeakEntity, Window, div, prelude::FluentBuilder, px,
};
use gpui_kit::component::input::{Input, InputEvent, InputState};
use gpui_kit::component::list::ListItem;
use gpui_kit::component::menu::{ContextMenuExt as _, PopupMenuItem};
use gpui_kit::component::tree::{TreeEvent, TreeItem, TreeState, tree};
use gpui_kit::component::{ActiveTheme as _, Sizable as _, h_flex, v_flex};

use crate::disk::FileId;
use crate::vault::Node;
use crate::workspace::{LIGHTS, MARGIN, TITLE_BAR, Workspace};

const DIR: &str = "d:";
const FILE: &str = "f:";
/// The selection pill's inset from the sidebar's edges, as in AppKit.
const ROW_INSET: f32 = 10.;
/// The first row's top, from the window's: 19 pt below the traffic lights.
const LIST_TOP: f32 = LIGHTS + 7. + 19.;

fn item_id(node: &Node) -> String {
    format!("{}{}", if node.is_dir { DIR } else { FILE }, node.path.display())
}

fn parse_id(id: &str) -> (bool, PathBuf) {
    if let Some(p) = id.strip_prefix(DIR) {
        (true, PathBuf::from(p))
    } else {
        (false, PathBuf::from(id.strip_prefix(FILE).unwrap_or(id)))
    }
}

pub struct Sidebar {
    state: Entity<TreeState>,
    workspace: WeakEntity<Workspace>,
    expanded: HashSet<String>,
    /// File identity → tree item id from the last scan, so folders renamed
    /// or moved by other programs stay expanded.
    known: HashMap<FileId, String>,
    active: Option<PathBuf>,
    renaming: Option<(PathBuf, Entity<InputState>)>,
    root: PathBuf,
    _subscriptions: Vec<Subscription>,
}

impl Sidebar {
    pub fn new(workspace: WeakEntity<Workspace>, cx: &mut Context<Self>) -> Self {
        let state = cx.new(|cx| TreeState::new(cx));
        let subscription = cx.subscribe(&state, |this: &mut Self, _, event: &TreeEvent, _| match event {
            TreeEvent::Expanded(id) => {
                this.expanded.insert(id.to_string());
            }
            TreeEvent::Collapsed(id) => {
                this.expanded.remove(id.as_ref());
            }
        });
        Self {
            state,
            workspace,
            expanded: HashSet::new(),
            known: HashMap::new(),
            active: None,
            renaming: None,
            root: PathBuf::new(),
            _subscriptions: vec![subscription],
        }
    }

    pub fn set_tree(&mut self, root: &Path, nodes: &[Node], cx: &mut Context<Self>) {
        self.root = root.to_path_buf();
        fn follow(nodes: &[Node], known: &HashMap<FileId, String>, expanded: &mut HashSet<String>, next: &mut HashMap<FileId, String>) {
            for n in nodes {
                let id = item_id(n);
                if let Some(old) = known.get(&n.id)
                    && *old != id
                    && expanded.remove(old)
                {
                    expanded.insert(id.clone());
                }
                next.insert(n.id, id);
                follow(&n.children, known, expanded, next);
            }
        }
        let mut next = HashMap::new();
        follow(nodes, &self.known, &mut self.expanded, &mut next);
        self.known = next;
        fn build(nodes: &[Node], expanded: &HashSet<String>) -> Vec<TreeItem> {
            nodes
                .iter()
                .map(|n| {
                    let id = item_id(n);
                    let open = expanded.contains(&id);
                    TreeItem::new(id, n.name.clone()).expanded(open).children(build(&n.children, expanded))
                })
                .collect()
        }
        let items = build(nodes, &self.expanded);
        self.state.update(cx, |s, cx| s.set_items(items, cx));
        let active = self.active.clone();
        self.set_active(active.as_deref(), cx);
    }

    pub fn set_active(&mut self, path: Option<&Path>, cx: &mut Context<Self>) {
        self.active = path.map(Path::to_path_buf);
        let Some(path) = path else {
            self.state.update(cx, |s, cx| s.set_selected_index(None, cx));
            return;
        };
        let id: SharedString = format!("{FILE}{}", path.display()).into();
        self.state.update(cx, |s, cx| {
            s.reveal_item(&id, ScrollStrategy::Center, cx);
            let ix = s.index_of(&id);
            s.set_selected_index(ix, cx);
        });
        // Remember folders that reveal_item opened.
        let mut dir = path.parent();
        while let Some(d) = dir {
            if d == self.root || !d.starts_with(&self.root) {
                break;
            }
            self.expanded.insert(format!("{DIR}{}", d.display()));
            dir = d.parent();
        }
        cx.notify();
    }

    pub fn start_rename(&mut self, path: PathBuf, window: &mut Window, cx: &mut Context<Self>) {
        let name = if path.is_dir() {
            path.file_name().map(|s| s.to_string_lossy().to_string()).unwrap_or_default()
        } else {
            path.file_stem().map(|s| s.to_string_lossy().to_string()).unwrap_or_default()
        };
        let input = cx.new(|cx| InputState::new(window, cx).default_value(name));
        let target = path.clone();
        let sub = cx.subscribe_in(&input, window, move |this: &mut Self, input, event: &InputEvent, window, cx| {
            match event {
                InputEvent::PressEnter { .. } | InputEvent::Blur => {
                    if this.renaming.as_ref().is_none_or(|(p, _)| *p != target) {
                        return;
                    }
                    let value = input.read(cx).value().to_string();
                    this.renaming = None;
                    let path = target.clone();
                    if let Some(ws) = this.workspace.upgrade() {
                        ws.update(cx, |ws, cx| ws.rename_path(&path, &value, window, cx));
                    }
                    cx.notify();
                }
                _ => {}
            }
        });
        self._subscriptions.push(sub);
        input.update(cx, |i, cx| {
            i.focus(window, cx);
            i.select_all(window, cx);
        });
        self.renaming = Some((path, input));
        cx.notify();
    }

    fn menu_for(ws: WeakEntity<Workspace>, sidebar: WeakEntity<Sidebar>, path: PathBuf, is_dir: bool, menu: gpui_kit::component::menu::PopupMenu) -> gpui_kit::component::menu::PopupMenu {
        let dir = if is_dir { path.clone() } else { path.parent().map(Path::to_path_buf).unwrap_or_default() };
        let (w1, w2, w3, w4) = (ws.clone(), ws.clone(), ws.clone(), ws);
        let (d1, d2) = (dir.clone(), dir);
        let (p1, p2, p3) = (path.clone(), path.clone(), path);
        menu.item(PopupMenuItem::new("New note").on_click(move |_, window, cx| {
            let _ = w1.update(cx, |ws, cx| ws.new_note_in(&d1, window, cx));
        }))
        .item(PopupMenuItem::new("New folder").on_click(move |_, window, cx| {
            let _ = w2.update(cx, |ws, cx| ws.new_folder_in(&d2, window, cx));
        }))
        .separator()
        .item(PopupMenuItem::new("Rename").on_click(move |_, window, cx| {
            let p = p1.clone();
            let _ = sidebar.update(cx, |s, cx| s.start_rename(p, window, cx));
        }))
        .item(PopupMenuItem::new("Reveal in Finder").on_click(move |_, _, cx: &mut App| {
            cx.reveal_path(&p2);
        }))
        .separator()
        .item(PopupMenuItem::new("Delete").on_click(move |_, window, cx| {
            let _ = w3.update(cx, |ws, cx| ws.trash_path(&p3, window, cx));
        }))
        .when(false, |m| {
            let _ = w4;
            m
        })
    }
}

impl Render for Sidebar {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let theme = cx.theme();
        let fg = theme.sidebar_foreground;
        let muted = theme.muted_foreground;
        let ws = self.workspace.clone();
        let renaming = self.renaming.clone();
        let sidebar = cx.entity().downgrade();
        let sidebar2 = sidebar.clone();
        let ws_menu = ws.clone();
        let ws_root = ws.clone();
        let root = self.root.clone();
        let root2 = root.clone();
        // Row height and text size of AppKit's source lists, per System
        // Settings ▸ Appearance ▸ Sidebar icon size.
        let size = crate::system::sidebar_size();

        let tree_view = tree(&self.state, move |ix, entry, selected, _, _| {
            let id = entry.item().id.to_string();
            let (is_dir, path) = parse_id(&id);
            let depth = entry.depth();
            let label = entry.item().label.clone();
            let expanded = entry.is_expanded();
            let editing = renaming.as_ref().filter(|(p, _)| *p == path).map(|(_, i)| i.clone());
            let ws = ws.clone();
            let open_path = path.clone();
            // Measured on AppKit's sidebar: a full-height pill inset 10 pt,
            // the chevron centred at 19 pt, the name at 27.5 pt, 13 pt per
            // level, the selected name semibold.
            ListItem::new(ix)
                .h(px(size.row))
                .py_0()
                .px(px(2.))
                .rounded(px(8.))
                .child(
                    h_flex()
                        .h_full()
                        .gap(px(1.5))
                        .pl(px(depth as f32 * 13.))
                        .text_size(px(size.font))
                        .text_color(fg)
                        .when(selected, |row| row.font_weight(gpui::FontWeight::SEMIBOLD))
                        .child(
                            div().w(px(14.)).flex().justify_center().when(is_dir, |d| {
                                d.child(
                                    gpui::svg()
                                        .path(if expanded { "safire/disclosure-down.svg" } else { "safire/disclosure-right.svg" })
                                        .size(px(14.))
                                        .text_color(muted),
                                )
                            }),
                        )
                        .map(|row| match editing {
                            Some(input) => row.child(div().flex_1().child(Input::new(&input).xsmall())),
                            None => row.child(div().flex_1().overflow_hidden().whitespace_nowrap().text_ellipsis().child(label)),
                        }),
                )
                .on_click(move |_: &ClickEvent, window, cx| {
                    if !is_dir {
                        let p = open_path.clone();
                        let _ = ws.update(cx, |ws, cx| ws.open_path(&p, window, cx));
                    }
                })
        })
        .context_menu(move |_, entry, menu, _, _| {
            let (is_dir, path) = parse_id(&entry.item().id);
            Self::menu_for(ws_menu.clone(), sidebar2.clone(), path, is_dir, menu)
        });

        v_flex()
            .size_full()
            .bg(theme.sidebar)
            // The title bar, with the traffic lights: drag area above the list.
            .child(div().h(px(TITLE_BAR)).flex_none().on_mouse_down(gpui::MouseButton::Left, |e, window, _| {
                if e.click_count == 2 {
                    window.titlebar_double_click();
                } else {
                    window.start_window_move();
                }
            }))
            .child(
                div()
                    .id("sidebar-tree")
                    .flex_1()
                    // Selection pills 10 pt from the window edge, and as far
                    // from the content surface (past the margin before it).
                    .pl(px(ROW_INSET))
                    .pr(px(ROW_INSET - MARGIN))
                    // The first row 19 pt below the traffic lights, as AppKit has it.
                    .pt(px(LIST_TOP - TITLE_BAR))
                    .pb(px(10.))
                    .child(tree_view)
                    .context_menu(move |menu, _, _| {
                        let (w1, w2) = (ws_root.clone(), ws_root.clone());
                        let (r1, r2) = (root.clone(), root2.clone());
                        menu.item(PopupMenuItem::new("New note").on_click(move |_, window, cx| {
                            let _ = w1.update(cx, |ws, cx| ws.new_note_in(&r1, window, cx));
                        }))
                        .item(PopupMenuItem::new("New folder").on_click(move |_, window, cx| {
                            let _ = w2.update(cx, |ws, cx| ws.new_folder_in(&r2, window, cx));
                        }))
                    }),
            )
            .when(false, |d| {
                let _ = &sidebar;
                d
            })
    }
}
