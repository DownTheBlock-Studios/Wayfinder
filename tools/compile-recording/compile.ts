// compile-recording: turn a recorder stream (Modules/Recorder.lua,
// WayfinderCharData.recorder) into a DRAFT guide in upstream's guide language
// and a report. Pure functions; index.ts does the file work.
//
// Coordinates: the recorder writes wx, wy, wi from HereBeDragons-2.0
// GetPlayerWorldPosition, the space of a ".goto <map>/<instance>,wx,wy" guide
// line (functions.lua:1890-1910 stores the two numbers as element.wx, wy and
// the number after "/" as element.instance; map.lua:1253 compares them with
// GetPlayerWorldPosition). They are written unchanged, with the UiMapID the
// recorder stamped (m) as the map. Nothing is emitted that was not recorded:
// a step that lacks a value is written commented out with
// "DRAFT: missing <what>" and listed in the report.
//
// Since 2026-12-07: the recorder's reward choice (quest_turnin ch, from the
// GetQuestReward hook or the engine) becomes the reward argument of
// ".turnin <quest>,<reward>", the form upstream's parser already reads
// (functions.lua:1345-1368); combat events give the XP report its pulls and
// combat share; a flight leg whose landing was not confirmed (uc) is marked
// in the draft and kept out of flight timing in the report.

import { linearize, type LogEvent, type Obj, type ResearchRow } from "../analyze-log/analyze.ts";

export const STREAM_KEY = "recorder";
export const DRAFT_GROUP = "Wayfinder Drafts";
/** A leg between two recorded positions longer than this is a teleport, not a path. */
export const MAX_LEG_YARDS = 1000;

const isObj = (v: unknown): v is Obj => typeof v === "object" && v !== null && !Array.isArray(v);
const num = (v: unknown): number | undefined => (typeof v === "number" && Number.isFinite(v) ? v : undefined);
const str = (v: unknown): string | undefined => (typeof v === "string" && v !== "" ? v : undefined);

export interface Recording {
  source: string;
  installId: string;
  events: LogEvent[];
}

/** The recorder stream in parsed SavedVariables data, or undefined. */
export function findRecording(data: unknown, source: string): Recording | undefined {
  if (!isObj(data)) return undefined;
  const charData = data.WayfinderCharData;
  if (!isObj(charData) || !isObj(charData[STREAM_KEY])) return undefined;
  const events = linearize(charData[STREAM_KEY] as Obj);
  const start = events.find((e) => e.k === "rec_start" && str(e.id));
  const installId = (start && str(start.id)?.replace(/[^0-9A-Za-z]/g, "")) || "noid";
  return { source, installId, events };
}

/** Absolute seconds for each event: the epoch of its run's rec_start plus t since it. */
export function absoluteTimes(events: LogEvent[]): number[] {
  const out: number[] = [];
  let base = 0;
  let t0 = 0;
  let last = 0;
  for (const e of events) {
    const t = num(e.t) ?? 0;
    if (e.k === "rec_start") {
      const ep = num(e.ep);
      base = ep !== undefined ? ep : last;
      t0 = t;
    }
    last = base + (t - t0);
    out.push(last);
  }
  return out;
}

const pad2 = (n: number) => String(n).padStart(2, "0");

/** YYYY-MM-DD of the recording: the first rec_start's date text, else its epoch (UTC). */
export function recordingDate(events: LogEvent[]): string {
  const start = events.find((e) => e.k === "rec_start");
  const d = str(start?.d);
  if (d && /^\d{4}-\d{2}-\d{2}/.test(d)) return d.slice(0, 10);
  const ep = num(start?.ep);
  if (ep !== undefined) {
    const dt = new Date(ep * 1000);
    return `${dt.getUTCFullYear()}-${pad2(dt.getUTCMonth() + 1)}-${pad2(dt.getUTCDate())}`;
  }
  return "0000-00-00";
}

export function baseName(rec: Recording): string {
  return `recording-${recordingDate(rec.events)}-${rec.installId}`;
}

/** Text safe inside guide text: no long-string end, no comment start, no condition or display markers, no escapes. */
export function clean(text: string): string {
  return text
    .replace(/[\r\n\t]+/g, " ")
    .replace(/[[\]|<>]/g, "")
    .replace(/-{2,}/g, "-")
    .replace(/\s+/g, " ")
    .trim();
}

