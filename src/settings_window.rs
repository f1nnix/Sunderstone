//! The Settings window (Safire ▸ Settings…, ⌘,).

use gpui::{
    AnyWindowHandle, App, AppContext, Bounds, ClickEvent, Context, Global, IntoElement, ParentElement, PathPromptOptions,
    Render, SharedString, Styled, TitlebarOptions, Window, WindowBounds, WindowOptions, div, px, size,
};
use gpui_kit::component::button::{Button, ButtonVariants as _};
use gpui_kit::component::setting::{
    NumberFieldOptions, SettingField, SettingGroup, SettingItem, SettingPage, Settings as SettingsPanel,
};
use gpui_kit::component::{ActiveTheme as _, Disableable as _, Sizable as _, h_flex, v_flex};

use crate::editor::style::TextScale;
use crate::settings::Settings;

/// The open Settings window, so ⌘, focuses it instead of opening another.
struct SettingsWindow(AnyWindowHandle);

impl Global for SettingsWindow {}

pub fn open(cx: &mut App) {
    if let Some(SettingsWindow(handle)) = cx.try_global::<SettingsWindow>().map(|w| SettingsWindow(w.0))
        && handle.update(cx, |_, window, _| window.activate_window()).is_ok()
    {
        return;
    }
    let options = WindowOptions {
        window_bounds: Some(WindowBounds::Windowed(Bounds::centered(None, size(px(820.), px(560.)), cx))),
        titlebar: Some(TitlebarOptions { title: Some("Settings".into()), appears_transparent: false, traffic_light_position: None }),
        window_min_size: Some(size(px(620.), px(420.))),
        ..Default::default()
    };
    if let Ok((handle, _)) = gpui_kit::open_window(options, cx, |window, cx| {
        window.on_window_should_close(cx, |_, cx| {
            cx.remove_global::<SettingsWindow>();
            true
        });
        cx.new(|_| SettingsView)
    }) {
        cx.set_global(SettingsWindow(handle));
    }
}

pub struct SettingsView;

fn options(pairs: &[(&str, &str)]) -> Vec<(SharedString, SharedString)> {
    pairs.iter().map(|(v, l)| (SharedString::from(v.to_string()), SharedString::from(l.to_string()))).collect()
}

fn choose_vault(cx: &mut App) {
    let rx = cx.prompt_for_paths(PathPromptOptions {
        files: false,
        directories: true,
        multiple: false,
        prompt: Some("Use as Vault".into()),
    });
    cx.spawn(async move |cx| {
        if let Ok(Ok(Some(paths))) = rx.await
            && let Some(path) = paths.into_iter().next()
        {
            cx.update(|cx| crate::workspace::open_vault_in_main_window(path, cx));
        }
    })
    .detach();
}

fn vault_row(cx: &App) -> impl IntoElement + use<> {
    let theme = cx.theme();
    let path = Settings::get(cx).vault.clone();
    let label: SharedString = match &path {
        Some(p) => p.display().to_string().into(),
        None => "No vault selected".into(),
    };
    h_flex()
        .w_full()
        .gap_2()
        .items_center()
        .child(
            div()
                .flex_1()
                .min_w_0()
                .overflow_hidden()
                .whitespace_nowrap()
                .text_ellipsis()
                .text_size(px(13.))
                .text_color(theme.muted_foreground)
                .child(label),
        )
        .child(
            Button::new("vault-change")
                .label("Change…")
                .small()
                .on_click(|_: &ClickEvent, _, cx: &mut App| choose_vault(cx)),
        )
        .child(
            Button::new("vault-reveal")
                .label("Show in Finder")
                .small()
                .ghost()
                .disabled(path.is_none())
                .on_click(move |_: &ClickEvent, _, cx: &mut App| {
                    if let Some(p) = &path {
                        cx.reveal_path(p);
                    }
                }),
        )
}

