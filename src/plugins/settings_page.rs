//! Settings ▸ Plugins: the vault's plugins, each with a switch, what it may
//! do, its problems and log, and the settings it declared.

use gpui::{App, ClickEvent, IntoElement, ParentElement, SharedString, Styled, div, prelude::FluentBuilder as _, px};
use gpui_kit::component::button::{Button, ButtonVariants as _};
use gpui_kit::component::setting::{NumberFieldOptions, SettingField, SettingGroup, SettingItem, SettingPage};
use gpui_kit::component::{ActiveTheme as _, Sizable as _, h_flex};
use serde_json::{Value, json};

use super::{Entry, PluginStatus, Plugins};

fn permission_text(p: &str) -> &str {
    match p {
        "vault" => "read and change notes",
        "network" => "connect to the internet",
        "clipboard" => "use the clipboard",
        "reminders" => "see your Reminders lists",
        "calendar" => "see your Calendar events",
        other => other,
    }
}

fn about(e: &Entry) -> String {
    let mut parts = Vec::new();
    if !e.manifest.description.is_empty() {
        parts.push(e.manifest.description.clone());
    }
    let mut line = Vec::new();
    if !e.manifest.version.is_empty() {
        line.push(format!("Version {}", e.manifest.version));
    }
    if e.builtin {
        line.push("built in".into());
    } else if !e.manifest.author.is_empty() {
        line.push(format!("by {}", e.manifest.author));
    }
    if !e.manifest.permissions.is_empty() {
        let can: Vec<&str> = e.manifest.permissions.iter().map(|p| permission_text(p)).collect();
        line.push(format!("can {}", can.join(", ")));
    }
    if !line.is_empty() {
        parts.push(line.join(" · "));
    }
    parts.join("\n")
}

fn status_text(status: &PluginStatus) -> Option<String> {
    match status {
        PluginStatus::Failed(m) => Some(format!("Stopped: {m}")),
        PluginStatus::Starting => Some("Starting…".into()),
        _ => None,
    }
}

fn actions(id: String, builtin: bool, dir: std::path::PathBuf) -> impl Fn(&gpui_kit::component::setting::RenderOptions, &mut gpui::Window, &mut App) -> gpui::AnyElement {
    move |_, _, _| {
        let (a, b, c) = (id.clone(), id.clone(), dir.clone());
        h_flex()
            .gap_2()
            .child(Button::new(SharedString::from(format!("{id}-reload"))).label("Reload").small().on_click(move |_: &ClickEvent, _, cx: &mut App| {
                super::reload(&a, cx);
            }))
            .child(Button::new(SharedString::from(format!("{id}-log"))).label("Show Log").small().on_click(move |_: &ClickEvent, _, cx: &mut App| {
                if let Some(path) = super::log_path(&b)
                    && path.exists()
                {
                    cx.open_with_system(&path);
                }
            }))
            .when(!builtin, |d| {
                d.child(Button::new(SharedString::from(format!("{id}-finder"))).label("Show in Finder").small().ghost().on_click(
                    move |_: &ClickEvent, _, cx: &mut App| cx.reveal_path(&c),
                ))
            })
            .into_any_element()
    }
}

