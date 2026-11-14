//! Editor typography and colours, derived from the active gpui-component theme.

use gpui::{App, Font, FontFeatures, FontStyle, FontWeight, Hsla, Pixels, px};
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
/// SF Mono, the system's monospaced font (`NSFont.monospacedSystemFont`).
pub const MONO_FONT: &str = ".AppleSystemUIFontMonospaced";

/// Line height of note text, as a multiple of the font size.
///
/// The text styles below give the native *sizes*. Their own line heights
/// are AppKit's interface leading (labels, lists, a few lines at a time);
/// a note is read in long paragraphs, which need more air, as Notes and
/// Pages give them. 1.5 is also what Obsidian uses.
pub const LEADING: f32 = 1.5;

/// macOS text styles (`NSFont.TextStyle`) at the default size: point size
/// and the line height AppKit lays them out at in the interface.
pub mod text_style {
    /// Body: document text.
    pub const BODY: (f32, f32) = (13., 16.);
    /// Callout: secondary information, such as note properties.
    pub const CALLOUT: (f32, f32) = (12., 15.);
    /// Footnote: the quiet second line of a list row.
    pub const FOOTNOTE: (f32, f32) = (11., 14.);
    /// SF Mono for code: one point under the body, as in Xcode.
    pub const MONO: (f32, f32) = (12., 15.);
    pub const LARGE_TITLE: (f32, f32) = (26., 32.);
    pub const TITLE_1: (f32, f32) = (22., 26.);
    pub const TITLE_2: (f32, f32) = (17., 22.);
    pub const TITLE_3: (f32, f32) = (15., 20.);
    /// Headline: the body size in bold.
    pub const HEADLINE: (f32, f32) = (13., 16.);
}

#[derive(Clone, Debug, PartialEq)]
pub struct EditorStyle {
    pub dark: bool,
    pub scale: f32,
    pub font_size: Pixels,
    pub line_height: Pixels,
    pub max_width: Pixels,
    pub text: Hsla,
    /// Markup shown around the caret, list guides (tertiary label).
    pub muted: Hsla,
    /// List numbers, secondary text (secondary label).
    pub faint: Hsla,
    pub accent: Hsla,
    pub accent_soft: Hsla,
    pub link: Hsla,
    pub unresolved: Hsla,
    pub selection: Hsla,
    /// Selection while the editor or its window is not focused.
    pub selection_inactive: Hsla,
    pub caret: Hsla,
    pub code_bg: Hsla,
    pub code_text: Hsla,
    pub highlight_bg: Hsla,
    pub border: Hsla,
    pub table_head_bg: Hsla,
    pub background: Hsla,
    pub popover: Hsla,
    pub syntax: Syntax,
    /// System hues for callouts.
    hues: Hues,
}

