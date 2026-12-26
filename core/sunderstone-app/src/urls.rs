//! `sunderstone://` links (Swift `URLRouter`; spec-app.md §1.5).
//!
//! Daily notes (a built-in plugin): `sunderstone://daily/today[?day=YYYY-MM-DD]`,
//! `…/new-block`, and the old plugin's links
//! (`sunderstone://plugin/daily-notes/<action>`), which it answers too.
//!
//! Panes' action links: `sunderstone://open?path=<note>[&line=<n>]` opens a
//! note (vault-relative or absolute, `.md` optional) with the caret at the
//! start of line `n` (1-based); `sunderstone://agent?skill=…&prompt=…` starts
//! an agent run in the active note's folder ([`crate::agents`]).
//!
//! The other routes Swift had were for removed features: other plugins'
//! handlers (`sunderstone://plugin/<id>/<path>`) and Reminders tasks
//! (`sunderstone://task/<blockId>`). They are still recognized, so links in old
//! reminders and notes don't open something else, but do nothing.

/// A link the app understands.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Route {
    /// `sunderstone://task/<blockId>`: a task's line in its note.
    Task(String),
    /// `sunderstone://plugin/<id>/<path>?<query>`.
    Plugin { id: String, path: String },
    /// `sunderstone://daily/<action>?day=…`: `today`, `new-block` (the Daily Notes plugin's).
    Daily { action: String, day: Option<String> },
    /// `sunderstone://open?path=…&line=…`: a note, at a line (1-based).
    Open { path: String, line: Option<u32> },
    /// `sunderstone://agent?skill=…&prompt=…`: run an agent.
    Agent { skill: Option<String>, prompt: Option<String> },
}

/// The scheme the app answers to.
pub const SCHEME: &str = "sunderstone";

/// The route of `url`, or `None` for links that aren't ours (or malformed).
pub fn parse(url: &str) -> Option<Route> {
    let (scheme, rest) = url.split_once("://")?;
    if !SCHEME.eq_ignore_ascii_case(scheme) {
        return None;
    }
    let rest = rest.split('#').next().unwrap_or("");
    let (rest, query) = rest.split_once('?').unwrap_or((rest, ""));
    let (host, path) = rest.split_once('/').unwrap_or((rest, ""));
    match host.to_ascii_lowercase().as_str() {
        "task" => block_id(path).map(Route::Task),
        "daily" => {
            let action = crate::paths::percent_decode(path.trim_matches('/'), true);
            (!action.is_empty()).then(|| Route::Daily { action, day: query_value(query, "day") })
        }
        "open" => {
            let path = query_value(query, "path").filter(|p| !p.trim().is_empty())?;
            let line = query_value(query, "line").and_then(|l| l.trim().parse::<u32>().ok()).filter(|l| *l > 0);
            Some(Route::Open { path, line })
        }
        "agent" => Some(Route::Agent {
            skill: query_value(query, "skill").filter(|s| !s.is_empty()),
            prompt: query_value(query, "prompt").filter(|s| !s.is_empty()),
        }),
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

/// The value of `key` in a link's query (`?day=2026-11-20`), decoded.
pub fn query(url: &str, key: &str) -> Option<String> {
    let rest = url.split('#').next().unwrap_or("");
    query_value(rest.split_once('?')?.1, key)
}

fn query_value(query: &str, key: &str) -> Option<String> {
    query.split('&').find_map(|pair| {
        let (k, v) = pair.split_once('=').unwrap_or((pair, ""));
        (crate::paths::percent_decode(k, true) == key).then(|| crate::paths::percent_decode(v, true))
    })
}

/// The block id of `sunderstone://task/<id>`: ASCII letters, digits and `-`,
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
        assert_eq!(parse("sunderstone://task/"), None);
        assert_eq!(parse("sunderstone://task/k3x9qa//"), Some(Route::Task("k3x9qa".into())));
        assert_eq!(parse("sunderstone://task/My-Task-1"), Some(Route::Task("My-Task-1".into())));
        assert_eq!(parse("sunderstone://task/a b"), None);
        assert_eq!(parse("sunderstone://task/ёж"), None);
        assert_eq!(parse("sunderstone://task/a/b"), None);
        assert_eq!(parse("sunderstone://task///"), None);
        assert_eq!(parse("Sunderstone://task/abc"), Some(Route::Task("abc".into())));
        assert_eq!(parse("SUNDERSTONE://TASK/abc"), Some(Route::Task("abc".into())));
    }

    #[test]
    fn other_links_are_not_ours() {
        assert_eq!(parse("https://example.com/task/abc"), None);
        assert_eq!(parse("sunderstone://elsewhere/abc"), None);
        assert_eq!(parse("not a url"), None);
        assert_eq!(
            parse("sunderstone://plugin/daily-notes/open%20today/?x=1"),
            Some(Route::Plugin { id: "daily-notes".into(), path: "open today".into() })
        );
    }

    #[test]
    fn daily_links_carry_an_action_and_a_day() {
        assert_eq!(parse("sunderstone://daily/today?day=2026-11-20"), Some(Route::Daily { action: "today".into(), day: Some("2026-11-20".into()) }));
        assert_eq!(parse("sunderstone://daily/new-block/"), Some(Route::Daily { action: "new-block".into(), day: None }));
        assert_eq!(parse("sunderstone://Daily/today#x"), Some(Route::Daily { action: "today".into(), day: None }));
        assert_eq!(parse("sunderstone://daily/"), None);
        assert_eq!(query("sunderstone://plugin/daily-notes/today?x=1&day=2001-02-03#top", "day").as_deref(), Some("2001-02-03"));
        assert_eq!(query("sunderstone://plugin/daily-notes/today", "day"), None);
        assert_eq!(query("sunderstone://daily/today?day", "day").as_deref(), Some(""));
    }

    #[test]
    fn pane_action_links() {
        assert_eq!(
            parse("sunderstone://open?path=job%2FProject%20X.md&line=12"),
            Some(Route::Open { path: "job/Project X.md".into(), line: Some(12) })
        );
        assert_eq!(parse("sunderstone://open/?path=a+b&line=0"), Some(Route::Open { path: "a b".into(), line: None }));
        assert_eq!(parse("sunderstone://open?line=3"), None);
        assert_eq!(parse("sunderstone://open?path=%20"), None);
        assert_eq!(
            parse("sunderstone://agent?skill=day-picture&prompt=Rebuild%20it"),
            Some(Route::Agent { skill: Some("day-picture".into()), prompt: Some("Rebuild it".into()) })
        );
        assert_eq!(parse("sunderstone://agent"), Some(Route::Agent { skill: None, prompt: None }));
    }
}
