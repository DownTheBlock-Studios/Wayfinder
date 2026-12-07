import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, readdirSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { parseSavedVariables } from "../read-savedvars/parse.ts";
import {
  buildReport,
  findLogs,
  linearize,
  NO_DATA,
  previousReportName,
  questRows,
  readSummary,
  splitSessions,
  walkSteps,
  type LogEvent,
  type Obj,
} from "./analyze.ts";
import { analyze, parseArgs } from "./index.ts";

// Synthetic values throughout: made-up quest, NPC and install IDs.
const ID = "0a1b2c3d4e5f";

const session = (n: number, s: number, d: string, lv: number, extra: Obj = {}): LogEvent => ({
  n, k: "session", t: 0, s, id: ID, d, lv, cl: "WARRIOR", r: "Troll", av: "0.1.0-dev", cv: "1.60.1", b: "99999",
  gd: { key: "k", name: "1-10 Test", version: 3 }, ...extra,
});

const ring = (events: LogEvent[], extra: Obj = {}): Obj => ({
  v: 1, id: ID, cap: 20000, head: 1, count: events.length, dropped: 0, events, ...extra,
});

const charLog = (log: Obj, source = "Wayfinder.lua") => findLogs({ WayfinderCharData: { log } }, source).logs;

const MULTI: LogEvent[] = [
  session(1, 1, "2026-11-18 20:00:00", 5),
  { n: 2, k: "quest_accept", t: 10, lv: 5, q: 99001, g: true, c: 99901, nm: "Test Giver" },
  { n: 3, k: "quest_accept", t: 20, lv: 5, q: 99002, g: false, c: 99902, nm: "Other Giver" },
  { n: 4, k: "quest_turnin", t: 100, lv: 5, q: 99001, xp: 450, mo: 75, g: true },
  { n: 5, k: "xp", t: 101, lv: 5, a: 450, src: "quest", s: 1 },
  { n: 6, k: "xp", t: 600, lv: 5, a: 300, src: "other", s: 4 },
  { n: 7, k: "level", t: 1800, lv: 6, nl: 6, pl: 7200 },
  { n: 8, k: "xp", t: 3600, lv: 6, a: 900, src: "other", s: 9 },
  { n: 9, k: "error", t: 3601, lv: 6, msg: "Modules/FieldLog.lua:10: boom\nmore", mod: "fieldlog", c: 3, st: "stack" },
  { n: 10, k: "note", t: 3602, lv: 6, m: 9001, x: 41.2, y: 56.8, tx: "the | arrow points wrong" },
  session(11, 2, "2026-11-19 19:00:00", 6),
  { n: 12, k: "quest_turnin", t: 50, lv: 6, q: 99002, xp: 300, g: false },
  { n: 13, k: "quest_turnin", t: 60, lv: 6, q: 99003, xp: 210 },
  { n: 14, k: "error", t: 70, lv: 6, msg: "Modules/FieldLog.lua:10: boom", mod: "fieldlog", c: 1 },
  { n: 15, k: "blocked", t: 80, lv: 6, fn: "UseAction()", ad: "Wayfinder", ev: "blocked", c: 2 },
  { n: 16, k: "probe", t: 90, lv: 6, id: "fieldlog.xp", st: "info", dt: "UnitXP/UnitXPMax secret" },
  { n: 17, k: "xp", t: 1800, lv: 6, a: 600, src: "quest", s: 2 },
];

test("linearize: a wrapped ring comes out oldest first", () => {
  const events = [
    { n: 4, k: "note" }, { n: 5, k: "note" }, { n: 3, k: "note" },
  ];
  const out = linearize({ cap: 3, head: 3, count: 3, events });
  assert.deepEqual(out.map((e) => e.n), [3, 4, 5]);
});

test("linearize: an object-shaped events table and a damaged ring fall back to sequence order", () => {
  assert.deepEqual(linearize({ cap: 1000, head: 1, count: 2, events: { "1": { n: 1, k: "a" }, "2": { n: 2, k: "b" } } }).map((e) => e.n), [1, 2]);
  const damaged = { cap: 1000, head: 7, count: 3, events: [{ n: 9, k: "a" }, { n: 2, k: "b" }, { bad: true }] };
  assert.deepEqual(linearize(damaged).map((e) => e.n), [2, 9]);
  assert.deepEqual(linearize({}), []);
});

test("splitSessions: sessions start at each session event; earlier events form session 0", () => {
  const sessions = splitSessions([{ n: 1, k: "note" }, ...MULTI]);
  assert.deepEqual(sessions.map((s) => [s.index, s.events.length]), [[0, 1], [1, 10], [2, 7]]);
  assert.equal(sessions[1]!.label, "Troll WARRIOR");
});

