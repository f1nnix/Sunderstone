use super::*;

/// Cheap enough for a test; the real cost is only the number.
const QUICK: u8 = 4;

fn password(s: &str) -> To {
    To::Password(Secret::from(s))
}

const TEXT: &str = "\n# Дневник\n\nТекст, **жирный** и ```код```.\n---\n- [ ] дело\n";

#[test]
fn a_password_opens_what_it_locked() {
    let (block, _) = lock_at(TEXT, &password("пароль 1"), QUICK).unwrap();
    assert!(block.starts_with("-----BEGIN AGE ENCRYPTED FILE-----\n") && !block.contains("Дневник"));
    assert_eq!(kind(&block), Kind::Password);
    let (text, _) = open(&block, &With::Password("пароль 1".into())).unwrap();
    assert_eq!(text.as_str(), TEXT);
    assert_eq!(open(&block, &With::Password("пароль 2".into())).unwrap_err(), Fail::Wrong);
    assert_eq!(open(&block, &With::Password("".into())).unwrap_err(), Fail::Wrong);
    assert_eq!(open(&block, &With::Keys(vec![new_keys().0])).unwrap_err(), Fail::Wrong);
}

#[test]
fn a_public_key_locks_and_its_other_half_opens() {
    let ((mine, public), (other, _)) = (new_keys(), new_keys());
    let (block, _) = lock(TEXT, &To::Key(public)).unwrap();
    assert_eq!(kind(&block), Kind::Key);
    assert_eq!(open(&block, &With::Keys(vec![other.clone(), mine])).unwrap().0.as_str(), TEXT, "the first that fits");
    assert_eq!(open(&block, &With::Keys(vec![other])).unwrap_err(), Fail::Wrong);
    assert_eq!(open(&block, &With::Keys(vec![])).unwrap_err(), Fail::Wrong);
    assert_eq!(open(&block, &With::Password("x".into())).unwrap_err(), Fail::Wrong);
    assert!(lock(TEXT, &To::Key("age1nothing".into())).is_err());
}

/// What `relock` writes is read by the age crate, not by code of ours.
#[test]
fn an_open_file_is_written_again() {
    let (public, mine) = { let (s, p) = new_keys(); (p, s) };
    for (to, with) in [(password("a"), With::Password("a".into())), (To::Key(public), With::Keys(vec![mine]))] {
        let (first, key) = lock_at("one", &to, QUICK).unwrap();
        // Around the edges of the payload's pieces, and nothing at all.
        for len in [0, 1, 15, CHUNK - 1, CHUNK, CHUNK + 1, 3 * CHUNK, 3 * CHUNK + 7] {
            let text: String = "абвгд efg\n".chars().cycle().scan(0, |n, c| { *n += c.len_utf8(); (*n <= len).then_some(c) }).collect();
            let text = format!("{text}{}", "x".repeat(len - text.len()));
            assert_eq!(text.len(), len);
            let block = relock(&text, &key).unwrap();
            let (back, again) = open(&block, &with).unwrap();
            assert!(back.as_str() == text, "{len} bytes");
            assert_eq!(again, key);
            assert!(open(&block, &With::Key(key.clone())).unwrap().0.as_str() == text);
        }
        assert_ne!(relock("one", &key).unwrap(), relock("one", &key).unwrap(), "never the same twice");
        assert_ne!(relock("one", &key).unwrap(), first);
        // A key opens its own file only.
        let (strange, _) = lock_at("one", &to, QUICK).unwrap();
        assert_eq!(open(&strange, &With::Key(key)).unwrap_err(), Fail::Wrong);
    }
}

const CHUNK: usize = 64 * 1024;

