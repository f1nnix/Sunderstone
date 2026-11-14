//! Blocks run by the real engine on a small vault.

use std::path::{Path, PathBuf};

use super::engine::run_once;
use super::{Lang, Node, Output};

fn vault(name: &str, files: &[(&str, &str)]) -> PathBuf {
    let root = std::env::temp_dir().join(format!("safire-dataview-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    for (path, text) in files {
        let p = root.join(path);
        std::fs::create_dir_all(p.parent().unwrap()).unwrap();
        std::fs::write(&p, text).unwrap();
    }
    root
}

fn js(root: &Path, note: &str, source: &str) -> Output {
    run_once(root, note, Lang::Js, source)
}

fn query(root: &Path, note: &str, source: &str) -> Output {
    run_once(root, note, Lang::Query, source)
}

/// The Markdown of every part of a rich text, joined.
fn md(r: &super::Rich) -> String {
    r.iter().map(|p| if p.line { format!("\n{}", p.md) } else { p.md.clone() }).collect()
}

fn paragraphs(out: &Output) -> Vec<String> {
    out.nodes
        .iter()
        .map(|n| match n {
            Node::Paragraph { text } | Node::Header { text, .. } => md(text),
            Node::Error { message } => format!("ERROR {message}"),
            other => format!("{other:?}"),
        })
        .collect()
}

fn sample(name: &str) -> PathBuf {
    vault(
        name,
        &[
            ("daily/2026-11-14/2026-11-14.md", "# Day\n\n```dataviewjs\nawait dv.view(\"scripts/views/day-blocks\")\n```\n"),
            ("daily/2026-11-14/Call the bank.md", "---\ntags:\n  - money\n  - job/contoso\n---\n\n- [ ] Call [[Bank]] ⏳ 2026-11-14 ^k3x9qa\n- [x] Pay rent ✅ 2026-11-13\n  - [ ] Sub task\n\nmood:: fine\n"),
            ("daily/2026-11-14/Notes.md", "---\ntags:\n---\n\n## Idea\nSome **text** with #idea and [[Call the bank]].\nRating:: 9\n"),
            ("reading/Book.md", "---\nadded: 2026-10-15\nread: false\n---\n# Book\n"),
            ("reading/Old.md", "---\nadded: 2026-09-01\nread: true\n---\n"),
            ("Project.md", "---\nactive: true\n---\n"),
            ("Bank.md", ""),
            ("scripts/bad.js", "const a = 1;\nnull.x;\n"),
            ("scripts/views/day-blocks.js", "const cur = dv.current().file;\nconst pages = dv.pages(`\"${cur.folder}\"`).where(p => p.file.path !== cur.path).sort(p => p.file.name, 'asc');\nconst rows = [];\nfor (const p of pages) {\n  const t = await dv.app.vault.cachedRead(dv.app.vault.getAbstractFileByPath(p.file.path));\n  rows.push([`[[${p.file.path}|${p.file.name}]]` + `<span class=\"day-preview\">${t.split('\\n').filter(Boolean).length} lines</span>`, [...p.file.tags].join(' ')]);\n}\nif (rows.length) dv.table(['Блок', 'Теги'], rows);\n"),
        ],
    )
}

#[test]
fn renders_the_day_blocks_view() {
    let root = sample("day");
    let out = js(&root, "daily/2026-11-14/2026-11-14.md", "await dv.view(\"scripts/views/day-blocks\")");
    let [Node::Table { headers, rows }] = out.nodes.as_slice() else { panic!("{out:?}") };
    assert_eq!(headers.iter().map(md).collect::<Vec<_>>(), ["Блок", "Теги"]);
    assert_eq!(rows.len(), 2);
    let first = &rows[0][0];
    assert_eq!(first[0].md, "[[daily/2026-11-14/Call the bank.md|Call the bank]]");
    assert!(first[1].quiet && first[1].line, "{first:?}");
    assert_eq!(first[1].md, "9 lines");
    assert_eq!(md(&rows[0][1]), "#money #job #job/contoso");
    let _ = std::fs::remove_dir_all(root);
}

#[test]
fn queries_like_dataview() {
    let root = sample("query");
    let note = "daily/2026-11-14/2026-11-14.md";
    let out = query(&root, note, "TABLE WITHOUT ID file.link AS \"Почитать\", added AS \"Лежит с\"\nFROM \"reading\"\nWHERE !read\nSORT added ASC\nLIMIT 5");
    let [Node::Table { headers, rows }] = out.nodes.as_slice() else { panic!("{out:?}") };
    assert_eq!(headers.iter().map(md).collect::<Vec<_>>(), ["Почитать", "Лежит с"]);
    assert_eq!(rows.len(), 1);
    assert_eq!(md(&rows[0][0]), "[[reading/Book.md|Book]]");
    assert_eq!(md(&rows[0][1]), "15 Oct");
    let out = query(&root, note, "TABLE WITHOUT ID file.link AS \"Документ\", file.folder AS \"Где\"\nWHERE active\nSORT file.mtime DESC");
    let [Node::Table { rows, .. }] = out.nodes.as_slice() else { panic!("{out:?}") };
    assert_eq!(md(&rows[0][0]), "[[Project.md|Project]]");
    assert_eq!(md(&rows[0][1]), "");
    let out = query(&root, note, "LIST FROM #idea");
    let [Node::List { items, .. }] = out.nodes.as_slice() else { panic!("{out:?}") };
    assert_eq!(md(&items[0].text), "[[daily/2026-11-14/Notes.md|Notes]]");
    let out = query(&root, note, "TABLE rating, length(file.tasks) AS Tasks FROM \"daily\" WHERE file.folder = this.file.folder AND file.name != this.file.name SORT file.name");
    let [Node::Table { headers, rows }] = out.nodes.as_slice() else { panic!("{out:?}") };
    assert_eq!(headers.iter().map(md).collect::<Vec<_>>(), ["File", "rating", "Tasks"]);
    assert_eq!(rows.iter().map(|r| md(&r[2])).collect::<Vec<_>>(), ["3", "0"]);
    assert_eq!(md(&rows[1][1]), "9");
    let out = query(&root, note, "TASK FROM \"daily\" WHERE !completed");
    let [Node::Tasks { groups }] = out.nodes.as_slice() else { panic!("{out:?}") };
    assert_eq!(groups.len(), 1);
    // The open sub task shows under its (done) parent? No: the parent isn't listed, so it's a root.
    assert_eq!(groups[0].items.iter().map(|t| t.text.as_str()).collect::<Vec<_>>(), ["Call [[Bank]] ⏳ 2026-11-14", "Sub task"]);
    assert_eq!(groups[0].items[0].raw, "- [ ] Call [[Bank]] ⏳ 2026-11-14 ^k3x9qa");
    assert_eq!(groups[0].items[0].line, 6);
    let out = query(&root, note, "LIST length(rows) FROM \"reading\" GROUP BY read");
    let [Node::List { items, .. }] = out.nodes.as_slice() else { panic!("{out:?}") };
    assert_eq!(items.iter().map(|i| md(&i.text)).collect::<Vec<_>>(), ["false: 1", "true: 1"]);
    let out = query(&root, note, "LIST FROM \"reading\" GROUP BY read");
    let [Node::List { items, .. }] = out.nodes.as_slice() else { panic!("{out:?}") };
    assert_eq!(md(&items[1].children[0].text), "[[reading/Old.md|Old]]");
    let out = query(&root, note, "TABLE WITHOUT ID t AS Tag FROM \"daily\" FLATTEN file.etags AS t SORT t DESC");
    let [Node::Table { rows, .. }] = out.nodes.as_slice() else { panic!("{out:?}") };
    assert_eq!(rows.iter().map(|r| md(&r[0])).collect::<Vec<_>>(), ["#money", "#job/contoso", "#idea"]);
    let out = query(&root, note, "LIST added FROM \"reading\" SORT added DESC");
    let [Node::List { items, .. }] = out.nodes.as_slice() else { panic!("{out:?}") };
    assert_eq!(md(&items[0].text), "[[reading/Book.md|Book]]: 15 Oct");
    let out = query(&root, note, "TABLE WHERE file.name = \"Nothing\"");
    assert_eq!(out.nodes, vec![Node::Empty { what: "table".into() }]);
    let out = query(&root, note, "TABLE x FROM WHERE");
    assert!(matches!(out.nodes.as_slice(), [Node::Error { .. }]), "{out:?}");
    let _ = std::fs::remove_dir_all(root);
}

#[test]
fn runs_dataviewjs() {
    let root = sample("js");
    let note = "daily/2026-11-14/Call the bank.md";
    let out = js(
        &root,
        note,
        r##"
        const p = dv.current();
        dv.header(2, p.file.name);
        dv.paragraph(`mood ${p.mood}, tasks ${p.file.tasks.length}, done ${p.file.tasks.where(t => t.completed).length}`);
        dv.paragraph(`inlinks ${p.file.inlinks.map(l => l.fileName()).join()}`);
        dv.paragraph(`tags ${dv.pages("#job").file.name.join()}`);
        const d = dv.date("2026-11-14").plus({ days: 3 });
        dv.span(d.toFormat("yyyy-MM-dd EEE") + " " + d.weekday + " " + dv.luxon.Duration.fromObject({ hours: 36 }).as("days"));
        dv.span(` ${dv.pages('"reading"').sort(p => p.added, "desc").map(p => p.file.name).join("|")}`);
        dv.list(dv.pages('"reading"').file.link);
        dv.taskList(p.file.tasks.where(t => !t.completed), false);
        await new Promise(r => setTimeout(r, 20));
        dv.paragraph(moment("2026-11-14", "YYYY-MM-DD").add(1, "day").format("D MMMM YYYY dddd"));
        "##,
    );
    let texts = paragraphs(&out);
    assert_eq!(texts[0], "Call the bank");
    assert_eq!(texts[1], "mood fine, tasks 3, done 1");
    assert_eq!(texts[2], "inlinks Notes");
    assert_eq!(texts[3], "tags Call the bank");
    assert_eq!(texts[4], "2026-11-17 Tue 2 1.5 Book|Old");
    assert!(matches!(&out.nodes[5], Node::List { items, .. } if items.len() == 2), "{:?}", out.nodes[5]);
    let Node::Tasks { groups } = &out.nodes[6] else { panic!("{:?}", out.nodes[6]) };
    assert_eq!(groups[0].items.len(), 2);
    assert_eq!(texts[7], "15 November 2026 Sunday");
    let _ = std::fs::remove_dir_all(root);
}

#[test]
fn errors_show_in_the_block() {
    let root = sample("errors");
    let note = "Bank.md";
    let out = js(&root, note, "dv.paragraph('before');\nconst x = 1;\nmissing.call();");
    let texts = paragraphs(&out);
    assert_eq!(texts[0], "before");
    assert_eq!(texts[1], "ERROR ReferenceError: Can't find variable: missing (line 3)");
    let out = js(&root, note, "await dv.view('scripts/bad')");
    assert_eq!(paragraphs(&out), ["ERROR TypeError: null is not an object (evaluating 'null.x') (scripts/bad.js, line 2)"]);
    let out = js(&root, note, "await dv.view('nope')");
    assert!(paragraphs(&out)[0].contains("custom view not found for 'nope.js' or 'nope/view.js'"), "{out:?}");
    let out = js(&root, note, "while (true) {}");
    assert!(paragraphs(&out)[0].contains("Stopped"), "{out:?}");
    // The context still works after that.
    let out = js(&root, note, "dv.paragraph(dv.current().file.name)");
    assert_eq!(paragraphs(&out), ["Bank"]);
    let out = js(&root, note, "this is not javascript");
    assert!(paragraphs(&out)[0].starts_with("ERROR SyntaxError"), "{out:?}");
    let _ = std::fs::remove_dir_all(root);
}

/// Every Dataview block of a real vault, run and summed up:
/// `SAFIRE_DATAVIEW_VAULT=/path/to/vault cargo test vault_blocks -- --ignored --nocapture`.
#[test]
#[ignore]
fn vault_blocks() {
    let Some(root) = std::env::var_os("SAFIRE_DATAVIEW_VAULT").map(PathBuf::from) else { return };
    let mut notes = Vec::new();
    let mut stack = vec![root.clone()];
    while let Some(dir) = stack.pop() {
        for e in std::fs::read_dir(&dir).unwrap().flatten() {
            let p = e.path();
            if e.file_name().to_string_lossy().starts_with('.') {
                continue;
            }
            if p.is_dir() {
                stack.push(p);
            } else if p.extension().is_some_and(|x| x == "md") {
                notes.push(p);
            }
        }
    }
    notes.sort();
    let (tx, mut rx) = futures::channel::mpsc::unbounded();
    let engine = super::engine::spawn(tx);
    engine.send(super::engine::ToEngine::Vault { root: Some(root.clone()), locale: "en-US".into() }).unwrap();
    let mut id = 0;
    for note in notes {
        let text = std::fs::read_to_string(&note).unwrap_or_default();
        let doc = safire_markdown::parse(&text);
        for b in &doc.blocks {
            let safire_markdown::BlockKind::Code { lang, .. } = &b.kind else { continue };
            let Some(l) = Lang::of(lang) else { continue };
            let source: Vec<&str> = (b.lines.start + 1..b.lines.end.saturating_sub(1)).map(|i| &text[doc.lines[i].range.clone()]).collect();
            id += 1;
            let started = std::time::Instant::now();
            let rel = note.strip_prefix(&root).unwrap().to_string_lossy().to_string();
            engine.send(super::engine::ToEngine::Run(super::engine::Job { id, path: rel.clone(), lang: l, source: source.join("\n") })).unwrap();
            use futures::StreamExt as _;
            let super::engine::FromEngine::Done { output, .. } = futures::executor::block_on(rx.next()).unwrap();
            let summary: Vec<String> = output
                .nodes
                .iter()
                .map(|n| match n {
                    Node::Table { rows, .. } => format!("table {} rows; first: {}", rows.len(), rows.first().map(|r| r.iter().map(md).collect::<Vec<_>>().join(" | ")).unwrap_or_default()),
                    Node::Error { message } => format!("ERROR {message}"),
                    Node::Empty { what } => format!("empty {what}"),
                    other => format!("{other:?}").chars().take(120).collect(),
                })
                .collect();
            println!("{rel} [{lang}] {:.1} ms: {}", started.elapsed().as_secs_f64() * 1000., summary.join(" ; "));
        }
    }
}
