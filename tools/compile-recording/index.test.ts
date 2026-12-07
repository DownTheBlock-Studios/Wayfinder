import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import type { LogEvent } from "../analyze-log/analyze.ts";
import { buildVocab, lintSources } from "../lint-guides/index.ts";
import { extractGuides } from "../lint-guides/parse.ts";
import { checkWfHeader, foreverAcceptance } from "../lint-guides/rules.ts";
import { parseSavedVariables } from "../read-savedvars/parse.ts";
import { absoluteTimes, buildDraft, buildReport, findRecording, pathLength, segments } from "./compile.ts";
import { FIXTURE } from "./fixture.ts";
import { compile, parseArgs } from "./index.ts";

const REPO_ROOT = resolve(fileURLToPath(new URL("../..", import.meta.url)));
const recording = () => findRecording(parseSavedVariables(FIXTURE), "WTF/x/Wayfinder.lua")!;

// The guide text the fixture must compile to (every value from the fixture).
const GOLDEN = `RXPGuides.RegisterGuide([[
#forever
<< Horde
#name 5-6 Recording 2026-12-01 abc123
#group Wayfinder Drafts

    -- recording started (rec #1)
step -- rec #2 quest_accept
    .goto 9001/1,-110,210 -- rec #2 quest_accept
    -- rec #2 quest_accept
    >>Talk to Fixture Giver
    -- rec #2 quest_accept
    .accept 70001 >>Accept Fixture - Quest
step -- rec #6 quest_complete_ready
    .goto 9001/1,-200,250 -- rec #6 quest_complete_ready
    -- rec #6 quest_complete_ready
    >>Complete Fixture - Quest
    .complete 70001,1 -- rec #6 quest_complete_ready
step -- rec #7 quest_turnin
    .goto 9001/1,-110,210 -- rec #7 quest_turnin
    -- rec #7 quest_turnin
    >>Talk to Fixture Giver
    -- rec #7 quest_turnin
    .turnin 70001,2 >>Turn in Fixture - Quest
    -- level 6 (rec #8)
    -- DRAFT: missing world coordinates (rec #9 quest_accept)
    -- step
    --     .accept 70002
step -- rec #10 flight
    .goto 9001/1,-105,205 -- rec #10 flight
    .fly Fixture Port -- rec #10 flight
    -- zone: Other Zone (rec #11)
    -- death (rec #12)
    -- mark: camp here (rec #13)
step -- rec #14 hearth
    -- rec #14 hearth
    .hs >>Hearth to Test Inn
    -- DRAFT: missing area ID for .home (rec #15 bind)
    -- step
    --     .home ? >>Set your Hearthstone to Test Inn
    -- recording stopped (player) (rec #16)
]])
`;

test("golden: the fixture compiles to the expected guide text, with the strict Guides/wf header", () => {
  const draft = buildDraft(recording());
  assert.equal(draft.name, "recording-2026-12-01-abc123.lua");
  assert.equal(draft.lua.slice(draft.lua.indexOf("RXPGuides.RegisterGuide")), GOLDEN);
  assert.match(draft.lua, /^-- recording-2026-12-01-abc123\.lua\n/);
  for (const line of ["-- Levels: 5-6", "-- Faction: Horde", "-- Race: Troll", "-- Class: Warrior", "-- STATUS: DRAFT", "-- Sources: recording, install id abc123, 2026-12-01, events #1-#16", "-- Date: 2026-12-01"]) {
    assert.ok(draft.lua.includes(`\n${line}\n`), line);
  }
  assert.deepEqual([draft.steps, draft.drafted], [5, 2]);
});

test("golden: the draft passes the guide linter's rules with the engine's real vocabulary", () => {
  const draft = buildDraft(recording());
  const path = `Guides/wf/drafts/${draft.name}`;
  assert.deepEqual(checkWfHeader(path, draft.lua), []);
  const { vocab } = buildVocab(REPO_ROOT);
  const { findings, loaded } = lintSources([{ path, src: draft.lua }], vocab);
  assert.deepEqual(findings, []);
  assert.equal(loaded.length, 1);
  const guide = extractGuides(path, draft.lua)[0]!;
  assert.deepEqual(foreverAcceptance(guide), { loads: true });
  // What the engine reads: commands with their arguments, comments stripped.
  const commands = guide.steps.flatMap((s) => s.body.filter((b) => b.command).map((b) => `${b.command!.name} ${b.command!.args}`.trim()));
  assert.deepEqual(commands, [
    "goto 9001/1,-110,210", "accept 70001", "goto 9001/1,-200,250", "complete 70001,1",
    "goto 9001/1,-110,210", "turnin 70001,2", "goto 9001/1,-105,205", "fly Fixture Port", "hs",
  ]);
});

