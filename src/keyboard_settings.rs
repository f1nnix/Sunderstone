//! Settings ▸ Keyboard: every command (Safire's and the plugins') with its
//! shortcuts. Click a shortcut and type a new one; ⌫ removes it, Esc keeps
//! it. The sidebar's search finds commands by name, id or shortcut. The
//! choices are saved in `keymap.json` (see `commands`).

use gpui::{
    AnyWindowHandle, App, ClickEvent, Global, IntoElement, ParentElement, SharedString, Styled, Subscription, Window,
    div, prelude::FluentBuilder as _, px,
};
use gpui_kit::component::button::{Button, ButtonVariants as _};
use gpui_kit::component::setting::{SettingField, SettingGroup, SettingItem, SettingPage};
use gpui_kit::component::{ActiveTheme as _, Sizable as _, h_flex};

use crate::commands::{self, Layer, Registry};

/// The shortcut being typed: which command, which of its shortcuts (`None`
/// adds one), in which window.
struct Recording {
    id: SharedString,
    slot: Option<usize>,
    window: AnyWindowHandle,
    _intercept: Subscription,
}

#[derive(Default)]
struct RecordingState(Option<Recording>);

impl Global for RecordingState {}

fn recording(cx: &App) -> Option<(SharedString, Option<usize>)> {
    cx.try_global::<RecordingState>().and_then(|r| r.0.as_ref()).map(|r| (r.id.clone(), r.slot))
}

/// The keys a command is set to (the user's choice, else its defaults).
fn configured(id: &str, cx: &App) -> Vec<String> {
    let r = Registry::get(cx);
    let mut keys: Vec<String> = Vec::new();
    for b in r.bindings_of(id) {
        if !keys.contains(&b.keys.to_string()) {
            keys.push(b.keys.to_string());
        }
    }
    keys
}

fn start(id: SharedString, slot: Option<usize>, window: &mut Window, cx: &mut App) {
    let handle = window.window_handle();
    let intercept = cx.intercept_keystrokes(move |event, window, cx| {
        if window.window_handle() != handle {
            return;
        }
        let k = &event.keystroke;
        if k.is_modifier_key() {
            return;
        }
        cx.stop_propagation();
        let plain = !(k.modifiers.platform || k.modifiers.control || k.modifiers.alt || k.modifiers.shift || k.modifiers.function);
        let outcome = if plain && k.key == "escape" {
            Outcome::Cancel
        } else if plain && (k.key == "backspace" || k.key == "delete") {
            Outcome::Remove
        } else {
            Outcome::Set(k.unparse(cx.platform_info().os))
        };
        cx.defer(move |cx| finish(outcome, cx));
        window.refresh();
    });
    cx.set_global(RecordingState(Some(Recording { id, slot, window: handle, _intercept: intercept })));
    window.refresh();
}

enum Outcome {
    Cancel,
    Remove,
    Set(String),
}

/// A key on its own would get in the way of typing: shortcuts need a
/// modifier, except function keys and keys of the editor's and planner's
/// own commands (arrows, ↩, Space).
fn acceptable(keys: &str, id: &str) -> bool {
    if id.starts_with("text.") || id.starts_with("planner.") {
        return true;
    }
    let last = keys.split_whitespace().next().unwrap_or("");
    let parts: Vec<&str> = last.split('-').collect();
    let key = parts.last().copied().unwrap_or("");
    let modified = parts[..parts.len().saturating_sub(1)].iter().any(|m| matches!(*m, "cmd" | "ctrl" | "alt" | "fn"));
    modified || (key.starts_with('f') && key[1..].parse::<u8>().is_ok())
}

fn finish(outcome: Outcome, cx: &mut App) {
    let Some(rec) = cx.try_global::<RecordingState>().and_then(|r| r.0.as_ref()) else { return };
    let (id, slot, window) = (rec.id.clone(), rec.slot, rec.window);
    let mut keys = configured(&id, cx);
    let changed = match outcome {
        Outcome::Cancel => false,
        Outcome::Remove => {
            if let Some(i) = slot.filter(|&i| i < keys.len()) {
                keys.remove(i);
            }
            true
        }
        Outcome::Set(new) => {
            if !acceptable(&new, &id) {
                // Keep listening: the user can try another.
                return;
            }
            keys.retain(|k| *k != new);
            match slot.filter(|&i| i < keys.len()) {
                Some(i) => keys[i] = new,
                None => keys.push(new),
            }
            true
        }
    };
    cx.set_global(RecordingState(None));
    if changed {
        commands::set_hotkeys(&id, Some(keys), cx);
    }
    let _ = window.update(cx, |_, window, _| window.refresh());
}

fn cancel(cx: &mut App) {
    if recording(cx).is_some() {
        cx.set_global(RecordingState(None));
    }
}

/// The name of a command, for "Used by …" notes.
fn name_of(id: &str, cx: &App) -> String {
    Registry::get(cx).command(id).map(|c| c.title()).unwrap_or_else(|| id.to_string())
}

