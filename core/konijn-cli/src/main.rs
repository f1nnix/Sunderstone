//! `konijn`: the command line of Konijn. Every command prints JSON (the
//! tool's answer, as `konijn mcp` gives it) and exits 0, or prints
//! `{"error":{"code":…,"message":…}}` and exits 1; a command it doesn't
//! understand prints help to standard error and exits 2.

use std::io::{IsTerminal, Read};
use std::process::ExitCode;

use konijn_cli::{Env, VERSION, mcp, tools};
use serde_json::{Value, json};

const HELP: &str = "konijn — the command line of Konijn

Usage:
  konijn mcp                               an MCP server on stdin/stdout (for Claude Code)
  konijn state                             what the user sees: vault, note, selection, panes
  konijn open <path> [--line N] [--new-tab]
  konijn reveal <path> [--finder]
  konijn notify <text> [--title T]
  konijn panes list
  konijn panes put <name> (--body TEXT | --file PATH | --body -) [--title T]
                   [--pinned | --unpinned] [--order N] [--icon NAME] [--folder F]
  konijn panes remove <name|path> [--folder F]
  konijn panes pin <name|path> [--folder F]
  konijn panes unpin <name|path> [--folder F]
  konijn blocks [<path>] [--day YYYY-MM-DD]  a note's blocks (default: today's page)
  konijn add <text> [--title T] [--day YYYY-MM-DD] [--under-last]
                                           a block added to a day's page
  konijn refs <path> [--day YYYY-MM-DD]    the blocks that link to a note
  konijn convert <path>                    a note rewritten as an outline
  konijn approve <tool_name> [<input JSON>] [--tool-use-id ID]
  konijn version

Every command prints JSON. Konijn is found through KONIJN_SOCKET (else its
support folder); panes work without the app, in KONIJN_VAULT or the vault
above the working folder.
";

/// A command line that isn't one.
struct Usage(String);

