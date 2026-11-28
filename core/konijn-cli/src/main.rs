//! `konijn`: the command line of Konijn (`konijn_api::cli` reads it; `konijn
//! help` lists the commands). An operation prints its answer as JSON (or,
//! with `--plain`, its main field) and exits 0, or prints
//! `{"error":{"code":…,"message":…}}` and exits 1; a command line that
//! isn't one prints why and help to standard error and exits 2.

use std::io::{IsTerminal, Read};
use std::process::ExitCode;
use std::sync::Arc;

use konijn_api::cli::{self, Command, Parsed, TextFrom};
use konijn_api::mcp::{self, Cancel, Caller};
use konijn_cli::VERSION;
use konijn_cli::call::AppCaller;
use serde_json::{Value, json};

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match cli::parse(&args) {
        Ok(Command::Help(topic)) => match cli::help(topic.as_deref()) {
            Some(text) => {
                print!("{text}");
                ExitCode::SUCCESS
            }
            None => usage(&format!("no group “{}”", topic.unwrap_or_default()), None),
        },
        Ok(Command::Version) => {
            println!("{}", json!({ "konijn": VERSION }));
            ExitCode::SUCCESS
        }
        Ok(Command::Mcp) => {
            mcp::serve_lines(Arc::new(AppCaller::from_process()), mcp::all, std::io::stdin().lock(), std::io::stdout());
            ExitCode::SUCCESS
        }
        Ok(Command::Op(parsed)) => run(parsed),
        Err(u) => usage(&u.message, u.group),
    }
}

fn usage(message: &str, group: Option<&str>) -> ExitCode {
    let help = cli::help(group).or_else(|| cli::help(None)).unwrap_or_default();
    eprintln!("konijn: {message}\n\n{help}");
    ExitCode::from(2)
}

/// A text parameter's text, from a file or standard input.
fn read_text(from: &TextFrom) -> Result<String, String> {
    match from {
        TextFrom::File(path) => std::fs::read_to_string(path).map_err(|e| format!("{path}: {e}")),
        TextFrom::Stdin => {
            let mut stdin = std::io::stdin();
            if stdin.is_terminal() {
                return Err("“-” reads standard input: pipe the text in".into());
            }
            let mut text = String::new();
            stdin.read_to_string(&mut text).map_err(|e| format!("standard input: {e}"))?;
            Ok(text)
        }
    }
}

fn run(parsed: Parsed) -> ExitCode {
    let Parsed { op, mut params, text, plain } = parsed;
    if let Some(t) = text {
        match read_text(&t.from) {
            Ok(text) => {
                params.insert(t.param.into(), json!(text));
            }
            Err(why) => return usage(&format!("{}: {why}", op.name.replace('.', " ")), Some(op.group())),
        }
    }
    match AppCaller::from_process().call(op.name, Value::Object(params), &Cancel::new()) {
        Ok(answer) => {
            match op.plain.filter(|_| plain) {
                Some(field) => print!("{}", cli::plain_text(&answer, field)),
                None => println!("{}", serde_json::to_string_pretty(&answer).unwrap_or_default()),
            }
            ExitCode::SUCCESS
        }
        Err(e) => {
            println!("{}", e.to_json());
            ExitCode::from(1)
        }
    }
}