fn pages() -> Vec<SettingPage> {
    let general = SettingPage::new("General").resettable(false).groups([
        SettingGroup::new().title("Vault").item(
            SettingItem::new("Location", SettingField::render(|_, _, cx| vault_row(cx)))
                .layout(gpui::Axis::Vertical)
                .description("The folder of notes Safire opens at launch."),
        ),
        SettingGroup::new()
            .title("Files")
            .item(
                SettingItem::new(
                    "New notes",
                    SettingField::dropdown(
                        options(&[("current", "In the current folder"), ("root", "In the vault root")]),
                        |cx: &App| Settings::get(cx).new_note_location.clone().into(),
                        |v: SharedString, cx: &mut App| Settings::update(cx, |s| s.new_note_location = v.to_string()),
                    ),
                )
                .description("Where ⌘N creates notes."),
            )
            .item(
                SettingItem::new(
                    "Attachments folder",
                    SettingField::input(
                        |cx: &App| Settings::get(cx).attachments_folder.clone().into(),
                        |v: SharedString, cx: &mut App| {
                            let v = v.trim().trim_matches('/').to_string();
                            Settings::update(cx, |s| s.attachments_folder = v)
                        },
                    ),
                )
                .description("For pasted and dropped files."),
            ),
    ]);

    let scale_options: Vec<(SharedString, SharedString)> = TextScale::STEPS
        .iter()
        .map(|s| (format!("{s}").into(), format!("{}%", (s * 100.).round()).into()))
        .collect();
    let appearance = SettingPage::new("Appearance").resettable(false).group(
        SettingGroup::new()
            .item(SettingItem::new(
                "Theme",
                SettingField::dropdown(
                    options(&[("system", "Match System"), ("light", "Light"), ("dark", "Dark")]),
                    |cx: &App| Settings::get(cx).theme.clone().into(),
                    |v: SharedString, cx: &mut App| Settings::update(cx, |s| s.theme = v.to_string()),
                ),
            ))
            .item(
                SettingItem::new(
                    "Text size",
                    SettingField::dropdown(
                        scale_options,
                        |cx: &App| format!("{}", Settings::get(cx).text_scale).into(),
                        |v: SharedString, cx: &mut App| {
                            if let Ok(scale) = v.parse::<f32>() {
                                Settings::update(cx, |s| s.text_scale = scale)
                            }
                        },
                    ),
                )
                .description("Also View ▸ Zoom In / Zoom Out (⌘+ / ⌘−)."),
            )
            .item(
                SettingItem::new(
                    "Readable line length",
                    SettingField::switch(
                        |cx: &App| Settings::get(cx).readable_line_length,
                        |v: bool, cx: &mut App| Settings::update(cx, |s| s.readable_line_length = v),
                    ),
                )
                .description("Keep lines at a comfortable width instead of filling the window."),
            ),
    );

    let editor = SettingPage::new("Editor").resettable(false).group(
        SettingGroup::new()
            .item(
                SettingItem::new(
                    "Open notes in",
                    SettingField::dropdown(
                        options(&[("editing", "Editing view"), ("reading", "Reading view")]),
                        |cx: &App| Settings::get(cx).default_view.clone().into(),
                        |v: SharedString, cx: &mut App| Settings::update(cx, |s| s.default_view = v.to_string()),
                    ),
                )
                .description("⇧⌘E switches between editing and reading."),
            )
            .item(
                SettingItem::new(
                    "Auto-pair brackets",
                    SettingField::switch(
                        |cx: &App| Settings::get(cx).auto_pair,
                        |v: bool, cx: &mut App| Settings::update(cx, |s| s.auto_pair = v),
                    ),
                )
                .description("Insert the closing ), ], } and ` automatically."),
            )
            .item(SettingItem::new(
                "Indent with",
                SettingField::dropdown(
                    options(&[("tab", "Tabs"), ("4", "4 spaces"), ("2", "2 spaces")]),
                    |cx: &App| Settings::get(cx).indent.clone().into(),
                    |v: SharedString, cx: &mut App| Settings::update(cx, |s| s.indent = v.to_string()),
                ),
            )),
    );
    let _ = NumberFieldOptions::default;
    vec![general, appearance, editor]
}

impl Render for SettingsView {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let theme = cx.theme();
        v_flex()
            .size_full()
            .bg(theme.background)
            .text_color(theme.foreground)
            .child(SettingsPanel::new("safire-settings").sidebar_width(px(200.)).pages(pages()))
    }
}
