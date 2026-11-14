//! Scripted input for testing: `--script "type:Hello;key:enter;wait:200;dump"`.
//!
//! Commands (separated by `;`, `\;` for a literal semicolon):
//! * `type:TEXT` — type text character by character (`\n` becomes Enter)
//! * `key:cmd-b` — dispatch a keystroke through the keymap
//! * `caret:N` / `select:A-B` — move the caret / select (byte offsets)
//! * `find:TEXT` — put the caret right after the first occurrence of TEXT
//! * `action:editor::MakeUpperCase` — dispatch an action by name
//! * `drag:X1,Y1,X2,Y2` — press, move and release the mouse (window points)
//! * `hover:X,Y` — move the pointer there (window points)
//! * `wait:MS` — pause
//! * `dump` — print the note text to stdout between markers
//! * `sh:COMMAND` — run a shell command (simulates other programs)
//! * `state` — print the open note, unsaved/issue state, all notes and the text
//! * `url:safire://task/ID` — open a task link, as a reminder's link does
//! * `picker:TITLE` — the planner's list menu for that task (lists from
//!   `SAFIRE_DEBUG_LISTS=Safire,Work,…`, debug builds)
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
                "gesture" | "momentum" | "pull" => {
                    // A synthetic trackpad gesture (or its inertia), straight to
                    // the editor's AppKit scroll view: `gesture:dy,count`.
                    #[cfg(target_os = "macos")]
                    {
                        let (dy, n) = arg.split_once(',').unwrap_or((&arg, "10"));
                        let (dy, n): (f64, usize) = (dy.parse().unwrap_or(10.), n.parse().unwrap_or(10));
                        for i in 0..=n {
                            // kCGScrollPhaseBegan/Changed/Ended, kCGMomentumScrollPhaseBegin/Continue/End.
                            // `pull` is a gesture whose fingers stay down (no end).
                            let gesture = name.ends_with("gesture") || name == "pull";
                            let (phase, momentum, d) = match (gesture, i) {
                                (true, 0) => (1, 0, dy),
                                (true, i) if i == n && name == "pull" => (2, 0, 0.),
                                (true, i) if i == n => (4, 0, 0.),
                                (true, _) => (2, 0, dy),
                                (_, 0) => (0, 1, dy),
                                (_, i) if i == n => (0, 3, 0.),
                                // Inertia slows down.
                                (_, i) => (0, 2, dy * (1. - i as f64 / n as f64)),
                            };
                            let ws = workspace.clone();
                            cx.update(|cx| {
                                let editor = ws.read(cx).editor().read(cx);
                                if let (Some(native), Some(event)) =
                                    (&editor.native_scroll, crate::native_scroll::synthetic_scroll(phase, momentum, d))
                                {
                                    native.send(&event);
                                }
                            });
                            cx.background_executor().timer(Duration::from_millis(16)).await;
                            let ws = workspace.clone();
                            let offset = cx.update(|cx| ws.read(cx).editor().read(cx).native_scroll.as_ref().map(|n| n.offset()));
                            print!("{}:{:.1} ", if i == n { "end" } else { "ev" }, offset.unwrap_or(f32::NAN));
                        }
                        println!();
                    }
                }
                "agesture" | "apull" => {
                    // A synthetic trackpad gesture to the AppKit scroll view of the
                    // area at a point: `agesture:x,y,dy,count`; prints its offsets.
                    #[cfg(target_os = "macos")]
                    {
                        let parts: Vec<f64> = arg.split(',').filter_map(|p| p.trim().parse().ok()).collect();
                        let [x, y, dy, n] = parts[..] else {
                            eprintln!("safire script: agesture:x,y,dy,count");
                            continue;
                        };
                        let n = n as usize;
                        let mut out = Vec::new();
                        for i in 0..=n {
                            let (phase, d) = match i {
                                0 => (1, dy),
                                i if i == n && name == "apull" => (2, 0.),
                                i if i == n => (4, 0.),
                                _ => (2, dy),
                            };
                            let offset = cx.update(|_| {
                                let area = gpui_kit::base::native_scroll::debug_area_at(x as f32, y as f32)?;
                                let event = crate::native_scroll::synthetic_scroll(phase, 0, d)?;
                                area.send(&event);
                                Some(area.offset())
                            });
                            out.push(offset.map(|o| format!("{o:.1}")).unwrap_or_else(|| "none".into()));
                            cx.background_executor().timer(Duration::from_millis(16)).await;
                        }
                        println!("AREA {}", out.join(" "));
                    }
                }
                "atrace" => {
                    // The offset of the area at a point every frame: `atrace:x,y,ms`.
                    #[cfg(target_os = "macos")]
                    {
                        let parts: Vec<f64> = arg.split(',').filter_map(|p| p.trim().parse().ok()).collect();
                        let [x, y, ms] = parts[..] else { continue };
                        let started = std::time::Instant::now();
                        let mut out = Vec::new();
                        while started.elapsed().as_millis() < ms as u128 {
                            let offset = cx.update(|_| gpui_kit::base::native_scroll::debug_area_at(x as f32, y as f32).map(|a| a.offset()));
                            out.push(format!("{}:{}", started.elapsed().as_millis(), offset.map(|o| format!("{o:.1}")).unwrap_or_else(|| "none".into())));
                            cx.background_executor().timer(Duration::from_millis(16)).await;
                        }
                        println!("ATRACE {}", out.join(" "));
                    }
                }
                "trace" => {
                    // The scroll offset every frame for `trace:ms`, as AppKit and the editor see it.
                    let ms: u64 = arg.parse().unwrap_or(500);
                    let started = std::time::Instant::now();
                    let mut line = Vec::new();
                    while started.elapsed().as_millis() < ms as u128 {
                        let ws = workspace.clone();
                        let (native, drawn) = cx.update(|cx| {
                            let editor = ws.read(cx).editor().read(cx);
                            #[cfg(target_os = "macos")]
                            let native = editor.native_scroll.as_ref().map(|n| n.offset()).unwrap_or(f32::NAN);
                            #[cfg(not(target_os = "macos"))]
                            let native = f32::NAN;
                            (native, f32::from(editor.scroll_y))
                        });
                        line.push(format!("{:.0}:{native:.1}/{drawn:.1}", started.elapsed().as_millis()));
                        cx.background_executor().timer(Duration::from_millis(16)).await;
                    }
                    println!("TRACE {}", line.join(" "));
                }
                "settings" => {
                    cx.update(crate::settings_window::open);
                }
                "stype" => {
                    // One character per update, as typing does.
                    let Some(target) = cx.update(|cx| crate::settings_window::window(cx)) else { continue };
                    for ch in arg.chars() {
                        let _ = target.update(cx, |_, window, cx| {
                            let key = Keystroke {
                                modifiers: gpui::Modifiers { shift: ch.is_uppercase(), ..Default::default() },
                                key: ch.to_lowercase().to_string(),
                                key_char: Some(ch.to_string()),
                            };
                            window.dispatch_keystroke(key, cx);
                        });
                        cx.background_executor().timer(Duration::from_millis(8)).await;
                    }
                }
                "sclick" | "skey" => {
                    // The same, in the Settings window.
                    let Some(target) = cx.update(|cx| crate::settings_window::window(cx)) else {
                        eprintln!("safire script: no Settings window");
                        continue;
                    };
                    let arg2 = arg.clone();
                    let _ = target.update(cx, |_, window, cx| match name {
                        "sclick" => {
                            let (x, y) = arg2.split_once(',').unwrap_or(("0", "0"));
                            let position = gpui::point(gpui::px(x.parse().unwrap_or(0.)), gpui::px(y.parse().unwrap_or(0.)));
                            window.dispatch_event(
                                gpui::PlatformInput::MouseDown(gpui::MouseDownEvent {
                                    button: gpui::MouseButton::Left,
                                    position,
                                    modifiers: Default::default(),
                                    click_count: 1,
                                    first_mouse: false,
                                }),
                                cx,
                            );
                            window.dispatch_event(
                                gpui::PlatformInput::MouseUp(gpui::MouseUpEvent {
                                    button: gpui::MouseButton::Left,
                                    position,
                                    modifiers: Default::default(),
                                    click_count: 1,
                                }),
                                cx,
                            );
                        }
                        "skey" => match Keystroke::parse_with_os(&arg2, cx.platform_info().os) {
                            Ok(k) => {
                                window.dispatch_keystroke(k, cx);
                            }
                            Err(_) => eprintln!("safire script: bad key {arg2}"),
                        },
                        _ => {}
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
                "hover" => {
                    // Move the pointer there without pressing a button.
                    let (x, y) = arg.split_once(',').unwrap_or(("0", "0"));
                    let position = gpui::point(gpui::px(x.parse().unwrap_or(0.)), gpui::px(y.parse().unwrap_or(0.)));
                    let _ = window.update(cx, |_, window, cx| {
                        window.dispatch_event(
                            gpui::PlatformInput::MouseMove(gpui::MouseMoveEvent { position, pressed_button: None, modifiers: Default::default() }),
                            cx,
                        );
                    });
                }
                "drag" => {
                    // Press at the first point, move to the second in steps, release.
                    let n: Vec<f32> = arg.split(',').filter_map(|v| v.trim().parse().ok()).collect();
                    let [x1, y1, x2, y2] = n[..] else {
                        eprintln!("safire script: drag needs x1,y1,x2,y2");
                        continue;
                    };
                    let at = |t: f32| gpui::point(gpui::px(x1 + (x2 - x1) * t), gpui::px(y1 + (y2 - y1) * t));
                    let _ = window.update(cx, |_, window, cx| {
                        window.dispatch_event(
                            gpui::PlatformInput::MouseDown(gpui::MouseDownEvent {
                                button: gpui::MouseButton::Left,
                                position: at(0.),
                                modifiers: Default::default(),
                                click_count: 1,
                                first_mouse: false,
                            }),
                            cx,
                        );
                    });
                    for step in 1..=10 {
                        cx.background_executor().timer(Duration::from_millis(16)).await;
                        let _ = window.update(cx, |_, window, cx| {
                            window.dispatch_event(
                                gpui::PlatformInput::MouseMove(gpui::MouseMoveEvent {
                                    position: at(step as f32 / 10.),
                                    pressed_button: Some(gpui::MouseButton::Left),
                                    modifiers: Default::default(),
                                }),
                                cx,
                            );
                        });
                    }
                    let _ = window.update(cx, |_, window, cx| {
                        window.dispatch_event(
                            gpui::PlatformInput::MouseUp(gpui::MouseUpEvent {
                                button: gpui::MouseButton::Left,
                                position: at(1.),
                                modifiers: Default::default(),
                                click_count: 1,
                            }),
                            cx,
                        );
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
                "sh" => {
                    // Simulate another program touching the vault.
                    let status = std::process::Command::new("/bin/sh").arg("-c").arg(&arg).status();
                    if !status.is_ok_and(|s| s.success()) {
                        eprintln!("safire script: sh failed: {arg}");
                    }
                }
                "state" => {
                    let ws = workspace.clone();
                    cx.update(|cx| {
                        let w = ws.read(cx);
                        let e = w.editor().read(cx);
                        println!(
                            "STATE path={:?} dirty={} issue={:?} sel={:?}",
                            e.path().map(|p| p.file_name().unwrap_or_default().to_string_lossy().to_string()),
                            e.is_dirty(),
                            e.issue,
                            e.selection.range()
                        );
                        println!("NOTES {:?}", w.note_paths());
                        println!("TEXT {:?}", e.text());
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
                "url" => {
                    // As if a `safire://` link (from a reminder) was opened.
                    let ws = workspace.clone();
                    let _ = window.update(cx, |_, window, cx| ws.update(cx, |ws, cx| ws.open_task_url(&arg, window, cx)));
                }
                "picker" => {
                    // The list menu of a ⌥-drop of this task onto tomorrow.
                    let ws = workspace.clone();
                    let _ = window.update(cx, |_, window, cx| {
                        let planner = ws.read(cx).planner().clone();
                        planner.update(cx, |p, cx| p.debug_list_picker(&arg, window, cx));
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