const CLASS_NAMES: Record<string, string> = { DEATHKNIGHT: "Death Knight", DEMONHUNTER: "Demon Hunter" };
function className(token: string | undefined): string {
  if (!token) return "any";
  return CLASS_NAMES[token] ?? token.charAt(0) + token.slice(1).toLowerCase();
}

export interface Missing {
  n: number;
  kind: string;
  what: string;
}

interface Pos {
  m: number;
  wx: number;
  wy: number;
  wi: number;
}

function posOf(e: LogEvent, keys: [string, string, string, string] = ["m", "wx", "wy", "wi"]): Pos | string {
  const m = num(e[keys[0]]);
  const wx = num(e[keys[1]]);
  const wy = num(e[keys[2]]);
  const wi = num(e[keys[3]]);
  if (wx === undefined || wy === undefined || wi === undefined) return "world coordinates";
  if (m === undefined) return "map ID";
  return { m, wx, wy, wi };
}

const fmtNum = (v: number) => String(Math.round(v * 10) / 10);
const gotoLine = (p: Pos) => `.goto ${p.m}/${p.wi},${fmtNum(p.wx)},${fmtNum(p.wy)}`;

interface StepOut {
  lines: string[];
  missing?: string;
}

/** Build a guide body line with its provenance: trailing comment on plain command lines, own line before display text. */
function withProv(line: string, prov: string): string[] {
  if (line.includes(">>") || /^[+*]/.test(line)) return [`    -- ${prov}`, `    ${line}`];
  return [`    ${line} -- ${prov}`];
}

export interface Draft {
  name: string;
  lua: string;
  steps: number;
  drafted: number;
  missing: Missing[];
}