test("findLogs: reads the log and the self-test from SavedVariables text", () => {
  const text = `
WayfinderData = {
	["installId"] = "${ID}",
	["selftest"] = { ["status"] = "done", ["counts"] = { ["pass"] = 60, ["fail"] = 2 } },
}
WayfinderCharData = {
	["log"] = {
		["v"] = 1, ["id"] = "${ID}", ["cap"] = 1000, ["head"] = 2, ["count"] = 1000, ["dropped"] = 5,
		["events"] = {},
	},
}
`;
  const data = parseSavedVariables(text) as Obj;
  const log = (data.WayfinderCharData as Obj).log as Obj;
  const events: LogEvent[] = [];
  for (let i = 0; i < 1000; i++) events.push({ n: i === 0 ? 1005 : i + 5, k: i === 1 ? "session" : "note", t: 0 });
  log.events = events;
  const found = findLogs(data, "x.lua");
  assert.equal(found.logs.length, 1);
  assert.equal(found.logs[0]!.installId, ID);
  assert.equal(found.logs[0]!.events[0]!.n, 6);
  assert.equal(found.logs[0]!.events.at(-1)!.n, 1005);
  assert.equal(found.selftest?.status, "done");
});

test("report: an empty log still has every fixed section", () => {
  const report = buildReport({ installId: ID, logs: charLog(ring([])) });
  assert.equal(report.name, `undated-${ID}.md`);
  for (const heading of ["## 1. Errors and blocked actions", "## 2. Guide data corrections", "### Coordinate drift",
    "### Quests never offered", "### Quests the guide does not contain", "### Quest XP observed",
    "### Steps that needed a manual tick or a skip", "## 3. Pace", "### Level timeline", "## 4. Choices",
    "## 5. Research reconciliation"]) {
    assert.ok(report.markdown.includes(heading), heading);
  }
  assert.ok(report.markdown.includes(NO_DATA));
  assert.deepEqual(readSummary(report.markdown), { installId: ID, findings: [] });
  assert.ok(report.patch.includes("None at this stage"));
});

