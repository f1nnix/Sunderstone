//! Panes without the app: the same operations as the app's (`panes_list`,
//! `panes_put`, `panes_remove`, `panes_pin`), done on the vault's files.
//! The app, when it runs later (or now, on another vault), finds them.

use std::path::Path;

use konijn_app::bridge::{compose_pane, pane_name, pane_path, pane_props};
use konijn_app::panes::{self, DIR};
use konijn_app::paths::{self, file_name, has_hidden_component, stem};
use serde_json::{Value, json};

use crate::tools::ToolError;

fn text<'a>(args: &'a Value, key: &str) -> Option<&'a str> {
    args.get(key).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty())
}

fn invalid(message: impl Into<String>) -> ToolError {
    ToolError::invalid(message)
}

fn failed(message: impl Into<String>) -> ToolError {
    ToolError::failed(message)
}

fn root_of(vault: &Path) -> Result<String, ToolError> {
    let root = vault.to_str().ok_or_else(|| failed("the vault’s path isn’t UTF-8"))?;
    Ok(root.trim_end_matches('/').to_string())
}

/// A vault folder (`""`: the vault) from what a caller said.
fn folder_rel(root: &str, folder: Option<&str>) -> Result<String, ToolError> {
    let Some(f) = folder else { return Ok(String::new()) };
    match paths::to_rel(root, f) {
        Some(rel) if rel.is_empty() => Ok(rel),
        Some(rel) if !has_hidden_component(&rel) && Path::new(&paths::join(root, &rel)).is_dir() => Ok(rel),
        _ => Err(invalid(format!("There’s no folder “{f}” in the vault"))),
    }
}

/// A pane file of the vault: its path and what it says.
struct Found {
    rel: String,
    text: String,
}

/// Every pane file of the vault, by path.
fn all(root: &str) -> Result<Vec<Found>, ToolError> {
    let entries = konijn_runtime::disk::scan_panes(Path::new(root)).map_err(|e| failed(format!("{root}: {e}")))?;
    let mut found: Vec<Found> = entries
        .into_iter()
        .filter(|e| panes::scope_of(&e.rel).is_some())
        .filter_map(|e| {
            let text = std::fs::read_to_string(paths::join(root, &e.rel)).ok()?;
            Some(Found { rel: e.rel, text })
        })
        .collect();
    found.sort_by(|a, b| a.rel.cmp(&b.rel));
    Ok(found)
}

fn pane_json(root: &str, rel: &str, text: &str) -> Value {
    let meta = panes::meta(rel, text);
    json!({
        "path": rel,
        "abs_path": paths::join(root, rel),
        "name": stem(file_name(rel)),
        "folder": panes::scope_of(rel).unwrap_or(""),
        "title": meta.title,
        "pinned": meta.pinned,
        "order": meta.order,
        "icon": meta.icon,
    })
}

pub fn list(vault: &Path) -> Result<Value, ToolError> {
    let root = root_of(vault)?;
    let panes: Vec<Value> = all(&root)?.iter().map(|f| pane_json(&root, &f.rel, &f.text)).collect();
    Ok(json!({ "panes": panes }))
}

/// The pane `args` names (`pane`: a name or a path; `folder`).
fn find(root: &str, args: &Value) -> Result<String, ToolError> {
    let said = text(args, "pane").or_else(|| text(args, "path")).or_else(|| text(args, "name"));
    let said = said.ok_or_else(|| invalid("“pane” is missing (a pane’s name or the path of its file)"))?;
    if said.contains('/') {
        return match paths::to_rel(root, said) {
            Some(rel) if panes::scope_of(&rel).is_some() => Ok(rel),
            _ => Err(invalid(format!("“{said}” isn’t a pane file of the vault (<folder>/{DIR}/<name>.md)"))),
        };
    }
    let name = pane_name(said).map_err(invalid)?;
    if let Some(folder) = text(args, "folder") {
        return Ok(pane_path(&folder_rel(root, Some(folder))?, &name));
    }
    let found: Vec<String> = all(root)?.into_iter().map(|f| f.rel).filter(|rel| stem(file_name(rel)) == name).collect();
    match found.as_slice() {
        [] => Ok(pane_path("", &name)),
        [one] => Ok(one.clone()),
        many => match many.iter().find(|p| panes::scope_of(p) == Some("")) {
            Some(top) => Ok(top.clone()),
            None => Err(invalid(format!("Several panes are called “{name}” ({}): say which folder", many.join(", ")))),
        },
    }
}

