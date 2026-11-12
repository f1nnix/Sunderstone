//! Editor typography and colours, derived from the active gpui-component theme.

use gpui::{App, Font, FontFeatures, FontStyle, FontWeight, Hsla, Pixels, hsla, px};
use gpui_kit::component::ActiveTheme as _;

pub const BODY_FONT: &str = ".SystemUIFont";

/// View ▸ Zoom level for note text (1.0 = actual size).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct TextScale(pub f32);

impl TextScale {
    pub const STEPS: [f32; 9] = [0.75, 0.85, 0.92, 1.0, 1.1, 1.2, 1.35, 1.5, 1.75];

    pub fn current(cx: &App) -> f32 {
        cx.try_global::<crate::settings::Settings>().map(|s| s.text_scale).unwrap_or(1.0)
    }

    /// The next step up or down from `scale`.
    pub fn step(scale: f32, up: bool) -> f32 {
        if up {
            Self::STEPS.iter().copied().find(|s| *s > scale + 0.001).unwrap_or(scale)
        } else {
            Self::STEPS.iter().rev().copied().find(|s| *s < scale - 0.001).unwrap_or(scale)
        }
    }
}
pub const MONO_FONT: &str = "Menlo";

#[derive(Clone, Debug, PartialEq)]
pub struct EditorStyle {
    pub dark: bool,
    pub scale: f32,
    pub font_size: Pixels,
    pub line_height: Pixels,
    pub max_width: Pixels,
    pub text: Hsla,
    pub muted: Hsla,
    pub faint: Hsla,
    pub accent: Hsla,
    pub accent_soft: Hsla,
    pub unresolved: Hsla,
    pub selection: Hsla,
    pub caret: Hsla,
    pub code_bg: Hsla,
    pub code_text: Hsla,
    pub highlight_bg: Hsla,
    pub border: Hsla,
    pub table_head_bg: Hsla,
    pub background: Hsla,
    pub popover: Hsla,
    pub syntax: Syntax,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Syntax {
    pub keyword: Hsla,
    pub string: Hsla,
    pub comment: Hsla,
    pub number: Hsla,
    pub ty: Hsla,
    pub function: Hsla,
    pub constant: Hsla,
    pub attribute: Hsla,
    pub property: Hsla,
    pub tag: Hsla,
    pub punctuation: Hsla,
}

fn hsl(h: f32, s: f32, l: f32) -> Hsla {
    hsla(h / 360., s, l, 1.)
}

impl EditorStyle {
    pub fn from_theme(cx: &App) -> Self {
        let scale = TextScale::current(cx);
        let readable = cx.try_global::<crate::settings::Settings>().is_none_or(|s| s.readable_line_length);
        let theme = cx.theme();
        let dark = theme.is_dark();
        // Near-black / near-white body text for maximum contrast (with the
        // system smoothing from `settings::apply_text_rendering`).
        let text = if dark { hsl(0., 0., 0.95) } else { hsl(0., 0., 0.04) };
        let accent = if dark { hsl(258., 0.88, 0.74) } else { hsl(258., 0.6, 0.55) };
        let syntax = if dark {
            Syntax {
                keyword: hsl(286., 0.6, 0.72),
                string: hsl(95., 0.38, 0.62),
                comment: hsl(220., 0.1, 0.5),
                number: hsl(29., 0.7, 0.65),
                ty: hsl(187., 0.47, 0.6),
                function: hsl(207., 0.8, 0.7),
                constant: hsl(29., 0.7, 0.65),
                attribute: hsl(40., 0.6, 0.65),
                property: hsl(355., 0.55, 0.7),
                tag: hsl(355., 0.55, 0.7),
                punctuation: hsl(0., 0., 0.62),
            }
        } else {
            Syntax {
                keyword: hsl(286., 0.6, 0.42),
                string: hsl(119., 0.34, 0.36),
                comment: hsl(220., 0.08, 0.55),
                number: hsl(29., 0.8, 0.42),
                ty: hsl(187., 0.7, 0.32),
                function: hsl(221., 0.7, 0.48),
                constant: hsl(29., 0.8, 0.42),
                attribute: hsl(35., 0.7, 0.4),
                property: hsl(355., 0.6, 0.45),
                tag: hsl(355., 0.6, 0.45),
                punctuation: hsl(0., 0., 0.4),
            }
        };
        Self {
            dark,
            scale,
            font_size: px(16. * scale),
            line_height: px((26. * scale).round()),
            max_width: if readable { px(720. * scale.max(1.)) } else { px(100_000.) },
            text,
            muted: text.opacity(0.38),
            faint: text.opacity(0.55),
            accent,
            accent_soft: accent.opacity(if dark { 0.16 } else { 0.1 }),
            unresolved: accent.opacity(0.6),
            selection: if dark { hsla(258. / 360., 0.6, 0.6, 0.32) } else { hsla(258. / 360., 0.8, 0.6, 0.2) },
            caret: accent,
            code_bg: if dark { hsla(0., 0., 1., 0.055) } else { hsla(0., 0., 0., 0.04) },
            code_text: if dark { hsl(0., 0., 0.84) } else { hsl(0., 0., 0.2) },
            highlight_bg: if dark { hsla(50. / 360., 0.9, 0.5, 0.28) } else { hsla(50. / 360., 1., 0.55, 0.42) },
            border: if dark { hsla(0., 0., 1., 0.1) } else { hsla(0., 0., 0., 0.09) },
            table_head_bg: if dark { hsla(0., 0., 1., 0.035) } else { hsla(0., 0., 0., 0.025) },
            background: theme.background,
            popover: theme.popover,
            syntax,
        }
    }

