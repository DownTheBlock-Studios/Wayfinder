// compile-recording: turn a Wayfinder recording (the recorder stream in a
// per-character SavedVariables file) into a DRAFT guide and a report
// (docs/DESIGN.md section 5.2, PIPELINE P4).
//
//   npm run compile:recording -- <SavedVariables file> [--out Guides/wf/drafts] [--research docs/research/csv]
//
// The input is WTF/Account/<acct>/<realm>/<char>/SavedVariables/Wayfinder.lua
// (or JSON from `npm run savedvars`). Writes <out>/recording-<date>-<id>.lua
// (the draft guide: STATUS DRAFT, never loaded, since no TOC or guide list
// names Guides/wf/drafts) and <out>/recording-<date>-<id>.md (the report).
// Research quest tabs (riverglades-quests.csv, shendralas-quests.csv) are
// read from --research if present.
//
// Exit codes: 0 ok, 1 input or parse error (or no recording found), 2 usage.

import { mkdirSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import type { ResearchRow } from "../analyze-log/analyze.ts";
import { loadFile, readResearch } from "../analyze-log/index.ts";
import { baseName, buildDraft, buildReport, findRecording } from "./compile.ts";

const REPO_ROOT = resolve(fileURLToPath(new URL("../..", import.meta.url)));
export const DEFAULT_OUT = "Guides/wf/drafts";
export const DEFAULT_RESEARCH = "docs/research/csv";

export interface Args {
  file: string;
  out: string;
  research: string;
}

export function parseArgs(argv: string[]): Args | string {
  let file: string | undefined;
  let out = join(REPO_ROOT, DEFAULT_OUT);
  let research = join(REPO_ROOT, DEFAULT_RESEARCH);
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i]!;
    if (a === "--out" || a === "--research") {
      const v = argv[++i];
      if (v === undefined || v.startsWith("--")) return `${a} needs a value`;
      if (a === "--out") out = resolve(v);
      else research = resolve(v);
    } else if (a.startsWith("--")) return `unknown option ${a}`;
    else if (file) return `more than one input file (${file}, ${a})`;
    else file = a;
  }
  if (!file) return "give a SavedVariables file";
  return { file, out, research };
}

export interface Written {
  guide: string;
  report: string;
  steps: number;
  drafted: number;
}

/** Compile parsed input data and write the draft guide and the report. Undefined when the data holds no recording. */
export function compile(source: string, data: unknown, outDir: string, research?: ResearchRow[]): Written | undefined {
  const rec = findRecording(data, source);
  if (!rec || !rec.events.length) return undefined;
  const draft = buildDraft(rec);
  const report = buildReport(rec, draft, research);
  mkdirSync(outDir, { recursive: true });
  const guide = join(outDir, draft.name);
  const reportPath = join(outDir, `${baseName(rec)}.md`);
  writeFileSync(guide, draft.lua, "utf8");
  writeFileSync(reportPath, report, "utf8");
  return { guide, report: reportPath, steps: draft.steps, drafted: draft.drafted };
}

function main(argv: string[]): number {
  const args = parseArgs(argv);
  if (typeof args === "string") {
    console.error(`compile-recording: ${args}`);
    console.error("usage: npm run compile:recording -- <SavedVariables file> [--out Guides/wf/drafts] [--research docs/research/csv]");
    return 2;
  }
  const research = readResearch(args.research);
  const written = compile(args.file, loadFile(args.file), args.out, research);
  if (!written) {
    console.error("compile-recording: no WayfinderCharData.recorder events in the input (pass the per-character Wayfinder.lua).");
    return 1;
  }
  console.log(`compile-recording: wrote ${written.guide} (${written.steps} step(s), ${written.drafted} commented out as DRAFT) and ${written.report}`);
  if (!research) console.log(`compile-recording: no research quest tabs in ${args.research}; section 6 lists no comparison.`);
  return 0;
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    process.exitCode = main(process.argv.slice(2));
  } catch (e) {
    console.error(`compile-recording: ${(e as Error).message}`);
    process.exitCode = 1;
  }
}
