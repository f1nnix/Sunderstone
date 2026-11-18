// Konijn's Dataview runtime: the `dv` object of ```dataviewjs blocks and the
// interpreter of ```dataview queries, over Konijn's index of the vault.
//
// Natives (src/dataview/engine.rs):
//   native.gen()                 the index generation
//   native.index(since)          { gen, full, pages, removed, folders, files }
//   native.read(path)            a file's text, or undefined
//   native.resolve(link, from)   the path a link points to, or undefined
//   native.done(job, json)       a block finished: its output
//   native.timer(id, ms)         fire(id) after `ms`
//   native.log(level, text)
//   native.compile(code, url)    evaluate code as a script named url
//   native.locale                e.g. "ru-RU"
//
// The engine calls run(job, path, lang, source), fire(timer) and
// abort(job, message) (which returns the output so far).
//
// Output: { nodes: [...] }, see `Node` in src/dataview/mod.rs. Text is
// "rich": parts of Markdown, some quiet (smaller, fainter) or on a new line.
(function (native) {
  "use strict";

  const LOCALE = (() => {
    try {
      return new Intl.DateTimeFormat(native.locale).resolvedOptions().locale;
    } catch (_) {
      return "en-US";
    }
  })();
  const pad = (n, w = 2) => String(Math.trunc(Math.abs(n))).padStart(w, "0");
  const isPlainObject = (v) => v !== null && typeof v === "object" && (Object.getPrototypeOf(v) === Object.prototype || Object.getPrototypeOf(v) === null);

  // ---------------------------------------------------------------------------
  // Durations and dates: the parts of Luxon that Dataview scripts use.

  const DAY = 864e5;
  const UNIT_MS = {
    years: 365 * DAY, quarters: 91 * DAY, months: 30 * DAY, weeks: 7 * DAY, days: DAY,
    hours: 36e5, minutes: 6e4, seconds: 1e3, milliseconds: 1,
  };
  const UNITS = Object.keys(UNIT_MS);
  const UNIT_NAMES = {};
  for (const [unit, names] of Object.entries({
    years: "y yr yrs year years",
    quarters: "q quarter quarters",
    months: "mo mos month months",
    weeks: "w wk wks week weeks",
    days: "d day days",
    hours: "h hr hrs hour hours",
    minutes: "m min mins minute minutes",
    seconds: "s sec secs second seconds",
    milliseconds: "ms millisecond milliseconds",
  })) {
    for (const n of names.split(" ")) UNIT_NAMES[n] = unit;
  }
  const unitOf = (u) => UNIT_NAMES[String(u)] || UNIT_NAMES[String(u).toLowerCase()];

  class Duration {
    constructor(values) {
      this.values = {};
      for (const u of UNITS) if (values[u]) this.values[u] = values[u];
    }
    static fromObject(o) {
      const v = {};
      for (const [k, n] of Object.entries(o || {})) {
        const u = unitOf(k);
        if (u) v[u] = (v[u] || 0) + Number(n);
      }
      return new Duration(v);
    }
    static fromMillis(ms) {
      return new Duration({ milliseconds: ms });
    }
    static fromISO(s) {
      const m = /^P(?:(\d+(?:\.\d+)?)Y)?(?:(\d+(?:\.\d+)?)M)?(?:(\d+(?:\.\d+)?)W)?(?:(\d+(?:\.\d+)?)D)?(?:T(?:(\d+(?:\.\d+)?)H)?(?:(\d+(?:\.\d+)?)M)?(?:(\d+(?:\.\d+)?)S)?)?$/.exec(String(s));
      if (!m) return null;
      const [, years, months, weeks, days, hours, minutes, seconds] = m.map(Number);
      return Duration.fromObject({ years, months, weeks, days, hours, minutes, seconds });
    }
    static isDuration(x) {
      return x instanceof Duration;
    }
    get isValid() {
      return true;
    }
    toMillis() {
      let ms = 0;
      for (const [u, n] of Object.entries(this.values)) ms += n * UNIT_MS[u];
      return ms;
    }
    valueOf() {
      return this.toMillis();
    }
    as(unit) {
      return this.toMillis() / UNIT_MS[unitOf(unit)];
    }
    get(unit) {
      return this.values[unitOf(unit)] || 0;
    }
    get years() { return this.get("years"); }
    get quarters() { return this.get("quarters"); }
    get months() { return this.get("months"); }
    get weeks() { return this.get("weeks"); }
    get days() { return this.get("days"); }
    get hours() { return this.get("hours"); }
    get minutes() { return this.get("minutes"); }
    get seconds() { return this.get("seconds"); }
    get milliseconds() { return this.get("milliseconds"); }
    plus(other) {
      const d = toDuration(other);
      const v = { ...this.values };
      for (const [u, n] of Object.entries(d.values)) v[u] = (v[u] || 0) + n;
      return new Duration(v);
    }
    minus(other) {
      return this.plus(toDuration(other).negate());
    }
    negate() {
      const v = {};
      for (const [u, n] of Object.entries(this.values)) v[u] = -n;
      return new Duration(v);
    }
    mapUnits(f) {
      const v = {};
      for (const [u, n] of Object.entries(this.values)) v[u] = f(n, u);
      return new Duration(v);
    }
    /** The same length in `units` (the last one takes the rest, fractions included). */
    shiftTo(...units) {
      units = units.map(unitOf).filter(Boolean).sort((a, b) => UNITS.indexOf(a) - UNITS.indexOf(b));
      if (!units.length) return this;
      let rest = this.toMillis();
      const v = {};
      units.forEach((u, i) => {
        if (i === units.length - 1) v[u] = rest / UNIT_MS[u];
        else {
          v[u] = Math.trunc(rest / UNIT_MS[u]);
          rest -= v[u] * UNIT_MS[u];
        }
      });
      return new Duration(v);
    }
    rescale() {
      return this.shiftTo("days", "hours", "minutes", "seconds", "milliseconds").mapUnits((n) => Math.round(n * 1000) / 1000);
    }
    normalize() {
      return this;
    }
    toObject() {
      return { ...this.values };
    }
    toISO() {
      const v = this.values;
      let date = "";
      for (const [u, c] of [["years", "Y"], ["months", "M"], ["weeks", "W"], ["days", "D"]]) if (v[u]) date += `${v[u]}${c}`;
      let time = "";
      const secs = (v.seconds || 0) + (v.milliseconds || 0) / 1000;
      for (const [n, c] of [[v.hours, "H"], [v.minutes, "M"], [secs, "S"]]) if (n) time += `${n}${c}`;
      const iso = `P${date}${time ? `T${time}` : ""}`;
      return iso === "P" ? "PT0S" : iso;
    }
    toHuman() {
      const parts = [];
      for (const u of UNITS) {
        const n = this.values[u];
        if (!n) continue;
        const r = Math.round(n * 100) / 100;
        const name = Math.abs(r) === 1 ? u.slice(0, -1) : u;
        parts.push(`${r} ${name}`);
      }
      return parts.length ? parts.join(", ") : "0 seconds";
    }
    toFormat(fmt) {
      const ms = Math.abs(this.toMillis());
      const sign = this.toMillis() < 0 ? "-" : "";
      const take = { y: 365 * DAY, M: 30 * DAY, w: 7 * DAY, d: DAY, h: 36e5, m: 6e4, s: 1e3, S: 1 };
      const used = new Set((String(fmt).replace(/'[^']*'/g, "").match(/[yMwdhmsS]/g) || []));
      let rest = ms;
      const value = {};
      for (const k of "yMwdhmsS") {
        if (!used.has(k)) continue;
        value[k] = Math.floor(rest / take[k]);
        rest -= value[k] * take[k];
      }
      return sign + String(fmt).replace(/'([^']*)'|y+|M+|w+|d+|h+|m+|s+|S+/g, (t, lit) => (lit !== undefined ? lit : pad(value[t[0]] || 0, t.length)));
    }
    equals(o) {
      return o instanceof Duration && o.toMillis() === this.toMillis();
    }
    toString() {
      return this.toISO();
    }
    toJSON() {
      return this.toISO();
    }
  }

  function toDuration(x) {
    if (x instanceof Duration) return x;
    if (typeof x === "number") return Duration.fromMillis(x);
    if (typeof x === "string") return parseDuration(x) || Duration.fromObject({});
    return Duration.fromObject(x);
  }

  /** `3 days`, `1h 30m`, `2 weeks, 1 day`. */
  function parseDuration(text) {
    const s = String(text).trim().toLowerCase();
    if (!/^(?:[+-]?\d+(?:\.\d+)?\s*[a-z]+\s*,?\s*(?:and\s+)?)+$/.test(s)) return null;
    const v = {};
    for (const m of s.matchAll(/([+-]?\d+(?:\.\d+)?)\s*([a-z]+)/g)) {
      const u = unitOf(m[2]);
      if (!u) return null;
      v[u] = (v[u] || 0) + Number(m[1]);
    }
    return new Duration(v);
  }

  const intlCache = new Map();
  function intl(options, locale = LOCALE) {
    const key = locale + JSON.stringify(options);
    if (!intlCache.has(key)) intlCache.set(key, new Intl.DateTimeFormat(locale, options));
    return intlCache.get(key);
  }
  const monthName = (d, style, standalone) => {
    if (standalone) return intl({ month: style }).format(d);
    const parts = intl({ day: "numeric", month: style }).formatToParts(d);
    return (parts.find((p) => p.type === "month") || {}).value || "";
  };
  const weekdayName = (d, style) => intl({ weekday: style }).format(d);

  function isoWeek(d) {
    const t = new Date(d.getFullYear(), d.getMonth(), d.getDate());
    const dow = (t.getDay() + 6) % 7;
    t.setDate(t.getDate() - dow + 3);
    const yearOfWeek = t.getFullYear();
    const firstThursday = new Date(yearOfWeek, 0, 4);
    const week = 1 + Math.round(((t - firstThursday) / DAY - 3 + ((firstThursday.getDay() + 6) % 7)) / 7);
    return { week, year: yearOfWeek };
  }

  const LUXON_TOKENS =
    /'([^']*)'|yyyy|yy|y|MMMM|MMM|MM|M|LLLL|LLL|LL|L|dd|d|EEEE|EEE|E|cccc|ccc|c|HH|H|hh|h|mm|m|ss|s|SSS|S|a|kkkk|kk|WW|W|ooo|o|qq|q|ZZ|Z|DDDD|DDD|DD|D|TT|T|tt|t/g;

  class DateTime {
    constructor(ts) {
      this.ts = ts;
      this._d = new Date(ts);
    }
    static now() {
      return new DateTime(Date.now());
    }
    static local(...a) {
      if (!a.length) return DateTime.now();
      const [y, m = 1, d = 1, h = 0, mi = 0, s = 0, ms = 0] = a;
      return new DateTime(new Date(y, m - 1, d, h, mi, s, ms).getTime());
    }
    static utc(...a) {
      const [y, m = 1, d = 1, h = 0, mi = 0, s = 0, ms = 0] = a;
      return new DateTime(Date.UTC(y, m - 1, d, h, mi, s, ms));
    }
    static fromMillis(ms) {
      return new DateTime(Number(ms));
    }
    static fromSeconds(s) {
      return new DateTime(Number(s) * 1000);
    }
    static fromJSDate(d) {
      return new DateTime(d.getTime());
    }
    static fromObject(o = {}) {
      const now = new Date();
      return DateTime.local(o.year ?? now.getFullYear(), o.month ?? (o.year === undefined ? now.getMonth() + 1 : 1), o.day ?? (o.year === undefined && o.month === undefined ? now.getDate() : 1), o.hour || 0, o.minute || 0, o.second || 0, o.millisecond || 0);
    }
    static fromISO(text) {
      const s = String(text).trim();
      let m = /^(\d{4})(?:-(\d{2})(?:-(\d{2}))?)?(?:[T ](\d{1,2})(?::(\d{2})(?::(\d{2})(?:[.,](\d{1,3})\d*)?)?)?)?\s*(Z|[+-]\d{2}(?::?\d{2})?)?$/.exec(s);
      if (!m) {
        m = /^(\d{4})-?W(\d{2})(?:-?(\d))?$/.exec(s);
        if (!m) return DateTime.invalid("unparsable");
        const jan4 = new Date(Number(m[1]), 0, 4);
        const monday = new Date(jan4.getFullYear(), 0, 4 - ((jan4.getDay() + 6) % 7));
        monday.setDate(monday.getDate() + (Number(m[2]) - 1) * 7 + (Number(m[3] || 1) - 1));
        return DateTime.fromJSDate(monday);
      }
      const [, y, mo = "1", d = "1", h = "0", mi = "0", sec = "0", ms = "0", zone] = m;
      const parts = [Number(y), Number(mo) - 1, Number(d), Number(h), Number(mi), Number(sec), Number(ms.padEnd(3, "0"))];
      if (parts[1] > 11 || parts[2] < 1 || parts[2] > 31 || parts[3] > 24 || parts[4] > 59 || parts[5] > 60) return DateTime.invalid("out of range");
      if (!zone) {
        const dt = new Date(...parts);
        if (dt.getDate() !== parts[2]) return DateTime.invalid("out of range");
        return new DateTime(dt.getTime());
      }
      let ts = Date.UTC(...parts);
      if (zone !== "Z") {
        const zm = /([+-])(\d{2}):?(\d{2})?/.exec(zone);
        const offset = (Number(zm[2]) * 60 + Number(zm[3] || 0)) * (zm[1] === "-" ? -1 : 1);
        ts -= offset * 6e4;
      }
      return new DateTime(ts);
    }
    /** Luxon format tokens (`yyyy-MM-dd HH:mm`). */
    static fromFormat(text, fmt) {
      const fields = [];
      let re = "^";
      let last = 0;
      const esc = (s) => s.replace(/[.*+?^${}()|[\]\\/]/g, "\\$&");
      String(fmt).replace(LUXON_TOKENS, (tok, lit, at) => {
        re += esc(fmt.slice(last, at));
        last = at + tok.length;
        if (lit !== undefined) {
          re += esc(lit);
          return tok;
        }
        const field = (k, src) => {
          fields.push(k);
          re += `(${src})`;
        };
        switch (tok) {
          case "yyyy": field("year", "\\d{4}"); break;
          case "yy": field("year2", "\\d{2}"); break;
          case "MM": case "LL": field("month", "\\d{2}"); break;
          case "M": case "L": field("month", "\\d{1,2}"); break;
          case "dd": field("day", "\\d{2}"); break;
          case "d": field("day", "\\d{1,2}"); break;
          case "HH": case "hh": field("hour", "\\d{2}"); break;
          case "H": case "h": field("hour", "\\d{1,2}"); break;
          case "mm": field("minute", "\\d{2}"); break;
          case "m": field("minute", "\\d{1,2}"); break;
          case "ss": field("second", "\\d{2}"); break;
          case "s": field("second", "\\d{1,2}"); break;
          case "a": field("ampm", "AM|PM|am|pm"); break;
          case "MMMM": case "MMM": case "LLLL": case "LLL": {
            const style = tok.length === 4 ? "long" : "short";
            const names = [...Array(12).keys()].map((i) => monthName(new Date(2024, i, 13), style, tok[0] === "L"));
            fields.push({ names: names.map((n) => n.toLowerCase()) });
            re += `(${names.map(esc).join("|")})`;
            break;
          }
          default: re += "\\S+?";
        }
        return tok;
      });
      re += esc(String(fmt).slice(last)) + "$";
      const m = new RegExp(re, "i").exec(String(text));
      if (!m) return DateTime.invalid("unparsable");
      const o = { year: new Date().getFullYear(), month: 1, day: 1, hour: 0, minute: 0, second: 0 };
      let pm = null;
      fields.forEach((f, i) => {
        const v = m[i + 1];
        if (f === "year2") o.year = 2000 + Number(v);
        else if (f === "ampm") pm = v.toLowerCase() === "pm";
        else if (typeof f === "string") o[f] = Number(v);
        else o.month = f.names.indexOf(v.toLowerCase()) + 1;
      });
      if (pm !== null) o.hour = (o.hour % 12) + (pm ? 12 : 0);
      return DateTime.local(o.year, o.month, o.day, o.hour, o.minute, o.second);
    }
    static invalid(reason) {
      const d = new DateTime(NaN);
      d.invalidReason = reason;
      return d;
    }
    static isDateTime(x) {
      return x instanceof DateTime;
    }
    static min(...ds) {
      return ds.reduce((a, b) => (b.ts < a.ts ? b : a));
    }
    static max(...ds) {
      return ds.reduce((a, b) => (b.ts > a.ts ? b : a));
    }
    get isValid() {
      return Number.isFinite(this.ts);
    }
    get year() { return this._d.getFullYear(); }
    get month() { return this._d.getMonth() + 1; }
    get day() { return this._d.getDate(); }
    get hour() { return this._d.getHours(); }
    get minute() { return this._d.getMinutes(); }
    get second() { return this._d.getSeconds(); }
    get millisecond() { return this._d.getMilliseconds(); }
    get weekday() { return ((this._d.getDay() + 6) % 7) + 1; }
    get weekNumber() { return isoWeek(this._d).week; }
    get weekYear() { return isoWeek(this._d).year; }
    get localWeekNumber() { return this.weekNumber; }
    get ordinal() { return Math.round((new Date(this.year, this.month - 1, this.day) - new Date(this.year, 0, 1)) / DAY) + 1; }
    get quarter() { return Math.ceil(this.month / 3); }
    get daysInMonth() { return new Date(this.year, this.month, 0).getDate(); }
    get daysInYear() { return new Date(this.year, 1, 29).getDate() === 29 ? 366 : 365; }
    get monthLong() { return monthName(this._d, "long", true); }
    get monthShort() { return monthName(this._d, "short", true); }
    get weekdayLong() { return weekdayName(this._d, "long"); }
    get weekdayShort() { return weekdayName(this._d, "short"); }
    get zoneName() { return "local"; }
    get offset() { return -this._d.getTimezoneOffset(); }
    get locale() { return LOCALE; }
    get c() { return { year: this.year, month: this.month, day: this.day, hour: this.hour, minute: this.minute, second: this.second, millisecond: this.millisecond }; }
    toMillis() { return this.ts; }
    valueOf() { return this.ts; }
    toSeconds() { return this.ts / 1000; }
    toUnixInteger() { return Math.floor(this.ts / 1000); }
    toJSDate() { return new Date(this.ts); }
    toObject() { return this.c; }
    toISODate() {
      return this.isValid ? `${pad(this.year, 4)}-${pad(this.month)}-${pad(this.day)}` : null;
    }
    toISOTime() {
      const off = this.offset;
      const zone = `${off < 0 ? "-" : "+"}${pad(Math.abs(off) / 60)}:${pad(Math.abs(off) % 60)}`;
      return `${pad(this.hour)}:${pad(this.minute)}:${pad(this.second)}.${pad(this.millisecond, 3)}${zone}`;
    }
    toISO() {
      return this.isValid ? `${this.toISODate()}T${this.toISOTime()}` : null;
    }
    toISOWeekDate() {
      return `${this.weekYear}-W${pad(this.weekNumber)}-${this.weekday}`;
    }
    toSQLDate() { return this.toISODate(); }
    toString() { return this.isValid ? this.toISO() : "Invalid DateTime"; }
    toJSON() { return this.toISO(); }
    toFormat(fmt) {
      if (!this.isValid) return "Invalid DateTime";
      const d = this._d;
      return String(fmt).replace(LUXON_TOKENS, (tok, lit) => {
        if (lit !== undefined) return lit;
        switch (tok) {
          case "yyyy": return pad(this.year, 4);
          case "yy": return pad(this.year % 100);
          case "y": return String(this.year);
          case "MMMM": return monthName(d, "long", false);
          case "MMM": return monthName(d, "short", false);
          case "LLLL": return monthName(d, "long", true);
          case "LLL": return monthName(d, "short", true);
          case "MM": case "LL": return pad(this.month);
          case "M": case "L": return String(this.month);
          case "dd": return pad(this.day);
          case "d": return String(this.day);
          case "EEEE": case "cccc": return weekdayName(d, "long");
          case "EEE": case "ccc": return weekdayName(d, "short");
          case "E": case "c": return String(this.weekday);
          case "HH": return pad(this.hour);
          case "H": return String(this.hour);
          case "hh": return pad(((this.hour + 11) % 12) + 1);
          case "h": return String(((this.hour + 11) % 12) + 1);
          case "mm": return pad(this.minute);
          case "m": return String(this.minute);
          case "ss": return pad(this.second);
          case "s": return String(this.second);
          case "SSS": return pad(this.millisecond, 3);
          case "S": return String(this.millisecond);
          case "a": return this.hour < 12 ? "AM" : "PM";
          case "kkkk": return pad(this.weekYear, 4);
          case "kk": return pad(this.weekYear % 100);
          case "WW": return pad(this.weekNumber);
          case "W": return String(this.weekNumber);
          case "ooo": return pad(this.ordinal, 3);
          case "o": return String(this.ordinal);
          case "qq": return pad(this.quarter);
          case "q": return String(this.quarter);
          case "ZZ": case "Z": {
            const off = this.offset;
            return `${off < 0 ? "-" : "+"}${tok === "Z" ? Math.abs(off) / 60 : pad(Math.abs(off) / 60) + ":" + pad(Math.abs(off) % 60)}`;
          }
          case "D": return this.toLocaleString(DATE_SHORT);
          case "DD": return this.toLocaleString(DATE_MED);
          case "DDD": return this.toLocaleString(DATE_FULL);
          case "DDDD": return this.toLocaleString(DATE_HUGE);
          case "t": return this.toLocaleString(TIME_SIMPLE);
          case "T": return this.toLocaleString(TIME_24_SIMPLE);
          case "tt": case "TT": return this.toLocaleString(TIME_WITH_SECONDS);
        }
        return tok;
      });
    }
    toLocaleString(preset = DATE_SHORT, options = {}) {
      if (!this.isValid) return "Invalid DateTime";
      return intl({ ...preset, ...options }, options.locale || LOCALE).format(this._d);
    }
    toRelative(options = {}) {
      const base = options.base ? options.base.ts : Date.now();
      const diff = this.ts - base;
      const rtf = new Intl.RelativeTimeFormat(options.locale || LOCALE, { numeric: "auto" });
      for (const [u, ms] of [["year", 365 * DAY], ["month", 30 * DAY], ["week", 7 * DAY], ["day", DAY], ["hour", 36e5], ["minute", 6e4]]) {
        if (Math.abs(diff) >= ms || u === "minute") return rtf.format(Math.round(diff / ms), options.unit || u);
      }
      return "";
    }
    toRelativeCalendar(options = {}) {
      const base = options.base || DateTime.now();
      const days = Math.round((this.startOf("day").ts - base.startOf("day").ts) / DAY);
      return new Intl.RelativeTimeFormat(options.locale || LOCALE, { numeric: "auto" }).format(days, "day");
    }
    plus(x) {
      const dur = toDuration(x);
      const d = new Date(this.ts);
      const v = dur.values;
      if (v.years) d.setFullYear(d.getFullYear() + v.years);
      if (v.quarters) d.setMonth(d.getMonth() + v.quarters * 3);
      if (v.months) {
        const day = d.getDate();
        d.setDate(1);
        d.setMonth(d.getMonth() + v.months);
        d.setDate(Math.min(day, new Date(d.getFullYear(), d.getMonth() + 1, 0).getDate()));
      }
      if (v.weeks) d.setDate(d.getDate() + v.weeks * 7);
      if (v.days) d.setDate(d.getDate() + v.days);
      const ms = (v.hours || 0) * 36e5 + (v.minutes || 0) * 6e4 + (v.seconds || 0) * 1e3 + (v.milliseconds || 0);
      return new DateTime(d.getTime() + ms);
    }
    minus(x) {
      return this.plus(toDuration(x).negate());
    }
    set(o) {
      const c = { ...this.c, ...o };
      if (o.weekday !== undefined) return this.set({ ...o, weekday: undefined }).plus({ days: o.weekday - this.weekday });
      return DateTime.local(c.year, c.month, c.day, c.hour, c.minute, c.second, c.millisecond);
    }
    startOf(unit) {
      const u = unitOf(unit);
      const { year, month, day, hour, minute, second } = this;
      switch (u) {
        case "years": return DateTime.local(year);
        case "quarters": return DateTime.local(year, (this.quarter - 1) * 3 + 1);
        case "months": return DateTime.local(year, month);
        case "weeks": return DateTime.local(year, month, day).minus({ days: this.weekday - 1 });
        case "days": return DateTime.local(year, month, day);
        case "hours": return DateTime.local(year, month, day, hour);
        case "minutes": return DateTime.local(year, month, day, hour, minute);
        case "seconds": return DateTime.local(year, month, day, hour, minute, second);
      }
      return this;
    }
    endOf(unit) {
      const u = unitOf(unit);
      if (!u || u === "milliseconds") return this;
      return this.startOf(u).plus({ [u]: 1 }).minus({ milliseconds: 1 });
    }
    diff(other, units = "milliseconds") {
      const list = (Array.isArray(units) ? units : [units]).map(unitOf).filter(Boolean);
      const o = toDateTime(other);
      if (list.length === 1 && (list[0] === "months" || list[0] === "years" || list[0] === "quarters")) {
        let months = (this.year - o.year) * 12 + (this.month - o.month);
        const anchor = o.plus({ months });
        const next = o.plus({ months: months + Math.sign(this.ts - anchor.ts || 1) });
        const frac = next.ts === anchor.ts ? 0 : (this.ts - anchor.ts) / Math.abs(next.ts - anchor.ts);
        months += frac;
        const n = list[0] === "years" ? months / 12 : list[0] === "quarters" ? months / 3 : months;
        return new Duration({ [list[0]]: n });
      }
      return Duration.fromMillis(this.ts - o.ts).shiftTo(...list);
    }
    diffNow(units) {
      return this.diff(DateTime.now(), units);
    }
    hasSame(other, unit) {
      const o = toDateTime(other);
      return o.isValid && this.startOf(unit).ts === o.startOf(unit).ts;
    }
    equals(other) {
      return other instanceof DateTime && other.ts === this.ts;
    }
    setLocale() { return this; }
    setZone() { return this; }
    toLocal() { return this; }
    toUTC() { return this; }
    reconfigure() { return this; }
  }

  const DATE_SHORT = { year: "numeric", month: "numeric", day: "numeric" };
  const DATE_MED = { year: "numeric", month: "short", day: "numeric" };
  const DATE_FULL = { year: "numeric", month: "long", day: "numeric" };
  const DATE_HUGE = { year: "numeric", month: "long", day: "numeric", weekday: "long" };
  const TIME_SIMPLE = { hour: "numeric", minute: "2-digit" };
  const TIME_24_SIMPLE = { hour: "2-digit", minute: "2-digit", hourCycle: "h23" };
  const TIME_WITH_SECONDS = { hour: "numeric", minute: "2-digit", second: "2-digit" };
  Object.assign(DateTime, {
    DATE_SHORT, DATE_MED, DATE_FULL, DATE_HUGE, TIME_SIMPLE, TIME_24_SIMPLE, TIME_WITH_SECONDS,
    DATE_MED_WITH_WEEKDAY: { ...DATE_MED, weekday: "short" },
    DATETIME_SHORT: { ...DATE_SHORT, ...TIME_SIMPLE },
    DATETIME_MED: { ...DATE_MED, ...TIME_SIMPLE },
    DATETIME_FULL: { ...DATE_FULL, ...TIME_SIMPLE },
  });

  class Interval {
    constructor(start, end) {
      this.start = start;
      this.end = end;
    }
    static fromDateTimes(a, b) {
      return new Interval(toDateTime(a), toDateTime(b));
    }
    static after(a, d) {
      return new Interval(toDateTime(a), toDateTime(a).plus(d));
    }
    static before(b, d) {
      return new Interval(toDateTime(b).minus(d), toDateTime(b));
    }
    get isValid() { return this.start.isValid && this.end.isValid && this.start.ts <= this.end.ts; }
    contains(d) { const t = toDateTime(d).ts; return this.start.ts <= t && t < this.end.ts; }
    length(unit = "milliseconds") { return this.end.diff(this.start, unit).as(unit); }
    toDuration(unit) { return this.end.diff(this.start, unit); }
    overlaps(o) { return this.start.ts < o.end.ts && o.start.ts < this.end.ts; }
    splitBy(d) {
      const out = [];
      for (let s = this.start; s.ts < this.end.ts; ) {
        const e = DateTime.min(s.plus(d), this.end);
        out.push(new Interval(s, e));
        s = e;
      }
      return out;
    }
    toString() { return `${this.start.toISO()}/${this.end.toISO()}`; }
  }

  function toDateTime(x) {
    if (x instanceof DateTime) return x;
    if (x instanceof Date) return DateTime.fromJSDate(x);
    if (typeof x === "number") return DateTime.fromMillis(x);
    return parseDate(x) || DateTime.invalid("not a date");
  }

  /** `dv.date`: a DateTime, a date text (ISO, `today`, `sow`, …), a link to a daily note. */
  function parseDate(x) {
    if (x === null || x === undefined) return null;
    if (x instanceof DateTime) return x;
    if (x instanceof Date) return DateTime.fromJSDate(x);
    if (typeof x === "number") return DateTime.fromMillis(x);
    if (x instanceof Link) {
      const page = pageFor(x.path);
      return (page && page.file.day) || null;
    }
    const s = String(x).trim().toLowerCase();
    const today = DateTime.now().startOf("day");
    switch (s) {
      case "now": return DateTime.now();
      case "today": return today;
      case "tomorrow": return today.plus({ days: 1 });
      case "yesterday": return today.minus({ days: 1 });
      case "sow": return today.startOf("week");
      case "eow": return today.endOf("week");
      case "som": return today.startOf("month");
      case "eom": return today.endOf("month");
      case "soq": return today.startOf("quarter");
      case "eoq": return today.endOf("quarter");
      case "soy": return today.startOf("year");
      case "eoy": return today.endOf("year");
    }
    const d = DateTime.fromISO(String(x).trim());
    return d.isValid ? d : null;
  }

  // ---------------------------------------------------------------------------
  // Links

  const fileTitle = (path) => {
    const name = String(path).split("/").pop();
    return name.endsWith(".md") ? name.slice(0, -3) : name;
  };

  class Link {
    constructor(o) {
      this.path = o.path;
      this.display = o.display || undefined;
      this.subpath = o.subpath || undefined;
      this.embed = !!o.embed;
      this.type = o.type || "file";
    }
    static file(path, embed = false, display) {
      return new Link({ path, embed, display, type: "file" });
    }
    static header(path, header, embed = false, display) {
      return new Link({ path, subpath: header, embed, display, type: "header" });
    }
    static block(path, blockId, embed = false, display) {
      return new Link({ path, subpath: blockId, embed, display, type: "block" });
    }
    static infer(linkpath, embed = false, display) {
      const [path, sub] = String(linkpath).split("#");
      if (sub === undefined) return Link.file(path, embed, display);
      if (sub.startsWith("^")) return Link.block(path, sub.slice(1), embed, display);
      return Link.header(path, sub, embed, display);
    }
    static isLink(x) {
      return x instanceof Link;
    }
    withPath(path) { return new Link({ ...this, path }); }
    withDisplay(display) { return new Link({ ...this, display }); }
    withHeader(header) { return Link.header(this.path, header, this.embed, this.display); }
    toFile() { return Link.file(this.path, this.embed, this.display); }
    toEmbed() { return new Link({ ...this, embed: true }); }
    fromEmbed() { return new Link({ ...this, embed: false }); }
    equals(o) {
      return o instanceof Link && o.path === this.path && o.type === this.type && o.subpath === this.subpath;
    }
    obsidianLink() {
      if (!this.subpath) return this.path;
      return `${this.path}#${this.type === "block" ? "^" : ""}${this.subpath}`;
    }
    fileName() {
      return fileTitle(this.path);
    }
    markdown() {
      const display = this.display || (this.subpath ? `${this.fileName()} > ${this.subpath}` : this.fileName());
      return `${this.embed ? "!" : ""}[[${this.obsidianLink()}|${display}]]`;
    }
    toString() {
      return this.markdown();
    }
    toObject() {
      return { path: this.path, type: this.type, subpath: this.subpath, display: this.display, embed: this.embed };
    }
    toJSON() {
      return this.toObject();
    }
  }

  /** A link written as `target#heading|display` in `from`. */
  function linkFrom(inner, embed, from) {
    const bar = inner.indexOf("|");
    const target = bar < 0 ? inner : inner.slice(0, bar);
    const display = bar < 0 ? undefined : inner.slice(bar + 1);
    const hash = target.indexOf("#");
    const file = hash < 0 ? target : target.slice(0, hash);
    const sub = hash < 0 ? undefined : target.slice(hash + 1);
    const path = file ? native.resolve(file, from) || (file.endsWith(".md") ? file : `${file}.md`) : from;
    if (sub === undefined) return Link.file(path, embed, display);
    return sub.startsWith("^") ? Link.block(path, sub.slice(1), embed, display) : Link.header(path, sub, embed, display);
  }

  // ---------------------------------------------------------------------------
  // Values: types, comparison, parsing

  const IS_DATA_ARRAY = Symbol("DataArray");
  const isArrayLike = (v) => Array.isArray(v) || !!(v && v[IS_DATA_ARRAY]);

  function typeOf(v) {
    if (v === null || v === undefined) return "null";
    if (typeof v === "number") return Number.isNaN(v) ? "null" : "number";
    if (typeof v === "string") return "string";
    if (typeof v === "boolean") return "boolean";
    if (typeof v === "function") return "function";
    if (v instanceof DateTime) return "date";
    if (v instanceof Duration) return "duration";
    if (v instanceof Link) return "link";
    if (isArrayLike(v)) return "array";
    if (v instanceof El) return "html";
    return "object";
  }

  const TYPE_ORDER = ["null", "boolean", "number", "string", "date", "duration", "link", "array", "object", "html", "function"];
  const collator = new Intl.Collator(LOCALE, { numeric: true, sensitivity: "base" });

  function compare(a, b) {
    const ta = typeOf(a);
    const tb = typeOf(b);
    if (ta !== tb) return TYPE_ORDER.indexOf(ta) - TYPE_ORDER.indexOf(tb);
    switch (ta) {
      case "null": return 0;
      case "boolean": return a === b ? 0 : a ? 1 : -1;
      case "number": return a === b ? 0 : a < b ? -1 : 1;
      case "string": return collator.compare(a, b) || (a < b ? -1 : a > b ? 1 : 0);
      case "date": case "duration": return Math.sign(a.valueOf() - b.valueOf());
      case "link": return compare(a.path, b.path) || compare(a.subpath || "", b.subpath || "") || compare(a.display || "", b.display || "");
      case "array": {
        const x = [...a];
        const y = [...b];
        for (let i = 0; i < Math.min(x.length, y.length); i++) {
          const c = compare(x[i], y[i]);
          if (c) return c;
        }
        return x.length - y.length;
      }
      case "object": {
        const ka = Object.keys(a).sort();
        const kb = Object.keys(b).sort();
        return compare(ka, kb) || compare(ka.map((k) => a[k]), kb.map((k) => b[k]));
      }
    }
    return 0;
  }

  const equal = (a, b) => compare(a, b) === 0;

  function truthy(v) {
    switch (typeOf(v)) {
      case "null": return false;
      case "boolean": return v;
      case "number": return v !== 0;
      case "string": return v.length > 0;
      case "array": return v.length > 0;
      default: return true;
    }
  }

  /** `Due Date` → `due-date`, as Dataview names fields too. */
  const canonical = (key) =>
    String(key)
      .replace(/[^\p{L}\p{N}\s\-_]/gu, "")
      .trim()
      .replace(/\s+/g, "-")
      .toLowerCase();

  function addField(obj, key, value) {
    if (key === "file") return;
    const set = (k) => {
      if (!(k in obj)) obj[k] = value;
      else if (Array.isArray(obj[k]) && obj[`$multi:${k}`]) obj[k].push(value);
      else {
        obj[k] = [obj[k], value];
        Object.defineProperty(obj, `$multi:${k}`, { value: true, enumerable: false, configurable: true });
      }
    };
    set(key);
    const c = canonical(key);
    if (c && c !== key) set(c);
  }

  /** A field's value as Dataview reads it: numbers, booleans, dates, durations, links. */
  function parseValue(raw, from) {
    if (raw === null || raw === undefined) return null;
    if (Array.isArray(raw)) return raw.map((v) => parseValue(v, from));
    if (typeof raw !== "string") return raw;
    const s = raw.trim();
    if (s === "") return null;
    if (/^(true|false)$/i.test(s)) return s.toLowerCase() === "true";
    if (/^[+-]?\d+(\.\d+)?$/.test(s)) return Number(s);
    const link = /^(!?)\[\[([^\]]+)\]\]$/.exec(s);
    if (link) return linkFrom(link[2], link[1] === "!", from);
    if (/^\d{4}-\d{2}(-\d{2})?([T ]\d{1,2}(:\d{2}(:\d{2}(\.\d+)?)?)?(Z|[+-]\d{2}(:?\d{2})?)?)?$/.test(s)) {
      const d = DateTime.fromISO(s);
      if (d.isValid) return d;
    }
    const dur = parseDuration(s);
    if (dur) return dur;
    if (/^"(.*)"$/.test(s)) return s.slice(1, -1);
    if (s.includes("[[") && s.includes(",")) {
      const parts = s.split(/,(?![^[]*\]\])/).map((p) => p.trim());
      if (parts.every((p) => /^!?\[\[[^\]]+\]\]$/.test(p))) return parts.map((p) => parseValue(p, from));
    }
    return s;
  }

  // ---------------------------------------------------------------------------
  // DataArray

  class DataArrayImpl {
    constructor(values) {
      this.values = values;
    }
    get length() { return this.values.length; }
    where(pred) { return wrap(this.values.filter(pred)); }
    filter(pred) { return this.where(pred); }
    map(f) { return wrap(this.values.map(f)); }
    flatMap(f) { return wrap(this.values.flatMap((v, i, a) => { const r = f(v, i, a); return isArrayLike(r) ? [...r] : [r]; })); }
    mutate(f) { this.values.forEach(f); return wrap(this.values); }
    limit(n) { return wrap(this.values.slice(0, n)); }
    slice(a, b) { return wrap(this.values.slice(a, b)); }
    concat(other) { return wrap(this.values.concat(isArrayLike(other) ? [...other] : [other])); }
    indexOf(el, from) { return this.findIndex((v) => equal(v, el), from); }
    find(pred) { return this.values.find(pred); }
    findIndex(pred, from = 0) { for (let i = from; i < this.values.length; i++) if (pred(this.values[i], i, this.values)) return i; return -1; }
    includes(el) { return this.values.some((v) => equal(v, el)); }
    join(sep = ", ") { return this.values.map(display).join(sep); }
    sort(key, direction = "asc", comparator = compare) {
      const k = typeof key === "function" ? key : key === undefined ? (x) => x : (x) => x[key];
      const sign = String(direction).toLowerCase() === "desc" ? -1 : 1;
      const keyed = this.values.map((v, i) => ({ v, k: k(v), i }));
      keyed.sort((a, b) => sign * comparator(a.k, b.k) || a.i - b.i);
      return wrap(keyed.map((x) => x.v));
    }
    sortInPlace(key, direction, comparator) {
      this.values = this.sort(key, direction, comparator).values;
      return this;
    }
    groupBy(key, comparator = compare) {
      const groups = [];
      for (const v of this.values) {
        const k = key(v);
        const g = groups.find((x) => comparator(x.key, k) === 0);
        if (g) g.rows.push(v);
        else groups.push({ key: k, rows: [v] });
      }
      groups.sort((a, b) => comparator(a.key, b.key));
      return wrap(groups.map((g) => ({ key: g.key, rows: wrap(g.rows) })));
    }
    groupIn(key, comparator = compare) {
      if (this.values.every((v) => v && "key" in v && v.rows && v.rows[IS_DATA_ARRAY])) {
        return wrap(this.values.map((g) => ({ key: g.key, rows: g.rows.groupIn(key, comparator) })));
      }
      return this.groupBy(key, comparator);
    }
    distinct(key = (x) => x, comparator = compare) {
      const seen = [];
      const out = [];
      for (const v of this.values) {
        const k = key(v);
        if (!seen.some((s) => comparator(s, k) === 0)) {
          seen.push(k);
          out.push(v);
        }
      }
      return wrap(out);
    }
    every(f) { return this.values.every(f); }
    some(f) { return this.values.some(f); }
    none(f) { return !this.values.some(f); }
    first() { return this.values[0]; }
    last() { return this.values[this.values.length - 1]; }
    to(key) {
      const out = [];
      for (const v of this.values) {
        const x = field(v, key);
        if (isArrayLike(x)) out.push(...x);
        else if (x !== undefined) out.push(x);
      }
      return wrap(out);
    }
    into(key) {
      const out = [];
      for (const v of this.values) {
        const x = field(v, key);
        if (isArrayLike(x)) for (const y of x) isArrayLike(y) ? out.push(...y) : out.push(y);
        else if (x !== undefined) out.push(x);
      }
      return wrap(out);
    }
    expand(key) {
      const out = [];
      const queue = [...this.values];
      while (queue.length) {
        const v = queue.shift();
        out.push(v);
        const next = field(v, key);
        if (isArrayLike(next)) queue.push(...next);
      }
      return wrap(out);
    }
    forEach(f) { this.values.forEach(f); }
    array() { return [...this.values]; }
    toString() { return this.join(); }
    toJSON() { return this.values; }
    [Symbol.iterator]() { return this.values[Symbol.iterator](); }
  }

  function wrap(values) {
    if (values && values[IS_DATA_ARRAY]) return values;
    const list = Array.isArray(values) ? values : values === null || values === undefined ? [] : typeof values[Symbol.iterator] === "function" && typeof values !== "string" ? [...values] : [values];
    const impl = new DataArrayImpl(list);
    return new Proxy(impl, {
      get(target, prop) {
        if (prop === IS_DATA_ARRAY) return true;
        if (typeof prop === "symbol") return target[prop];
        if (prop === "then") return undefined;
        if (prop in target) {
          const v = target[prop];
          return typeof v === "function" ? v.bind(target) : v;
        }
        if (/^\d+$/.test(prop)) return target.values[Number(prop)];
        return target.to(prop);
      },
      set(target, prop, value) {
        if (/^\d+$/.test(String(prop))) target.values[Number(prop)] = value;
        else target[prop] = value;
        return true;
      },
      has(target, prop) {
        return prop in target || (/^\d+$/.test(String(prop)) && Number(prop) < target.values.length);
      },
    });
  }

  /** `obj.key` as Dataview reads it: arrays map over their elements, links reach into their note. */
  function field(obj, key) {
    if (obj === null || obj === undefined) return undefined;
    if (isArrayLike(obj) && !(key in Array.prototype)) return wrap(obj).to(key);
    if (obj instanceof Link) {
      if (key in obj) return obj[key];
      const page = pageFor(obj.path);
      return page ? field(page, key) : undefined;
    }
    if (typeof obj !== "object" && typeof obj !== "function") {
      if (typeof obj === "string" && key === "length") return obj.length;
      return undefined;
    }
    if (key in obj) return obj[key];
    const c = canonical(key);
    if (c in obj) return obj[c];
    return undefined;
  }

  // ---------------------------------------------------------------------------
  // The vault: pages from the index

  const vault = { gen: -1, records: new Map(), pages: new Map(), folders: [], files: [] };

  /** Bring pages up to date with the index (cheap when nothing changed). */
  function sync() {
    const gen = native.gen();
    if (gen === vault.gen) return;
    const r = native.index(vault.gen < 0 ? 0 : vault.gen);
    if (r.full) {
      vault.records.clear();
      vault.pages.clear();
    }
    for (const p of r.removed) {
      vault.records.delete(p);
      vault.pages.delete(p);
    }
    for (const rec of r.pages) vault.records.set(rec.path, rec);
    for (const rec of r.pages) vault.pages.set(rec.path, pageOf(rec));
    vault.folders = r.folders;
    vault.files = r.files;
    vault.gen = r.gen;
    // Backlinks, from everyone's links.
    const inlinks = new Map();
    for (const page of vault.pages.values()) {
      for (const l of page.file.outlinks) {
        if (l.path === page.file.path) continue;
        if (!inlinks.has(l.path)) inlinks.set(l.path, []);
        const list = inlinks.get(l.path);
        if (!list.some((x) => x.path === page.file.path)) list.push(Link.file(page.file.path));
      }
    }
    for (const page of vault.pages.values()) page.file.inlinks = wrap(inlinks.get(page.file.path) || []);
  }

  function pageFor(path) {
    if (!path) return undefined;
    const p = String(path);
    return vault.pages.get(p) || vault.pages.get(`${p}.md`) || vault.pages.get(native.resolve(p) || "");
  }

  const DAY_IN_NAME = /(\d{4})-?(\d{2})-?(\d{2})/;

  function pageOf(rec) {
    const path = rec.path;
    const slash = path.lastIndexOf("/");
    const folder = slash < 0 ? "" : path.slice(0, slash);
    const name = fileTitle(path);
    const page = {};
    const front = rec.frontmatter || {};
    for (const [k, v] of Object.entries(front)) addField(page, k, parseValue(v, path));
    for (const [k, v] of rec.fields) addField(page, k, parseValue(v, path));
    const etags = rec.tags;
    const tags = [];
    for (const t of etags) {
      const parts = t.slice(1).split("/");
      for (let i = 1; i <= parts.length; i++) {
        const x = `#${parts.slice(0, i).join("/")}`;
        if (!tags.includes(x)) tags.push(x);
      }
    }
    const aliasField = front.aliases ?? front.alias;
    const aliases = aliasField === null || aliasField === undefined ? [] : Array.isArray(aliasField) ? aliasField : String(aliasField).split(",").map((a) => a.trim());
    const items = rec.lists.map((li) => listItem(li, path));
    const byLine = new Map(items.map((i) => [i.line, i]));
    for (const item of items) {
      if (item.parent !== undefined && byLine.has(item.parent)) byLine.get(item.parent).children.push(item);
    }
    const fully = (i) => (i.task ? i.completed : true) && i.children.every(fully);
    for (const item of items) if (item.task) item.fullyCompleted = fully(item);
    const ctime = DateTime.fromMillis(rec.ctime);
    const mtime = DateTime.fromMillis(rec.mtime);
    const m = DAY_IN_NAME.exec(name);
    let day = m ? DateTime.fromISO(`${m[1]}-${m[2]}-${m[3]}`) : null;
    if (!(day && day.isValid)) day = page.date instanceof DateTime ? page.date : undefined;
    const outlinks = rec.links.map((l) => Link.file(l.path || (l.target.endsWith(".md") ? l.target : `${l.target}.md`), l.embed));
    page.file = {
      path,
      folder,
      name,
      link: Link.file(path),
      outlinks: wrap(outlinks),
      inlinks: wrap([]),
      etags: wrap(etags),
      tags: wrap(tags),
      aliases: wrap(aliases),
      lists: wrap(items),
      tasks: wrap(items.filter((i) => i.task)),
      ctime,
      cday: ctime.startOf("day"),
      mtime,
      mday: mtime.startOf("day"),
      size: rec.size,
      ext: "md",
      day,
      starred: false,
      frontmatter: front,
    };
    return page;
  }

  function listItem(li, path) {
    const section = li.section ? Link.header(path, li.section) : Link.file(path);
    const item = {
      symbol: li.symbol,
      link: li.block ? Link.block(path, li.block) : section,
      section,
      header: section,
      text: li.text,
      tags: wrap(li.tags),
      line: li.line,
      lineCount: li.lineCount,
      outlinks: wrap(li.links.map((l) => Link.file(l.path || `${l.target}.md`, l.embed))),
      path,
      children: [],
      task: li.status !== null,
      annotated: li.fields.length > 0,
      position: { start: { line: li.line, col: 0, offset: 0 }, end: { line: li.line + li.lineCount - 1, col: 0, offset: 0 } },
      parent: li.parent === null ? undefined : li.parent,
      blockId: li.block || undefined,
      real: true,
    };
    item.subtasks = item.children;
    if (item.task) {
      item.status = li.status;
      item.checked = li.status !== " ";
      item.completed = li.status === "x" || li.status === "X";
      item.fullyCompleted = item.completed;
      for (const [k, v] of Object.entries(li.dates || {})) if (v) item[k] = DateTime.fromISO(v);
    }
    for (const [k, v] of li.fields) addField(item, k, parseValue(v, path));
    Object.defineProperty(item, "$raw", { value: li.raw, enumerable: false });
    return item;
  }

  // ---------------------------------------------------------------------------
  // Sources: `"folder"`, `#tag`, `[[note]]`, `outgoing([[note]])`, and / or / -

  function sourcePaths(text, origin) {
    sync();
    const all = () => new Set(vault.pages.keys());
    if (text === undefined || text === null || String(text).trim() === "") return all();
    const tokens = lex(String(text));
    let at = 0;
    const peek = () => tokens[at];
    const word = (t, w) => t && t.t === "id" && t.v.toLowerCase() === w;
    const parseOr = () => {
      let left = parseAnd();
      while (word(peek(), "or") || (peek() && peek().t === "op" && peek().v === "|")) {
        at++;
        const right = parseAnd();
        left = new Set([...left, ...right]);
      }
      return left;
    };
    const parseAnd = () => {
      let left = parseNot();
      while (word(peek(), "and") || (peek() && peek().t === "op" && peek().v === "&")) {
        at++;
        const right = parseNot();
        left = new Set([...left].filter((p) => right.has(p)));
      }
      return left;
    };
    const parseNot = () => {
      const t = peek();
      if (t && t.t === "op" && (t.v === "-" || t.v === "!")) {
        at++;
        const inner = parseNot();
        return new Set([...all()].filter((p) => !inner.has(p)));
      }
      return parseAtom();
    };
    const parseAtom = () => {
      const t = tokens[at++];
      if (!t) throw new Error("Expected a source");
      if (t.t === "op" && t.v === "(") {
        const inner = parseOr();
        if (!(peek() && peek().v === ")")) throw new Error("Expected ) in the source");
        at++;
        return inner;
      }
      if (t.t === "str") return folderPaths(t.v);
      if (t.t === "tag") return tagPaths(t.v);
      if (t.t === "link") return linkedPaths(t.v, origin, "in");
      if (word(t, "outgoing") && peek() && peek().v === "(") {
        at++;
        const l = tokens[at++];
        if (!l || l.t !== "link") throw new Error("outgoing() takes a link");
        if (!(peek() && peek().v === ")")) throw new Error("Expected ) after outgoing(");
        at++;
        return linkedPaths(l.v, origin, "out");
      }
      throw new Error(`Unrecognized source: ${t.v}`);
    };
    const result = parseOr();
    if (at < tokens.length) throw new Error(`Unexpected "${tokens[at].v}" in the source`);
    return result;
  }

  function folderPaths(folder) {
    const f = folder.replace(/^\/+|\/+$/g, "");
    const out = new Set();
    for (const p of vault.pages.keys()) {
      if (!f || p.startsWith(`${f}/`) || p === f || p === `${f}.md`) out.add(p);
    }
    return out;
  }

  function tagPaths(tag) {
    const t = tag.toLowerCase();
    const out = new Set();
    for (const [p, page] of vault.pages) if (page.file.tags.values.some((x) => x.toLowerCase() === t)) out.add(p);
    return out;
  }

  function linkedPaths(inner, origin, direction) {
    const target = inner === "" || inner === "#" ? Link.file(origin) : linkFrom(inner, false, origin);
    const page = pageFor(target.path);
    if (!page) return new Set();
    const links = direction === "in" ? page.file.inlinks : page.file.outlinks;
    return new Set(links.values.map((l) => l.path).filter((p) => vault.pages.has(p)));
  }

  function sourcePages(text, origin) {
    const paths = [...sourcePaths(text, origin)].sort();
    return paths.map((p) => vault.pages.get(p)).filter(Boolean);
  }

  // ---------------------------------------------------------------------------
  // DQL: tokens

  const IDENT_START = /[\p{L}_]/u;
  const IDENT = /[\p{L}\p{N}_\-]/u;
  const TAG_CHAR = /[\p{L}\p{N}_\-/]/u;

  function lex(src) {
    const out = [];
    let i = 0;
    while (i < src.length) {
      const c = src[i];
      if (/\s/.test(c)) {
        i++;
        continue;
      }
      if (c === "/" && src[i + 1] === "/") {
        while (i < src.length && src[i] !== "\n") i++;
        continue;
      }
      const start = i;
      if (c === '"') {
        let s = "";
        i++;
        while (i < src.length && src[i] !== '"') {
          if (src[i] === "\\" && i + 1 < src.length) {
            const n = src[++i];
            s += n === "n" ? "\n" : n === "t" ? "\t" : n;
          } else s += src[i];
          i++;
        }
        if (src[i] !== '"') throw new Error("A string is missing its closing quote");
        i++;
        out.push({ t: "str", v: s, s: start, e: i });
        continue;
      }
      if (c === "[" && src[i + 1] === "[") {
        const end = src.indexOf("]]", i + 2);
        if (end < 0) throw new Error("A link is missing its closing ]]");
        out.push({ t: "link", v: src.slice(i + 2, end), s: start, e: end + 2 });
        i = end + 2;
        continue;
      }
      if (c === "#" && i + 1 < src.length && TAG_CHAR.test(src[i + 1])) {
        i++;
        while (i < src.length && TAG_CHAR.test(src[i])) i++;
        out.push({ t: "tag", v: src.slice(start, i), s: start, e: i });
        continue;
      }
      if (/[0-9]/.test(c)) {
        while (i < src.length && /[0-9]/.test(src[i])) i++;
        if (src[i] === "." && /[0-9]/.test(src[i + 1] || "")) {
          i++;
          while (i < src.length && /[0-9]/.test(src[i])) i++;
        }
        out.push({ t: "num", v: Number(src.slice(start, i)), s: start, e: i });
        continue;
      }
      if (IDENT_START.test(c)) {
        while (i < src.length && IDENT.test(src[i])) {
          // A dash ends the name when it is followed by a space (`a - b`).
          if (src[i] === "-" && !IDENT.test(src[i + 1] || " ")) break;
          i++;
        }
        out.push({ t: "id", v: src.slice(start, i), s: start, e: i });
        continue;
      }
      const two = src.slice(i, i + 2);
      if (["=>", "!=", "<=", ">=", "=="].includes(two)) {
        out.push({ t: "op", v: two === "==" ? "=" : two, s: start, e: i + 2 });
        i += 2;
        continue;
      }
      if ("=<>+-*/%!&|()[]{},.:".includes(c)) {
        out.push({ t: "op", v: c, s: start, e: i + 1 });
        i++;
        continue;
      }
      throw new Error(`Unexpected "${c}"`);
    }
    return out;
  }

  // ---------------------------------------------------------------------------
  // DQL: expressions

  const CLAUSES = new Set(["from", "where", "sort", "group", "flatten", "limit"]);
  const DATE_LITERAL = /^\s*(\d{4}-\d{2}(-\d{2}([T ][\d:.]+(Z|[+-]\d{2}:?\d{2})?)?)?|today|now|tomorrow|yesterday|sow|eow|som|eom|soq|eoq|soy|eoy)\s*$/i;
  const DUR_LITERAL = /^\s*([+-]?\d+(\.\d+)?\s*[a-z]+\s*,?\s*)+$/i;

  class Parser {
    constructor(src) {
      this.src = src;
      this.tokens = lex(src);
      this.at = 0;
    }
    peek(k = 0) {
      return this.tokens[this.at + k];
    }
    next() {
      return this.tokens[this.at++];
    }
    is(v, k = 0) {
      const t = this.peek(k);
      return !!t && t.t === "op" && t.v === v;
    }
    word(w, k = 0) {
      const t = this.peek(k);
      return !!t && t.t === "id" && t.v.toLowerCase() === w;
    }
    expect(v) {
      if (!this.is(v)) throw new Error(`Expected "${v}"${this.peek() ? ` before "${this.peek().v}"` : " at the end"}`);
      return this.next();
    }
    done() {
      return this.at >= this.tokens.length;
    }
    atClause() {
      const t = this.peek();
      return !t || (t.t === "id" && CLAUSES.has(t.v.toLowerCase()) && (t.v.toLowerCase() !== "group" || this.word("by", 1)));
    }
    expr() {
      return this.binary(0);
    }
    binary(min) {
      let left = this.unary();
      for (;;) {
        const t = this.peek();
        if (!t) return left;
        const op = t.t === "op" ? t.v : t.t === "id" ? t.v.toLowerCase() : null;
        const prec = { or: 1, "|": 1, and: 2, "&": 2, "=": 3, "!=": 3, "<": 3, ">": 3, "<=": 3, ">=": 3, "+": 4, "-": 4, "*": 5, "/": 5, "%": 5 }[op];
        if (!prec || prec <= min) return left;
        this.next();
        const right = this.binary(prec);
        left = { k: "bin", op: op === "|" ? "or" : op === "&" ? "and" : op, left, right };
      }
    }
    unary() {
      if (this.is("!")) {
        this.next();
        return { k: "not", e: this.unary() };
      }
      if (this.is("-")) {
        this.next();
        return { k: "neg", e: this.unary() };
      }
      return this.postfix(this.primary());
    }
    postfix(e) {
      for (;;) {
        if (this.is(".") && this.peek(1) && this.peek(1).t === "id") {
          this.next();
          e = { k: "field", e, name: this.next().v };
        } else if (this.is("[")) {
          this.next();
          const index = this.expr();
          this.expect("]");
          e = { k: "index", e, index };
        } else if (this.is("(") && e.k === "var") {
          e = { k: "call", name: e.name, args: this.args() };
        } else return e;
      }
    }
    args() {
      this.expect("(");
      const args = [];
      while (!this.is(")")) {
        args.push(this.expr());
        if (!this.is(")")) this.expect(",");
      }
      this.expect(")");
      return args;
    }
    /** The raw text between `(` (the current token) and its `)`. */
    rawCall() {
      const open = this.peek();
      let depth = 0;
      for (let j = this.at; j < this.tokens.length; j++) {
        const t = this.tokens[j];
        if (t.t === "op" && t.v === "(") depth++;
        if (t.t === "op" && t.v === ")" && --depth === 0) return { text: this.src.slice(open.e, t.s), end: j + 1 };
      }
      return null;
    }
    primary() {
      const t = this.next();
      if (!t) throw new Error("The query ends too early");
      switch (t.t) {
        case "num": return { k: "lit", v: t.v };
        case "str": return { k: "lit", v: t.v };
        case "link": return { k: "link", v: t.v };
        case "tag": return { k: "lit", v: t.v };
      }
      if (t.t === "op") {
        if (t.v === "(") {
          // A lambda, `(x, y) => …`, or parentheses.
          let j = this.at;
          const params = [];
          while (this.tokens[j] && this.tokens[j].t === "id") {
            params.push(this.tokens[j].v);
            j++;
            if (this.tokens[j] && this.tokens[j].t === "op" && this.tokens[j].v === ",") j++;
            else break;
          }
          if (this.tokens[j] && this.tokens[j].v === ")" && this.tokens[j + 1] && this.tokens[j + 1].v === "=>") {
            this.at = j + 2;
            return { k: "lambda", params, body: this.expr() };
          }
          const e = this.expr();
          this.expect(")");
          return e;
        }
        if (t.v === "[") {
          const items = [];
          while (!this.is("]")) {
            items.push(this.expr());
            if (!this.is("]")) this.expect(",");
          }
          this.expect("]");
          return { k: "list", items };
        }
        if (t.v === "{") {
          const entries = [];
          while (!this.is("}")) {
            const key = this.next();
            if (!key || (key.t !== "id" && key.t !== "str")) throw new Error("Expected a key in the object");
            this.expect(":");
            entries.push([key.v, this.expr()]);
            if (!this.is("}")) this.expect(",");
          }
          this.expect("}");
          return { k: "object", entries };
        }
        throw new Error(`Unexpected "${t.v}"`);
      }
      // A name.
      const lower = t.v.toLowerCase();
      if (lower === "true" || lower === "false") return { k: "lit", v: lower === "true" };
      if (lower === "null") return { k: "lit", v: null };
      if ((lower === "date" || lower === "dur") && this.is("(")) {
        const raw = this.rawCall();
        if (raw && (lower === "date" ? DATE_LITERAL : DUR_LITERAL).test(raw.text) && !/["(]/.test(raw.text)) {
          this.at = raw.end;
          return { k: "lit", v: lower === "date" ? parseDate(raw.text.trim()) : parseDuration(raw.text) };
        }
      }
      return { k: "var", name: t.v };
    }
  }

  function parseExpression(src) {
    const p = new Parser(src);
    const e = p.expr();
    if (!p.done()) throw new Error(`Unexpected "${p.peek().v}"`);
    return e;
  }

  function evaluate(e, ctx) {
    switch (e.k) {
      case "lit": return e.v;
      case "link": return e.v === "" ? Link.file(ctx.origin) : linkFrom(e.v, false, ctx.origin);
      case "var": {
        if (ctx.vars && e.name in ctx.vars) return ctx.vars[e.name];
        if (e.name === "this") return ctx.this;
        const v = field(ctx.row, e.name);
        return v === undefined ? null : v;
      }
      case "field": {
        const v = field(evaluate(e.e, ctx), e.name);
        return v === undefined ? null : v;
      }
      case "index": {
        const obj = evaluate(e.e, ctx);
        const ix = evaluate(e.index, ctx);
        let v;
        if (typeof ix === "number" && isArrayLike(obj)) v = [...obj][ix < 0 ? obj.length + ix : ix];
        else if (typeof ix === "string") v = field(obj, ix);
        return v === undefined ? null : v;
      }
      case "not": return !truthy(evaluate(e.e, ctx));
      case "neg": {
        const v = evaluate(e.e, ctx);
        return v instanceof Duration ? v.negate() : typeof v === "number" ? -v : null;
      }
      case "list": return wrap(e.items.map((x) => evaluate(x, ctx)));
      case "object": return Object.fromEntries(e.entries.map(([k, x]) => [k, evaluate(x, ctx)]));
      case "lambda":
        return (...args) => evaluate(e.body, { ...ctx, vars: { ...(ctx.vars || {}), ...Object.fromEntries(e.params.map((p, i) => [p, args[i]])) } });
      case "call": {
        const f = FUNCTIONS[e.name.toLowerCase()];
        if (!f) throw new Error(`No function "${e.name}"`);
        return f(...e.args.map((a) => evaluate(a, ctx)));
      }
      case "bin": return binary(e.op, e.left, e.right, ctx);
    }
    throw new Error("Can't evaluate this expression");
  }

  function binary(op, l, r, ctx) {
    if (op === "and") return truthy(evaluate(l, ctx)) && truthy(evaluate(r, ctx));
    if (op === "or") return truthy(evaluate(l, ctx)) || truthy(evaluate(r, ctx));
    const a = evaluate(l, ctx);
    const b = evaluate(r, ctx);
    switch (op) {
      case "=": return equal(a, b);
      case "!=": return !equal(a, b);
      case "<": return compare(a, b) < 0;
      case ">": return compare(a, b) > 0;
      case "<=": return compare(a, b) <= 0;
      case ">=": return compare(a, b) >= 0;
    }
    return arithmetic(op, a, b);
  }

  function arithmetic(op, a, b) {
    const ta = typeOf(a);
    const tb = typeOf(b);
    if (ta === "null" || tb === "null") return null;
    if (op === "+" && (ta === "string" || tb === "string")) return display(a) + display(b);
    if (ta === "number" && tb === "number") {
      switch (op) {
        case "+": return a + b;
        case "-": return a - b;
        case "*": return a * b;
        case "/": return a / b;
        case "%": return a % b;
      }
    }
    if (ta === "date" && tb === "duration") return op === "+" ? a.plus(b) : op === "-" ? a.minus(b) : null;
    if (ta === "duration" && tb === "date" && op === "+") return b.plus(a);
    if (ta === "date" && tb === "date" && op === "-") return a.diff(b, ["years", "months", "days", "hours", "minutes", "seconds", "milliseconds"]);
    if (ta === "duration" && tb === "duration") return op === "+" ? a.plus(b) : op === "-" ? a.minus(b) : null;
    if (ta === "duration" && tb === "number") return op === "*" ? a.mapUnits((n) => n * b) : op === "/" ? a.mapUnits((n) => n / b) : null;
    if (ta === "number" && tb === "duration" && op === "*") return b.mapUnits((n) => n * a);
    if (ta === "array" && tb === "array" && op === "+") return wrap([...a, ...b]);
    if (ta === "object" && tb === "object" && op === "+") return { ...a, ...b };
    return null;
  }

  // ---------------------------------------------------------------------------
  // DQL: functions

  const list = (v) => (v === null || v === undefined ? [] : isArrayLike(v) ? [...v] : [v]);
  const vectorize = (f) => (v, ...rest) => (isArrayLike(v) ? wrap([...v].map((x) => f(x, ...rest))) : f(v, ...rest));
  const str = (v) => (v === null || v === undefined ? "" : display(v));

  function containsIn(container, value, exact, fold) {
    const norm = (s) => (fold ? String(s).toLowerCase() : String(s));
    switch (typeOf(container)) {
      case "string": return typeOf(value) === "string" && norm(container).includes(norm(value));
      case "array": return [...container].some((x) => (!exact && typeOf(x) === "string" ? containsIn(x, value, exact, fold) : fold && typeOf(x) === "string" && typeOf(value) === "string" ? norm(x) === norm(value) : equal(x, value)));
      case "object": return typeOf(value) === "string" && value in container;
      case "link": return containsIn(container.path, value, exact, fold);
    }
    return false;
  }

  const FUNCTIONS = {
    contains: (c, v) => containsIn(c, v, false, false),
    icontains: (c, v) => containsIn(c, v, false, true),
    econtains: (c, v) => containsIn(c, v, true, false),
    containsword: (s, w) => (isArrayLike(s) ? [...s].some((x) => FUNCTIONS.containsword(x, w)) : new RegExp(`(^|[^\\p{L}\\p{N}])${String(w).replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}($|[^\\p{L}\\p{N}])`, "iu").test(str(s))),
    length: (v) => (v === null || v === undefined ? 0 : typeof v === "string" || isArrayLike(v) ? v.length : typeof v === "object" ? Object.keys(v).length : 0),
    list: (...xs) => wrap(xs),
    array: (...xs) => wrap(xs),
    object: (...kv) => {
      const o = {};
      for (let i = 0; i + 1 < kv.length; i += 2) o[kv[i]] = kv[i + 1];
      return o;
    },
    date: (x, fmt) => (fmt !== undefined && typeof x === "string" ? DateTime.fromFormat(x, fmt) : parseDate(x)),
    dur: (x) => (x instanceof Duration ? x : parseDuration(str(x))),
    number: (x) => {
      if (typeof x === "number") return x;
      const m = /-?\d+(\.\d+)?/.exec(str(x));
      return m ? Number(m[0]) : null;
    },
    string: (x) => str(x),
    link: (path, d) => (path instanceof Link ? path.withDisplay(d) : linkFrom(String(path), false, currentOrigin).withDisplay(d)),
    embed: (l, e = true) => (l instanceof Link ? (e ? l.toEmbed() : l.fromEmbed()) : null),
    elink: (url, d) => `[${d || url}](${url})`,
    typeof: (v) => typeOf(v),
    round: (n, d = 0) => (typeof n === "number" ? Math.round(n * 10 ** d) / 10 ** d : null),
    trunc: (n) => Math.trunc(n),
    floor: (n) => Math.floor(n),
    ceil: (n) => Math.ceil(n),
    min: (...xs) => { const l = xs.length === 1 ? list(xs[0]) : xs; return l.length ? l.reduce((a, b) => (compare(b, a) < 0 ? b : a)) : null; },
    max: (...xs) => { const l = xs.length === 1 ? list(xs[0]) : xs; return l.length ? l.reduce((a, b) => (compare(b, a) > 0 ? b : a)) : null; },
    minby: (l, f) => list(l).reduce((a, b) => (a === undefined || compare(f(b), f(a)) < 0 ? b : a), undefined) ?? null,
    maxby: (l, f) => list(l).reduce((a, b) => (a === undefined || compare(f(b), f(a)) > 0 ? b : a), undefined) ?? null,
    sum: (l) => list(l).reduce((a, b) => (a === null ? b : arithmetic("+", a, b)), null) ?? 0,
    product: (l) => list(l).reduce((a, b) => a * b, 1),
    average: (l) => { const xs = list(l); return xs.length ? FUNCTIONS.sum(xs) / xs.length : null; },
    reverse: (l) => (typeof l === "string" ? [...l].reverse().join("") : wrap(list(l).reverse())),
    sort: (l, f) => wrap(list(l)).sort(f),
    flat: (l, depth = 1) => wrap(list(l).flat(depth).map((x) => (isArrayLike(x) ? [...x] : x))),
    unique: (l) => wrap(list(l)).distinct(),
    nonnull: (...xs) => wrap((xs.length === 1 && isArrayLike(xs[0]) ? [...xs[0]] : xs).filter((x) => x !== null && x !== undefined)),
    firstvalue: (l) => list(l).find((x) => x !== null && x !== undefined) ?? null,
    all: (l, f) => (f ? list(l).every((x) => truthy(f(x))) : list(l).every(truthy)),
    any: (l, f) => (f ? list(l).some((x) => truthy(f(x))) : list(l).some(truthy)),
    none: (l, f) => !(f ? list(l).some((x) => truthy(f(x))) : list(l).some(truthy)),
    filter: (l, f) => wrap(list(l).filter((x) => truthy(f(x)))),
    map: (l, f) => wrap(list(l).map((x) => f(x))),
    reduce: (l, op) => {
      const xs = list(l);
      if (!xs.length) return null;
      return typeof op === "function" ? xs.reduce((a, b) => op(a, b)) : xs.reduce((a, b) => arithmetic(op, a, b));
    },
    join: (l, sep = ", ") => list(l).map(str).join(sep),
    split: (s, sep, limit) => wrap(str(s).split(new RegExp(sep), limit)),
    replace: vectorize((s, a, b) => str(s).split(a).join(b)),
    regexreplace: vectorize((s, re, b) => str(s).replace(new RegExp(re, "g"), b)),
    regextest: (re, s) => new RegExp(re).test(str(s)),
    regexmatch: (re, s) => new RegExp(`^(?:${re})$`).test(str(s)),
    lower: vectorize((s) => str(s).toLowerCase()),
    upper: vectorize((s) => str(s).toUpperCase()),
    startswith: (s, p) => str(s).startsWith(p),
    endswith: (s, p) => str(s).endsWith(p),
    padleft: (s, n, c = " ") => str(s).padStart(n, c),
    padright: (s, n, c = " ") => str(s).padEnd(n, c),
    substring: (s, a, b) => str(s).substring(a, b),
    truncate: (s, n, suffix = "...") => (str(s).length > n ? str(s).slice(0, Math.max(0, n - suffix.length)) + suffix : str(s)),
    default: vectorize((v, d) => (v === null || v === undefined ? d : v)),
    ldefault: (v, d) => (v === null || v === undefined ? d : v),
    choice: (b, x, y) => (truthy(b) ? x : y),
    striptime: vectorize((d) => (d instanceof DateTime ? d.startOf("day") : null)),
    dateformat: (d, fmt) => (d instanceof DateTime ? d.toFormat(fmt) : null),
    durationformat: (d, fmt) => (d instanceof Duration ? d.toFormat(fmt) : null),
    localtime: (d) => d,
    meta: (l) => (l instanceof Link ? { display: l.display ?? null, embed: l.embed, path: l.path, subpath: l.subpath ?? null, type: l.type } : null),
    extract: (o, ...keys) => Object.fromEntries(keys.map((k) => [k, field(o, k) ?? null])),
    hash: (...xs) => {
      let h = 0;
      for (const c of xs.map(str).join("|")) h = (Math.imul(31, h) + c.codePointAt(0)) | 0;
      return Math.abs(h);
    },
    display: (v) => str(v),
    currencyformat: (n, cur = "USD") => new Intl.NumberFormat(LOCALE, { style: "currency", currency: cur }).format(n),
  };
  /** The note the running block is in (for links written without a path). */
  let currentOrigin = "";

  // ---------------------------------------------------------------------------
  // DQL: queries

  const SETTINGS = {
    renderNullAs: "\\-",
    tableIdColumnName: "File",
    tableGroupColumnName: "Group",
    taskCompletionTracking: false,
    defaultDateFormat: "MMMM dd, yyyy",
    defaultDateTimeFormat: "h:mm a - MMMM dd, yyyy",
  };

  function parseQuery(src) {
    const p = new Parser(src);
    const head = p.next();
    if (!head || head.t !== "id") throw new Error("A query starts with TABLE, LIST, TASK or CALENDAR");
    const q = { type: head.v.toLowerCase(), withoutId: false, fields: [], clauses: [] };
    if (!["table", "list", "task", "calendar"].includes(q.type)) throw new Error(`Unknown query type "${head.v}": use TABLE, LIST or TASK`);
    if (q.type === "calendar") throw new Error("CALENDAR queries aren't supported in Konijn");
    if ((q.type === "table" || q.type === "list") && p.word("without") && p.word("id", 1)) {
      p.at += 2;
      q.withoutId = true;
    }
    while (!p.atClause()) {
      if (q.type === "task") throw new Error(`Unexpected "${p.peek().v}" after TASK`);
      const start = p.peek().s;
      const expr = p.expr();
      const end = p.tokens[p.at - 1].e;
      let name = src.slice(start, end).trim();
      if (p.word("as")) {
        p.next();
        const n = p.next();
        if (!n || (n.t !== "str" && n.t !== "id")) throw new Error("Expected a name after AS");
        name = n.v;
      }
      q.fields.push({ expr, name });
      if (q.type === "list") break;
      if (p.is(",")) p.next();
      else break;
    }
    while (!p.done()) {
      const t = p.next();
      const kw = t.t === "id" ? t.v.toLowerCase() : "";
      if (kw === "from") {
        const start = p.peek() ? p.peek().s : src.length;
        while (!p.atClause()) p.next();
        const end = p.at > 0 && p.tokens[p.at - 1].e > start ? p.tokens[p.at - 1].e : start;
        q.clauses.push({ k: "from", source: src.slice(start, end) });
      } else if (kw === "where") {
        q.clauses.push({ k: "where", expr: p.expr() });
      } else if (kw === "sort") {
        const keys = [];
        do {
          if (p.is(",")) p.next();
          const expr = p.expr();
          let dir = 1;
          if (p.word("asc") || p.word("ascending")) p.next();
          else if (p.word("desc") || p.word("descending")) {
            p.next();
            dir = -1;
          }
          keys.push({ expr, dir });
        } while (p.is(","));
        q.clauses.push({ k: "sort", keys });
      } else if (kw === "group" && p.word("by")) {
        p.next();
        const start = p.peek() ? p.peek().s : src.length;
        const expr = p.expr();
        let name = src.slice(start, p.tokens[p.at - 1].e).trim();
        if (p.word("as")) {
          p.next();
          name = p.next().v;
        }
        q.clauses.push({ k: "group", expr, name });
      } else if (kw === "flatten") {
        const start = p.peek() ? p.peek().s : src.length;
        const expr = p.expr();
        let name = src.slice(start, p.tokens[p.at - 1].e).trim();
        if (p.word("as")) {
          p.next();
          name = p.next().v;
        }
        q.clauses.push({ k: "flatten", expr, name });
      } else if (kw === "limit") {
        const n = p.next();
        if (!n || n.t !== "num") throw new Error("LIMIT takes a number");
        q.clauses.push({ k: "limit", n: n.v });
      } else {
        throw new Error(`Unexpected "${t.v}"`);
      }
    }
    return q;
  }

  /** Run a query: `{ type, headers, values }` (rows for tables, items for lists, tasks for TASK). */
  function executeQuery(src, origin) {
    sync();
    const q = parseQuery(src);
    const self = pageFor(origin) || null;
    const from = q.clauses.find((c) => c.k === "from");
    const pages = sourcePages(from ? from.source : "", origin);
    let rows = q.type === "task" ? pages.flatMap((p) => p.file.tasks.values.map((t) => ({ ...t, file: p.file, $page: p, $task: t }))) : pages;
    let grouped = false;
    const ctxFor = (row) => ({ row, this: self, origin });
    for (const c of q.clauses) {
      if (c.k === "where") rows = rows.filter((row) => truthy(evaluate(c.expr, ctxFor(row))));
      else if (c.k === "sort") {
        const keyed = rows.map((row, i) => ({ row, i, keys: c.keys.map((k) => evaluate(k.expr, ctxFor(row))) }));
        keyed.sort((a, b) => {
          for (let j = 0; j < c.keys.length; j++) {
            const r = compare(a.keys[j], b.keys[j]) * c.keys[j].dir;
            if (r) return r;
          }
          return a.i - b.i;
        });
        rows = keyed.map((x) => x.row);
      } else if (c.k === "limit") rows = rows.slice(0, c.n);
      else if (c.k === "flatten") {
        const out = [];
        for (const row of rows) {
          const v = evaluate(c.expr, ctxFor(row));
          for (const x of isArrayLike(v) ? [...v] : [v]) out.push(Object.assign(Object.create(Object.getPrototypeOf(row)), row, { [c.name]: x }));
        }
        rows = out;
      } else if (c.k === "group") {
        const groups = wrap(rows).groupBy((row) => evaluate(c.expr, ctxFor(row)));
        rows = groups.values.map((g) => ({ key: g.key, rows: g.rows, [c.name]: g.key }));
        grouped = true;
      }
    }
    const value = (row, f) => evaluate(f.expr, ctxFor(row));
    if (q.type === "table") {
      const idName = grouped ? SETTINGS.tableGroupColumnName : SETTINGS.tableIdColumnName;
      const headers = q.withoutId ? q.fields.map((f) => f.name) : [idName, ...q.fields.map((f) => f.name)];
      const values = rows.map((row) => {
        const cells = q.fields.map((f) => value(row, f));
        return q.withoutId ? cells : [grouped ? row.key : row.file.link, ...cells];
      });
      return { type: "table", headers, values };
    }
    if (q.type === "list") {
      const f = q.fields[0];
      if (grouped && !f) {
        // Each group's key, with its notes under it.
        const values = rows.map((g) => ({ key: g.key, rows: g.rows.values.map((r) => r.file.link) }));
        return { type: "list", values, grouped: true };
      }
      if (grouped) {
        // The expression is about the group: `key: value`.
        const values = rows.map((g) => (q.withoutId ? value(g, f) : [g.key, value(g, f)]));
        return { type: "list", values, pair: !q.withoutId };
      }
      const values = rows.map((row) => (f ? (q.withoutId ? value(row, f) : [row.file.link, value(row, f)]) : row.file.link));
      return { type: "list", values, pair: !!f && !q.withoutId };
    }
    // TASK
    const tasks = grouped ? rows.map((g) => ({ key: g.key, rows: g.rows.values.map((r) => r.$task) })) : rows.map((r) => r.$task);
    return { type: "task", values: tasks, grouped };
  }

  // ---------------------------------------------------------------------------
  // Rendering values as rich text

  /** A value as plain text (for joins and string arithmetic). */
  function display(v) {
    switch (typeOf(v)) {
      case "null": return "";
      case "string": return v;
      case "date": return formatDate(v);
      case "duration": return v.toHuman();
      case "link": return v.display || v.fileName();
      case "array": return [...v].map(display).join(", ");
      case "object": return JSON.stringify(v);
      case "html": return v.textContent;
    }
    return String(v);
  }

  /** Dates as the editor shows them: `14 Nov`, `14 Nov 2025`, with the time if there is one. */
  function formatDate(d) {
    if (!d.isValid) return "Invalid date";
    const sameYear = d.year === new Date().getFullYear();
    const months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
    let s = `${d.day} ${months[d.month - 1]}${sameYear ? "" : ` ${d.year}`}`;
    if (d.hour || d.minute || d.second) s += `, ${pad(d.hour)}:${pad(d.minute)}`;
    return s;
  }

  const ENTITIES = { amp: "&", lt: "<", gt: ">", quot: '"', apos: "'", nbsp: " ", mdash: "—", ndash: "–", hellip: "…", laquo: "«", raquo: "»" };
  const decodeEntities = (s) =>
    s.replace(/&(#x[0-9a-f]+|#\d+|[a-z]+);/gi, (all, e) => {
      if (e[0] === "#") return String.fromCodePoint(e[1] === "x" || e[1] === "X" ? parseInt(e.slice(2), 16) : Number(e.slice(1)));
      return ENTITIES[e.toLowerCase()] ?? all;
    });

  const BLOCK_TAGS = new Set(["div", "p", "section", "article", "header", "footer", "blockquote", "li", "ul", "ol", "h1", "h2", "h3", "h4", "h5", "h6", "pre", "table", "tr"]);
  const VOID_TAGS = new Set(["img", "hr", "input", "meta", "link", "wbr", "source"]);
  /** Classes that read as secondary text (`day-preview`, `muted`, `subtitle`…). */
  const QUIET_CLASS = /(^|[-_\s])(preview|subtitle|caption|secondary|description|desc|detail|details|meta|muted|faint|hint|note|sub|small|dim|aside)($|[-_\s])/i;
  /** …and those of them that sit on a line of their own. */
  const LINE_CLASS = /(^|[-_\s])(preview|subtitle|caption|description|desc|detail|details|block)($|[-_\s])/i;

  /** Markdown text with a few HTML tags, as rich parts. */
  function richText(text, base = {}) {
    const s = String(text);
    if (!s.includes("<")) return [{ md: decodeEntities(s), ...base }];
    const parts = [];
    const stack = [];
    let newLine = false;
    const flags = () => Object.assign({}, base, ...stack.map((x) => x.flags));
    const push = (t) => {
      if (!t) return;
      const f = flags();
      const href = stack.map((x) => x.href).filter(Boolean).pop();
      let md = decodeEntities(t);
      if (href) md = `[${md}](${href})`;
      parts.push({ md, ...f, line: newLine || !!f.line });
      newLine = false;
      for (const x of stack) if (x.flags.line) x.flags = { ...x.flags, line: false };
    };
    const re = /<(\/?)([a-zA-Z][a-zA-Z0-9-]*)((?:\s+[^\s=>]+(?:\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+))?)*)\s*(\/?)>/g;
    let last = 0;
    let m;
    while ((m = re.exec(s))) {
      push(s.slice(last, m.index));
      last = re.lastIndex;
      const [, close, rawTag, attrs, selfClose] = m;
      const tag = rawTag.toLowerCase();
      if (tag === "br") {
        newLine = true;
        continue;
      }
      if (close) {
        const i = stack.map((x) => x.tag).lastIndexOf(tag);
        if (i >= 0) stack.splice(i);
        if (BLOCK_TAGS.has(tag)) newLine = true;
        continue;
      }
      if (VOID_TAGS.has(tag) || selfClose) continue;
      const cls = (/\bclass\s*=\s*(?:"([^"]*)"|'([^']*)'|(\S+))/i.exec(attrs) || []).slice(1).find((x) => x !== undefined) || "";
      const href = tag === "a" ? (/\bhref\s*=\s*(?:"([^"]*)"|'([^']*)'|(\S+))/i.exec(attrs) || []).slice(1).find((x) => x !== undefined) : undefined;
      const f = {};
      if (tag === "b" || tag === "strong") f.bold = true;
      if (tag === "i" || tag === "em") f.italic = true;
      if (tag === "s" || tag === "del" || tag === "strike") f.strike = true;
      if (tag === "code" || tag === "kbd" || tag === "samp") f.code = true;
      if (tag === "mark") f.mark = true;
      if (tag === "small" || tag === "sub" || tag === "sup" || (cls && QUIET_CLASS.test(cls))) f.quiet = true;
      if (BLOCK_TAGS.has(tag) || (cls && LINE_CLASS.test(cls))) {
        f.line = parts.length > 0;
      }
      if (/^h[1-6]$/.test(tag)) f.bold = true;
      stack.push({ tag, flags: f, href });
    }
    push(s.slice(last));
    return parts;
  }

  /** A value as rich text: links as `[[path|name]]`, lists one item per line. */
  function rich(v, base = {}) {
    switch (typeOf(v)) {
      case "null": return [{ md: SETTINGS.renderNullAs, quiet: true, ...base }];
      case "string": return richText(v, base);
      case "link": return [{ md: v.markdown(), ...base }];
      case "array": {
        const out = [];
        [...v].forEach((x, i) => {
          const r = rich(x, base);
          if (i > 0 && r.length) r[0] = { ...r[0], line: true };
          out.push(...r);
        });
        return out;
      }
      case "object": {
        const out = [];
        Object.entries(v).forEach(([k, x], i) => {
          const r = rich(x, base);
          out.push({ md: `${k}: `, line: i > 0, ...base, bold: true }, ...r);
        });
        return out;
      }
      case "html": return v.rich(base);
    }
    return [{ md: display(v).replace(/[\\*_`~=[\]<>#|]/g, "\\$&"), ...base }];
  }

  // ---------------------------------------------------------------------------
  // Output: an element tree, so code can keep changing what it made

  class El {
    constructor(tag, content, o = {}) {
      this.tag = String(tag || "div").toLowerCase();
      this.children = [];
      this.classes = new Set();
      this.attrs = {};
      this.style = {};
      this.dataset = {};
      if (content !== undefined) this.children.push({ value: content });
      if (o.text !== undefined) this.children.push({ value: String(o.text) });
      for (const c of [].concat(o.cls || [])) for (const x of String(c).split(/\s+/)) if (x) this.classes.add(x);
      Object.assign(this.attrs, o.attr || {});
      if (o.title) this.attrs.title = o.title;
      if (o.href) this.attrs.href = o.href;
    }
    createEl(tag, o = {}, cb) {
      const e = new El(tag, undefined, typeof o === "string" ? { text: o } : o);
      this.children.push(e);
      if (typeof cb === "function") cb(e);
      return e;
    }
    createDiv(o, cb) { return this.createEl("div", o, cb); }
    createSpan(o, cb) { return this.createEl("span", o, cb); }
    appendChild(e) { this.children.push(e); return e; }
    append(...xs) { for (const x of xs) this.children.push(x instanceof El ? x : { value: String(x) }); }
    prepend(...xs) { this.children.unshift(...xs.map((x) => (x instanceof El ? x : { value: String(x) }))); }
    appendText(t) { this.children.push({ value: String(t) }); }
    setText(t) { this.children = [{ value: String(t) }]; }
    empty() { this.children = []; }
    remove() { this.removed = true; }
    detach() { this.removed = true; }
    addClass(...c) { c.flat().forEach((x) => this.classes.add(x)); }
    addClasses(c) { this.addClass(...c); }
    removeClass(...c) { c.flat().forEach((x) => this.classes.delete(x)); }
    toggleClass(c, on) { (on ?? !this.classes.has(c)) ? this.classes.add(c) : this.classes.delete(c); }
    hasClass(c) { return this.classes.has(c); }
    get classList() {
      const el = this;
      return { add: (...c) => el.addClass(...c), remove: (...c) => el.removeClass(...c), toggle: (c, on) => el.toggleClass(c, on), contains: (c) => el.hasClass(c) };
    }
    get className() { return [...this.classes].join(" "); }
    set className(v) { this.classes = new Set(String(v).split(/\s+/).filter(Boolean)); }
    setAttr(k, v) { this.attrs[k] = v; }
    setAttribute(k, v) { this.attrs[k] = v; }
    getAttr(k) { return this.attrs[k]; }
    getAttribute(k) { return this.attrs[k]; }
    setCssStyles(s) { Object.assign(this.style, s); }
    addEventListener() {}
    removeEventListener() {}
    onClickEvent() {}
    querySelector() { return null; }
    querySelectorAll() { return []; }
    get textContent() { return this.children.map((c) => (c instanceof El ? c.textContent : display(c.value))).join(""); }
    set textContent(t) { this.setText(t); }
    get innerText() { return this.textContent; }
    set innerText(t) { this.setText(t); }
    set innerHTML(h) { this.children = [{ value: String(h) }]; }
    get innerHTML() { return this.textContent; }
    get isBlock() {
      return BLOCK_TAGS.has(this.tag) || this.tag.startsWith("dv-");
    }
    /** As inline rich text. */
    rich(base = {}) {
      const f = { ...base };
      if (this.tag === "b" || this.tag === "strong" || /^h[1-6]$/.test(this.tag)) f.bold = true;
      if (this.tag === "i" || this.tag === "em") f.italic = true;
      if (this.tag === "code" || this.tag === "kbd") f.code = true;
      if (this.tag === "s" || this.tag === "del") f.strike = true;
      if (this.tag === "mark") f.mark = true;
      const cls = this.className;
      if (this.tag === "small" || (cls && QUIET_CLASS.test(cls))) f.quiet = true;
      const out = [];
      for (const c of this.children) {
        if (c.removed) continue;
        const r = c instanceof El ? c.rich(f) : rich(c.value, f);
        if (c instanceof El && (c.isBlock || (c.className && LINE_CLASS.test(c.className))) && out.length && r.length) r[0] = { ...r[0], line: true };
        out.push(...r);
      }
      if (this.tag === "a" && this.attrs.href && out.length) return [{ md: `[${out.map((p) => p.md).join("")}](${this.attrs.href})`, ...f }];
      return out;
    }
  }

  /** Output nodes from a container's children. */
  function nodesOf(container) {
    const nodes = [];
    let line = null;
    const flush = () => {
      if (line && line.length) nodes.push({ t: "paragraph", text: line });
      line = null;
    };
    for (const c of container.children) {
      if (c.removed) continue;
      if (!(c instanceof El)) {
        (line = line || []).push(...rich(c.value));
        continue;
      }
      if (c.node) {
        flush();
        nodes.push(c.node);
        continue;
      }
      const heading = /^h([1-6])$/.exec(c.tag);
      if (heading) {
        flush();
        nodes.push({ t: "header", level: Number(heading[1]), text: c.rich() });
        continue;
      }
      if (c.tag === "ul" || c.tag === "ol") {
        flush();
        const items = (el) => el.children.filter((x) => x instanceof El && x.tag === "li" && !x.removed).map((li) => ({
          text: new El("span", undefined).appendAll(li.children.filter((x) => !(x instanceof El && (x.tag === "ul" || x.tag === "ol")))).rich(),
          children: li.children.filter((x) => x instanceof El && (x.tag === "ul" || x.tag === "ol")).flatMap(items),
        }));
        nodes.push({ t: "list", items: items(c), ordered: c.tag === "ol" });
        continue;
      }
      const hasBlocks = c.children.some((x) => x instanceof El && (x.node || x.isBlock));
      if ((c.tag === "div" || c.tag === "section" || c.tag === "span") && hasBlocks) {
        flush();
        nodes.push(...nodesOf(c));
        continue;
      }
      if (c.isBlock) {
        flush();
        const text = c.rich();
        if (text.length) nodes.push({ t: "paragraph", text });
        continue;
      }
      (line = line || []).push(...c.rich());
    }
    flush();
    return nodes;
  }
  El.prototype.appendAll = function (xs) {
    this.children.push(...xs);
    return this;
  };

  function nodeEl(node) {
    const e = new El(`dv-${node.t}`);
    e.node = node;
    return e;
  }

  function tableNode(headers, rows) {
    const values = rows.map((r) => (isArrayLike(r) ? [...r] : [r]));
    if (!values.length) return { t: "empty", what: "table" };
    return { t: "table", headers: [...headers].map((h) => rich(h)), rows: values.map((r) => r.map((c) => rich(c))) };
  }

  function listItems(values) {
    return values.map((v) => {
      if (isArrayLike(v)) return { text: [], children: listItems([...v]) };
      return { text: rich(v), children: [] };
    });
  }

  function listNode(values) {
    const vs = [...values];
    if (!vs.length) return { t: "empty", what: "list" };
    // Dataview nests an array that follows an item under it.
    const items = [];
    for (const v of vs) {
      if (isArrayLike(v) && items.length) items[items.length - 1].children.push(...listItems([...v]));
      else items.push(...listItems([v]));
    }
    return { t: "list", items };
  }

  function taskItem(t, inSet) {
    const children = (t.children || []).map((c) => taskItem(c, inSet));
    return { text: t.text, status: t.task ? t.status : null, path: t.path, line: t.line, raw: t.$raw || "", children };
  }

  function taskNode(tasks, groupByFile = true) {
    const list = [...tasks].filter((t) => t && typeof t === "object");
    if (!list.length) return { t: "empty", what: "task" };
    const key = (t) => `${t.path}:${t.line}`;
    const inSet = new Set(list.map(key));
    // A task under another listed task shows under it, not twice.
    const isUnder = (t) => {
      const page = vault.pages.get(t.path);
      let parent = t.parent;
      while (parent !== undefined && page) {
        if (inSet.has(`${t.path}:${parent}`)) return true;
        const p = page.file.lists.values.find((x) => x.line === parent);
        parent = p ? p.parent : undefined;
      }
      return false;
    };
    const roots = list.filter((t) => !isUnder(t));
    if (!groupByFile) return { t: "tasks", groups: [{ title: null, items: roots.map((t) => taskItem(t, inSet)) }] };
    const groups = [];
    for (const t of roots) {
      let g = groups.find((x) => x.path === t.path);
      if (!g) groups.push((g = { path: t.path, items: [] }));
      g.items.push(taskItem(t, inSet));
    }
    return { t: "tasks", groups: groups.map((g) => ({ title: rich(Link.file(g.path)), items: g.items })) };
  }

  function queryNode(result) {
    if (result.type === "table") return tableNode(result.headers, result.values);
    if (result.type === "list") {
      if (result.grouped) {
        if (!result.values.length) return { t: "empty", what: "list" };
        return { t: "list", items: result.values.map((g) => ({ text: rich(g.key), children: g.rows.map((r) => ({ text: isArrayLike(r) ? pairRich(r) : rich(r), children: [] })) })) };
      }
      if (!result.values.length) return { t: "empty", what: "list" };
      return { t: "list", items: result.values.map((v) => ({ text: result.pair ? pairRich(v) : rich(v), children: [] })) };
    }
    if (result.grouped) {
      if (!result.values.length) return { t: "empty", what: "task" };
      const groups = result.values.map((g) => ({ title: rich(g.key), items: taskNode(g.rows, false).groups?.[0]?.items || [] }));
      return { t: "tasks", groups };
    }
    return taskNode(result.values, true);
  }

  /** `[[Note]]: value` (a LIST with an expression). */
  function pairRich([link, v]) {
    return [...rich(link), { md: ": " }, ...rich(v)];
  }

  function markdownOf(v) {
    return rich(v).map((p) => (p.line ? `<br>${p.md}` : p.md)).join("");
  }

  // ---------------------------------------------------------------------------
  // What scripts written for Obsidian reach for: `app` and `moment`

  function tfolder(path) {
    if (path === null || path === undefined) return null;
    const p = String(path).replace(/^\/+|\/+$/g, "");
    if (p && !vault.folders.includes(p)) return null;
    return {
      path: p || "/",
      name: p.split("/").pop() || "",
      isRoot: () => p === "",
      get parent() {
        return p ? tfolder(p.includes("/") ? p.slice(0, p.lastIndexOf("/")) : "") : null;
      },
      get children() {
        const inside = (x) => (p ? x.startsWith(`${p}/`) && !x.slice(p.length + 1).includes("/") : !x.includes("/"));
        return [
          ...vault.folders.filter(inside).map(tfolder),
          ...[...vault.pages.keys(), ...vault.files.map((f) => f.path)].filter(inside).map(tfile),
        ];
      },
    };
  }

  function tfile(path) {
    const page = vault.pages.get(path);
    const other = page ? null : vault.files.find((f) => f.path === path);
    if (!page && !other) return null;
    const rec = page ? vault.records.get(path) : other;
    const name = path.split("/").pop();
    const dot = name.lastIndexOf(".");
    return {
      path,
      name,
      basename: dot > 0 ? name.slice(0, dot) : name,
      extension: dot > 0 ? name.slice(dot + 1) : "",
      stat: { ctime: rec.ctime, mtime: rec.mtime, size: rec.size },
      get parent() {
        return tfolder(path.includes("/") ? path.slice(0, path.lastIndexOf("/")) : "");
      },
    };
  }

  const pathOf = (f) => (typeof f === "string" ? f : f && f.path);
  const readText = (f) => {
    const text = native.read(pathOf(f));
    if (text === undefined) throw new Error(`Can't read ${pathOf(f)}`);
    return text;
  };

  function fileCache(file) {
    const rec = vault.records.get(pathOf(file));
    if (!rec) return null;
    const pos = (line) => ({ start: { line, col: 0, offset: 0 }, end: { line, col: 0, offset: 0 } });
    return {
      frontmatter: rec.frontmatter || undefined,
      tags: rec.tags.map((tag) => ({ tag, position: pos(0) })),
      headings: rec.headings.map((h) => ({ heading: h.text, level: h.level, position: pos(h.line) })),
      links: rec.links.filter((l) => !l.embed).map((l) => ({ link: l.target, displayText: l.display, original: `[[${l.target}]]`, position: pos(l.line) })),
      embeds: rec.links.filter((l) => l.embed).map((l) => ({ link: l.target, displayText: l.display, original: `![[${l.target}]]`, position: pos(l.line) })),
      listItems: rec.lists.map((li) => ({ task: li.status === null ? undefined : li.status, parent: li.parent === null ? -1 : li.parent, position: pos(li.line) })),
    };
  }

  function makeApp(origin) {
    const allFiles = () => [...vault.pages.keys(), ...vault.files.map((f) => f.path)].map(tfile);
    const resolvedLinks = () => {
      const out = {};
      for (const page of vault.pages.values()) {
        const m = {};
        for (const l of page.file.outlinks) if (vault.pages.has(l.path)) m[l.path] = (m[l.path] || 0) + 1;
        out[page.file.path] = m;
      }
      return out;
    };
    return {
      vault: {
        getAbstractFileByPath: (p) => tfile(String(p)) || tfolder(String(p)),
        getFileByPath: (p) => tfile(String(p)),
        getFolderByPath: (p) => tfolder(String(p)),
        getMarkdownFiles: () => [...vault.pages.keys()].map(tfile),
        getFiles: allFiles,
        getAllLoadedFiles: () => [...vault.folders.map(tfolder), ...allFiles()],
        getRoot: () => tfolder(""),
        getName: () => "",
        cachedRead: async (f) => readText(f),
        read: async (f) => readText(f),
        adapter: {
          read: async (p) => readText(p),
          exists: async (p) => native.read(String(p)) !== undefined || vault.folders.includes(String(p)),
        },
        on: () => ({}),
        modify: notAllowed,
        create: notAllowed,
        process: notAllowed,
        delete: notAllowed,
        rename: notAllowed,
      },
      metadataCache: {
        getFileCache: fileCache,
        getCache: (p) => fileCache(p),
        getFirstLinkpathDest: (link, source) => {
          const p = native.resolve(String(link), source);
          return p ? tfile(p) : null;
        },
        get resolvedLinks() {
          return resolvedLinks();
        },
        unresolvedLinks: {},
        on: () => ({}),
      },
      workspace: {
        getActiveFile: () => tfile(origin),
        activeLeaf: null,
        on: () => ({}),
        openLinkText: notAllowed,
      },
      fileManager: { processFrontMatter: notAllowed },
      plugins: { plugins: {}, enabledPlugins: new Set(), getPlugin: () => null },
    };
  }

  function notAllowed() {
    return Promise.reject(new Error("Dataview blocks in Konijn only read the vault"));
  }

  const MOMENT_TOKENS = /\[([^\]]*)\]|YYYY|YY|MMMM|MMM|MM|M|Do|DD|D|dddd|ddd|dd|d|E|HH|H|hh|h|mm|m|ss|s|A|a|WW|W|X|x/g;

  function moment(input, fmt) {
    let dt;
    if (input === undefined || input === null) dt = DateTime.now();
    else if (input && input.$dt) dt = input.$dt;
    else if (fmt !== undefined && typeof input === "string") {
      const lux = String(fmt).replace(MOMENT_TOKENS, (t, lit) => (lit !== undefined ? `'${lit}'` : ({ YYYY: "yyyy", YY: "yy", DD: "dd", D: "d", Do: "d", dddd: "EEEE", ddd: "EEE", A: "a" })[t] || t));
      dt = DateTime.fromFormat(input, lux);
    } else dt = toDateTime(input);
    return momentOf(dt);
  }
  moment.isMoment = (x) => !!(x && x.$dt);
  moment.duration = (n, unit) => Duration.fromObject(typeof n === "object" ? n : { [unit || "milliseconds"]: n });

  function momentOf(dt) {
    const unit = (u) => unitOf(u === "M" ? "months" : u === "d" ? "days" : u) || "days";
    return {
      $dt: dt,
      format(f = "YYYY-MM-DDTHH:mm:ssZ") {
        const d = dt._d;
        return String(f).replace(MOMENT_TOKENS, (t, lit) => {
          if (lit !== undefined) return lit;
          switch (t) {
            case "YYYY": return pad(dt.year, 4);
            case "YY": return pad(dt.year % 100);
            case "MMMM": return monthName(d, "long", false);
            case "MMM": return monthName(d, "short", false);
            case "MM": return pad(dt.month);
            case "M": return String(dt.month);
            case "Do": case "D": return String(dt.day);
            case "DD": return pad(dt.day);
            case "dddd": return weekdayName(d, "long");
            case "ddd": return weekdayName(d, "short");
            case "dd": return weekdayName(d, "short").slice(0, 2);
            case "d": return String(d.getDay());
            case "E": return String(dt.weekday);
            case "HH": return pad(dt.hour);
            case "H": return String(dt.hour);
            case "hh": return pad(((dt.hour + 11) % 12) + 1);
            case "h": return String(((dt.hour + 11) % 12) + 1);
            case "mm": return pad(dt.minute);
            case "m": return String(dt.minute);
            case "ss": return pad(dt.second);
            case "s": return String(dt.second);
            case "A": return dt.hour < 12 ? "AM" : "PM";
            case "a": return dt.hour < 12 ? "am" : "pm";
            case "WW": return pad(dt.weekNumber);
            case "W": return String(dt.weekNumber);
            case "X": return String(Math.floor(dt.ts / 1000));
            case "x": return String(dt.ts);
          }
          return t;
        });
      },
      add(n, u) { return momentOf(typeof n === "object" ? dt.plus(n) : dt.plus({ [unit(u)]: n })); },
      subtract(n, u) { return momentOf(typeof n === "object" ? dt.minus(n) : dt.minus({ [unit(u)]: n })); },
      startOf(u) { return momentOf(dt.startOf(unit(u))); },
      endOf(u) { return momentOf(dt.endOf(unit(u))); },
      isBefore(o, u) { const b = moment(o).$dt; return u ? dt.startOf(unit(u)).ts < b.startOf(unit(u)).ts : dt.ts < b.ts; },
      isAfter(o, u) { const b = moment(o).$dt; return u ? dt.startOf(unit(u)).ts > b.startOf(unit(u)).ts : dt.ts > b.ts; },
      isSame(o, u) { return dt.hasSame(moment(o).$dt, unit(u || "milliseconds")); },
      isSameOrBefore(o, u) { return this.isSame(o, u) || this.isBefore(o, u); },
      isSameOrAfter(o, u) { return this.isSame(o, u) || this.isAfter(o, u); },
      diff(o, u = "milliseconds") { return Math.trunc(dt.diff(moment(o).$dt, unit(u)).as(unit(u))); },
      isValid() { return dt.isValid; },
      clone() { return momentOf(dt); },
      toDate() { return dt.toJSDate(); },
      toISOString() { return new Date(dt.ts).toISOString(); },
      valueOf() { return dt.ts; },
      unix() { return Math.floor(dt.ts / 1000); },
      year() { return dt.year; },
      month() { return dt.month - 1; },
      date() { return dt.day; },
      day() { return dt._d.getDay(); },
      isoWeekday() { return dt.weekday; },
      week() { return dt.weekNumber; },
      isoWeek() { return dt.weekNumber; },
      hour() { return dt.hour; },
      minute() { return dt.minute; },
      locale() { return this; },
      toString() { return dt.toString(); },
    };
  }

  // ---------------------------------------------------------------------------
  // Blocks

  const jobs = new Map();
  let nextTimer = 1;
  const timers = new Map();

  function show(v) {
    if (typeof v === "string") return v;
    if (v instanceof Error) return `${v.name}: ${v.message}`;
    try {
      return JSON.stringify(v);
    } catch (_) {
      return String(v);
    }
  }
  const consoleFor = () => {
    const log = (level) => (...xs) => native.log(level, xs.map(show).join(" "));
    return { log: log("log"), info: log("info"), warn: log("warn"), error: log("error"), debug: log("log") };
  };

  /**
   * Compile a block's or a view's code as an async function, as a script
   * of its own named `url` (so errors say where they happened).
   */
  function compile(code, url) {
    return native.compile(`(async function (dv, input, app, moment, luxon, console) {\n${code}\n})`, url);
  }

  /** Where in the user's code an error happened: the first frame outside the runtime. */
  function location(e) {
    for (const frame of String(e.stack || "").split("\n")) {
      const m = /@(.+):(\d+):(\d+)$/.exec(frame);
      if (m && !m[1].startsWith("konijn://")) return { url: m[1], line: Number(m[2]) - 1 };
    }
    if (typeof e.line === "number" && e.sourceURL && !String(e.sourceURL).startsWith("konijn://")) return { url: e.sourceURL, line: e.line - 1 };
    return null;
  }

  /** "ReferenceError: Can't find variable: x (line 3)", "… (scripts/views/v.js, line 3)". */
  function describe(e) {
    if (!(e instanceof Error)) return `Evaluation Error: ${show(e)}`;
    const at = location(e);
    let where = "";
    if (at && at.line > 0) where = at.url === "dataviewjs" ? ` (line ${at.line})` : ` (${at.url}, line ${at.line})`;
    return `${e.name}: ${e.message}${where}`;
  }

  function makeDv(job) {
    const origin = job.path;
    const container = job.container;
    const app = makeApp(origin);
    const component = { register() {}, registerEvent() {}, addChild() {}, removeChild() {}, load() {}, unload() {}, registerDomEvent() {}, registerInterval() {} };
    const add = (node) => container.appendChild(nodeEl(node));
    const page = (path, from = origin) => {
      sync();
      if (path instanceof Link) return pageFor(path.path) || undefined;
      const p = native.resolve(String(path), from) || String(path);
      return pageFor(p) || undefined;
    };
    const dv = {
      app,
      component,
      container,
      settings: SETTINGS,
      luxon: { DateTime, Duration, Interval },
      func: FUNCTIONS,
      current: () => page(origin),
      page,
      pages: (source) => wrap(sourcePages(source, origin)),
      pagePaths: (source) => wrap([...sourcePaths(source, origin)].sort()),
      array: (x) => wrap(x),
      isArray: (x) => isArrayLike(x),
      fileLink: (path, embed = false, display) => Link.file(native.resolve(String(path), origin) || String(path), embed, display),
      sectionLink: (path, section, embed = false, display) => Link.header(native.resolve(String(path), origin) || String(path), section, embed, display),
      blockLink: (path, id, embed = false, display) => Link.block(native.resolve(String(path), origin) || String(path), id, embed, display),
      date: (x) => parseDate(x),
      duration: (x) => (x instanceof Duration ? x : parseDuration(String(x))),
      compare,
      equal,
      clone: (x) => (x && typeof x === "object" && !(x instanceof DateTime) && !(x instanceof Duration) && !(x instanceof Link) ? JSON.parse(JSON.stringify(x)) : x),
      parse: (x) => parseValue(x, origin),
      value: { typeOf, compareValue: compare, isTruthy: truthy, toString: display },
      literal: (x) => x,
      evaluate: (expr, context = {}) => {
        try {
          return { successful: true, value: evaluate(parseExpression(String(expr)), { row: context, this: page(origin), origin }) };
        } catch (e) {
          return { successful: false, error: e.message };
        }
      },
      tryEvaluate: (expr, context = {}) => evaluate(parseExpression(String(expr)), { row: context, this: page(origin), origin }),
      query: async (src, file = origin) => {
        try {
          return { successful: true, value: executeQuery(String(src), file) };
        } catch (e) {
          return { successful: false, error: e.message };
        }
      },
      tryQuery: async (src, file = origin) => executeQuery(String(src), file),
      queryMarkdown: async (src, file = origin) => {
        try {
          return { successful: true, value: queryMarkdown(executeQuery(String(src), file)) };
        } catch (e) {
          return { successful: false, error: e.message };
        }
      },
      tryQueryMarkdown: async (src, file = origin) => queryMarkdown(executeQuery(String(src), file)),
      execute: (src) => {
        try {
          add(queryNode(executeQuery(String(src), origin)));
        } catch (e) {
          add({ t: "error", message: `Dataview: ${e.message}` });
        }
      },
      executeJs: (code) => runJs(String(code), job),
      el: (tag, text, o = {}) => {
        const e = new El(tag, text, o);
        container.appendChild(e);
        return e;
      },
      header: (level, text, o = {}) => dv.el(`h${Math.min(6, Math.max(1, Number(level) || 1))}`, text, o),
      paragraph: (text, o = {}) => dv.el("p", text, o),
      span: (text, o = {}) => dv.el("span", text, o),
      list: (values) => add(listNode(wrap(values).values)),
      table: (headers, values) => add(tableNode(headers || [], wrap(values).values)),
      taskList: (tasks, groupByFile = true) => add(taskNode(wrap(tasks).values, groupByFile)),
      markdownTable: (headers, values) => {
        const rows = wrap(values).values.map((r) => [...r]);
        const line = (cells) => `| ${cells.map((c) => markdownOf(c).replace(/\|/g, "\\|")).join(" | ")} |`;
        return [line([...headers]), `| ${[...headers].map(() => "---").join(" | ")} |`, ...rows.map(line)].join("\n");
      },
      markdownList: (values) => wrap(values).values.map((v) => `- ${markdownOf(v)}`).join("\n"),
      markdownTaskList: (tasks) => wrap(tasks).values.map((t) => `- [${t.status || " "}] ${t.text}`).join("\n"),
      view: async (path, input) => {
        const p = String(path).replace(/^\/+/, "");
        const candidates = p.endsWith(".js") ? [p] : [`${p}.js`, `${p}/view.js`];
        const found = candidates.find((c) => native.read(c) !== undefined);
        if (!found) throw new Error(`custom view not found for '${candidates.join("' or '")}'`);
        const f = compile(native.read(found), found);
        await f.call({ container, app, component }, dv, input, app, moment, dv.luxon, consoleFor());
      },
      io: {
        load: async (path) => readText(native.resolve(String(path), origin) || String(path)),
        csv: async (path) => wrap(parseCsv(readText(native.resolve(String(path), origin) || String(path)))),
        normalize: (path) => native.resolve(String(path), origin) || String(path),
      },
    };
    return dv;
  }

  function queryMarkdown(result) {
    const node = queryNode(result);
    if (node.t === "table") {
      const md = (r) => r.map((p) => p.md).join(" ");
      return [`| ${node.headers.map(md).join(" | ")} |`, `| ${node.headers.map(() => "---").join(" | ")} |`, ...node.rows.map((row) => `| ${row.map(md).join(" | ")} |`)].join("\n");
    }
    if (node.t === "list") return node.items.map((i) => `- ${i.text.map((p) => p.md).join(" ")}`).join("\n");
    if (node.t === "tasks") return node.groups.flatMap((g) => g.items.map((t) => `- [${t.status || " "}] ${t.text}`)).join("\n");
    return "";
  }

  function parseCsv(text) {
    const rows = [];
    let row = [];
    let cell = "";
    let quoted = false;
    for (let i = 0; i < text.length; i++) {
      const c = text[i];
      if (quoted) {
        if (c === '"' && text[i + 1] === '"') {
          cell += '"';
          i++;
        } else if (c === '"') quoted = false;
        else cell += c;
      } else if (c === '"') quoted = true;
      else if (c === ",") {
        row.push(cell);
        cell = "";
      } else if (c === "\n" || c === "\r") {
        if (c === "\r" && text[i + 1] === "\n") i++;
        row.push(cell);
        rows.push(row);
        row = [];
        cell = "";
      } else cell += c;
    }
    if (cell || row.length) {
      row.push(cell);
      rows.push(row);
    }
    const [head = [], ...body] = rows.filter((r) => r.some((c) => c.trim()));
    return body.map((r) => Object.fromEntries(head.map((h, i) => [h.trim(), parseValue(r[i] ?? "", "")])));
  }

  function runJs(source, job) {
    const dv = makeDv(job);
    const f = compile(source, "dataviewjs");
    return f.call({ container: job.container, app: dv.app, component: dv.component }, dv, undefined, dv.app, moment, dv.luxon, consoleFor());
  }

  /** Text that went through `slice` may end in half an emoji (JSON can't carry that). */
  const wellFormed = (s) => (typeof s.toWellFormed === "function" ? s.toWellFormed() : s.replace(/[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/g, "\uFFFD"));

  function output(job, extra) {
    const nodes = nodesOf(job.container);
    if (extra) nodes.push(extra);
    return JSON.stringify({ nodes }, (_, v) => (typeof v === "string" ? wellFormed(v) : v));
  }

  function finish(job, extra) {
    if (job.done) return;
    job.done = true;
    jobs.delete(job.id);
    for (const [id, t] of timers) if (t.job === job.id) timers.delete(id);
    native.done(job.id, output(job, extra));
  }

  function run(id, path, lang, source) {
    const job = { id, path, container: new El("div"), done: false };
    jobs.set(id, job);
    currentOrigin = path;
    const fail = (e) => finish(job, { t: "error", message: lang === "dataview" ? `Dataview: ${e && e.message ? e.message : show(e)}` : describe(e) });
    let promise;
    try {
      sync();
      if (lang === "dataview") {
        job.container.appendChild(nodeEl(queryNode(executeQuery(source, path))));
        promise = Promise.resolve();
      } else {
        promise = Promise.resolve(runJs(source, job));
      }
    } catch (e) {
      fail(e);
      return;
    }
    promise.then(() => finish(job), fail);
  }

  function fire(id) {
    const t = timers.get(id);
    if (!t) return;
    if (t.repeat) native.timer(id, t.ms);
    else timers.delete(id);
    const job = jobs.get(t.job);
    if (!job) return;
    currentOrigin = job.path;
    try {
      t.fn();
    } catch (e) {
      native.log("error", show(e));
    }
  }

  function abort(id, message) {
    const job = jobs.get(id);
    if (!job) return JSON.stringify({ nodes: [{ t: "error", message: wellFormed(message) }] });
    job.done = true;
    jobs.delete(id);
    for (const [tid, t] of timers) if (t.job === id) timers.delete(tid);
    return output(job, { t: "error", message });
  }

  const timer = (repeat) => (fn, ms = 0) => {
    if (typeof fn !== "function") return 0;
    const job = [...jobs.values()].find((j) => j.path === currentOrigin && !j.done);
    if (!job) return 0;
    const id = nextTimer++;
    const delay = Math.max(0, Number(ms) || 0);
    timers.set(id, { fn, job: job.id, repeat, ms: Math.max(1, delay) });
    native.timer(id, delay);
    return id;
  };
  globalThis.setTimeout = timer(false);
  globalThis.setInterval = timer(true);
  globalThis.clearTimeout = (id) => timers.delete(id);
  globalThis.clearInterval = (id) => timers.delete(id);
  globalThis.console = consoleFor();
  globalThis.moment = moment;

  return { run, fire, abort };
})
