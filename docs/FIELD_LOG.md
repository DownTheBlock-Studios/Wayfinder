# FIELD_LOG.md — the play log and the correction loop

Added 2026-11-16 at Don's request. Purpose: every test run produces a log that
Claude Code can analyze to find bugs, wrong guide data and slow routing, so
the guide gets more accurate and faster with each session.

## 1. What it is

`Modules/FieldLog.lua` writes a structured event log into SavedVariables while
the player plays. `tools/analyze-log` (off-game) turns one or more logs into a
corrections report and proposed guide patches. Nothing leaves the player's
computer: addons have no network access, and sharing a log means copying a
file by hand.

It differs from the Recorder. The Recorder captures a route where no guide
exists yet. The Field log measures a guide that does exist against what
actually happened. They share one event writer.

## 2. Constraints

- Lua cannot write files. The log lives in the addon's SavedVariables and is
  written to disk only at logout or `/reload`. Test cards must end with
  `/reload`.
- Forever hides combat state from addons. The log never contains health,
  auras, cooldowns or enemy casts, and must not try to read them. The one
  thing it records about fights is when each began and ended (Don,
  2026-12-07), taken from `PLAYER_REGEN_DISABLED` and `PLAYER_REGEN_ENABLED`.
  Nothing in the addon changes behaviour because of it.
- Size: ring buffer per character, default cap 20,000 events, oldest dropped
  first. Field names are short keys; positions are rounded to 0.1.
- Privacy: no chat, no other players' names. Character name and realm are
  replaced by a per-install random ID unless the player turns that off.
- Off by default in release builds, on in development builds. It is one entry
  in the options table (DESIGN § 6).

## 3. Events

Every event has `t` (seconds since session start), `lv` (level), `m`
(UiMapID), `x`, `y`.

| Event | Extra fields | What it lets us correct |
|---|---|---|
| `session` | addon version, guide file + content hash, client build, interface, locale, race, class, spec, options snapshot | Ties findings to an exact guide version |
| `step_show` | step id, kind, quest id, target x/y | Baseline for timing |
| `step_done` | step id, seconds on step, distance from the step's target at completion, how it completed (auto, manual tick) | Wrong coordinates; steps that never auto-complete |
| `step_skip` | step id, seconds on step, reason if given | Broken or unwanted steps |
| `quest_accept` | quest id, NPC or object name, in guide? | Quest IDs, quest givers, quests missing from the guide |
| `quest_absent` | step id, quest id, seconds waited | An `.accept` step whose quest was never offered: wrong faction, missing prerequisite, wrong level |
| `quest_turnin` | quest id, xp, money, reward item chosen, in guide? | Quest XP values; reward choices |
| `xp` | amount, source (quest, kill, explore, other) | XP per hour by segment and by source |
| `level` | new level, /played seconds | Pace against the plan |
| `travel` | kind (flight, hearth, boat, zeppelin, death run), from, to, seconds | Travel-time assumptions |
| | Built 2026-12-07: flight and hearth only. A flight leg carries `uc = true` when the landing could not be confirmed. A flight dropped without a leg writes a `probe` with id `fieldlog.flight` | |
| `death` | step id | Steps that are too dangerous at the planned level |
| `train` | spell id, rank, cost | Trainer data on the Spell IDs tab |
| `talent` | talent, rank, matched suggestion? | Whether players follow the build |
| `equip` | slot, item id, was a tracked hunt?, score before and after | Stat weights; gear hunt predictions |
| `opportunity` | id, shown / taken / dismissed, seconds spent | Ranking of optional tasks (DESIGN § 5.8) |
| `macro` | macro id, installed / failed, reason | Macro installer bugs |
| `probe` | name, result | Self-test results, kept with the session |
| `error` | message, stack, module, count | Lua errors in our code |
| `blocked` | function name, addon | `ADDON_ACTION_BLOCKED` / `FORBIDDEN`: taint bugs |
| `note` | text, current step id | The player's own words: `/wf note <text>` or the "report a problem" button |
| `combat` | seconds in combat, start time, cut short? | Time per pull, per step and per level |

Added 2026-12-07 (untested in client):

- `combat` is written once when a fight ends: `s` seconds (to 0.1), `cs`
  the `t` at which it began, `ct = true` when a logout or `/reload` cut it
  short. A fight end with no start seen is ignored, so the part of a fight
  after a `/reload` is not recorded. A fight longer than 1,800 seconds is
  dropped and a `probe` with id `fieldlog.combat` is written. Option
  "Record time in combat" (`fieldlogCombat`, `recorderCombat`), default on.
- `quest_turnin` carries the reward picked: `ch` chosen index, `ci` chosen
  item ID, `ro` the item IDs offered (0 where a link could not be read).
  They come from a post-hook on `GetQuestReward` (`Modules/RewardHook.lua`)
  and are set only when a choice was offered.