export function buildDraft(rec: Recording): Draft {
  const { events } = rec;
  const date = recordingDate(events);
  const name = baseName(rec);
  const start = events.find((e) => e.k === "rec_start");
  const levels = events.map((e) => num(e.lv)).filter((v): v is number => v !== undefined);
  const lmin = levels.length ? Math.min(...levels) : 1;
  const lmax = levels.length ? Math.max(...levels) : lmin;
  const faction = str(start?.f);
  const first = events[0]?.n ?? 0;
  const last = events[events.length - 1]?.n ?? 0;

  const titles = new Map<number, string>();
  const progress = new Map<number, LogEvent[]>(); // quest -> progress events since its accept
  const missing: Missing[] = [];
  const body: string[] = [];
  let steps = 0;
  let drafted = 0;

  const emit = (e: LogEvent, out: StepOut) => {
    const prov = `rec #${e.n} ${e.k}`;
    if (out.missing) {
      drafted++;
      missing.push({ n: e.n, kind: e.k, what: out.missing });
      body.push(`    -- DRAFT: missing ${out.missing} (${prov})`, "    -- step");
      for (const l of out.lines) body.push(`    --     ${l}`);
    } else {
      steps++;
      body.push(`step -- ${prov}`);
      for (const l of out.lines) body.push(...withProv(l, prov));
    }
  };
  const note = (e: LogEvent, text: string) => body.push(`    -- ${clean(text)} (rec #${e.n})`);

  for (const e of events) {
    const q = num(e.q);
    const tl = str(e.tl);
    if (q !== undefined && tl) titles.set(q, clean(tl));
    switch (e.k) {
      case "quest_accept": {
        if (q === undefined) break;
        progress.set(q, []);
        const p = posOf(e);
        const lines: string[] = [];
        if (typeof p !== "string") lines.push(gotoLine(p));
        const npc = str(e.nm);
        if (npc) lines.push(`>>Talk to ${clean(npc)}`);
        const title = titles.get(q);
        lines.push(title ? `.accept ${q} >>Accept ${title}` : `.accept ${q}`);
        emit(e, typeof p === "string" ? { lines, missing: p } : { lines });
        break;
      }
      case "quest_progress": {
        if (q === undefined) break;
        if (!progress.has(q)) progress.set(q, []);
        progress.get(q)!.push(e);
        break;
      }
      case "quest_complete_ready": {
        if (q === undefined) break;
        const seen = progress.get(q) ?? [];
        const objectives = [...new Set(seen.map((x) => num(x.o)).filter((v): v is number => v !== undefined))].sort((a, b) => a - b);
        const placed = seen.filter((x) => typeof posOf(x) !== "string");
        const mid = placed[Math.floor((placed.length - 1) / 2)];
        const p = mid ? posOf(mid) : "world coordinates";
        const lines: string[] = [];
        if (typeof p !== "string") lines.push(gotoLine(p));
        const title = titles.get(q);
        if (title) lines.push(`>>Complete ${title}`);
        for (const o of objectives) lines.push(`.complete ${q},${o}`);
        const lack = !objectives.length ? "objective indices" : typeof p === "string" ? p : undefined;
        if (!objectives.length) lines.push(`.complete ${q},?`);
        emit(e, lack ? { lines, missing: lack } : { lines });
        break;
      }
      case "quest_turnin": {
        if (q === undefined) break;
        const p = posOf(e);
        const lines: string[] = [];
        if (typeof p !== "string") lines.push(gotoLine(p));
        const npc = str(e.nm);
        if (npc) lines.push(`>>Talk to ${clean(npc)}`);
        const ch = num(e.ch);
        const title = titles.get(q);
        const cmd = `.turnin ${q}${ch !== undefined ? `,${ch}` : ""}`;
        lines.push(title ? `${cmd} >>Turn in ${title}` : cmd);
        emit(e, typeof p === "string" ? { lines, missing: p } : { lines });
        break;
      }
      case "flight": {
        const p = posOf(e, ["sm", "sx", "sy", "si"]);
        const dest = str(e.ton) ? clean(str(e.ton)!.split(",")[0]!).replace(/[()%.+*?^$]/g, "").trim() : "";
        const lines: string[] = [];
        if (typeof p !== "string") lines.push(gotoLine(p));
        lines.push(dest ? `.fly ${dest}` : `.fly ?`);
        const lack = typeof p === "string" ? `${p} of the flight start` : !dest ? "flight destination name" : undefined;
        emit(e, lack ? { lines, missing: lack } : { lines });
        // The client could not confirm the landing (UnitOnTaxi unreadable): the leg's seconds are not a flight time.
        if (e.uc === true) note(e, "flight landing unconfirmed (uc): its duration is not used as a flight time");
        break;
      }
      case "hearth": {
        const to = str(e.to);
        emit(e, { lines: [to ? `.hs >>Hearth to ${clean(to)}` : ".hs >>Hearth"] });
        break;
      }
      case "bind": {
        const to = str(e.to);
        emit(e, { lines: [`.home ? >>Set your Hearthstone to ${clean(to ?? "?")}`], missing: "area ID for .home" });
        break;
      }
      case "level":
        note(e, `level ${num(e.nl) ?? "?"}`);
        break;
      case "zone":
        note(e, `zone: ${str(e.zn) ?? "?"}${str(e.sz) ? ` / ${str(e.sz)}` : ""}`);
        break;
      case "death":
        note(e, "death");
        break;
      case "mark":
        note(e, `mark: ${str(e.tx) ?? ""}`);
        break;
      case "rec_start":
        note(e, `recording ${e.rs ? "resumed" : "started"}`);
        break;
      case "rec_stop":
        note(e, `recording stopped (${str(e.why) ?? "?"})`);
        break;
      default:
        break;
    }
  }

  const header = [
    `-- ${name}.lua`,
    "-- DRAFT guide generated by tools/compile-recording from a recorder stream. It is in",
    "-- no TOC and no guide list, so it is never loaded. Reconcile it, then move it.",
    `-- Levels: ${lmin}-${lmax}`,
    `-- Faction: ${faction ?? "any"}`,
    `-- Race: ${str(start?.r) ?? "any"}`,
    `-- Class: ${className(str(start?.cl))}`,
    "-- STATUS: DRAFT",
    `-- Sources: recording, install id ${rec.installId}, ${date}, events #${first}-#${last}`,
    `-- Date: ${date}`,
  ];
  const guideHeader = ["#forever", ...(faction === "Horde" || faction === "Alliance" ? [`<< ${faction}`] : []), `#name ${lmin}-${lmax} Recording ${date} ${rec.installId}`, `#group ${DRAFT_GROUP}`, ""];
  if (steps === 0) body.push("step", "    +No complete step was recorded.");
  const lua = [...header, "RXPGuides.RegisterGuide([[", ...guideHeader, ...body, "]])", ""].join("\n");
  return { name: `${name}.lua`, lua, steps, drafted, missing };
}