test("report: multi-session errors, missing quests, quest XP, pace and notes", () => {
  const report = buildReport({ installId: ID, logs: charLog(ring(MULTI)) });
  const md = report.markdown;
  assert.equal(report.name, `2026-11-19-${ID}.md`);
  // Errors grouped by module and first line, counts summed across sessions.
  assert.match(md, /\| fieldlog \| Modules\/FieldLog\.lua:10: boom \| 4 \| s1 t=3601s \| s2 t=70s \| #9 #14 \|/);
  assert.match(md, /\| blocked \| UseAction\(\) \| 2 \|/);
  assert.match(md, /\| fieldlog\.xp \| info \|/);
  // Only g === false counts as "not in the guide"; g missing is counted apart.
  assert.match(md, /\| 99002 \| 1 \| 1 \| NPC 99902 \(Other Giver\) \| 5, 6 \| #3 #12 \|/);
  assert.ok(!/\| 99001 \| 1 \| 1 \| NPC/.test(md));
  assert.match(md, /1 quest event\(s\) happened with no active guide/);
  assert.match(md, /\| 99001 \| 1 \| 450 \| 450 \| 5 \| #4 \|/);
  // Pace: session 1 logged 1h 00m (t=3602), 450 quest + 1200 other.
  assert.match(md, /\| 1 \| 2026-11-18 20:00:00 \| 1h 00m \| 450 \| 1200 \| 1650 \| 1649 \|/);
  // By level: level 5 for 1800 s (session 1) with 750 XP; level 6 for 1802 s + 1800 s.
  assert.match(md, /\| 5 \| 0h 30m \| 450 \| 300 \| 1500 \|/);
  assert.match(md, /\| 6 \| 1h 00m \| 600 \| 900 \| 1499 \|/);
  assert.match(md, /\| 6 \| 1 \| t=1800s \| 2h 00m \| #7 \|/);
  // Notes keep the player's words; pipes are escaped.
  assert.match(md, /\| #10 \| s1 t=3602s \| 6 \| 9001 41\.2, 56\.8 \|  \|  \|  \| the \\\| arrow points wrong \|/);
  assert.deepEqual(report.findings, ["blocked:blocked:UseAction()", "error:fieldlog:Modules/FieldLog.lua:10: boom",
    "notInGuide:99002", "probe:fieldlog.xp:info"]);
});

test("report: XP per level follows a level-up inside a session", () => {
  const events: LogEvent[] = [
    session(1, 1, "2026-11-18 20:00:00", 9),
    { n: 2, k: "xp", t: 100, lv: 9, a: 850, src: "other" },
    { n: 3, k: "level", t: 120, lv: 10, nl: 10 },
    { n: 4, k: "xp", t: 121, lv: 10, a: 100, src: "other" },
    { n: 5, k: "note", t: 480, lv: 10, tx: "end" },
  ];
  const md = buildReport({ installId: ID, logs: charLog(ring(events)) }).markdown;
  assert.match(md, /\| 9 \| 0h 02m \| 0 \| 850 \| 25500 \|/);
  assert.match(md, /\| 10 \| 0h 06m \| 0 \| 100 \| 1000 \|/);
});

test("research: compares by exact quest ID, with the workbook row number", () => {
  const csv = "row,Quest ID,Quest,Level,Required level,Faction,XP,Type,Filed under\n" +
    "2,99001,A Test Quest,5,4,Horde,450,Solo,Test\n" +
    "3,99002,Another Test,6,5,Horde,\"1,250\",Solo,Test\n" +
    "4,99009,A Test Quest,5,4,Horde,999,Solo,Test\n";
  const research = questRows("riverglades-quests", csv);
  assert.deepEqual(research.map((r) => [r.row, r.questId, r.xp]), [["2", 99001, 450], ["3", 99002, 1250], ["4", 99009, 999]]);
  const md = buildReport({ installId: ID, logs: charLog(ring(MULTI)), research }).markdown;
  assert.match(md, /\| 99001 \| A Test Quest \| riverglades-quests row 2 \| 450 \| #4 \|/);
  assert.match(md, /\| 99002 \| Another Test \| riverglades-quests row 3 \| 1250 \| 300 \| 6 \| #12 \|/);
  assert.ok(!md.includes("row 4"), "a same-titled row with another ID is never matched");
  assert.match(md, /Turned in but not in the quest tabs: 99003\./);
});

test("analyze: writes report and patch, deterministic, and lists repeated findings first", () => {
  const dir = mkdtempSync(join(tmpdir(), "analyze-log-"));
  try {
    const first = ring(MULTI.slice(0, 10));
    const [w1] = analyze([{ source: "a.lua", data: { WayfinderCharData: { log: first } } }], dir);
    assert.ok(w1);
    assert.equal(w1.again, 0);
    const firstText = readFileSync(w1.report, "utf8");
    analyze([{ source: "a.lua", data: { WayfinderCharData: { log: first } } }], dir);
    assert.equal(readFileSync(w1.report, "utf8"), firstText, "same input, same output");

    const [w2] = analyze([{ source: "b.lua", data: { WayfinderCharData: { log: ring(MULTI) } } }], dir);
    assert.ok(w2);
    assert.deepEqual(readdirSync(dir).sort(), [`2026-11-18-${ID}.md`, `2026-11-18-${ID}.patch.md`,
      `2026-11-19-${ID}.md`, `2026-11-19-${ID}.patch.md`]);
    const md = readFileSync(w2.report, "utf8");
    assert.ok(md.includes(`previous report \`2026-11-18-${ID}.md\``));
    assert.match(md, /\| \*\*again\*\* \| fieldlog \| Modules\/FieldLog\.lua:10: boom \|/);
    assert.equal(w2.again, 2); // the error and quest 99002 were in the first report
    const missing = md.slice(md.indexOf("### Quests the guide does not contain"));
    assert.ok(missing.indexOf("**again**") < missing.indexOf("| 99002"));
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("report: opted-in player name (pn/pr) labels the session; approximate XP is flagged", () => {
  const events: LogEvent[] = [
    session(1, 1, "2026-11-18 20:00:00", 3, { pn: "Testchar", pr: "Testrealm" }),
    { n: 2, k: "quest_accept", t: 5, lv: 3, q: 99001, g: false, c: 99901, nm: "Test Giver" },
    { n: 3, k: "xp", t: 10, lv: 5, a: 4000, src: "quest", ap: true },
  ];
  const sessions = splitSessions(events);
  assert.equal(sessions[0]!.label, "Troll WARRIOR Testchar-Testrealm");
  const md = buildReport({ installId: ID, logs: charLog(ring(events)) }).markdown;
  assert.match(md, /1 xp event\(s\) span more than one level and are approximate: #3\./);
  assert.match(md, /NPC 99901 \(Test Giver\)/);
});

test("previousReportName picks the latest earlier report for the same install only", () => {
  const names = [`2026-11-10-${ID}.md`, `2026-11-12-${ID}.md`, `2026-11-12-${ID}.patch.md`, "2026-11-13-ffffffffffff.md",
    `2026-11-14-${ID}.md`];
  assert.equal(previousReportName(names, ID, `2026-11-14-${ID}.md`), `2026-11-12-${ID}.md`);
  assert.equal(previousReportName(names, ID, `2026-11-10-${ID}.md`), undefined);
});

test("parseArgs", () => {
  assert.equal(parseArgs([]), "give at least one SavedVariables file");
  assert.equal(parseArgs(["a.lua", "--bogus"]), "unknown option --bogus");
  assert.equal(parseArgs(["a.lua", "--out"]), "--out needs a value");
  const args = parseArgs(["a.lua", "b.lua", "--out", "x"]);
  assert.ok(typeof args !== "string");
  assert.deepEqual(args.files, ["a.lua", "b.lua"]);
});

// Step events (Modules/FieldLogSteps.lua). The step id is "<guide key>#<index>";
// guide keys contain pipes, which tables escape.
const K = "Test|Sub|1-10 Test";
const E = K.split("|").join("\\|");
const STEPS: LogEvent[] = [
  session(1, 1, "2026-11-20 20:00:00", 5),
  { n: 2, k: "step_show", t: 0, lv: 5, st: `${K}#1`, sid: 5001, lb: "start", kd: "accept", q: 99001, gm: 9001, gx: 40, gy: 50, gn: 1 },
  { n: 3, k: "step_done", t: 100, lv: 5, st: `${K}#1`, s: 100, d: 40, how: "auto", m: 9001, x: 42, y: 51, wx: 130, wy: 220 },
  { n: 4, k: "xp", t: 101, lv: 5, a: 300, src: "quest" },
  { n: 5, k: "step_show", t: 101, lv: 5, st: `${K}#2`, kd: "complete", gm: 9001, gx: 10, gy: 10, gn: 2 },
  { n: 6, k: "xp", t: 150, lv: 5, a: 60, src: "other" },
  { n: 7, k: "death", t: 160, lv: 5, st: `${K}#2` },
  { n: 8, k: "error", t: 170, lv: 5, msg: "boom", mod: "fieldlog", c: 1 },
  { n: 9, k: "step_skip", t: 300, lv: 5, st: `${K}#2`, s: 199, to: 4 },
  { n: 10, k: "quest_absent", t: 300, lv: 5, st: `${K}#2`, q: 99002, s: 199, how: "skip" },
  { n: 11, k: "travel", t: 400, lv: 5, kd: "flight", fr: 11, to: 22, s: 95, es: 90 },
  { n: 12, k: "travel", t: 500, lv: 5, kd: "hearth", to: "Test Inn", st: `${K}#4` },
  session(13, 2, "2026-11-21 20:00:00", 6),
  { n: 14, k: "step_show", t: 5, lv: 6, st: `${K}#1`, lb: "start", kd: "accept", gm: 9001, gx: 40, gy: 50, gn: 1 },
  { n: 15, k: "step_done", t: 90, lv: 6, st: `${K}#1`, s: 85, d: 38, how: "manual", m: 9001, x: 43, y: 52, wx: 131, wy: 222 },
  { n: 16, k: "step_done", t: 200, lv: 6, st: `${K}#7`, s: 30, d: 200, how: "auto", m: 9001, x: 1, y: 1 },
  { n: 17, k: "travel", t: 300, lv: 6, kd: "flight", fr: 11, to: 22, s: 105, es: 90 },
];

test("steps: coordinate drift with a median proposal, and the patch cites its events", () => {
  const report = buildReport({ installId: ID, logs: charLog(ring(STEPS)) });
  const md = report.markdown;
  assert.ok(md.includes(`| ${E}#1 | start | accept | 9001 40, 50 | 2 | 2 | 0 | 39 | 9001 42.5, 51.5 | #3 #15 |`), "drift row");
  assert.ok(md.includes(`| ${E}#7 |  | ? | ? | 1 | 1 | 0 | 200 | - (no step_show with a goto target) | #16 |`), "no target");
  assert.ok(report.patch.includes(`## ${K}#1 (label start)`));
  assert.ok(report.patch.includes("- Current target: `.goto 9001,40,50` (step_show #14)."));
  assert.ok(report.patch.includes("- Proposed: `.goto 9001,42.5,51.5`, the median of 2 completion position(s) agreeing within 15 yd."));
  assert.ok(report.patch.includes("- Evidence: step_done #3 (40 yd at 42, 51), #15 (38 yd at 43, 52)."));
  assert.ok(!report.patch.includes(`${K}#7`), "no edit without a target");
  assert.ok(!report.patch.includes("None at this stage"));
});

test("steps: the coordinate-fix rule (frame-open accept/turn-in, single samples, agreeing samples)", () => {
  const show = (kd?: string, extra: Obj = {}): LogEvent => ({ n: 2, k: "step_show", t: 0, st: `${K}#1`, gm: 9001, gx: 40, gy: 50, gn: 1, ...(kd ? { kd } : {}), ...extra });
  const done = (n: number, d: number, extra: Obj = {}): LogEvent => ({ n, k: "step_done", t: n, st: `${K}#1`, s: 10, d, m: 9001, x: 45, y: 55, ...extra });
  const reportOf = (events: LogEvent[]) => buildReport({ installId: ID, logs: charLog(ring([session(1, 1, "2026-11-20 20:00:00", 5), ...events])) });
  const proposes = (events: LogEvent[]) => reportOf(events).patch.includes("`.goto 9001,45,55`");
  const reason = (events: LogEvent[], text: string) => reportOf(events).markdown.includes(`- (${text})`);
  // Accept or turn-in with the quest-giver frame open: one sample of 20+ yd is enough.
  assert.ok(proposes([show("accept"), done(3, 22, { fo: true })]), "frame-open accept, 22 yd");
  assert.ok(proposes([show("turnin"), done(3, 20, { fo: true })]), "frame-open turn-in, 20 yd");
  assert.ok(reportOf([show("accept"), done(3, 22, { fo: true })]).patch.includes("recorded with the quest-giver frame open"));
  assert.ok(!proposes([show("accept"), done(3, 19, { fo: true })]), "under 20 yd");
  assert.ok(!proposes([show("complete"), done(3, 22, { fo: true })]), "fo counts for accept and turn-in steps only");
  // Several frame-open samples must agree.
  assert.ok(proposes([show("accept"), done(3, 30, { fo: true, wx: 100, wy: 100 }), done(4, 31, { fo: true, wx: 105, wy: 100 })]));
  assert.ok(reason([show("accept"), done(3, 30, { fo: true, wx: 100, wy: 100 }), done(4, 31, { fo: true, wx: 140, wy: 100 })],
    "frame-open samples disagree (over 15 yd apart)"));
  // Any other step (or an accept without the frame open): a single sample never proposes.
  assert.ok(!proposes([show("accept"), done(3, 80)]), "accept without fo");
  assert.ok(reason([show("accept"), done(3, 80)], "single sample, review"));
  assert.ok(reason([show("complete"), done(3, 40)], "single sample"));
  assert.ok(reason([show(), done(3, 90)], "single sample, review; step kind unknown (no kd on step_show)"));
  // Two or more drifted samples, the majority, agreeing within 15 yd of each other.
  assert.ok(proposes([show("complete"), done(3, 40, { wx: 100, wy: 100 }), done(4, 42, { wx: 110, wy: 105 })]), "two agree");
  assert.ok(reason([show("complete"), done(3, 40, { wx: 100, wy: 100 }), done(4, 42, { wx: 130, wy: 100 })],
    "no 2 samples within 15 yd of each other"));
  assert.ok(reason([show("complete"), done(3, 40), done(4, 40)], "no world positions (step_done wx, wy) to check that the samples agree"));
  assert.ok(reason([show("complete"), done(3, 40, { wx: 1, wy: 1 }), done(4, 40, { wx: 1, wy: 1 }), done(5, 5), done(6, 5)],
    "drifted completions are not the majority (2 drifted, 2 on target; majority rule)"));
  // Frame-open samples under 20 yd count against the drifted frame-open ones.
  const near = (n: number): LogEvent => done(n, 3, { fo: true, wx: 100, wy: 100 });
  assert.ok(proposes([show("accept"), done(3, 30, { fo: true })]), "1 drifted vs 0 near");
  const oneVsFive = [show("accept"), done(3, 30, { fo: true }), near(4), near(5), near(6), near(7), near(8)];
  assert.ok(!proposes(oneVsFive), "1 drifted vs 5 near");
  assert.ok(reason(oneVsFive, "frame-open samples conflict, review (1 at 20+ yd, 5 under; majority rule)"));
  assert.ok(reason([show("turnin"), done(3, 30, { fo: true }), near(4)], "frame-open samples conflict, review (1 at 20+ yd, 1 under; majority rule)"), "a tie is a conflict");
  assert.ok(proposes([show("turnin"), done(3, 30, { fo: true, wx: 200, wy: 200 }), done(4, 32, { fo: true, wx: 205, wy: 200 }), near(5)]),
    "2 drifted (agreeing) vs 1 near");
  assert.ok(reason([show("turnin"), done(3, 30, { fo: true, wx: 200, wy: 200 }), done(4, 32, { fo: true, wx: 260, wy: 200 }), near(5)],
    "frame-open samples disagree (over 15 yd apart)"), "2 drifted vs 1 near, but the 2 disagree");
  // The agreeing pair is used; the far third sample is left out of the median.
  const three = reportOf([show("complete"), done(3, 40, { wx: 100, wy: 100 }), done(4, 41, { wx: 104, wy: 100 }),
    done(5, 90, { wx: 300, wy: 100, x: 70, y: 70 })]);
  assert.ok(three.patch.includes("`.goto 9001,45,55`, the median of 2 completion position(s) agreeing within 15 yd"));
  assert.ok(three.patch.includes("step_done #3 (40 yd at 45, 55), #4 (41 yd at 45, 55)."));
  // Target checks still apply.
  assert.ok(reason([show("accept", { gn: 2 }), done(3, 80, { fo: true })], "2 goto targets: ambiguous"));
  assert.ok(reason([show("accept"), done(3, 80, { fo: true, m: 9002 })], "completed on another map than the target's"));
});

test("combat: time and pulls per session, level and step, with the share of time", () => {
  const events: LogEvent[] = [
    session(1, 1, "2026-11-20 20:00:00", 5),
    { n: 2, k: "step_show", t: 0, lv: 5, st: `${K}#1`, lb: "camp" },
    { n: 3, k: "combat", t: 30, lv: 5, s: 20, cs: 10 },
    { n: 4, k: "combat", t: 70, lv: 5, s: 10, cs: 60 },
    { n: 5, k: "step_done", t: 100, lv: 5, st: `${K}#1`, s: 100 },
    { n: 6, k: "level", t: 100, lv: 6, nl: 6 },
    { n: 7, k: "combat", t: 150, lv: 6, s: 15, cs: 135, ct: true },
    { n: 8, k: "note", t: 200, lv: 6, tx: "end" },
  ];
  const md = buildReport({ installId: ID, logs: charLog(ring(events)) }).markdown;
  const part = md.slice(md.indexOf("### Time in combat"), md.indexOf("### Ten slowest steps"));
  assert.ok(part.includes("| 1 | 2026-11-20 20:00:00 | 3 | 45 s | 0h 03m | 22.5% |"), "session");
  assert.ok(part.includes("| 5 | 2 | 30 s | 0h 01m | 30% |"), "level 5: 100 s at the level");
  assert.ok(part.includes("| 6 | 1 | 15 s | 0h 01m | 15% |"), "level 6: 100 s at the level");
  assert.ok(part.includes(`| ${E}#1 | camp | 2 | 30 s | 100 s | 30% | #3 #4 |`), "step");
  assert.ok(part.includes("| (no step open) |  | 1 | 15 s | - | - | #7 |"), "no step");
  assert.ok(part.includes("1 fight(s) were cut by a logout or /reload (ct)"));
  assert.ok(buildReport({ installId: ID, logs: charLog(ring([])) }).markdown.includes("No combat events"));
});

test("choices: quest reward picks, grouped by quest, offer and choice", () => {
  const events: LogEvent[] = [
    session(1, 1, "2026-11-20 20:00:00", 5),
    { n: 2, k: "quest_turnin", t: 10, lv: 5, q: 99001, xp: 100, ch: 2, ci: 80002, ro: [80001, 80002, 80003] },
    { n: 3, k: "quest_turnin", t: 20, lv: 6, q: 99001, xp: 100, ch: 2, ci: 80002, ro: { "1": 80001, "2": 80002, "3": 80003 } },
    { n: 4, k: "quest_turnin", t: 30, lv: 6, q: 99002, xp: 100, ch: 1, ci: 80004, ro: [80004] },
    { n: 5, k: "quest_turnin", t: 40, lv: 6, q: 99003, xp: 100 },
  ];
  const md = buildReport({ installId: ID, logs: charLog(ring(events)) }).markdown;
  const part = md.slice(md.indexOf("### Quest reward choices"), md.indexOf("### Optional tasks"));
  assert.ok(part.includes("| 99001 | 80001, 80002, 80003 | 2 of 3 | 80002 | 2 | 5, 6 | #2 #3 |"));
  assert.ok(!part.includes("| 99002 |"), "one offered item is not a choice");
  assert.ok(!part.includes("| 99003 |"));
  assert.ok(md.includes(NO_DATA), "the other choices still have no data");
});

test("travel: unconfirmed flight legs are flagged and kept out of the timing", () => {
  const events: LogEvent[] = [
    session(1, 1, "2026-11-20 20:00:00", 5),
    { n: 2, k: "travel", t: 100, lv: 5, kd: "flight", fr: 11, to: 22, s: 90, es: 90 },
    { n: 3, k: "travel", t: 300, lv: 5, kd: "flight", fr: 11, to: 22, s: 400, es: 90, uc: true },
    { n: 4, k: "travel", t: 500, lv: 5, kd: "flight", fr: 22, to: 33, s: 60, uc: true },
  ];
  const md = buildReport({ installId: ID, logs: charLog(ring(events)) }).markdown;
  assert.ok(md.includes("| 11 -> 22 | 2 | 1 (#3) | 90 | 90 | 90 | 90 | #2 #3 |"));
  assert.ok(md.includes("| 22 -> 33 | 1 | 1 (#4) | - | - | - | - | #4 |"));
});

test("steps: quests never offered, manual ticks and skips", () => {
  const md = buildReport({ installId: ID, logs: charLog(ring(STEPS)) }).markdown;
  assert.ok(md.includes(`| 99002 | ${E}#2 | 1 | 199 | 5 | Troll | skip | #10 |`), "quest_absent row");
  assert.ok(md.includes(`| ${E}#1 | start | 1 | 0 |  |  | #15 |`), "manual tick row");
  assert.ok(md.includes(`| ${E}#2 |  | 0 | 1 | 4 |  | #9 |`), "skip row");
});

test("steps: slowest steps, travel by leg, deaths by step and the step of each error", () => {
  const report = buildReport({ installId: ID, logs: charLog(ring(STEPS)) });
  const md = report.markdown;
  const slow = md.slice(md.indexOf("### Ten slowest steps"), md.indexOf("### Travel time by leg"));
  // Step 2: 60 XP in 199 s. Step 1: 300 XP (turn-in XP 1 s after it closed) in 100 + 85 s. Step 7: under 60 s.
  assert.ok(slow.indexOf(`| ${E}#2 |  | 1 | 199 s | 60 | 18.1 | #5 #9 |`) >= 0, "step 2");
  assert.ok(slow.indexOf(`| ${E}#1 | start | 2 | 185 s | 300 | 97.3 | #2 #3 #14 #15 |`) > slow.indexOf(`${E}#2`), "step 1 after");
  assert.ok(!slow.includes(`${E}#7`));
  assert.ok(md.includes("| 11 -> 22 | 2 | 0 | 95 | 100 | 105 | 90 | #11 #17 |"));
  assert.ok(md.includes("| Test Inn | 1 | #12 |"));
  assert.ok(md.includes(`| ${E}#2 |  | 1 | 5 | #7 |`), "death row");
  assert.ok(md.includes(`| fieldlog | boom | 1 | s1 t=170s | s1 t=170s | #8 | ${E}#2 |`), "error step");
  assert.deepEqual(report.findings, [`absent:99002`, `death:${K}#2`, `drift:${K}#1`, `drift:${K}#7`, "error:fieldlog:boom",
    `manualOrSkip:${K}#1`, `manualOrSkip:${K}#2`]);
});

test("steps: the step of an error is looked up in its own log (event numbers restart per log)", () => {
  const logOf = (st: string | undefined, msg: string, source: string) => charLog(ring([
    session(1, 1, "2026-11-20 20:00:00", 5),
    st ? { n: 2, k: "step_show", t: 0, lv: 5, st } : { n: 2, k: "note", t: 0, lv: 5, tx: "x" },
    { n: 3, k: "error", t: 10, lv: 5, msg, mod: "fieldlog", c: 1 },
  ]), source);
  const logs = [...logOf(`${K}#1`, "alpha", "a.lua"), ...logOf(`${K}#9`, "beta", "b.lua"), ...logOf(undefined, "gamma", "c.lua")];
  const md = buildReport({ installId: ID, logs }).markdown;
  assert.ok(md.includes(`| fieldlog | alpha | 1 | s1 t=10s | s1 t=10s | #3 | ${E}#1 |`), "log a keeps its own step");
  assert.ok(md.includes(`| fieldlog | beta | 1 | s1 t=10s | s1 t=10s | #3 | ${E}#9 |`), "log b keeps its own step");
  assert.ok(md.includes("| fieldlog | gamma | 1 | s1 t=10s | s1 t=10s | #3 |  |"), "log c had no step open");
});

test("steps: an open step is closed at a session boundary unless the next session resumes it", () => {
  const show: LogEvent = { n: 2, k: "step_show", t: 0, lv: 5, st: `${K}#3` };
  const walk = (events: LogEvent[]) => walkSteps(splitSessions(events));
  // Not resumed: the error, death and XP of the next session belong to no step.
  const stale = walk([
    session(1, 1, "2026-11-20 20:00:00", 5), show,
    session(3, 2, "2026-11-21 20:00:00", 5),
    { n: 4, k: "error", t: 1, lv: 5, msg: "boom", mod: "fieldlog", c: 1 },
    { n: 5, k: "death", t: 2, lv: 5 },
    { n: 6, k: "xp", t: 3, lv: 5, a: 100, src: "other" },
    { n: 7, k: "step_show", t: 4, lv: 5, st: `${K}#4` },
    { n: 8, k: "step_done", t: 50, lv: 5, st: `${K}#4`, s: 46 },
  ]);
  assert.equal(stale.activeAt.get(4), undefined);
  assert.equal(stale.activeAt.get(5), undefined);
  assert.deepEqual(stale.visits.map((v) => [v.st, v.xp]), [[`${K}#4`, 0]]);
  // Resumed (the close carries rl): the visit goes on across the /reload.
  const resumed = walk([
    session(1, 1, "2026-11-20 20:00:00", 5), show,
    session(3, 2, "2026-11-21 20:00:00", 5),
    { n: 4, k: "error", t: 1, lv: 5, msg: "boom", mod: "fieldlog", c: 1 },
    { n: 5, k: "xp", t: 3, lv: 5, a: 100, src: "other" },
    { n: 6, k: "step_done", t: 20, lv: 5, st: `${K}#3`, s: 80, rl: true },
  ]);
  assert.equal(resumed.activeAt.get(4), `${K}#3`);
  assert.equal(resumed.visits.length, 1);
  assert.deepEqual([resumed.visits[0]!.show?.n, resumed.visits[0]!.close?.n, resumed.visits[0]!.xp], [2, 6, 100]);
});

test("steps: a guide switch closes every open step of the old guide", () => {
  const O = "Test|Sub|10-20 Other";
  const walk = (events: LogEvent[]) => walkSteps(splitSessions([session(1, 1, "2026-11-20 20:00:00", 5), ...events]));
  const oldSteps: LogEvent[] = [
    { n: 2, k: "step_show", t: 0, lv: 5, st: `${K}#1` },
    { n: 3, k: "step_show", t: 1, lv: 5, st: `${K}#2`, sk: true },
  ];
  // A step_show of another guide.
  const shown = walk([...oldSteps,
    { n: 4, k: "step_show", t: 5, lv: 5, st: `${O}#1` },
    { n: 5, k: "step_done", t: 9, lv: 5, st: `${O}#1`, s: 4 },
    { n: 6, k: "error", t: 10, lv: 5, msg: "boom", mod: "fieldlog", c: 1 },
  ]);
  assert.equal(shown.activeAt.get(6), undefined);
  // A step_skip for the guide change, before any step of the new guide...
  const skipped = walk([...oldSteps,
    { n: 4, k: "step_skip", t: 5, lv: 5, st: `${K}#1`, s: 5, rs: "guide" },
    { n: 5, k: "error", t: 10, lv: 5, msg: "boom", mod: "fieldlog", c: 1 },
  ]);
  assert.equal(skipped.activeAt.get(5), undefined);
  // ...or after the new guide's first step, which stays open.
  const late = walk([...oldSteps,
    { n: 4, k: "step_show", t: 5, lv: 5, st: `${O}#1` },
    { n: 5, k: "step_skip", t: 8, lv: 5, st: `${K}#1`, s: 8, rs: "guide" },
    { n: 6, k: "error", t: 10, lv: 5, msg: "boom", mod: "fieldlog", c: 1 },
  ]);
  assert.equal(late.activeAt.get(6), `${O}#1`);
});

test("steps: the same log gives the same report", () => {
  const a = buildReport({ installId: ID, logs: charLog(ring(STEPS)) });
  const b = buildReport({ installId: ID, logs: charLog(ring(STEPS.map((e) => ({ ...e })))) });
  assert.equal(a.markdown, b.markdown);
  assert.equal(a.patch, b.patch);
});