- `step_done` carries `fo = true` for an accept or turn-in step whose quest
  event was seen with the quest or gossip frame open, and `wx`, `wy` (world
  position in yards). With `fo` set, the position is the one captured at the
  quest event, not at the moment the step closed.
- `note` from the Quick notes panel (`Modules/NotePanel.lua`, module
  `notepanel`) carries `tx` text, `tg` tag (`spot`, `unclear`, `hard`,
  `missing`, `faster`, `bug`), `st`, `sid`, and `c` or `o`, the creature or
  object ID of the current target. Nothing is recorded for a player target.
  `/wf note` with no text opens the panel; `/wf notes reset` restores the
  button's position. When the recorder is running the note is also written
  there as a mark.

Step events (added 2026-12-07, `Modules/FieldLogSteps.lua`; untested in
client). The step id `st` is `<guide key>#<step index>`: the engine's
`guide.key` (`group|subgroup|name`) and `step.index`, the step's position in
the guide's step list. It is stable across `/reload` for one guide version
and class. Each step event also carries `sid`, the engine's own
`step.stepId` (guide line number plus a guide hash), and `step_show` the
step's label `lb`. Short keys: `kd` kind (the step's main element tag),
`q` quest, `gm`/`gx`/`gy` first goto target (UiMapID, map percent), `gn`
number of goto targets, `sk` sticky, `s` seconds on step, `d` yards from the
target at completion, `how` auto or manual, `rs` skip reason, `to` the step
the engine moved to, `rl` the seconds span a `/reload` (logged-out time is
not counted). Travel: `kd` flight (`fr`, `to` taxi node IDs, `s`, `es` the
engine's estimate) or hearth (`to` bind location); boats, zeppelins and
death runs are not recorded. All hook points are the engine's own messages
(see the file header).

Errors: wrap our module entry points and event handlers in a guarded call
that logs message and stack, then re-raises to the default handler. If
BugGrabber is installed, also subscribe to its callback. Do not replace the
global error handler.

## 4. Analysis (`tools/analyze-log`)

Input: one or more SavedVariables files. Output: `docs/reports/<date>-<id>.md`
plus `docs/reports/<date>-<id>.patch.md` with proposed guide edits.

The report has fixed sections so runs can be compared:

1. **Errors and blocked actions**, grouped by message, with counts and the
   step that was active.
2. **Guide data corrections**
   - coordinate drift (rule of 2026-12-07; constants in
     `tools/analyze-log/analyze.ts`):
     - accept and turn-in steps completed with the quest frame open (`fo`):
       a fix is proposed from one sample 20 yards or more from the target,
       provided such samples outnumber the frame-open samples under 20
       yards; two or more must agree within 15 yards;
     - every other step: a fix needs two or more drifted samples that agree
       within 15 yards and are the majority of the step's completions. One
       sample 75 yards or more off is listed for review only;
     - logs written before 2026-12-07 lack `fo`, `wx` and `wy` and never
       propose a fix;
   - quest never offered (`quest_absent`): list with level and race;
   - quests accepted or turned in that the guide does not contain;
   - quest XP that differs from the workbook value;
   - steps that needed a manual tick or a skip.
3. **Pace**
   - XP per hour per guide segment, and the ten slowest steps by XP per
     minute;
   - travel time by leg (unconfirmed `uc` legs are flagged and left out of
     the minimum, median and maximum); deaths by step;
   - time in combat: pulls, combat time and share per session, level and
     step;
   - level timeline against the planned bands.
4. **Choices**: which optional tasks, gear hunts and suggested talents were
   taken, and the time each cost.
5. **Research reconciliation**: workbook rows this log confirms or
   contradicts, ready to be marked "Confirmed in game".

Rules for acting on a report:
- A proposed guide change needs evidence from the log (event ids) in the
  commit message. One session is enough for an error or a wrong ID; routing
  changes for speed want two sessions or a clear margin.
- The guide reviewer agent checks every proposed patch before it merges.
- After a fix, the next session's report must show the finding gone. Findings
  that reappear are listed first.

## 5. The loop

1. Claude Code builds, writes a test card, Don plays with the Field log on.
2. Don types `/reload` (or logs out) so the log reaches disk.
3. Claude Code runs `tools/read-savedvars` then `tools/analyze-log`, reads the
   report, proposes patches, and lists questions for Don.
4. Patches are reviewed and merged; the report is committed under
   `docs/reports/`.
5. Next session verifies the fixes.

Later, if Don accepts community logs (DESIGN § 7), the same analyzer runs
over many logs and weights findings by how many independent characters show
them.