fn read(abs: &str) -> Result<Option<String>, ToolError> {
    match std::fs::read(abs) {
        Ok(bytes) => {
            let (text, _, lossy) = konijn_runtime::disk::decode(&bytes);
            if lossy {
                return Err(failed(format!("“{abs}” isn’t UTF-8 text, so it can’t be changed")));
            }
            Ok(Some(text))
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(failed(format!("{abs}: {e}"))),
    }
}

fn write(abs: &str, text: &str) -> Result<(), ToolError> {
    konijn_runtime::disk::put(Path::new(abs), text).map(|_| ()).map_err(|e| failed(format!("{abs}: {}", konijn_runtime::disk::describe(&e))))
}

pub fn put(vault: &Path, args: &Value) -> Result<Value, ToolError> {
    let root = root_of(vault)?;
    let name = pane_name(text(args, "name").ok_or_else(|| invalid("“name” is missing"))?).map_err(invalid)?;
    let Some(body) = args.get("body").and_then(Value::as_str) else { return Err(invalid("“body” is missing (the pane’s Markdown)")) };
    let props = pane_props(args).map_err(invalid)?;
    let rel = pane_path(&folder_rel(&root, text(args, "folder"))?, &name);
    let abs = paths::join(&root, &rel);
    let existing = read(&abs)?;
    let new = compose_pane(existing.as_deref(), Some(body), &props).unwrap_or_default();
    let changed = existing.as_deref() != Some(new.as_str());
    if changed {
        write(&abs, &new)?;
    }
    Ok(json!({ "path": rel, "abs_path": abs, "created": existing.is_none(), "changed": changed }))
}

pub fn remove(vault: &Path, args: &Value, use_trash: bool) -> Result<Value, ToolError> {
    let root = root_of(vault)?;
    let rel = find(&root, args)?;
    let abs = paths::join(&root, &rel);
    if !Path::new(&abs).is_file() {
        return Err(failed(format!("There’s no pane “{rel}”")));
    }
    let removed = if use_trash { konijn_runtime::disk::trash(Path::new(&abs)) } else { std::fs::remove_file(&abs) };
    removed.map_err(|e| failed(format!("Couldn’t move to the Trash: {}", konijn_runtime::disk::describe(&e))))?;
    Ok(json!({ "path": rel, "abs_path": abs, "removed": true }))
}

pub fn pin(vault: &Path, args: &Value) -> Result<Value, ToolError> {
    let root = root_of(vault)?;
    let rel = find(&root, args)?;
    let pinned = match args.get("pinned") {
        None | Some(Value::Null) => true,
        Some(Value::Bool(b)) => *b,
        Some(_) => return Err(invalid("“pinned” must be true or false")),
    };
    let abs = paths::join(&root, &rel);
    let existing = read(&abs)?.ok_or_else(|| failed(format!("There’s no pane “{rel}”")))?;
    let meta = panes::meta(&rel, &existing);
    let mut props = vec![("pinned".to_string(), pinned.to_string())];
    // Pinned last, as the app does.
    if pinned && !meta.pinned && meta.order.is_none() {
        let last = all(&root)?.iter().map(|f| panes::meta(&f.rel, &f.text)).filter(|m| m.pinned).filter_map(|m| m.order).fold(0.0, f64::max);
        props.push(("order".to_string(), format!("{}", (last.floor() + 1.0) as i64)));
    }
    let new = compose_pane(Some(&existing), None, &props).unwrap_or_default();
    if new != existing {
        write(&abs, &new)?;
    }
    Ok(json!({ "path": rel, "abs_path": abs, "pinned": pinned }))
}
