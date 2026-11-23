//! `konijn://` links, and `larch://` and `safire://` ones from before the
//! renames (Swift `URLRouter`; spec-app.md §1.5).
//!
//! The routes Swift had were for removed features: plugin handlers
//! (`konijn://plugin/<id>/<path>`) and Reminders tasks
//! (`konijn://task/<blockId>`). They are still recognized, so links in old
//! reminders and notes don't open something else, but do nothing until
//! blocks come to the core.

/// A link the app understands.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Route {
    /// `konijn://task/<blockId>`: a task's line in its note.
    Task(String),
    /// `konijn://plugin/<id>/<path>?<query>`.
    Plugin { id: String, path: String },
}

/// The schemes the app answers to.
pub const SCHEMES: [&str; 3] = ["konijn", "larch", "safire"];

/// The route of `url`, or `None` for links that aren't ours (or malformed).
pub fn parse(url: &str) -> Option<Route> {
    let (scheme, rest) = url.split_once("://")?;
    if !SCHEMES.iter().any(|s| s.eq_ignore_ascii_case(scheme)) {
        return None;
    }
    let rest = rest.split('#').next().unwrap_or("");
    let (rest, _query) = rest.split_once('?').unwrap_or((rest, ""));
    let (host, path) = rest.split_once('/').unwrap_or((rest, ""));
    match host.to_ascii_lowercase().as_str() {
        "task" => block_id(path).map(Route::Task),
        "plugin" => {
            let (id, path) = path.split_once('/').unwrap_or((path, ""));
            let id = crate::paths::percent_decode(id, false);
            if id.is_empty() {
                return None;
            }
            let path = crate::paths::percent_decode(path.trim_matches('/'), true);
            Some(Route::Plugin { id, path })
        }
        _ => None,
    }
}

/// The block id of `konijn://task/<id>`: ASCII letters, digits and `-`,
/// slashes around it trimmed.
pub fn block_id(path: &str) -> Option<String> {
    let id = path.trim_matches('/');
    (!id.is_empty() && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-')).then(|| id.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn task_links_carry_a_block_id() {
        assert_eq!(parse("konijn://task/"), None);
        assert_eq!(parse("konijn://task/k3x9qa//"), Some(Route::Task("k3x9qa".into())));
        assert_eq!(parse("konijn://task/My-Task-1"), Some(Route::Task("My-Task-1".into())));
        assert_eq!(parse("konijn://task/a b"), None);
        assert_eq!(parse("konijn://task/ёж"), None);
        assert_eq!(parse("konijn://task/a/b"), None);
        assert_eq!(parse("konijn://task///"), None);
        assert_eq!(parse("larch://task/abc"), Some(Route::Task("abc".into())));
        assert_eq!(parse("SAFIRE://TASK/abc"), Some(Route::Task("abc".into())));
    }

    #[test]
    fn other_links_are_not_ours() {
        assert_eq!(parse("https://example.com/task/abc"), None);
        assert_eq!(parse("konijn://elsewhere/abc"), None);
        assert_eq!(parse("not a url"), None);
        assert_eq!(
            parse("konijn://plugin/daily-notes/open%20today/?x=1"),
            Some(Route::Plugin { id: "daily-notes".into(), path: "open today".into() })
        );
    }
}