// ---------------------------------------------------------------------------
// Report

export interface Segment {
  n: number;
  level?: number;
  zone: string;
  seconds: number;
  xp?: number;
  /** Seconds in combat inside the segment (combat events, clipped to it); only when the recording has combat events. */
  combat?: number;
  /** Fights that ended inside the segment. */
  pulls?: number;
}

/**
 * Segments split at rec_start, rec_stop, level and zone changes (map or zone
 * text, not subzone). When the recording has combat events (written at the
 * end of a fight with its seconds s), each segment also gets the seconds in
 * combat that overlap it and the number of fights that ended in it.
 */
export function segments(events: LogEvent[]): Segment[] {
  const abs = absoluteTimes(events);
  const out: Segment[] = [];
  const spans: { start: number; end: number }[] = []; // abs times of each segment in out
  const fights: { start: number; end: number }[] = [];
  events.forEach((e, i) => {
    const s = num(e.s);
    if (e.k === "combat" && s !== undefined) fights.push({ start: abs[i]! - s, end: abs[i]! });
  });
  let cur: { n: number; i: number; level?: number; zone: string; m?: number; xt0?: number; lastXt?: number; lastI: number } | undefined;
  let zone = "?";
  let map: number | undefined;
  const close = (endI: number, endXt: number | undefined) => {
    if (!cur) return;
    const seconds = abs[endI]! - abs[cur.i]!;
    const xtEnd = endXt ?? cur.lastXt;
    const xp = cur.xt0 !== undefined && xtEnd !== undefined ? xtEnd - cur.xt0 : undefined;
    if (seconds > 0) {
      out.push({ n: cur.n, ...(cur.level !== undefined ? { level: cur.level } : {}), zone: cur.zone, seconds, ...(xp !== undefined ? { xp } : {}) });
      spans.push({ start: abs[cur.i]!, end: abs[endI]! });
    }
    cur = undefined;
  };
  const open = (i: number, e: LogEvent) => {
    cur = { n: e.n, i, zone, ...(num(e.lv) !== undefined ? { level: num(e.lv)! } : {}), ...(num(e.xt) !== undefined ? { xt0: num(e.xt)!, lastXt: num(e.xt)! } : {}), lastI: i };
  };
  events.forEach((e, i) => {
    const xt = num(e.xt);
    if (e.k === "rec_start") {
      if (cur) close(cur.lastI, undefined);
      zone = str(e.zn) ?? zone;
      map = num(e.m);
      open(i, e);
      return;
    }
    if (!cur) return;
    if (e.k === "rec_stop") {
      close(i, xt);
      return;
    }
    const zn = str(e.zn);
    const changedZone = e.k === "zone" && ((zn !== undefined && zn !== zone) || (num(e.m) !== undefined && num(e.m) !== map));
    if (e.k === "level" || changedZone) {
      close(i, xt);
      if (e.k === "zone") {
        zone = zn ?? zone;
        map = num(e.m) ?? map;
      }
      open(i, e);
      return;
    }
    if (e.k === "zone") map = num(e.m) ?? map;
    cur.lastI = i;
    if (xt !== undefined) cur.lastXt = xt;
  });
  if (cur) close((cur as { lastI: number }).lastI, undefined);
  if (fights.length) {
    out.forEach((seg, j) => {
      const span = spans[j]!;
      let combat = 0;
      let pulls = 0;
      for (const f of fights) {
        combat += Math.max(0, Math.min(f.end, span.end) - Math.max(f.start, span.start));
        if (f.end > span.start && f.end <= span.end) pulls++;
      }
      seg.combat = Math.round(combat * 10) / 10;
      seg.pulls = pulls;
    });
  }
  return out;
}

/** Yards walked or ridden: legs between consecutive positions in one instance, not across flights, hearths, run starts or jumps. */
export function pathLength(events: LogEvent[]): number {
  let total = 0;
  let prev: Pos | undefined;
  for (const e of events) {
    const wx = num(e.wx);
    const wy = num(e.wy);
    const wi = num(e.wi);
    const here = wx !== undefined && wy !== undefined && wi !== undefined ? { m: 0, wx, wy, wi } : undefined;
    // A run start begins a new path; a flight event is stamped at the
    // landing, a hearth event may be before or after the teleport.
    if (e.k === "rec_start" || e.k === "flight" || e.k === "hearth") {
      prev = e.k === "hearth" ? undefined : here;
      continue;
    }
    if (!here) continue;
    if (prev && prev.wi === here.wi) {
      const d = Math.hypot(here.wx - prev.wx, here.wy - prev.wy);
      if (d <= MAX_LEG_YARDS) total += d;
    }
    prev = here;
  }
  return Math.round(total);
}