/// One declared setting, as a native control.
fn setting_item(id: &str, key: &str, spec: &Value, folders: &[String]) -> Option<SettingItem> {
    let title = spec.get("title").and_then(Value::as_str).unwrap_or(key).to_string();
    let kind = spec.get("type").and_then(Value::as_str).unwrap_or("text");
    let (id, key) = (id.to_string(), key.to_string());
    let (gid, gkey, sid, skey) = (id.clone(), key.clone(), id, key);
    let get = move |cx: &App| super::setting_value(&gid, &gkey, cx);
    let field_item = match kind {
        "switch" => SettingItem::new(
            title,
            SettingField::switch(move |cx: &App| get(cx).as_bool().unwrap_or(false), move |v: bool, cx: &mut App| super::set_setting(&sid, &skey, json!(v), cx)),
        ),
        "number" => {
            let options = NumberFieldOptions {
                min: spec.get("min").and_then(Value::as_f64).unwrap_or(f64::MIN),
                max: spec.get("max").and_then(Value::as_f64).unwrap_or(f64::MAX),
                step: spec.get("step").and_then(Value::as_f64).unwrap_or(1.),
            };
            SettingItem::new(
                title,
                SettingField::number_input(options, move |cx: &App| get(cx).as_f64().unwrap_or(0.), move |v: f64, cx: &mut App| {
                    super::set_setting(&sid, &skey, json!(v), cx)
                }),
            )
        }
        "choice" | "folder" => {
            let options: Vec<(SharedString, SharedString)> = if kind == "folder" {
                std::iter::once(("".to_string(), "Vault root".to_string()))
                    .chain(folders.iter().map(|f| (f.clone(), f.clone())))
                    .map(|(v, l)| (v.into(), l.into()))
                    .collect()
            } else {
                spec.get("options")
                    .and_then(Value::as_array)
                    .map(|o| {
                        o.iter()
                            .map(|o| {
                                let v = o.get("value").and_then(Value::as_str).unwrap_or("").to_string();
                                let t = o.get("title").and_then(Value::as_str).map(str::to_string).unwrap_or_else(|| v.clone());
                                (v.into(), t.into())
                            })
                            .collect()
                    })
                    .unwrap_or_default()
            };
            SettingItem::new(
                title,
                SettingField::scrollable_dropdown(
                    options,
                    move |cx: &App| get(cx).as_str().unwrap_or("").to_string().into(),
                    move |v: SharedString, cx: &mut App| super::set_setting(&sid, &skey, json!(v.to_string()), cx),
                ),
            )
        }
        _ => SettingItem::new(
            title,
            SettingField::input(
                move |cx: &App| get(cx).as_str().unwrap_or("").to_string().into(),
                move |v: SharedString, cx: &mut App| super::set_setting(&sid, &skey, json!(v.trim().to_string()), cx),
            ),
        ),
    };
    let item = match spec.get("description").and_then(Value::as_str) {
        Some(d) => field_item.description(d.to_string()),
        None => field_item,
    };
    Some(item)
}

pub fn page(cx: &App) -> SettingPage {
    let Some(p) = cx.try_global::<Plugins>() else { return SettingPage::new("Plugins") };
    let folders = crate::workspace::vault_folders(cx);
    let root = p.root.clone();
    let mut groups = Vec::new();
    let intro = match &root {
        Some(root) => {
            let dir = super::plugins_dir(root);
            SettingItem::new(
                "Plugins of this vault",
                SettingField::render(move |_, _, _| {
                    let dir = dir.clone();
                    h_flex()
                        .gap_2()
                        .child(Button::new("plugins-folder").label("Show Folder").small().on_click(move |_: &ClickEvent, _, cx: &mut App| {
                            let _ = std::fs::create_dir_all(&dir);
                            cx.reveal_path(&dir);
                        }))
                        .child(Button::new("plugins-rescan").label("Reload All").small().on_click(|_: &ClickEvent, _, cx: &mut App| super::rediscover(cx)))
                }),
            )
            .description("Each plugin is a folder in .safire/plugins with manifest.json and main.js. A plugin reloads by itself when its main.js changes.")
        }
        None => SettingItem::new("Plugins", SettingField::render(|_, _, cx| div().text_size(px(13.)).text_color(cx.theme().muted_foreground).child("Open a vault to use its plugins.")))
            .layout(gpui::Axis::Vertical),
    };
    groups.push(SettingGroup::new().item(intro));
    for e in &p.entries {
        let id = e.manifest.id.clone();
        let mut group = SettingGroup::new().title(e.manifest.name.clone());
        let (gid, sid) = (id.clone(), id.clone());
        let mut toggle = SettingItem::new(
            "On",
            SettingField::switch(
                move |cx: &App| cx.global::<Plugins>().entries.iter().any(|e| e.manifest.id == gid && e.enabled),
                move |v: bool, cx: &mut App| super::set_enabled(&sid, v, cx),
            ),
        );
        let about = about(e);
        if !about.is_empty() {
            toggle = toggle.description(about);
        }
        group = group.item(toggle);
        if let Some(status) = status_text(&e.status) {
            let failed = matches!(e.status, PluginStatus::Failed(_));
            group = group.item(
                SettingItem::new(
                    "Status",
                    SettingField::render(move |_, _, cx| {
                        let theme = cx.theme();
                        div()
                            .text_size(px(13.))
                            .text_color(if failed { theme.danger } else { theme.muted_foreground })
                            .child(SharedString::from(status.clone()))
                    }),
                )
                .layout(gpui::Axis::Vertical),
            );
        }
        if e.enabled {
            group = group.item(SettingItem::new("Plugin", SettingField::render(actions(id.clone(), e.builtin, e.dir.clone()))));
            if e.status == PluginStatus::Running {
                for (key, spec) in &e.schema {
                    if let Some(item) = setting_item(&id, key, spec, &folders) {
                        group = group.item(item);
                    }
                }
            }
        }
        groups.push(group);
    }
    SettingPage::new("Plugins").resettable(false).groups(groups)
}
