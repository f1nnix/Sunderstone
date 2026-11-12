//! Scripted input for testing: `--script "type:Hello;key:enter;wait:200;dump"`.
//!
//! Commands (separated by `;`, `\;` for a literal semicolon):
//! * `type:TEXT` — type text character by character (`\n` becomes Enter)
//! * `key:cmd-b` — dispatch a keystroke through the keymap
//! * `caret:N` / `select:A-B` — move the caret / select (byte offsets)
//! * `find:TEXT` — put the caret right after the first occurrence of TEXT
//! * `action:editor::MakeUpperCase` — dispatch an action by name
//! * `wait:MS` — pause
//! * `dump` — print the note text to stdout between markers
//! * `quit`

use std::time::Duration;

use gpui::{AnyWindowHandle, App, Entity, EntityInputHandler, Focusable, Keystroke};

use crate::editor::Selection;
use crate::workspace::Workspace;

fn split(script: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    let mut chars = script.chars().peekable();
    while let Some(c) = chars.next() {
        match c {
            '\\' if chars.peek() == Some(&';') => {
                cur.push(';');
                chars.next();
            }
            '\\' if chars.peek() == Some(&'n') => {
                cur.push('\n');
                chars.next();
            }
            ';' => out.push(std::mem::take(&mut cur)),
            _ => cur.push(c),
        }
    }
    if !cur.is_empty() {
        out.push(cur);
    }
    out
}

pub fn run_script(script: String, window: AnyWindowHandle, workspace: Entity<Workspace>, cx: &mut App) {
    let commands = split(&script);
    cx.spawn(async move |cx| {
        cx.background_executor().timer(Duration::from_millis(700)).await;
        for command in commands {
            let (name, arg) = command.split_once(':').unwrap_or((command.as_str(), ""));
            let arg = arg.to_string();
            match name {
                "wait" => {
                    let ms = arg.parse().unwrap_or(100);
                    cx.background_executor().timer(Duration::from_millis(ms)).await;
                    continue;
                }
                "type" => {
                    for ch in arg.chars() {
                        let ws = workspace.clone();
                        let _ = window.update(cx, |_, window, cx| {
                            let editor = ws.read(cx).editor().clone();
                            if ch == '\n' {
                                window.dispatch_keystroke(Keystroke::parse("enter").unwrap(), cx);
                            } else if editor.read(cx).focus_handle(cx).is_focused(window) {
                                editor.update(cx, |e, cx| e.replace_text_in_range(None, &ch.to_string(), window, cx));
                            } else {
                                // Some other input has focus: go through the platform input path.
                                let key = Keystroke {
                                    modifiers: Default::default(),
                                    key: ch.to_lowercase().to_string(),
                                    key_char: Some(ch.to_string()),
                                };
                                window.dispatch_keystroke(key, cx);
                            }
                        });
                        cx.background_executor().timer(Duration::from_millis(8)).await;
                    }
                }
                "key" => {
                    let key: &'static str = Box::leak(arg.into_boxed_str());
                    let _ = window.update(cx, |_, window, cx| {
                        if let Ok(k) = Keystroke::parse(key) {
                            window.dispatch_keystroke(k, cx);
                        } else {
                            eprintln!("safire script: bad key {key}");
                        }
                    });
                }
                "caret" | "select" | "find" => {
                    let ws = workspace.clone();
                    let _ = window.update(cx, |_, window, cx| {
                        let editor = ws.read(cx).editor().clone();
                        editor.update(cx, |e, cx| {
                            let sel = match name {
                                "caret" => Selection::caret(arg.parse().unwrap_or(0)),
                                "select" => {
                                    let (a, b) = arg.split_once('-').unwrap_or(("0", "0"));
                                    Selection::new(a.parse().unwrap_or(0), b.parse().unwrap_or(0))
                                }
                                _ => {
                                    let at = e.text().find(&arg).map(|i| i + arg.len()).unwrap_or(0);
                                    Selection::caret(at)
                                }
                            };
                            e.set_selection(sel, cx);
                            e.focus(window, cx);
                        });
                    });
                }
                "click" | "dblclick" => {
                    let (x, y) = arg.split_once(',').unwrap_or(("0", "0"));
                    let position = gpui::point(gpui::px(x.parse().unwrap_or(0.)), gpui::px(y.parse().unwrap_or(0.)));
                    let count = if name == "dblclick" { 2 } else { 1 };
                    let _ = window.update(cx, |_, window, cx| {
                        for click_count in 1..=count {
                            window.dispatch_event(
                                gpui::PlatformInput::MouseDown(gpui::MouseDownEvent {
                                    button: gpui::MouseButton::Left,
                                    position,
                                    modifiers: Default::default(),
                                    click_count,
                                    first_mouse: false,
                                }),
                                cx,
                            );
                            window.dispatch_event(
                                gpui::PlatformInput::MouseUp(gpui::MouseUpEvent {
                                    button: gpui::MouseButton::Left,
                                    position,
                                    modifiers: Default::default(),
                                    click_count,
                                }),
                                cx,
                            );
                        }
                    });
                }
                "action" => {
                    let _ = window.update(cx, |_, window, cx| match cx.build_action(&arg, None) {
                        Ok(action) => window.dispatch_action(action, cx),
                        Err(err) => eprintln!("safire script: bad action {arg}: {err}"),
                    });
                }
                "scroll" => {
                    let ws = workspace.clone();
                    cx.update(|cx| {
                        let editor = ws.read(cx).editor().clone();
                        editor.update(cx, |e, cx| {
                            e.scroll_y = gpui::px(arg.parse().unwrap_or(0.));
                            cx.notify();
                        });
                    });
                }
                "dump" => {
                    let ws = workspace.clone();
                    cx.update(|cx| {
                        let editor = ws.read(cx).editor().read(cx);
                        println!("--- SAFIRE DUMP BEGIN ---\n{}\n--- SAFIRE DUMP END ---", editor.text());
                        println!("selection: {:?} scroll: {:?} max: {:?}", editor.selection.range(), editor.scroll_y, editor.max_scroll());
                    });
                }
                "quit" => {
                    cx.update(|cx| cx.quit());
                }
                other => eprintln!("safire script: unknown command {other}"),
            }
            cx.background_executor().timer(Duration::from_millis(60)).await;
        }
    })
    .detach();
}