const minutes = (s: number) => (s / 60).toFixed(1);

function clock(seconds: number): string {
  const dt = new Date(seconds * 1000);
  return `${pad2(dt.getUTCHours())}:${pad2(dt.getUTCMinutes())}:${pad2(dt.getUTCSeconds())}`;
}

const cell = (s: string) => s.replace(/\|/g, "\\|");

export function buildReport(rec: Recording, draft: Draft, research?: ResearchRow[]): string {
  const { events } = rec;
  const abs = absoluteTimes(events);
  const first = events[0]?.n ?? 0;
  const last = events[events.length - 1]?.n ?? 0;
  const samples = events.filter((e) => e.k === "p").length;
  const runs = events.filter((e) => e.k === "rec_start").length;
  const out: string[] = [];
  out.push(`# Recording ${recordingDate(events)} ${rec.installId}`, "");
  out.push(`Source: \`${rec.source.replace(/\\/g, "/").split("/").pop()}\`. Events #${first}-#${last} (${events.length} events, ${samples} path samples), ${runs} run(s). Generated by tools/compile-recording; times are UTC from the client clock. Everything below is from the recording; untested in client until a reviewer replays the route.`, "");

  out.push("## 1. Draft guide", "");
  out.push(`\`${draft.name}\`: ${draft.steps} step(s) written, ${draft.drafted} written commented out (DRAFT: missing data).`, "");
  if (draft.missing.length) {
    out.push("| Event | Kind | Missing |", "|---|---|---|");
    for (const m of draft.missing) out.push(`| #${m.n} | ${m.kind} | ${m.what} |`);
    out.push("");
  } else out.push("No step lacks data.", "");

  out.push("## 2. XP per hour by segment", "", "Segments split at run starts and stops, level-ups and zone changes (map or zone text).", "");
  const segs = segments(events);
  if (!segs.length) out.push("No segment with a duration.", "");
  else {
    out.push("| # | From event | Level | Zone | Minutes | XP | XP/h | Pulls | Combat min | Combat share |", "|---|---|---|---|---|---|---|---|---|---|");
    segs.forEach((s, i) => {
      const xph = s.xp !== undefined ? String(Math.round((s.xp * 3600) / s.seconds)) : "";
      const share = s.combat !== undefined ? `${Math.round((s.combat * 1000) / s.seconds) / 10}%` : "";
      out.push(`| ${i + 1} | #${s.n} | ${s.level ?? ""} | ${cell(clean(s.zone))} | ${minutes(s.seconds)} | ${s.xp ?? ""} | ${xph} | ${s.pulls ?? ""} | ${s.combat !== undefined ? minutes(s.combat) : ""} | ${share} |`);
    });
    out.push("");
    if (!segs.some((s) => s.combat !== undefined)) out.push("No combat events in this recording (the recorder writes them since 2026-12-07 when its \"Record time in combat\" option is on).", "");
    else out.push("Combat: the seconds between PLAYER_REGEN_DISABLED and PLAYER_REGEN_ENABLED that fall inside the segment (combat events); a fight is counted as a pull in the segment where it ended.", "");
  }

  out.push("## 3. Time per quest (accept to turn-in)", "");
  const accepts = new Map<number, { i: number; title?: string }>();
  const rows: string[] = [];
  const titles = new Map<number, string>();
  events.forEach((e, i) => {
    const q = num(e.q);
    if (q === undefined) return;
    if (str(e.tl)) titles.set(q, clean(str(e.tl)!));
    if (e.k === "quest_accept" && !accepts.has(q)) accepts.set(q, { i });
    if (e.k === "quest_turnin") {
      const a = accepts.get(q);
      const title = titles.get(q) ?? "";
      if (a) rows.push(`| ${q} | ${cell(title)} | #${events[a.i]!.n} ${clock(abs[a.i]!)} | #${e.n} ${clock(abs[i]!)} | ${minutes(abs[i]! - abs[a.i]!)} |`);
      else rows.push(`| ${q} | ${cell(title)} | before the recording | #${e.n} ${clock(abs[i]!)} | |`);
      accepts.delete(q);
    }
  });
  for (const [q, a] of accepts) rows.push(`| ${q} | ${cell(titles.get(q) ?? "")} | #${events[a.i]!.n} ${clock(abs[a.i]!)} | not turned in | |`);
  if (rows.length) out.push("| Quest | Title | Accepted | Turned in | Minutes |", "|---|---|---|---|---|", ...rows, "");
  else out.push("No quest was accepted or turned in.", "");

  out.push("## 4. Path", "", `Path length: ${pathLength(events)} yards (legs between recorded positions in one instance; flights, hearths and jumps over ${MAX_LEG_YARDS} yards are left out).`, "");

  out.push("## 5. Deaths", "");
  const deaths = events.map((e, i) => ({ e, i })).filter(({ e }) => e.k === "death");
  if (!deaths.length) out.push("None.", "");
  else {
    out.push("| Event | Time | Level | Map | World position |", "|---|---|---|---|---|");
    for (const { e, i } of deaths) {
      const p = posOf(e);
      out.push(`| #${e.n} | ${clock(abs[i]!)} | ${num(e.lv) ?? ""} | ${num(e.m) ?? ""} | ${typeof p === "string" ? "" : `${p.wi}: ${fmtNum(p.wx)}, ${fmtNum(p.wy)}`} |`);
    }
    out.push("");
  }

  out.push("## 6. Research quests the recording did not touch", "");
  if (!research) out.push("No research quest tabs found (riverglades-quests.csv, shendralas-quests.csv); nothing compared.", "");
  else {
    const touched = new Set(events.filter((e) => /^quest_/.test(e.k)).map((e) => num(e.q)).filter((v): v is number => v !== undefined));
    const untouched = research.filter((r) => !touched.has(r.questId)).sort((a, b) => a.tab.localeCompare(b.tab) || a.questId - b.questId);
    out.push(`Matched by quest ID only. ${research.length - untouched.length} of ${research.length} research rows were touched.`, "");
    if (untouched.length) {
      out.push("| Tab | Row | Quest ID | Title |", "|---|---|---|---|");
      for (const r of untouched) out.push(`| ${r.tab} | ${r.row} | ${r.questId} | ${cell(r.title)} |`);
      out.push("");
    }
  }

  out.push("## 7. Flights", "");
  const flights = events.filter((e) => e.k === "flight");
  if (!flights.length) out.push("None.", "");
  else {
    out.push("| Leg (node -> node) | Destination | Flights | Unconfirmed | Median s (confirmed) | Engine estimate s | Events |", "|---|---|---|---|---|---|---|");
    const legs = new Map<string, LogEvent[]>();
    for (const e of flights) {
      const key = `${num(e.fr) ?? "?"} -> ${num(e.to) ?? "?"}`;
      legs.set(key, [...(legs.get(key) ?? []), e]);
    }
    for (const [leg, list] of [...legs].sort(([a], [b]) => a.localeCompare(b))) {
      // Unconfirmed landings (uc) are listed but kept out of the timing.
      const confirmed = list.filter((e) => e.uc !== true).map((e) => num(e.s)).filter((v): v is number => v !== undefined).sort((a, b) => a - b);
      const mid = confirmed.length ? (confirmed.length % 2 ? confirmed[(confirmed.length - 1) / 2]! : (confirmed[confirmed.length / 2 - 1]! + confirmed[confirmed.length / 2]!) / 2) : undefined;
      const uc = list.filter((e) => e.uc === true);
      const estimates = [...new Set(list.map((e) => num(e.es)).filter((v): v is number => v !== undefined))].sort((a, b) => a - b);
      const dest = str(list[0]!.ton) ? cell(clean(str(list[0]!.ton)!)) : "";
      out.push(`| ${leg} | ${dest} | ${list.length} | ${uc.length ? `${uc.length} (${uc.map((e) => `#${e.n}`).join(" ")})` : "0"} | ${mid !== undefined ? fmtNum(mid) : "-"} | ${estimates.join(", ") || "-"} | ${list.map((e) => `#${e.n}`).join(" ")} |`);
    }
    out.push("", "Unconfirmed: the client could not confirm the landing (flight uc, UnitOnTaxi unreadable); those legs are not used as flight times.", "");
  }
  return out.join("\n");
}