/// The tool and arguments a command line asks for.
fn parse(args: &[String]) -> Result<(String, Value), Usage> {
    let mut words = Vec::new();
    let mut flags: Vec<(String, Option<String>)> = Vec::new();
    let takes_value = ["--line", "--title", "--body", "--file", "--order", "--icon", "--folder", "--tool-use-id", "--day"];
    let mut it = args.iter();
    while let Some(a) = it.next() {
        if a.starts_with("--") && a.len() > 2 {
            let (name, inline) = match a.split_once('=') {
                Some((n, v)) => (n.to_string(), Some(v.to_string())),
                None => (a.clone(), None),
            };
            let value = if takes_value.contains(&name.as_str()) {
                Some(inline.or_else(|| it.next().cloned()).ok_or_else(|| Usage(format!("{name} needs a value")))?)
            } else {
                inline
            };
            flags.push((name, value));
        } else {
            words.push(a.clone());
        }
    }
    let flag = |name: &str| flags.iter().find(|(n, _)| n == name).map(|(_, v)| v.clone().unwrap_or_default());
    let has = |name: &str| flags.iter().any(|(n, _)| n == name);
    let known = |allowed: &[&str]| -> Result<(), Usage> {
        match flags.iter().find(|(n, _)| !allowed.contains(&n.as_str())) {
            Some((n, _)) => Err(Usage(format!("unknown option {n}"))),
            None => Ok(()),
        }
    };
    let arg = |i: usize, what: &str| words.get(i).cloned().ok_or_else(|| Usage(format!("{what} is missing")));
    let count = |n: usize| -> Result<(), Usage> {
        if words.len() > n { Err(Usage(format!("unexpected “{}”", words[n]))) } else { Ok(()) }
    };
    let mut out = json!({});
    let tool = match words.first().map(String::as_str) {
        Some("state") => {
            known(&[])?;
            count(1)?;
            "ui_state"
        }
        Some("open") => {
            known(&["--line", "--new-tab"])?;
            count(2)?;
            out["path"] = json!(arg(1, "the note")?);
            if let Some(l) = flag("--line") {
                out["line"] = json!(l.parse::<u64>().map_err(|_| Usage(format!("--line {l}: not a line number")))?);
            }
            if has("--new-tab") {
                out["new_tab"] = json!(true);
            }
            "ui_open"
        }
        Some("reveal") => {
            known(&["--finder"])?;
            count(2)?;
            out["path"] = json!(arg(1, "the path")?);
            if has("--finder") {
                out["finder"] = json!(true);
            }
            "ui_reveal"
        }
        Some("notify") => {
            known(&["--title"])?;
            count(2)?;
            out["text"] = json!(arg(1, "the text")?);
            if let Some(t) = flag("--title") {
                out["title"] = json!(t);
            }
            "ui_notify"
        }
        Some("panes") => match words.get(1).map(String::as_str) {
            Some("list") => {
                known(&[])?;
                count(2)?;
                "panes_list"
            }
            Some("put") => {
                known(&["--body", "--file", "--title", "--pinned", "--unpinned", "--order", "--icon", "--folder"])?;
                count(3)?;
                out["name"] = json!(arg(2, "the pane’s name")?);
                let body = match (flag("--body"), flag("--file")) {
                    (Some(b), None) if b == "-" => read_stdin()?,
                    (Some(b), None) => b,
                    (None, Some(f)) if f == "-" => read_stdin()?,
                    (None, Some(f)) => std::fs::read_to_string(&f).map_err(|e| Usage(format!("{f}: {e}")))?,
                    (Some(_), Some(_)) => return Err(Usage("give --body or --file, not both".into())),
                    (None, None) => return Err(Usage("the pane’s Markdown is missing (--body TEXT, --file PATH, or --body - for standard input)".into())),
                };
                out["body"] = json!(body);
                for (f, key) in [("--title", "title"), ("--icon", "icon"), ("--folder", "folder")] {
                    if let Some(v) = flag(f) {
                        out[key] = json!(v);
                    }
                }
                match (has("--pinned"), has("--unpinned")) {
                    (true, true) => return Err(Usage("--pinned or --unpinned, not both".into())),
                    (true, false) => out["pinned"] = json!(true),
                    (false, true) => out["pinned"] = json!(false),
                    _ => {}
                }
                if let Some(o) = flag("--order") {
                    out["order"] = json!(o.parse::<f64>().ok().filter(|n| n.is_finite()).ok_or_else(|| Usage(format!("--order {o}: not a number")))?);
                }
                "panes_put"
            }
            Some(which @ ("remove" | "pin" | "unpin")) => {
                known(&["--folder"])?;
                count(3)?;
                out["pane"] = json!(arg(2, "the pane")?);
                if let Some(f) = flag("--folder") {
                    out["folder"] = json!(f);
                }
                match which {
                    "remove" => "panes_remove",
                    "pin" => "panes_pin",
                    _ => {
                        out["pinned"] = json!(false);
                        "panes_pin"
                    }
                }
            }
            Some(other) => return Err(Usage(format!("no command “panes {other}”"))),
            None => return Err(Usage("panes what? (list, put, remove, pin, unpin)".into())),
        },
        Some("blocks") => {
            known(&["--day"])?;
            count(2)?;
            if let Some(p) = words.get(1) {
                out["path"] = json!(p);
            }
            if let Some(d) = flag("--day") {
                out["day"] = json!(d);
            }
            "blocks_get"
        }
        Some("add") => {
            known(&["--title", "--day", "--under-last"])?;
            count(2)?;
            out["text"] = json!(arg(1, "the text")?);
            for (f, key) in [("--title", "title"), ("--day", "day")] {
                if let Some(v) = flag(f) {
                    out[key] = json!(v);
                }
            }
            if has("--under-last") {
                out["under_last"] = json!(true);
            }
            "blocks_add"
        }
        Some("refs") => {
            known(&["--day"])?;
            count(2)?;
            out["path"] = json!(arg(1, "the note")?);
            if let Some(d) = flag("--day") {
                out["day"] = json!(d);
            }
            "refs"
        }
        Some("convert") => {
            known(&[])?;
            count(2)?;
            out["path"] = json!(arg(1, "the note")?);
            "blocks_convert"
        }
        Some("approve") => {
            known(&["--tool-use-id"])?;
            count(3)?;
            out["tool_name"] = json!(arg(1, "the tool’s name")?);
            let input = match words.get(2) {
                Some(i) => serde_json::from_str::<Value>(i).map_err(|e| Usage(format!("the input isn’t JSON: {e}")))?,
                None => json!({}),
            };
            out["input"] = input;
            if let Some(t) = flag("--tool-use-id") {
                out["tool_use_id"] = json!(t);
            }
            "approve"
        }
        Some(other) => return Err(Usage(format!("no command “{other}”"))),
        None => return Err(Usage("which command?".into())),
    };
    Ok((tool.to_string(), out))
}