test("every generated guide line carries provenance, no line has trailing blanks or a long-string end", () => {
  const lines = buildDraft(recording()).lua.split("\n");
  const start = lines.indexOf("#group Wayfinder Drafts");
  const end = lines.indexOf("]])");
  for (let i = start + 1; i < end; i++) {
    const line = lines[i]!;
    assert.doesNotMatch(line, /\s$/, `trailing blank: ${line}`);
    if (line === "" || line.trimStart().startsWith("--")) continue;
    const own = /-- rec #\d+ \w+$/.test(line);
    const before = /^\s*-- rec #\d+ \w+$/.test(lines[i - 1]!);
    assert.ok(own || before, `no provenance: ${line}`);
  }
  assert.equal(lines.filter((l) => l.includes("]]")).length, 1);
});

test("output is deterministic, and the files are written to --out", () => {
  const a = buildDraft(recording());
  const b = buildDraft(recording());
  assert.equal(a.lua, b.lua);
  assert.equal(buildReport(recording(), a), buildReport(recording(), b));
  const dir = mkdtempSync(join(tmpdir(), "wf-compile-"));
  try {
    const first = compile("Wayfinder.lua", parseSavedVariables(FIXTURE), dir)!;
    const text1 = [readFileSync(first.guide, "utf8"), readFileSync(first.report, "utf8")];
    const second = compile("Wayfinder.lua", parseSavedVariables(FIXTURE), dir)!;
    assert.deepEqual([readFileSync(second.guide, "utf8"), readFileSync(second.report, "utf8")], text1);
    assert.equal(first.guide, join(dir, "recording-2026-12-01-abc123.lua"));
    assert.equal(first.report, join(dir, "recording-2026-12-01-abc123.md"));
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
  assert.equal(compile("x", { WayfinderCharData: {} }, "unused"), undefined);
});

test("missing data: commented-out steps are listed in the report", () => {
  const rec = recording();
  const draft = buildDraft(rec);
  assert.deepEqual(draft.missing, [
    { n: 9, kind: "quest_accept", what: "world coordinates" },
    { n: 15, kind: "bind", what: "area ID for .home" },
  ]);
  const report = buildReport(rec, draft);
  assert.match(report, /\| #9 \| quest_accept \| world coordinates \|/);
  assert.match(report, /\| #15 \| bind \| area ID for \.home \|/);
  // A flight without its destination name and a completion without objectives are drafted too.
  const events = rec.events.map((e) => ({ ...e })) as LogEvent[];
  delete events.find((e) => e.k === "flight")!.ton;
  events.splice(3, 2);
  const lacking = buildDraft({ ...rec, events });
  assert.deepEqual(lacking.missing.map((m) => `${m.kind}:${m.what}`), ["quest_complete_ready:objective indices", "quest_accept:world coordinates", "flight:flight destination name", "bind:area ID for .home"]);
  assert.match(lacking.lua, /-- DRAFT: missing flight destination name \(rec #10 flight\)\n {4}-- step\n {4}-- {5}\.goto 9001\/1,-105,205\n {4}-- {5}\.fly \?/);
});

test("report: XP per hour by segment, quest times, path, deaths, untouched research rows", () => {
  const rec = recording();
  const report = buildReport(rec, buildDraft(rec), [
    { tab: "shendralas-quests", row: "12", questId: 70009, title: "Fixture B" },
    { tab: "riverglades-quests", row: "7", questId: 70001, title: "Fixture A" },
  ]);
  assert.match(report, /\| 1 \| #1 \| 5 \| Test Zone \| 1\.7 \| 900 \| 32079 \|/);
  assert.match(report, /\| 3 \| #11 \| 6 \| Other Zone \| 3\.3 \| 600 \| 10854 \|/);
  assert.match(report, /\| 70001 \| Fixture - Quest \| #2 10:00:10 \| #7 10:01:40 \| 1\.5 \|/);
  assert.match(report, /\| 70002 \|  \| #9 10:01:50 \| not turned in \| \|/);
  assert.match(report, /Path length: 294 yards/);
  assert.match(report, /\| #12 \| 10:04:20 \| 6 \| 9002 \| 1: 3030, 3040 \|/);
  assert.match(report, /1 of 2 research rows were touched/);
  assert.match(report, /\| shendralas-quests \| 12 \| 70009 \| Fixture B \|/);
  assert.doesNotMatch(report, /\| 70001 \| Fixture A \|/);
  assert.match(buildReport(rec, buildDraft(rec)), /No research quest tabs found/);
});

test("times continue across a resumed run; segments and path restart there", () => {
  const ev = (n: number, k: string, t: number, extra: Record<string, unknown> = {}) => ({ n, k, t, ...extra }) as LogEvent;
  const events = [
    ev(1, "rec_start", 0, { ep: 1000, xt: 0, lv: 5, zn: "A", wx: 0, wy: 0, wi: 1 }),
    ev(2, "p", 60, { wx: 30, wy: 40, wi: 1 }),
    ev(3, "rec_stop", 120, { xt: 100, why: "logout" }),
    ev(4, "rec_start", 0, { ep: 5000, xt: 0, lv: 5, zn: "A", rs: true, wx: 3000, wy: 0, wi: 1 }),
    ev(5, "p", 30, { wx: 3000, wy: 10, wi: 1 }),
    ev(6, "death", 60, { xt: 50 }),
  ];
  assert.deepEqual(absoluteTimes(events), [1000, 1060, 1120, 5000, 5030, 5060]);
  assert.deepEqual(segments(events), [
    { n: 1, level: 5, zone: "A", seconds: 120, xp: 100 },
    { n: 4, level: 5, zone: "A", seconds: 60, xp: 50 },
  ]);
  assert.equal(pathLength(events), 60);
});

test("combat: pulls, combat minutes and share per segment, a fight split across a level-up", () => {
  const ev = (n: number, k: string, t: number, extra: Record<string, unknown> = {}) => ({ n, k, t, ...extra }) as LogEvent;
  // In write order: the fight that spans the level-up (5 s before it, 5 s after) is written at its end.
  const ordered = [
    ev(1, "rec_start", 0, { ep: 1000, xt: 0, lv: 5, zn: "A" }),
    ev(2, "combat", 60, { s: 30, cs: 30, xt: 100 }),
    ev(3, "level", 120, { lv: 6, nl: 6, xt: 200 }),
    ev(4, "combat", 125, { s: 10, cs: 115, xt: 200 }),
    ev(5, "rec_stop", 240, { xt: 300, why: "player" }),
  ];
  const segs = segments(ordered);
  assert.deepEqual(segs.map((s) => [s.n, s.seconds, s.pulls, s.combat]), [[1, 120, 1, 35], [3, 120, 1, 5]]);
  const rec = { source: "x.lua", installId: "abc123", events: ordered };
  const report = buildReport(rec, buildDraft(rec));
  assert.match(report, /\| 1 \| #1 \| 5 \| A \| 2\.0 \| 200 \| 6000 \| 1 \| 0\.6 \| 29\.2% \|/);
  assert.match(report, /\| 2 \| #3 \| 6 \| A \| 2\.0 \| 100 \| 3000 \| 1 \| 0\.1 \| 4\.2% \|/);
  // Without combat events the columns stay empty and the report says why.
  assert.match(buildReport(recording(), buildDraft(recording())), /No combat events in this recording/);
});

test("flights: an unconfirmed landing is marked in the draft and kept out of the flight timing", () => {
  const rec = recording();
  const events = rec.events.map((e) => ({ ...e })) as LogEvent[];
  const flight = events.find((e) => e.k === "flight")!;
  const report = buildReport(rec, buildDraft(rec));
  assert.match(report, /\| 501 -> 502 \| Fixture Port, Other Zone \| 1 \| 0 \| 80 \| - \| #10 \|/);
  flight.uc = true;
  const unconfirmed = { ...rec, events };
  const draft = buildDraft(unconfirmed);
  assert.match(draft.lua, /\.fly Fixture Port -- rec #10 flight\n {4}-- flight landing unconfirmed \(uc\): its duration is not used as a flight time \(rec #10\)\n/);
  assert.match(buildReport(unconfirmed, draft), /\| 501 -> 502 \| Fixture Port, Other Zone \| 1 \| 1 \(#10\) \| - \| - \| #10 \|/);
});

test("parseArgs", () => {
  assert.equal(parseArgs([]), "give a SavedVariables file");
  assert.equal(parseArgs(["a", "b"]), "more than one input file (a, b)");
  assert.equal(parseArgs(["a", "--bogus"]), "unknown option --bogus");
  const args = parseArgs(["in.lua", "--out", "o"]);
  assert.ok(typeof args !== "string");
  assert.equal(args.file, "in.lua");
  assert.equal(args.out, resolve("o"));
});