    pub fn font(&self, mono: bool, bold: bool, italic: bool) -> Font {
        Font {
            family: if mono { MONO_FONT.into() } else { BODY_FONT.into() },
            features: FontFeatures::default(),
            fallbacks: None,
            weight: if bold { FontWeight::BOLD } else { FontWeight::NORMAL },
            style: if italic { FontStyle::Italic } else { FontStyle::Normal },
        }
    }

    pub fn title_size(&self) -> Pixels {
        px((30. * self.scale).round())
    }

    pub fn title_height(&self) -> Pixels {
        px((48. * self.scale).round())
    }

    /// Space above the text: drag area, inline title and a gap.
    pub fn top_inset(&self) -> Pixels {
        px(super::TITLE_TOP) + self.title_height() + px(14.)
    }

    /// Line height for code, frontmatter source and similar monospace text.
    pub fn mono_line_height(&self) -> Pixels {
        (self.line_height * 0.85).round()
    }

    /// Line height for table cells and properties.
    pub fn compact_line_height(&self) -> Pixels {
        (self.line_height * 0.92).round()
    }

    pub fn heading_scale(level: u8) -> f32 {
        match level {
            1 => 1.75,
            2 => 1.45,
            3 => 1.25,
            4 => 1.12,
            5 => 1.0,
            _ => 0.94,
        }
    }

    /// Colour of a callout type, as in Obsidian's default theme.
    pub fn callout_color(&self, kind: &str) -> Hsla {
        let (h, s, l) = match kind {
            "note" => (217., 0.8, 0.55),
            "abstract" | "summary" | "tldr" => (188., 0.75, 0.45),
            "info" => (217., 0.8, 0.55),
            "todo" => (217., 0.8, 0.55),
            "tip" | "hint" | "important" => (174., 0.7, 0.4),
            "success" | "check" | "done" => (142., 0.6, 0.42),
            "question" | "help" | "faq" => (36., 0.9, 0.5),
            "warning" | "caution" | "attention" => (28., 0.9, 0.52),
            "failure" | "fail" | "missing" => (0., 0.75, 0.55),
            "danger" | "error" => (0., 0.75, 0.55),
            "bug" => (0., 0.75, 0.55),
            "example" => (262., 0.7, 0.62),
            "quote" | "cite" => (0., 0., 0.55),
            _ => (217., 0.8, 0.55),
        };
        let l = if self.dark { (l + 0.12f32).min(0.75) } else { l };
        hsl(h, s, l)
    }

    pub fn callout_icon(kind: &str) -> &'static str {
        match kind {
            "abstract" | "summary" | "tldr" => "≡",
            "info" => "ℹ",
            "todo" => "☑",
            "tip" | "hint" | "important" => "✦",
            "success" | "check" | "done" => "✓",
            "question" | "help" | "faq" => "?",
            "warning" | "caution" | "attention" => "!",
            "failure" | "fail" | "missing" => "✕",
            "danger" | "error" => "⚡",
            "bug" => "✱",
            "example" => "☰",
            "quote" | "cite" => "❝",
            _ => "✎",
        }
    }
}
