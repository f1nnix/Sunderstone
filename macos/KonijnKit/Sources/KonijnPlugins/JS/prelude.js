// The `konijn` module and the globals every plugin gets, built on a few
// native functions of the plugin host (Host.swift, `installNatives`):
//
//   native.call(method, json)       synchronous: reads Konijn's mirrored state
//   native.send(method, json, id)   asynchronous: Konijn answers with receive("reply")
//   native.log(level, text)         the plugin's log
//   native.timer(id, ms)            receive("timer", { id }) after `ms`
//
// The host calls the function this script evaluates to with `receive(kind,
// payload)` for replies, events, commands, links, timers and unloading.
// Keep it in step with docs/plugins-guide.md, the API's description.
(function (native) {
  "use strict";

  const API_VERSION = "1.0";
  const encode = (v) => JSON.stringify(v === undefined ? null : v);

  class PermissionError extends Error {
    constructor(permission) {
      super(`This needs the "${permission}" permission in manifest.json`);
      this.name = "PermissionError";
      this.permission = permission;
    }
  }

  function rethrow(e) {
    if (e && typeof e === "object" && e.permission) throw new PermissionError(e.permission);
    throw e;
  }

  function call(method, args) {
    let r;
    try {
      r = native.call(method, encode(args));
    } catch (e) {
      rethrow(e);
    }
    return r;
  }

  // -- Asynchronous calls --------------------------------------------------

  let nextCall = 1;
  const pending = new Map();

  function send(method, args) {
    const id = nextCall++;
    return new Promise((resolve, reject) => {
      pending.set(id, { resolve, reject });
      native.send(method, encode(args), id);
    });
  }

  function post(method, args) {
    native.send(method, encode(args), 0);
  }

  function notYet(what) {
    return () => {
      throw new Error(`${what} is not available in this version of Konijn yet`);
    };
  }

  // -- Logging -------------------------------------------------------------

  function show(v) {
    if (typeof v === "string") return v;
    if (v instanceof Error) return v.stack ? `${v.name}: ${v.message}\n${v.stack}` : `${v.name}: ${v.message}`;
    if (v === undefined) return "undefined";
    if (typeof v === "function") return `[Function ${v.name || "anonymous"}]`;
    try {
      return JSON.stringify(v);
    } catch (_) {
      return String(v);
    }
  }

  const log = (level) => (...values) => native.log(level, values.map(show).join(" "));
  const console = { log: log("log"), info: log("info"), warn: log("warn"), error: log("error"), debug: log("log") };

  /** Report an error from plugin code: the log, and a notice. */
  function report(error, where) {
    console.error(where ? `${where}:` : "Error:", error);
    post("ui.error", { message: error && error.message ? error.message : String(error) });
  }

  // -- Timers --------------------------------------------------------------

  let nextTimer = 1;
  const timers = new Map();

  function setTimer(callback, ms, repeat) {
    if (typeof callback !== "function") throw new TypeError("callback must be a function");
    const id = nextTimer++;
    const delay = Math.max(0, Number(ms) || 0);
    timers.set(id, { callback, delay, repeat });
    native.timer(id, delay);
    return id;
  }

  function clearTimer(id) {
    timers.delete(id);
  }

  function fireTimer(id) {
    const t = timers.get(id);
    if (!t) return;
    if (t.repeat) native.timer(id, Math.max(1, t.delay));
    else timers.delete(id);
    try {
      t.callback();
    } catch (e) {
      report(e, "Timer");
    }
  }

  // -- Events --------------------------------------------------------------

  const listeners = new Map();
  const watchingVault = { on: false };

  function on(name, handler) {
    if (typeof handler !== "function") throw new TypeError("handler must be a function");
    if (!listeners.has(name)) listeners.set(name, new Set());
    listeners.get(name).add(handler);
    if (!watchingVault.on && (name.startsWith("vault:") || name.startsWith("metadata:"))) {
      watchingVault.on = true;
      call("events.watchVault", {});
    }
    return { dispose: () => listeners.get(name) && listeners.get(name).delete(handler) };
  }

  function emit(name, args) {
    const set = listeners.get(name);
    if (!set) return;
    for (const handler of [...set]) {
      try {
        const r = handler(...args);
        if (r && typeof r.then === "function") r.then(undefined, (e) => report(e, name));
      } catch (e) {
        report(e, name);
      }
    }
  }

  // -- Text positions (UTF-16, like JavaScript strings) ---------------------

  function lineStarts(text) {
    const starts = [0];
    for (let i = 0; i < text.length; i++) if (text.charCodeAt(i) === 10) starts.push(i + 1);
    return starts;
  }

  // A position inside a character (between the halves of an emoji) rounds
  // up to the next one, as `workspace.open`'s `select` does.
  function offsetAt(text, starts, pos) {
    const line = Math.max(0, Math.min(pos.line, starts.length - 1));
    const end = line + 1 < starts.length ? starts[line + 1] - 1 : text.length;
    let o = Math.min(starts[line] + Math.max(0, pos.ch), end);
    if (o > 0 && o < text.length) {
      const c = text.charCodeAt(o);
      const before = text.charCodeAt(o - 1);
      if (c >= 0xdc00 && c <= 0xdfff && before >= 0xd800 && before <= 0xdbff) o += 1;
    }
    return o;
  }

  function positionAt(starts, offset) {
    let lo = 0;
    let hi = starts.length - 1;
    while (lo < hi) {
      const mid = (lo + hi + 1) >> 1;
      if (starts[mid] <= offset) lo = mid;
      else hi = mid - 1;
    }
    return { line: lo, ch: offset - starts[lo] };
  }

  // -- Dates ---------------------------------------------------------------

  const pad = (n, w) => String(n).padStart(w, "0");

  function dayFromDate(d) {
    return `${pad(d.getFullYear(), 4)}-${pad(d.getMonth() + 1, 2)}-${pad(d.getDate(), 2)}`;
  }

  function dateFromDay(day) {
    const m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(day);
    if (!m) throw new TypeError(`not a day: ${day}`);
    return new Date(Number(m[1]), Number(m[2]) - 1, Number(m[3]));
  }

  function isoWeek(d) {
    const t = new Date(d.getFullYear(), d.getMonth(), d.getDate());
    const dow = (t.getDay() + 6) % 7;
    t.setDate(t.getDate() - dow + 3);
    const firstThursday = new Date(t.getFullYear(), 0, 4);
    return 1 + Math.round(((t - firstThursday) / 86400000 - 3 + ((firstThursday.getDay() + 6) % 7)) / 7);
  }

  function ordinal(n) {
    if (n % 100 >= 11 && n % 100 <= 13) return "th";
    return ["th", "st", "nd", "rd"][n % 10] || "th";
  }

  const TOKENS = /\[([^\]]*)\]|YYYY|YY|MMMM|MMM|MM|M|Do|DD|D|dddd|ddd|dd|d|E|HH|H|hh|h|mm|m|ss|s|A|a|WW|W/g;

  function names(locale, kind, genitive) {
    try {
      new Intl.DateTimeFormat(locale);
    } catch (_) {
      locale = undefined;
    }
    const out = [];
    for (let i = 0; i < (kind.startsWith("month") ? 12 : 7); i++) {
      const d = kind.startsWith("month") ? new Date(2024, i, 13) : new Date(2024, 0, 1 + i); // 2024-01-01 is a Monday
      const style = kind.endsWith("short") ? "short" : "long";
      if (kind.startsWith("month")) {
        if (genitive) {
          const parts = new Intl.DateTimeFormat(locale, { day: "numeric", month: style }).formatToParts(d);
          out.push((parts.find((p) => p.type === "month") || {}).value || "");
        } else {
          out.push(new Intl.DateTimeFormat(locale, { month: style }).format(d));
        }
      } else {
        out.push(new Intl.DateTimeFormat(locale, { weekday: style }).format(d));
      }
    }
    return out;
  }

  /** A month name after a day number takes the genitive in many languages ("13 ноября"). */
  function genitiveAt(pattern, index) {
    return /D[oD]?(\[[^\[\]]*\]|\s)+$/.test(pattern.slice(0, index));
  }

  function format(value, pattern, locale) {
    const d = value instanceof Date ? value : dateFromDay(value);
    locale = locale || app.system.locale;
    return pattern.replace(TOKENS, (token, literal, index) => {
      if (literal !== undefined) return literal;
      switch (token) {
        case "YYYY": return pad(d.getFullYear(), 4);
        case "YY": return pad(d.getFullYear() % 100, 2);
        case "MMMM": return names(locale, "month", genitiveAt(pattern, index))[d.getMonth()];
        case "MMM": return names(locale, "month-short", genitiveAt(pattern, index))[d.getMonth()];
        case "MM": return pad(d.getMonth() + 1, 2);
        case "M": return String(d.getMonth() + 1);
        case "Do": return `${d.getDate()}${locale.startsWith("en") ? ordinal(d.getDate()) : ""}`;
        case "DD": return pad(d.getDate(), 2);
        case "D": return String(d.getDate());
        case "dddd": return names(locale, "weekday")[(d.getDay() + 6) % 7];
        case "ddd": return names(locale, "weekday-short")[(d.getDay() + 6) % 7];
        case "dd": return names(locale, "weekday-short")[(d.getDay() + 6) % 7].slice(0, 2);
        case "d": return String(d.getDay());
        case "E": return String(((d.getDay() + 6) % 7) + 1);
        case "HH": return pad(d.getHours(), 2);
        case "H": return String(d.getHours());
        case "hh": return pad(((d.getHours() + 11) % 12) + 1, 2);
        case "h": return String(((d.getHours() + 11) % 12) + 1);
        case "mm": return pad(d.getMinutes(), 2);
        case "m": return String(d.getMinutes());
        case "ss": return pad(d.getSeconds(), 2);
        case "s": return String(d.getSeconds());
        case "A": return d.getHours() < 12 ? "AM" : "PM";
        case "a": return d.getHours() < 12 ? "am" : "pm";
        case "WW": return pad(isoWeek(d), 2);
        case "W": return String(isoWeek(d));
      }
      return token;
    });
  }

  const escapeRe = (s) => s.replace(/[.*+?^${}()|[\]\\\/]/g, "\\$&");

  function parse(text, pattern, locale) {
    locale = locale || app.system.locale;
    const fields = [];
    let re = "^";
    let last = 0;
    pattern.replace(TOKENS, (token, literal, index) => {
      re += escapeRe(pattern.slice(last, index));
      last = index + token.length;
      if (literal !== undefined) {
        re += escapeRe(literal);
        return token;
      }
      const field = (kind, source) => {
        fields.push(kind);
        re += `(${source})`;
      };
      switch (token) {
        case "YYYY": field("year", "\\d{4}"); break;
        case "YY": field("year2", "\\d{2}"); break;
        case "MM": field("month", "\\d{2}"); break;
        case "M": field("month", "\\d{1,2}"); break;
        case "DD": field("day", "\\d{2}"); break;
        case "D": field("day", "\\d{1,2}"); break;
        case "Do": field("day", "\\d{1,2}"); re += "(?:st|nd|rd|th)?"; break;
        case "MMMM": case "MMM": {
          const list = names(locale, token === "MMMM" ? "month" : "month-short", genitiveAt(pattern, index));
          fields.push({ names: list.map((n) => n.toLowerCase()) });
          re += `(${list.map(escapeRe).join("|")})`;
          break;
        }
        case "dddd": case "ddd": case "dd": {
          // Weekday names only have to be there; the day comes from the date.
          const list = names(locale, token === "dddd" ? "weekday" : "weekday-short");
          re += `(?:${list.map((n) => escapeRe(token === "dd" ? n.slice(0, 2) : n)).join("|")})`;
          break;
        }
        case "W": case "WW": case "E": case "d": re += "\\d{1,2}"; break;
        default: re += "\\d{1,2}";
      }
      return token;
    });
    re += escapeRe(pattern.slice(last)) + "$";
    const m = new RegExp(re, "i").exec(text);
    if (!m) return null;
    let year = new Date().getFullYear();
    let month = 1;
    let day = 1;
    fields.forEach((f, i) => {
      const v = m[i + 1];
      if (f === "year") year = Number(v);
      else if (f === "year2") year = 2000 + Number(v);
      else if (f === "month") month = Number(v);
      else if (f === "day") day = Number(v);
      else if (f && f.names) month = f.names.indexOf(v.toLowerCase()) + 1;
    });
    const d = new Date(year, month - 1, day);
    if (d.getFullYear() !== year || d.getMonth() !== month - 1 || d.getDate() !== day) return null;
    return dayFromDate(d);
  }

  // -- Shortcuts for display -------------------------------------------------

  const KEY_NAMES = {
    enter: "↩", escape: "⎋", backspace: "⌫", delete: "⌦", tab: "⇥", space: "Space", left: "←", right: "→",
    up: "↑", down: "↓", home: "↖", end: "↘", pageup: "⇞", pagedown: "⇟",
  };

  function displayKeys(keys) {
    return String(keys)
      .trim()
      .split(/\s+/)
      .map((stroke) => {
        const parts = stroke.split("-");
        let key = parts.pop();
        if (key === "" && parts.length) key = "-";
        const has = (m) => parts.includes(m);
        return (has("fn") ? "fn " : "") + (has("ctrl") ? "⌃" : "") + (has("alt") ? "⌥" : "") + (has("shift") ? "⇧" : "") +
          (has("cmd") ? "⌘" : "") + (KEY_NAMES[key] || key.toUpperCase());
      })
      .join(" ");
  }

  // -- The app ---------------------------------------------------------------

  let editorCache = { version: -1, text: "", starts: [0] };

  function editorState() {
    return call("editor.state", null);
  }

  function editorText(state) {
    if (state.version !== editorCache.version) {
      const text = call("editor.text", null);
      editorCache = { version: state.version, text, starts: lineStarts(text) };
    }
    return editorCache;
  }

  function toOffsets(edits, cache) {
    return edits.map((e) => ({
      from: offsetAt(cache.text, cache.starts, e.range.from),
      to: offsetAt(cache.text, cache.starts, e.range.to),
      text: String(e.text),
    }));
  }

  /** `text` with offset edits applied (they don't overlap). */
  function applyOffsets(text, edits) {
    let out = "";
    let last = 0;
    for (const e of [...edits].sort((a, b) => a.from - b.from)) {
      out += text.slice(last, Math.min(e.from, e.to)) + e.text;
      last = Math.max(e.from, e.to);
    }
    return out + text.slice(last);
  }

  function selectionOffsets(sel, cache) {
    if (!sel) return null;
    if ("line" in sel) {
      const o = offsetAt(cache.text, cache.starts, sel);
      return { anchor: o, head: o };
    }
    return { anchor: offsetAt(cache.text, cache.starts, sel.anchor), head: offsetAt(cache.text, cache.starts, sel.head) };
  }

  const editor = {
    get note() { return editorState().note; },
    get text() { const s = editorState(); return s.note ? editorText(s).text : ""; },
    get version() { return editorState().version; },
    get selection() {
      const s = editorState();
      const c = editorText(s);
      return { anchor: positionAt(c.starts, s.anchor), head: positionAt(c.starts, s.head) };
    },
    get lineCount() { return editorText(editorState()).starts.length; },
    get focused() { return editorState().focused; },
    get dirty() { return editorState().dirty; },
    line(index) {
      const c = editorText(editorState());
      if (index < 0 || index >= c.starts.length) return "";
      const end = index + 1 < c.starts.length ? c.starts[index + 1] - 1 : c.text.length;
      return c.text.slice(c.starts[index], end);
    },
    offsetAt(pos) { const c = editorText(editorState()); return offsetAt(c.text, c.starts, pos); },
    positionAt(offset) { return positionAt(editorText(editorState()).starts, offset); },
    get(range) {
      const c = editorText(editorState());
      return c.text.slice(offsetAt(c.text, c.starts, range.from), offsetAt(c.text, c.starts, range.to));
    },
    async edit(edits, options = {}) {
      const s = editorState();
      if (!s.note) return false;
      const c = editorText(s);
      const base = options.baseVersion !== undefined ? options.baseVersion : s.version;
      if (base !== c.version) return false;
      const offsets = toOffsets(edits, c);
      // The selection is in the coordinates of the text after the edits.
      let after = null;
      if (options.selection) {
        const text = applyOffsets(c.text, offsets);
        after = selectionOffsets(options.selection, { text, starts: lineStarts(text) });
      }
      return send("editor.edit", { edits: offsets, base, selection: after, reveal: !!options.reveal });
    },
    async transform(fn) {
      for (let attempt = 0; attempt < 5; attempt++) {
        const s = editorState();
        if (!s.note) return false;
        const c = editorText(s);
        const sel = { anchor: positionAt(c.starts, s.anchor), head: positionAt(c.starts, s.head) };
        const edits = fn(c.text, sel);
        if (!edits) return true;
        if (await editor.edit(edits, { baseVersion: s.version })) return true;
      }
      return false;
    },
    async replaceSelection(text, options = {}) {
      const s = editorState();
      if (!s.note) return false;
      const c = editorText(s);
      const from = Math.min(s.anchor, s.head);
      const to = Math.max(s.anchor, s.head);
      const end = from + String(text).length;
      const selection = options.select === "inserted" ? { anchor: from, head: end } : { anchor: end, head: end };
      return send("editor.edit", { edits: [{ from, to, text: String(text) }], base: c.version, selection, reveal: true });
    },
    async setSelection(selection, options = {}) {
      const c = editorText(editorState());
      await send("editor.select", { ...selectionOffsets(selection, c), reveal: options.reveal !== false });
    },
    async scrollTo(position, where = "center") {
      const c = editorText(editorState());
      await send("editor.scroll", { offset: offsetAt(c.text, c.starts, position), where });
    },
    focus: () => send("editor.focus", {}),
    save: () => send("editor.save", {}),
    on: (event, handler) => {
      if (event === "selection") {
        return on("editor:selection", (sel) => {
          const c = editorText(editorState());
          handler({ anchor: positionAt(c.starts, sel.anchor), head: positionAt(c.starts, sel.head) });
        });
      }
      return on(`editor:${event}`, handler);
    },
  };

  function filesList() {
    return call("vault.files", null);
  }

  const vault = {
    files(filter = {}) {
      let list = filesList();
      if (filter.folder) {
        const folder = String(filter.folder).replace(/\/+$/, "");
        const recursive = filter.recursive !== false;
        list = list.filter((f) => (recursive ? f.path.startsWith(`${folder}/`) : f.folder === folder));
      }
      if (filter.ext) {
        const ext = String(filter.ext).replace(/^\./, "").toLowerCase();
        list = list.filter((f) => f.ext === ext);
      }
      return list;
    },
    notes(folder) { return vault.files({ folder, ext: "md" }); },
    folders: () => call("vault.folders", null),
    exists: (path) => call("vault.exists", { path }),
    stat: (path) => call("vault.stat", { path }) || undefined,
    read: (path) => send("vault.read", { path }),
    readBinary: notYet("vault.readBinary"),
    write: (path, text, options = {}) => send("vault.write", { path, text: String(text), expect: options.expect }),
    async modify(path, fn) {
      for (let attempt = 0; attempt < 5; attempt++) {
        const text = await vault.read(path);
        const next = fn(text);
        if (next === text) return false;
        if (await vault.write(path, next, { expect: text })) return true;
      }
      return false;
    },
    create: (path, text = "", options = {}) => send("vault.create", { path, text: String(text), ifExists: options.ifExists || "fail" }),
    createBinary: notYet("vault.createBinary"),
    createFolder: (path) => send("vault.createFolder", { path }),
    rename: (path, newPath, options = {}) => send("vault.rename", { path, newPath, updateLinks: options.updateLinks !== false }),
    trash: (path) => send("vault.trash", { path }),
    resolveLink: (link, from) => call("vault.resolveLink", { link, from }),
    linkTo: (path) => call("vault.linkTo", { path }),
    on: (event, handler) => on(`vault:${event}`, handler),
  };

  const metadata = {
    properties: (path) => call("metadata.properties", { path }) || undefined,
    headings: (path) => call("metadata.headings", { path }),
    links: (path) => call("metadata.links", { path }),
    backlinks: (path) => call("metadata.backlinks", { path }),
    tags: (path) => call("metadata.tags", { path }),
    allTags: () => call("metadata.allTags", null),
    setProperty: (path, key, value) => send("metadata.setProperty", { path, key, value }),
    removeProperty: (path, key) => send("metadata.removeProperty", { path, key }),
    on: (event, handler) => on(`metadata:${event}`, handler),
  };

  const workspaceState = () => call("workspace.state", null);

  const workspace = {
    get vault() { return workspaceState().vault; },
    get activeNote() { return workspaceState().activeNote; },
    get mode() { return workspaceState().mode; },
    get view() { return workspaceState().view; },
    get sidebarVisible() { return workspaceState().sidebarVisible; },
    get history() { return workspaceState().history; },
    open: (path, options = {}) => send("workspace.open", { path, ...options }),
    back: () => send("workspace.back", {}),
    forward: () => send("workspace.forward", {}),
    setMode: (mode) => send("workspace.setMode", { mode }),
    showPlanner: (show = true) => send("workspace.showPlanner", { show }),
    setSidebarVisible: (visible) => send("workspace.setSidebarVisible", { visible }),
    revealInSidebar: (path) => send("workspace.revealInSidebar", { path }),
    openVault: (path) => send("workspace.openVault", { path }),
    on: (event, handler) => on(`workspace:${event}`, handler),
  };

  const commands = {
    list: () => call("commands.list", null),
    get: (id) => commands.list().find((c) => c.id === id),
    run: (id, args) => send("commands.run", { id, args }),
    on: (event, handler) => on(`commands:${event}`, handler),
  };

  const keymap = {
    hotkeys: (id) => call("keymap.hotkeys", { id }),
    commandFor: (hotkey, when) => call("keymap.commandFor", { keys: hotkey, when }) || undefined,
    display: displayKeys,
    on: (event, handler) => on(`keymap:${event}`, handler),
  };

  async function pick(items, options = {}) {
    const list = typeof items === "function" ? items() : items;
    const index = await send("ui.pick", {
      items: list.map((i) => ({ title: String(i.title), detail: i.detail === undefined ? "" : String(i.detail) })),
      placeholder: options.placeholder,
      selected: options.selected || 0,
    });
    return index === null || index === undefined ? null : list[index].value;
  }

  const ui = {
    notice: (message, options = {}) => post("ui.notice", { message: String(message), timeout: options.timeout }),
    pick,
    prompt: (options = {}) => send("ui.prompt", options),
    confirm: (options) => send("ui.confirm", options),
    menu: notYet("app.ui.menu"),
  };

  const date = {
    today: () => dayFromDate(new Date()),
    addDays(day, days) {
      const d = dateFromDay(day);
      d.setDate(d.getDate() + days);
      return dayFromDate(d);
    },
    format: (value, pattern, options = {}) => format(value, pattern, options.locale),
    parse: (text, pattern) => parse(String(text), pattern),
    toDate: dateFromDay,
    fromDate: dayFromDate,
    weekday: (day) => ((dateFromDay(day).getDay() + 6) % 7) + 1,
  };

  const info = () => call("app.info", null);

  const system = {
    get platform() { return info().platform; },
    get locale() { return info().locale; },
    get dark() { return info().dark; },
    openUrl: (url) => send("system.openUrl", { url }),
    revealInFinder: (path) => send("system.revealInFinder", { path }),
    readClipboard: () => send("system.readClipboard", {}),
    writeClipboard: (text) => send("system.writeClipboard", { text: String(text) }),
    fetch: notYet("app.system.fetch"),
    on: (event, handler) => on(`system:${event}`, handler),
  };

  const planner = {
    get visible() { return workspaceState().view === "planner"; },
    show: (day) => send("planner.show", { day }),
  };

  const app = {
    get version() { return info().version; },
    commands,
    keymap,
    workspace,
    editor,
    vault,
    metadata,
    tasks: { query: notYet("app.tasks"), get: notYet("app.tasks"), update: notYet("app.tasks"), add: notYet("app.tasks"), on: notYet("app.tasks") },
    planner,
    ui,
    date,
    system,
    reminders: { get syncing() { return notYet("app.reminders")(); }, lists: notYet("app.reminders") },
    calendar: { events: notYet("app.calendar") },
  };

  // -- The plugin -------------------------------------------------------------

  let manifest = null;
  let initialSettings = {};
  let plugin = null;
  const commandHandlers = new Map();
  const uriHandlers = new Map();
  const disposers = [];
  const settingsState = { schema: null, values: {}, listeners: new Set() };

  class Plugin {
    constructor(appArg, manifestArg) {
      this.app = appArg || app;
      this.manifest = manifestArg || manifest;
    }

    onload() {}

    onunload() {}

    addCommand(command) {
      if (!command || !/^[a-z0-9-]+$/.test(command.id || "")) throw new TypeError("a command needs an id of a-z, 0-9 and -");
      if (typeof command.run !== "function") throw new TypeError("a command needs a run function");
      const fullId = `${this.manifest.id}.${command.id}`;
      commandHandlers.set(command.id, command.run);
      const menus = command.menu ? (Array.isArray(command.menu) ? command.menu : [command.menu]) : [];
      post("commands.register", {
        id: fullId,
        name: String(command.name),
        hotkeys: command.hotkeys || [],
        when: command.when || "always",
        menus: menus.map((m) => ({ menu: m.menu || "Plugins", group: m.group === undefined ? null : String(m.group) })),
        hidden: !!command.hidden,
        icon: command.icon == null ? null : String(command.icon),
      });
      const handle = {
        id: fullId,
        setName: (name) => post("commands.update", { id: fullId, name: String(name) }),
        setEnabled: (enabled) => post("commands.update", { id: fullId, enabled: !!enabled }),
        setChecked: (checked) => post("commands.update", { id: fullId, checked: !!checked }),
        dispose: () => {
          commandHandlers.delete(command.id);
          post("commands.unregister", { id: fullId });
        },
      };
      return handle;
    }

    settings(schema) {
      if (settingsState.schema) throw new Error("settings() can only be called once");
      for (const key of Object.keys(schema)) {
        if (key === "set" || key === "on") throw new Error(`a setting can't be called "${key}": the values object has a method of that name`);
      }
      settingsState.schema = schema;
      for (const [key, s] of Object.entries(schema)) {
        settingsState.values[key] = key in initialSettings ? initialSettings[key] : s.default;
      }
      post("settings.schema", { schema });
      const values = {
        set: (key, value) => send("settings.set", { key, value }),
        on: (event, handler) => {
          if (event !== "change") throw new TypeError(`settings have no "${event}" event (only "change")`);
          if (typeof handler !== "function") throw new TypeError("handler must be a function");
          settingsState.listeners.add(handler);
          return { dispose: () => settingsState.listeners.delete(handler) };
        },
      };
      for (const key of Object.keys(schema)) {
        Object.defineProperty(values, key, { get: () => settingsState.values[key], enumerable: true });
      }
      return values;
    }

    async loadData() {
      const data = call("data.load", null);
      return data === null ? undefined : data;
    }

    async saveData(data) {
      call("data.save", { data });
    }

    registerUriHandler(path, handler) {
      uriHandlers.set(String(path).replace(/^\/+|\/+$/g, ""), handler);
    }

    registerEvent(disposable) {
      disposers.push(() => disposable.dispose());
      return disposable;
    }

    register(cleanup) {
      disposers.push(cleanup);
    }

    registerInterval(callback, ms) {
      const id = setTimer(callback, ms, true);
      disposers.push(() => clearTimer(id));
      return id;
    }

    log(...values) {
      console.log(...values);
    }
  }

  const konijn = Object.freeze({ apiVersion: API_VERSION, Plugin, PermissionError });

  function requireModule(name) {
    // "larch", "safire": plugins written under the app's older names.
    if (name === "konijn" || name === "larch" || name === "safire") return konijn;
    throw new Error(`Cannot find module "${name}": bundle it into main.js (only "konijn" is provided)`);
  }

  async function start(factory, manifestJson, settingsJson) {
    manifest = Object.freeze(JSON.parse(manifestJson));
    initialSettings = JSON.parse(settingsJson) || {};
    try {
      const module = { exports: {} };
      factory(module, module.exports, requireModule);
      const exported = module.exports && module.exports.default ? module.exports.default : module.exports;
      if (typeof exported !== "function") throw new Error(`${manifest.main || "main.js"} must export a Plugin class (module.exports or export default)`);
      plugin = new exported(app, manifest);
      await plugin.onload();
      call("plugin.status", { status: "running" });
    } catch (e) {
      console.error("Failed to load:", e);
      // Undo what onload got to (its timers, events, cleanups) before the
      // host drops this context.
      unload();
      call("plugin.status", { status: "failed", message: e && e.message ? e.message : String(e) });
    }
  }

  function unload() {
    try {
      if (plugin) plugin.onunload();
    } catch (e) {
      console.error("onunload:", e);
    }
    for (const d of disposers.splice(0).reverse()) {
      try {
        d();
      } catch (e) {
        console.error("Cleanup:", e);
      }
    }
    timers.clear();
    listeners.clear();
  }

  function runCommand({ id, source, args }) {
    const run = commandHandlers.get(id);
    if (!run) return;
    try {
      const r = run({ source, args });
      if (r && typeof r.then === "function") r.then(undefined, (e) => report(e, `Command ${id}`));
    } catch (e) {
      report(e, `Command ${id}`);
    }
  }

  function openUri({ path, params }) {
    const handler = uriHandlers.get(path);
    if (!handler) {
      console.warn(`No handler for konijn://plugin/${manifest.id}/${path}`);
      return;
    }
    try {
      const r = handler(params);
      if (r && typeof r.then === "function") r.then(undefined, (e) => report(e, "Link"));
    } catch (e) {
      report(e, "Link");
    }
  }

  function receive(kind, payload) {
    switch (kind) {
      case "reply": {
        const p = pending.get(payload.id);
        if (!p) return;
        pending.delete(payload.id);
        if (payload.ok) p.resolve(payload.value);
        else p.reject(payload.permission ? new PermissionError(payload.permission) : new Error(payload.error));
        return;
      }
      case "event":
        emit(payload.name, payload.args || []);
        return;
      case "command":
        runCommand(payload);
        return;
      case "uri":
        openUri(payload);
        return;
      case "setting":
        if (settingsState.schema && payload.key in settingsState.schema) {
          settingsState.values[payload.key] = payload.value;
          for (const h of [...settingsState.listeners]) {
            try {
              h(payload.key);
            } catch (e) {
              report(e, "Settings");
            }
          }
        }
        return;
      case "timer":
        fireTimer(payload.id);
        return;
      case "unload":
        unload();
        return;
    }
  }

  function unhandled(promise, reason) {
    report(reason, "Unhandled rejection");
  }

  // The globals plugins get.
  globalThis.console = console;
  globalThis.setTimeout = (cb, ms) => setTimer(cb, ms, false);
  globalThis.setInterval = (cb, ms) => setTimer(cb, ms, true);
  globalThis.clearTimeout = clearTimer;
  globalThis.clearInterval = clearTimer;
  if (typeof globalThis.queueMicrotask !== "function") {
    globalThis.queueMicrotask = (cb) => Promise.resolve().then(cb);
  }

  return { receive, start, unhandled };
})