#[derive(Clone, Debug, PartialEq)]
struct Hues {
    red: Hsla,
    orange: Hsla,
    green: Hsla,
    teal: Hsla,
    cyan: Hsla,
    blue: Hsla,
    purple: Hsla,
    gray: Hsla,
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

fn hex(rgb: u32) -> Hsla {
    gpui::rgb(rgb).into()
}

impl Syntax {
    /// Xcode's "Default (Light)" and "Default (Dark)" themes.
    fn xcode(dark: bool, plain: Hsla) -> Self {
        if dark {
            Self {
                keyword: hex(0xFC5FA3),
                string: hex(0xFC6A5D),
                comment: hex(0x6C7986),
                number: hex(0xD0BF69),
                ty: hex(0xD0A8FF),
                function: hex(0x67B7A4),
                constant: hex(0xA167E6),
                attribute: hex(0xBF8555),
                property: hex(0x67B7A4),
                tag: hex(0x5DD8FF),
                punctuation: plain,
            }
        } else {
            Self {
                keyword: hex(0x9B2393),
                string: hex(0xC41A16),
                comment: hex(0x5D6C79),
                number: hex(0x1C00CF),
                ty: hex(0x3900A0),
                function: hex(0x326D74),
                constant: hex(0x6C36A9),
                attribute: hex(0x815F03),
                property: hex(0x326D74),
                tag: hex(0x0B4F79),
                punctuation: plain,
            }
        }
    }
}

impl EditorStyle {
    pub fn from_theme(cx: &App) -> Self {
        let scale = TextScale::current(cx);
        let readable = cx.try_global::<crate::settings::Settings>().is_none_or(|s| s.readable_line_length);
        let theme = cx.theme();
        let dark = theme.is_dark();
        let c = crate::system::SystemColors::get(cx);
        let (size, _) = text_style::BODY;
        Self {
            dark,
            scale,
            font_size: px(size * scale),
            line_height: px((size * scale * LEADING).round()),
            // About 75 characters of body text.
            max_width: if readable { px((600. * scale.max(1.)).round()) } else { px(100_000.) },
            text: c.text,
            muted: c.tertiary_label,
            faint: c.secondary_label,
            accent: c.accent,
            accent_soft: c.accent.opacity(if dark { 0.2 } else { 0.12 }),
            link: c.link,
            unresolved: c.link.opacity(0.55),
            selection: c.selected_text,
            selection_inactive: c.selected_text_inactive,
            // The insertion point takes the accent colour, as in AppKit.
            caret: c.accent,
            code_bg: c.tertiary_fill,
            code_text: c.label,
            highlight_bg: c.yellow.opacity(if dark { 0.32 } else { 0.38 }),
            border: c.separator,
            table_head_bg: c.quaternary_fill,
            background: c.text_background,
            popover: c.elevated(),
            syntax: Syntax::xcode(dark, c.label),
            hues: Hues {
                red: c.red,
                orange: c.orange,
                green: c.green,
                teal: c.teal,
                cyan: c.cyan,
                blue: c.blue,
                purple: c.purple,
                gray: c.gray,
            },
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

    /// The inline note title: Large Title, bold.
    pub fn title_size(&self) -> Pixels {
        px(text_style::LARGE_TITLE.0 * self.scale)
    }

    pub fn title_height(&self) -> Pixels {
        px((text_style::LARGE_TITLE.1 * self.scale).round())
    }

    /// Space above the text: title bar, inline title and one blank line.
    pub fn top_inset(&self) -> Pixels {
        px(super::TITLE_TOP) + self.title_height() + self.line_height
    }

    /// SF Mono size for code.
    pub fn mono_size(&self) -> Pixels {
        px(text_style::MONO.0 * self.scale)
    }

    /// Line height for code blocks, frontmatter source and similar: a bit
    /// tighter than prose, as code is scanned line by line.
    pub fn mono_line_height(&self) -> Pixels {
        px((text_style::MONO.0 * self.scale * 1.4).round())
    }

    /// Size and line height of secondary text (the Callout style).
    pub fn callout(&self) -> (Pixels, Pixels) {
        let size = text_style::CALLOUT.0 * self.scale;
        (px(size), px((size * 1.4).round()))
    }

    /// Size and line height of small secondary text (the Footnote style).
    pub fn footnote(&self) -> (Pixels, Pixels) {
        let size = text_style::FOOTNOTE.0 * self.scale;
        (px(size), px((size * 1.3).round()))
    }

    /// Line height for table cells (short, scanned across).
    pub fn compact_line_height(&self) -> Pixels {
        (self.font_size * 1.35).round()
    }

    /// Size and line height of a heading: the macOS text styles from the
    /// largest down, bold.
    pub fn heading(&self, level: u8) -> (Pixels, Pixels) {
        let (size, _) = match level {
            1 => text_style::LARGE_TITLE,
            2 => text_style::TITLE_1,
            3 => text_style::TITLE_2,
            4 => text_style::TITLE_3,
            _ => text_style::HEADLINE,
        };
        let size = size * self.scale;
        // Headings are short: tighter than prose, never tighter than a body line.
        (px(size), px((size * 1.22).round()).max(self.line_height))
    }

    /// Space above and below a heading. Above is the whole gap from the
    /// text before it, blank lines included, so headings sit the same way
    /// whether or not the note has an empty line in front of them: two lines
    /// of air before a top-level heading, one before minor ones, half that
    /// right under another heading.
    pub fn heading_space(&self, level: u8, under_heading: bool) -> (Pixels, Pixels) {
        let above = match level {
            1 => 2.0,
            2 => 1.6,
            3 => 1.3,
            _ => 1.0,
        };
        let above = if under_heading { above * 0.4 } else { above };
        let below = if level <= 3 { 0.4 } else { 0.2 };
        ((self.line_height * above).round(), (self.line_height * below).round())
    }

    /// Colour of a callout type: Obsidian's choice of hue, in the system's
    /// version of it.
    pub fn callout_color(&self, kind: &str) -> Hsla {
        let h = &self.hues;
        match kind {
            "abstract" | "summary" | "tldr" => h.cyan,
            "tip" | "hint" | "important" => h.teal,
            "success" | "check" | "done" => h.green,
            "question" | "help" | "faq" | "warning" | "caution" | "attention" => h.orange,
            "failure" | "fail" | "missing" | "danger" | "error" | "bug" => h.red,
            "example" => h.purple,
            "quote" | "cite" => h.gray,
            _ => h.blue,
        }
    }

    /// Overdue dates.
    pub fn danger(&self) -> Hsla {
        self.hues.red
    }

    /// Task priority marks (!!!), as Reminders shows them.
    pub fn priority(&self) -> Hsla {
        self.hues.orange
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