/// What a command's shortcuts are up against: a key another command took,
/// or one it took from another.
fn conflicts(id: &str, cx: &App) -> Option<String> {
    let notes: Vec<String> = Registry::get(cx)
        .bindings_of(id)
        .iter()
        .filter_map(|b| {
            let other = b.conflict.as_ref()?;
            let key = commands::display(&b.keys, cx);
            Some(if b.active {
                format!("{key} replaces {}", name_of(other, cx))
            } else if b.layer == Layer::Plugin && Registry::get(cx).command(other).is_some_and(|c| !c.is_plugin()) {
                format!("{key} stays with {}", name_of(other, cx))
            } else {
                format!("{key} is used by {}", name_of(other, cx))
            })
        })
        .collect();
    (!notes.is_empty()).then(|| notes.join(" · "))
}

fn shortcut_field(id: SharedString, window: &mut Window, cx: &mut App) -> impl IntoElement + use<> {
    let theme = cx.theme();
    let muted = theme.muted_foreground;
    let keys = configured(&id, cx);
    let active = Registry::get(cx).hotkeys(&id);
    let rec = recording(cx).filter(|(r, _)| *r == id).map(|(_, slot)| slot);
    let customized = Registry::get(cx).is_customized(&id);
    let _ = window;
    let mut row = h_flex().gap_1().items_center().flex_wrap().justify_end();
    for (i, k) in keys.iter().enumerate() {
        let typing = rec == Some(Some(i));
        let label = if typing { "Type Shortcut…".to_string() } else { commands::display(k, cx) };
        let off = !active.iter().any(|a| a.as_ref() == k.as_str());
        let id2 = id.clone();
        let mut button = Button::new(SharedString::from(format!("{id}-{i}"))).label(label).small().on_click(
            move |_: &ClickEvent, window, cx| {
                cancel(cx);
                start(id2.clone(), Some(i), window, cx);
            },
        );
        if typing {
            button = button.primary();
        } else if off {
            button = button.ghost().tooltip("Not active: another command has this shortcut");
        }
        row = row.child(div().when(off && !typing, |d| d.line_through().text_color(muted)).child(button));
    }
    // A command without a shortcut can get one; more than one is rare
    // enough for keymap.json.
    let adding = rec == Some(None);
    if keys.is_empty() || adding {
        let id2 = id.clone();
        row = row.child(
            Button::new(SharedString::from(format!("{id}-add")))
                .label(if adding { "Type Shortcut…" } else { "Add Shortcut" })
                .small()
                .when(adding, |b| b.primary())
                .when(!adding, |b| b.ghost())
                .on_click(move |_: &ClickEvent, window, cx| {
                    cancel(cx);
                    start(id2.clone(), None, window, cx);
                }),
        );
    }
    if customized {
        let id2 = id.clone();
        row = row.child(
            Button::new(SharedString::from(format!("{id}-reset")))
                .label("Default")
                .small()
                .ghost()
                .on_click(move |_: &ClickEvent, window, cx| {
                    cancel(cx);
                    commands::set_hotkeys(&id2, None, cx);
                    window.refresh();
                }),
        );
    }
    row.child(div().w(px(2.)))
}

/// The Keyboard page, built from the registry as it is now.
pub fn page(cx: &App) -> SettingPage {
    const ORDER: &[&str] = &["App", "File", "Edit", "Format", "View", "Go", "Window", "Help", "Planner", "Text"];
    let r = Registry::get(cx);
    let mut categories: Vec<SharedString> = ORDER.iter().map(|c| SharedString::from(*c)).collect();
    for c in r.commands() {
        if !categories.contains(&c.category) {
            categories.push(c.category.clone());
        }
    }
    let intro = SettingGroup::new().item(
        SettingItem::new(
            "Shortcuts",
            SettingField::render(|_, _, _| {
                Button::new("keyboard-restore").label("Restore Defaults").small().on_click(|_: &ClickEvent, window, cx| {
                    cancel(cx);
                    commands::reset_all(cx);
                    window.refresh();
                })
            }),
        )
        .description("Click a shortcut and type a new one. ⌫ removes it, Esc keeps it as it was."),
    );
    let mut groups = vec![intro];
    for category in categories {
        let mut group = SettingGroup::new().title(category.clone());
        let mut any = false;
        for c in r.commands().iter().filter(|c| c.category == category) {
            any = true;
            let id = c.id.clone();
            let keywords: Vec<SharedString> = std::iter::once(c.id.clone())
                .chain(std::iter::once(c.category.clone()))
                .chain(r.hotkeys(&c.id).iter().map(|k| SharedString::from(commands::display(k, cx))))
                .collect();
            let mut item = SettingItem::new(c.name.clone(), SettingField::render(move |_, window, cx| shortcut_field(id.clone(), window, cx)))
                .keywords(keywords);
            if let Some(note) = conflicts(&c.id, cx) {
                item = item.description(note);
            }
            group = group.item(item);
        }
        if any {
            groups.push(group);
        }
    }
    SettingPage::new("Keyboard").resettable(false).groups(groups)
}

#[cfg(test)]
mod tests {
    use super::acceptable;

    #[test]
    fn shortcuts_need_a_modifier() {
        assert!(acceptable("cmd-d", "file.new-note"));
        assert!(acceptable("shift-cmd-enter", "daily-notes.today"));
        assert!(acceptable("f2", "file.rename"));
        assert!(!acceptable("d", "file.new-note"));
        assert!(!acceptable("shift-d", "daily-notes.today"));
        assert!(acceptable("space", "planner.toggle-done"));
        assert!(acceptable("shift-home", "text.select-line-start"));
    }
}