#[test]
fn a_changed_file_is_noticed() {
    let (block, key) = lock_at(&"text ".repeat(100), &password("a"), QUICK).unwrap();
    let lines: Vec<&str> = block.lines().collect();
    let without = |k: usize| lines.iter().enumerate().filter(|(i, _)| *i != k).map(|(_, l)| format!("{l}\n")).collect::<String>();
    for k in [lines.len() - 2, lines.len() - 3] {
        assert_eq!(open(&without(k), &With::Password("a".into())).unwrap_err(), Fail::Damaged, "line {k} is gone");
        assert_eq!(open(&without(k), &With::Key(key.clone())).unwrap_err(), Fail::Damaged);
    }
    assert_eq!(open("", &With::Password("a".into())).unwrap_err(), Fail::Damaged);
    assert_eq!(open("-----BEGIN AGE ENCRYPTED FILE-----\nAAAA\n-----END AGE ENCRYPTED FILE-----", &With::Password("a".into())).unwrap_err(), Fail::Damaged);
}

#[test]
fn a_file_is_found_by_its_shape() {
    let (block, _) = lock_at(TEXT, &password("a"), QUICK).unwrap();
    for front in ["", "---\ntags: [a, b]\nссылка: \"[[Другая]]\"\n---\n", "---\n---\n", "---\na: 1\n...\n"] {
        let file = compose(front, &block);
        let p = parts(&file).unwrap();
        assert_eq!((p.front, p.block), (front, block.trim()));
        assert_eq!(compose(p.front, p.block), file, "written back as it was");
        // As another program may leave it.
        assert_eq!(parts(&format!("{front}\n\n{block}\n\n")).unwrap().block, block.trim());
        assert_eq!(parts(&file.replace("```age", "```")).unwrap().front, front);
    }
    assert_eq!(parts(&compose("---\na: 1\n---", &block)).unwrap().front, "---\na: 1\n---\n");
    let file = compose("", &block);
    for other in [format!("Вот файл:\n\n{file}"), format!("{file}\nи текст\n"), format!("{file}{file}"), format!("{block}{block}"), "---\na: 1\n---\n".into(), String::new(), "```age\n```\n".into()] {
        assert!(parts(&other).is_none(), "{other}");
    }
}

#[test]
fn front_matter_as_the_parser_has_it() {
    assert_eq!(front("---\na: 1\n---\nтекст"), "---\na: 1\n---\n");
    assert_eq!(front("---  \na: 1\n...\nтекст"), "---  \na: 1\n...\n");
    assert_eq!(front("---\na: 1\n---"), "---\na: 1\n---");
    for none in ["", "---", "---\n", "---\na: 1\n", "текст\n---\na: 1\n---\n", "\n---\na: 1\n---\n", "----\na\n---\n"] {
        assert_eq!(front(none), "", "{none:?}");
    }
}

#[test]
fn a_code_is_read_as_people_paste_it() {
    let (secret, public) = new_keys();
    let s = secret.as_str();
    assert!(s.starts_with("AGE-SECRET-KEY-1") && public.starts_with("age1"));
    for typed in [s.to_string(), format!("  {s}\n"), s.to_lowercase(), format!("{} {}", &s[..30], &s[30..])] {
        assert_eq!(code(&typed), Some((secret.clone(), public.clone())), "{typed}");
    }
    let slip = if s.ends_with('Q') { "P" } else { "Q" };
    assert_eq!(code(&format!("{}{slip}", &s[..s.len() - 1])), None);
    assert_eq!((code(""), code(&public)), (None, None));
}

#[test]
fn nothing_secret_is_in_a_log() {
    let (block, key) = lock_at("секретный текст", &password("пароль"), QUICK).unwrap();
    let said = format!("{:?} {:?} {:?} {:?}", password("пароль"), With::Password("пароль".into()), key, open(&block, &With::Key(key.clone())).unwrap());
    assert!(!said.contains("пароль") && !said.contains("секретный"), "{said}");
}

/// The cost of a password is what it's meant to be: felt once, no more.
#[test]
fn a_real_password_takes_a_moment() {
    let (block, key) = lock("текст", &password("a")).unwrap();
    assert!(open(&block, &With::Password("a".into())).is_ok());
    let start = std::time::Instant::now();
    let big = "x".repeat(700_000);
    let block = relock(&big, &key).unwrap();
    assert!(open(&block, &With::Key(key)).unwrap().0.as_str() == big);
    assert!(start.elapsed().as_millis() < 500, "a large note is saved at once: {:?}", start.elapsed());
}