fn read_stdin() -> Result<String, Usage> {
    let mut stdin = std::io::stdin();
    if stdin.is_terminal() {
        return Err(Usage("--body -: pipe the pane’s Markdown in".into()));
    }
    let mut body = String::new();
    stdin.read_to_string(&mut body).map_err(|e| Usage(format!("standard input: {e}")))?;
    Ok(body)
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.first().map(String::as_str) {
        Some("mcp") if args.len() == 1 => {
            let stdin = std::io::stdin().lock();
            mcp::serve(Env::from_process(), stdin, std::io::stdout());
            return ExitCode::SUCCESS;
        }
        Some("help" | "--help" | "-h") => {
            print!("{HELP}");
            return ExitCode::SUCCESS;
        }
        Some("version" | "--version" | "-V") => {
            println!("{}", json!({ "konijn": VERSION }));
            return ExitCode::SUCCESS;
        }
        _ => {}
    }
    let (tool, input) = match parse(&args) {
        Ok(parsed) => parsed,
        Err(Usage(why)) => {
            eprintln!("konijn: {why}\n\n{HELP}");
            return ExitCode::from(2);
        }
    };
    let env = Env::from_process();
    match tools::call(&env, &tool, &input, &mut |_| {}) {
        Ok(answer) => {
            println!("{}", serde_json::to_string_pretty(&answer).unwrap_or_default());
            ExitCode::SUCCESS
        }
        Err(e) => {
            println!("{}", json!({ "error": { "code": e.code, "message": e.message } }));
            ExitCode::from(1)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parsed(line: &str) -> (String, Value) {
        let args: Vec<String> = line.split(' ').map(String::from).collect();
        parse(&args).unwrap_or_else(|Usage(u)| panic!("{line}: {u}"))
    }

    fn refused(line: &str) -> String {
        let args: Vec<String> = line.split(' ').map(String::from).collect();
        match parse(&args) {
            Err(Usage(u)) => u,
            Ok(p) => panic!("{line} parsed: {p:?}"),
        }
    }

    #[test]
    fn command_lines_become_tool_calls() {
        assert_eq!(parsed("state"), ("ui_state".into(), json!({})));
        assert_eq!(parsed("open job/Spec.md --line 12 --new-tab"), ("ui_open".into(), json!({ "path": "job/Spec.md", "line": 12, "new_tab": true })));
        assert_eq!(parsed("reveal a.md --finder"), ("ui_reveal".into(), json!({ "path": "a.md", "finder": true })));
        assert_eq!(parsed("notify Done --title=Weekly"), ("ui_notify".into(), json!({ "text": "Done", "title": "Weekly" })));
        assert_eq!(parsed("panes list"), ("panes_list".into(), json!({})));
        assert_eq!(
            parsed("panes put Today --body hi --pinned --order 2 --icon sun.max --folder job"),
            ("panes_put".into(), json!({ "name": "Today", "body": "hi", "pinned": true, "order": 2.0, "icon": "sun.max", "folder": "job" }))
        );
        assert_eq!(parsed("panes unpin Today"), ("panes_pin".into(), json!({ "pane": "Today", "pinned": false })));
        assert_eq!(parsed("panes remove job/.konijn/panes/x.md"), ("panes_remove".into(), json!({ "pane": "job/.konijn/panes/x.md" })));
        assert_eq!(
            parsed(r#"approve Bash {"command":"ls"} --tool-use-id t1"#),
            ("approve".into(), json!({ "tool_name": "Bash", "input": { "command": "ls" }, "tool_use_id": "t1" }))
        );
        assert!(refused("dance").contains("no command"));
        assert!(refused("open").contains("missing"));
        assert!(refused("open a.md --line x").contains("not a line number"));
        assert!(refused("state --verbose").contains("unknown option"));
        assert!(refused("panes put Today").contains("Markdown is missing"));
        assert!(refused("panes put Today --body x --pinned --unpinned").contains("not both"));
        assert!(refused("approve Bash {nope").contains("isn’t JSON"));
        assert!(refused("open a b").contains("unexpected"));
    }
}
