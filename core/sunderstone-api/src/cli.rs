//! The `sunderstone` command line, read by the operations' parameters:
//!
//! ```text
//! sunderstone <group> <verb> [arguments] [--name value | --name=value | --flag] [--plain]
//! sunderstone <group>.<verb> …                the same
//! sunderstone help [group]   sunderstone version   sunderstone mcp
//! ```
//!
//! Arguments fill the positional parameters in order; any parameter may
//! also be given as an option (`--new-tab` for `new_tab`). A bool is a
//! flag (`--finder`, `--finder=false`, or its own "off" flag such as
//! `--unpinned`). A text parameter ([`Kind::Text`]) takes `--<name> TEXT`,
//! `--file PATH` or `-` (standard input); the parser only says which
//! ([`TextInput`]): reading is the caller's. `--` ends the options.

use serde_json::{Map, Value, json};

use crate::{Kind, OPS, OpSpec, ParamSpec, groups};

/// What a command line asks for.
#[derive(Clone, Debug, PartialEq)]
pub enum Command {
    /// An operation.
    Op(Parsed),
    /// Help: on everything, or on a group (or an operation's group).
    Help(Option<String>),
    Version,
    /// The MCP server on standard input and output.
    Mcp,
}

/// An operation and its parameters, as a request has them.
#[derive(Clone, Debug, PartialEq)]
pub struct Parsed {
    pub op: &'static OpSpec,
    pub params: Map<String, Value>,
    /// A text parameter still to be read (it isn't in `params`).
    pub text: Option<TextInput>,
    /// `--plain`: print only the result's [`OpSpec::plain`] field.
    pub plain: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TextInput {
    pub param: &'static str,
    pub from: TextFrom,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum TextFrom {
    File(String),
    Stdin,
}

/// A command line that isn't one: why, and the group whose help helps.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Usage {
    pub message: String,
    pub group: Option<&'static str>,
}

fn usage(message: impl Into<String>, group: Option<&'static str>) -> Usage {
    Usage { message: message.into(), group }
}

/// Reads a command line (without the program's name).
pub fn parse(args: &[String]) -> Result<Command, Usage> {
    parse_in(OPS, args)
}

/// [`parse`] by the operations `ops`.
pub fn parse_in(ops: &'static [OpSpec], args: &[String]) -> Result<Command, Usage> {
    let Some(first) = args.first() else { return Err(usage("which command?", None)) };
    match first.as_str() {
        "help" | "--help" | "-h" => return Ok(Command::Help(args.get(1).cloned())),
        "version" | "--version" | "-V" if args.len() == 1 => return Ok(Command::Version),
        "mcp" if args.len() == 1 => return Ok(Command::Mcp),
        "version" | "mcp" => return Err(usage(format!("“sunderstone {first}” takes nothing more"), None)),
        _ => {}
    }
    let (group, verb, rest) = match first.split_once('.') {
        Some((g, v)) => (g, Some(v), &args[1..]),
        None => (first.as_str(), args.get(1).map(String::as_str), args.get(2..).unwrap_or(&[])),
    };
    let Some(group) = groups(ops).into_iter().find(|g| *g == group) else {
        return Err(usage(format!("no command “{first}”"), None));
    };
    let verbs: Vec<&str> = ops.iter().filter(|o| o.group() == group).map(|o| o.verb()).collect();
    let verb = match verb {
        Some("--help" | "-h") => return Ok(Command::Help(Some(group.to_string()))),
        Some(v) if !v.starts_with('-') => v,
        _ => return Err(usage(format!("{group} what? ({})", verbs.join(", ")), Some(group))),
    };
    let Some(op) = ops.iter().find(|o| o.group() == group && o.verb() == verb) else {
        return Err(usage(format!("no command “{group} {verb}” ({group}: {})", verbs.join(", ")), Some(group)));
    };
    parse_op(op, rest)
}

/// What `kind` reads `value` as.
fn convert(p: &ParamSpec, value: &str, said: &str) -> Result<Value, String> {
    match p.kind {
        Kind::Str | Kind::Path | Kind::Text => {
            if let Some(values) = p.values
                && !values.contains(&value)
            {
                return Err(format!("{said} {value}: one of {}", values.join(", ")));
            }
            Ok(json!(value))
        }
        Kind::Int => value.trim().parse::<i64>().map(|n| json!(n)).map_err(|_| format!("{said} {value}: not a whole number")),
        Kind::Num => value
            .trim()
            .parse::<f64>()
            .ok()
            .filter(|n| n.is_finite())
            .map(|n| json!(n))
            .ok_or_else(|| format!("{said} {value}: not a number")),
        Kind::Bool => bool_of(value).map(|b| json!(b)).ok_or_else(|| format!("{said}={value}: true or false")),
        Kind::Json => match serde_json::from_str::<Value>(value) {
            Ok(v @ Value::Object(_)) => Ok(v),
            Ok(_) => Err(format!("{said}: a JSON object, {{…}}")),
            Err(e) => Err(format!("{said} isn’t JSON: {e}")),
        },
    }
}

fn bool_of(s: &str) -> Option<bool> {
    match s.trim().to_ascii_lowercase().as_str() {
        "true" | "yes" | "1" | "on" => Some(true),
        "false" | "no" | "0" | "off" => Some(false),
        _ => None,
    }
}

/// How a parameter is named on the command line: `<path>` or `--line`.
fn said(p: &ParamSpec) -> String {
    if p.positional { format!("<{}>", p.name) } else { format!("--{}", p.flag()) }
}

/// Text parameter `p` comes from `from`.
fn set_text(text: &mut Option<TextInput>, params: &Map<String, Value>, p: &ParamSpec, from: TextFrom) -> Result<(), String> {
    if text.is_some() || params.contains_key(p.name) {
        return Err(format!("{} given twice", said(p)));
    }
    *text = Some(TextInput { param: p.name, from });
    Ok(())
}

fn parse_op(op: &'static OpSpec, rest: &[String]) -> Result<Command, Usage> {
    let group = Some(op.group());
    let fail = |m: String| usage(format!("{}: {m}", op.name.replace('.', " ")), group);
    let text_param = op.params.iter().find(|p| p.kind == Kind::Text);
    let mut params = Map::new();
    let mut text: Option<TextInput> = None;
    let mut plain = false;
    let mut positionals: Vec<&str> = Vec::new();
    let mut only_args = false;
    let mut it = rest.iter();
    while let Some(a) = it.next() {
        // `-5` or `-x` is an argument; `-` is standard input where a text is taken.
        let option = !only_args && (a.starts_with("--") || a == "-h" || (a == "-" && text_param.is_some()));
        if !option {
            positionals.push(a);
            continue;
        }
        match a.as_str() {
            "--" => {
                only_args = true;
                continue;
            }
            "--help" | "-h" => return Ok(Command::Help(Some(op.group().to_string()))),
            "-" => {
                let p = text_param.expect("only with a text parameter");
                set_text(&mut text, &params, p, TextFrom::Stdin).map_err(fail)?;
                continue;
            }
            _ => {}
        }
        let (flag, inline) = match a[2..].split_once('=') {
            Some((f, v)) => (f.replace('_', "-"), Some(v.to_string())),
            None => (a[2..].replace('_', "-"), None),
        };
        if flag == "plain" {
            if inline.is_some() {
                return Err(fail("--plain takes no value".into()));
            }
            if op.plain.is_none() {
                return Err(fail("there’s no --plain for it: it prints JSON".into()));
            }
            plain = true;
            continue;
        }
        if let Some(p) = text_param.filter(|_| flag == "file") {
            let path = inline.or_else(|| it.next().cloned()).ok_or_else(|| fail("--file needs a path".into()))?;
            let from = if path == "-" { TextFrom::Stdin } else { TextFrom::File(path) };
            set_text(&mut text, &params, p, from).map_err(fail)?;
            continue;
        }
        let found = op.params.iter().find_map(|p| {
            if p.flag() == flag {
                Some((p, true))
            } else if p.off == Some(flag.as_str()) {
                Some((p, false))
            } else {
                None
            }
        });
        let Some((p, on)) = found else { return Err(fail(format!("unknown option --{flag}"))) };
        if params.contains_key(p.name) || text.as_ref().is_some_and(|t| t.param == p.name) {
            return Err(fail(format!("{} given twice", said(p))));
        }
        let said_here = format!("--{flag}");
        let v = match (p.kind, on, inline) {
            (_, false, Some(_)) => return Err(fail(format!("{said_here} takes no value"))),
            (_, false, None) => json!(false),
            (Kind::Bool, true, None) => json!(true),
            (_, true, inline) => {
                let v = inline.or_else(|| it.next().cloned()).ok_or_else(|| fail(format!("{said_here} needs a value")))?;
                if p.kind == Kind::Text && v == "-" {
                    set_text(&mut text, &params, p, TextFrom::Stdin).map_err(fail)?;
                    continue;
                }
                convert(p, &v, &said_here).map_err(fail)?
            }
        };
        params.insert(p.name.to_string(), v);
    }
    let mut slots = op.params.iter().filter(|p| p.positional);
    for a in positionals {
        let Some(p) = slots.find(|p| !params.contains_key(p.name) && text.as_ref().is_none_or(|t| t.param != p.name)) else {
            return Err(fail(format!("unexpected “{a}”")));
        };
        if p.kind == Kind::Text && a == "-" {
            set_text(&mut text, &params, p, TextFrom::Stdin).map_err(fail)?;
            continue;
        }
        params.insert(p.name.to_string(), convert(p, a, &said(p)).map_err(fail)?);
    }
    for p in op.params.iter().filter(|p| p.required) {
        if params.contains_key(p.name) || text.as_ref().is_some_and(|t| t.param == p.name) {
            continue;
        }
        let how = match p.kind {
            Kind::Text => format!(" (--{} TEXT, --file PATH, or - for standard input)", p.flag()),
            _ => String::new(),
        };
        return Err(fail(format!("{} is missing{how}", said(p))));
    }
    Ok(Command::Op(Parsed { op, params, text, plain }))
}

// ----- output ----------------------------------------------------------------------------

/// What `--plain` prints of `result`: the field at `path` (dotted), a
/// string as it is with a line break after it (unless it ends with one),
/// nothing for null or a missing field, anything else as JSON.
pub fn plain_text(result: &Value, path: &str) -> String {
    let field = path.split('.').try_fold(result, |v, key| v.get(key));
    match field {
        None | Some(Value::Null) => String::new(),
        Some(Value::String(s)) if s.ends_with('\n') => s.clone(),
        Some(Value::String(s)) => format!("{s}\n"),
        Some(v @ (Value::Object(_) | Value::Array(_))) => format!("{}\n", serde_json::to_string_pretty(v).unwrap_or_default()),
        Some(v) => format!("{v}\n"),
    }
}

// ----- help ------------------------------------------------------------------------------

/// The help on everything (`None`), or on a group or an operation's group;
/// `None` if there's no such group.
pub fn help(topic: Option<&str>) -> Option<String> {
    help_in(OPS, topic)
}

/// A placeholder for a value: `N`, `TITLE`, `ID`.
fn placeholder(p: &ParamSpec) -> String {
    match (p.kind, p.values) {
        (_, Some(values)) => values.join("|"),
        (Kind::Int | Kind::Num, _) => "N".into(),
        (Kind::Json, _) => "JSON".into(),
        (Kind::Text, _) => "TEXT".into(),
        _ => p.name.rsplit('_').next().unwrap_or(p.name).to_uppercase(),
    }
}

/// `pane put <name> (--body TEXT | --file PATH | -) [--title TITLE] …`.
pub fn synopsis(op: &OpSpec) -> String {
    let mut s = op.name.replace('.', " ");
    for p in op.params.iter().filter(|p| p.positional) {
        let shown = if p.kind == Kind::Text { format!("<{}>|-", p.name) } else { format!("<{}>", p.name) };
        s.push(' ');
        s.push_str(&if p.required { shown } else { format!("[{shown}]") });
    }
    for p in op.params.iter().filter(|p| !p.positional) {
        let shown = match (p.kind, p.off) {
            (Kind::Bool, Some(off)) => format!("--{} | --{off}", p.flag()),
            (Kind::Bool, None) => format!("--{}", p.flag()),
            (Kind::Text, _) => format!("--{} TEXT | --file PATH | -", p.flag()),
            _ => format!("--{} {}", p.flag(), placeholder(p)),
        };
        s.push(' ');
        s.push_str(&match (p.required, p.kind) {
            (true, Kind::Text) => format!("({shown})"),
            (true, _) => shown,
            (false, _) => format!("[{shown}]"),
        });
    }
    if op.plain.is_some() {
        s.push_str(" [--plain]");
    }
    s
}

const FOOTER: &str = "Every command prints JSON on standard output and exits 0 (with --plain, only the
answer's main field). A failure prints {\"error\":{\"code\":…,\"message\":…}} and exits 1;
a command line that isn't one prints help on standard error and exits 2.
Sunderstone is reached through SUNDERSTONE_SOCKET, else its support folder's socket; then,
when it isn't running, it is started in the background (not with SUNDERSTONE_NO_LAUNCH).
";

/// [`help`] by the operations `ops`.
pub fn help_in(ops: &[OpSpec], topic: Option<&str>) -> Option<String> {
    let mut out = String::from("sunderstone — the command line of Sunderstone\n\n");
    let Some(topic) = topic else {
        out.push_str("Usage: sunderstone <group> <verb> [arguments] [options]\n\n");
        for group in groups(ops) {
            out.push_str(&format!("{group}\n"));
            for op in ops.iter().filter(|o| o.group() == group) {
                out.push_str(&format!("  sunderstone {}\n      {}.\n", synopsis(op), op.summary));
            }
        }
        out.push_str("\n  sunderstone help [group]      more on a group's commands\n");
        out.push_str("  sunderstone version           {\"sunderstone\": version}\n");
        out.push_str("  sunderstone mcp               an MCP server on standard input and output (for Claude Code)\n\n");
        out.push_str(FOOTER);
        return Some(out);
    };
    let group = topic.split(['.', ' ']).next().unwrap_or(topic);
    let group = groups(ops).into_iter().find(|g| *g == group)?;
    for op in ops.iter().filter(|o| o.group() == group) {
        out.push_str(&format!("sunderstone {}\n  {}.", synopsis(op), op.summary));
        if !op.details.is_empty() {
            out.push_str(&format!(" {}", op.details));
        }
        out.push('\n');
        for p in op.params {
            let required = if p.required && !p.positional { " (required)" } else { "" };
            out.push_str(&format!("    {}{required}: {}\n", said(p), p.help));
        }
        if let Some(field) = op.plain {
            out.push_str(&format!("    --plain: print only {field}\n"));
        }
        out.push('\n');
    }
    out.push_str(FOOTER);
    Some(out)
}
