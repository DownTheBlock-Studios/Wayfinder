-- Modules/FieldLogSteps.lua
-- Purpose: the Field log's guide-step, travel and death events
-- (docs/FIELD_LOG.md section 3). A part of Modules/FieldLog.lua
-- (FieldLog.AddPart): on exactly while the field log is on, sharing its
-- frame; off, it registers nothing.
--
-- Step id: "<guide key>#<step index>" (field st), where the guide key is the
-- engine's guide.key ("group|subgroup|name", GuideLoader.lua:580) and the
-- index is step.index, the step's 1-based position in guide.steps
-- (GuideWindow.lua:1999). It is stable across /reload for a given guide
-- version and character class (class-filtered steps are not in the list).
-- Each step event also carries sid, the engine's own step.stepId (guide
-- line number + guide hash, GuideLoader.lua:852), and step_show carries the
-- step's label (lb) when it has one. The guide version is on the session
-- event (gd.version).
--
-- Events, and the engine hook each one attaches to (all upstream AceEvent
-- messages, through the engine's RegisterMessage wrapper, RXPGuides.lua:71):
--   step_show   st, sid, lb, kd (kind: the step's main element tag), q (quest
--               id), gm, gx, gy (first goto target: UiMapID, map percent),
--               gn (number of goto targets), sk (sticky step)
--               <- RXP_STEP_ACTIVATED (GuideWindow.lua:807, one frame late),
--               confirmed by step.active at receipt; every other active step
--               without a record (sticky steps get no message) is opened at
--               the same time.
--   step_done   st, sid, s (seconds on step), d (yards from the first goto
--               target, only when both world positions are known in the same
--               instance) with wx, wy (the player's world position in yards,
--               0.1, the same space as the target; added 2026-12-07 so the
--               analyzer can tell whether drifted completions agree), how
--               ("auto", or "manual" when an element was ticked by hand: skip
--               set, completed not), rl (the seconds span a /reload: logged-
--               out time is not counted), fo (true: an accept or turn-in
--               step whose quest event was seen with a quest-giver frame
--               shown within CONTACT_SECONDS, FieldLog.Contact; the
--               player stood at the NPC or object). With fo, m, x, y, d, wx
--               and wy are the position taken at that quest event, not at
--               the step's close (the player may have moved since).
--               <- RXP_STEP_COMPLETE (GuideWindow.lua:739, queued) or
--               RXP_STEP_DEACTIVATED (GuideWindow.lua:930) with every
--               element completed, skipped or text only (the engine's own
--               test, GuideWindow.lua:695-702). Time and position are taken
--               at the first of the two.
--   step_skip   st, sid, s, rs ("guide" when another guide was loaded),
--               to (index of the step the engine went to), rl
--               <- RXP_STEP_DEACTIVATED with elements left undone and no
--               RXP_STEP_COMPLETE within GRACE_SECONDS (the complete message
--               is queued and can arrive after the deactivation).
--   quest_absent st, sid, q, s (seconds waited), how ("done" or "skip")
--               <- when a step with .accept elements closes and a quest was
--               not accepted: element not completed, not on the quest
--               (C_QuestLog.IsOnQuest) and not turned in
--               (C_QuestLog.IsQuestFlaggedCompleted).
--   travel      kd "flight": fr, to (taxi node IDs), s (seconds), es (the
--               engine's own estimate, when it has one)
--               <- RXP_FLIGHT_START (Timers.lua:229) to PLAYER_CONTROL_GAINED
--               with UnitOnTaxi false (re-checked FLIGHT_RETRIES times while
--               it still reads true); uc = true when UnitOnTaxi could not be
--               read (missing or secret), so the landing is unconfirmed. A
--               flight with no landing within its limit, or cut by a loading
--               screen or another flight start, is dropped with a probe
--               (id "fieldlog.flight", st "info") and no travel event.
--               kd "hearth": to (bind location name, GetBindLocation), st
--               <- RXP_OBJECTIVE_COMPLETE (functions.lua:948) for an .hs /
--               .hsbatching element: the engine's own hearth detection
--               (functions.lua:2568-2579), so no spell ID is copied here.
--               Boats, zeppelins and death runs are not recorded: nothing
--               tells them apart without guessing.
--   death       st, sid of the step the engine last activated <- PLAYER_DEAD.
-- Open steps are saved in WayfinderCharData.fieldlogSteps at logout (and
-- when the module is turned off) so a /reload continues their clock without
-- a second step_show.
-- Rules: no combat state (health, auras, cooldowns, threat, target or enemy
-- data, combat log, PLAYER_REGEN_*; time in combat is Modules/FieldLog.lua's
-- combat event, not this file's); secret values are checked before use.
-- Licence: CC BY-NC-SA 4.0, Wayfinder contributors
-- Date: 2026-12-07

local _, addon = ...

local WF = addon.WF
if not WF then return end
local FieldLog, EventWriter = WF.FieldLog, WF.EventWriter
if not (FieldLog and EventWriter and FieldLog.AddPart) then return end

local MODULE_ID = "fieldlog"
local STATE_KEY = "fieldlogSteps" -- WayfinderCharData.fieldlogSteps
local STATE_VERSION = 1
local GRACE_SECONDS = 3
local MAX_SAVED_OPEN = 50
-- A step closed while the engine still has it active is not reopened for
-- this long (its queued completion can come before the next activation).
local CLOSED_HOLD_SECONDS = 10
-- Flights: UnitOnTaxi can still read true on the landing frame, so a
-- PLAYER_CONTROL_GAINED is re-checked FLIGHT_RETRIES times; a flight not
-- closed within twice the engine's estimate plus FLIGHT_MARGIN (or
-- FLIGHT_CEILING without an estimate) is dropped without a travel event.
local FLIGHT_RETRY_SECONDS, FLIGHT_RETRIES = 1, 5
local FLIGHT_MARGIN, FLIGHT_CEILING = 120, 1200

-- Upstream messages, spelled as upstream sends them (the build renames them
-- together with the engine).
local MSG_ACTIVATED = "RXP_STEP_ACTIVATED" -- GuideWindow.lua:807 (step, guide)
local MSG_DEACTIVATED = "RXP_STEP_DEACTIVATED" -- GuideWindow.lua:930 (step, guide)
local MSG_COMPLETE = "RXP_STEP_COMPLETE" -- GuideWindow.lua:739, queued (step, guide)
local MSG_OBJECTIVE = "RXP_OBJECTIVE_COMPLETE" -- functions.lua:948, queued (element, guide)
local MSG_FLIGHT = "RXP_FLIGHT_START" -- Timers.lua:229 (fromNode, toNode, seconds)

-- Element tags (guide syntax names from functions.lua) in the order that
-- decides a step's kind.
local KIND_ORDER = { "accept", "turnin", "complete", "fp", "fly", "hs", "hsbatching", "home", "bindlocation",
    "train", "deathskip", "goto" }
-- Tags whose element carries a fixed target (functions.lua:1879-1931).
local GOTO_TAGS = { ["goto"] = true, groundgoto = true, flygoto = true }
local HEARTH_TAGS = { hs = true, hsbatching = true }
-- Step kinds completed at an NPC or object; their step_done says (fo)
-- whether the step's quest event was seen with a quest-giver frame shown
-- within CONTACT_SECONDS before the step closed.
local CONTACT_KINDS = { accept = true, turnin = true }
local CONTACT_SECONDS = 10

local isSecret = EventWriter.IsSecret
local call = EventWriter.Call
local number = EventWriter.Number
local now = EventWriter.Now
local round1 = EventWriter.Round1

local Steps = {}
FieldLog.Steps = Steps

local open = {} -- step table -> record of an open visit
local closed = {} -- step table -> GetTime() its visit closed, while the engine may still have it active
local restore -- st -> saved record, until the first reconcile that finds active steps
local current -- record of the step the engine last activated
local flight -- { at, fr, to, es } from RXP_FLIGHT_START to PLAYER_CONTROL_GAINED
local generation = 0 -- bumped on enable and disable; stale timers compare it

-- ---------------------------------------------------------------------------
-- Steps

local function elementsOf(step)
    return type(step.elements) == "table" and step.elements or {}
end

-- st and sid of a step of guide, or nil when the engine gave no key/index.
local function identity(step, guide)
    if type(guide) ~= "table" then return nil end
    local key, index = guide.key, step.index
    if type(key) ~= "string" or type(index) ~= "number" then return nil end
    return key .. "#" .. index, number(step.stepId), index
end

-- Kind, quest, accept elements and the first goto target of a step.
local function describe(step)
    local byTag, firstTag, accepts, target, gotos = {}, nil, {}, nil, 0
    for _, element in ipairs(elementsOf(step)) do
        local tag = type(element) == "table" and element.tag
        if type(tag) == "string" then
            firstTag = firstTag or tag
            byTag[tag] = byTag[tag] or element
            if tag == "accept" and number(element.questId) then accepts[#accepts + 1] = element end
            if GOTO_TAGS[tag] and number(element.wx) and number(element.wy) then
                gotos = gotos + 1
                target = target or element
            end
        end
    end
    local kind
    for _, tag in ipairs(KIND_ORDER) do
        if byTag[tag] then
            kind = tag
            break
        end
    end
    kind = kind or firstTag or "text"
    local quest = byTag[kind] and number(byTag[kind].questId)
    if not quest then
        for _, element in ipairs(elementsOf(step)) do
            quest = type(element) == "table" and number(element.questId)
            if quest then break end
        end
    end
    return kind, quest or nil, accepts, target, gotos
end

-- The engine's completion test (GuideWindow.lua:695-702).
local function allDone(step)
    for _, element in ipairs(elementsOf(step)) do
        if type(element) == "table" and not (element.completed or element.skip or element.textOnly) then
            return false
        end
    end
    return true
end

-- "manual" when an element was ticked by hand (GuideWindow.lua:242-253 sets
-- skip only; the engine's own completion sets completed too).
local function howOf(step)
    for _, element in ipairs(elementsOf(step)) do
        if type(element) == "table" and not element.textOnly and element.skip == true and element.completed ~= true then
            return "manual"
        end
    end
    return "auto"
end

-- The latest contact (FieldLog.Contact) for one of the step's quests within
-- CONTACT_SECONDS: an accept or turn-in seen with a quest-giver frame shown,
-- with the position the player had at that moment (at the NPC or object).
local function frameContact(rec, at)
    local best
    for _, questId in ipairs(rec.contactQuests or {}) do
        local seen = type(FieldLog.Contact) == "function" and FieldLog.Contact(questId)
        if seen and at - seen.at <= CONTACT_SECONDS and (not best or seen.at > best.at) then best = seen end
    end
    return best
end

-- Time, level, how, and the position and distance from the target. With a
-- frame contact (fo) the position is the one taken at the contact, not now:
-- the player may have moved (mounted) before the step closed.
local function snapshot(rec)
    local at = now()
    local seen = frameContact(rec, at)
    local m, x, y, px, py, instance
    if seen then
        m, x, y, px, py, instance = seen.m, seen.x, seen.y, seen.wx, seen.wy, seen.wi
    else
        m, x, y = EventWriter.Position()
    end
    local snap = { at = at, m = m, x = x, y = y, lv = EventWriter.Level(), how = howOf(rec.step),
        fo = seen and true or nil }
    if rec.wx then
        if not seen then px, py, instance = EventWriter.WorldPosition() end
        if px and instance == rec.instance then
            snap.d = math.floor(math.sqrt((px - rec.wx) ^ 2 + (py - rec.wy) ^ 2) + 0.5)
            snap.wx, snap.wy = round1(px), round1(py)
        end
    end
    return snap
end

local function accepted(element)
    if element.completed == true then return true end
    for _, path in ipairs({ "C_QuestLog.IsOnQuest", "C_QuestLog.IsQuestFlaggedCompleted" }) do
        local ok, value = call(path, element.questId)
        if ok and not isSecret(value) and value == true then return true end
    end
    return false
end

local function finish(rec, outcome, snap)
    if open[rec.step] ~= rec then return end
    open[rec.step] = nil
    closed[rec.step] = rec.step.active == true and now() or nil
    rec.closing = nil
    if current == rec then current = nil end
    local seconds = round1(rec.acc + math.max(0, snap.at - rec.since))
    local fields = { st = rec.st, sid = rec.sid, s = seconds, rl = rec.rl, m = snap.m, x = snap.x, y = snap.y,
        lv = snap.lv }
    if outcome == "done" then
        fields.d, fields.how, fields.fo, fields.wx, fields.wy = snap.d, snap.how, snap.fo, snap.wx, snap.wy
        WF.Log("step_done", fields, snap.at)
    else
        if addon.currentGuide ~= rec.guide then fields.rs = "guide" end
        if current and current.guide == rec.guide then fields.to = current.si end
        WF.Log("step_skip", fields, snap.at)
    end
    for _, element in ipairs(rec.accepts) do
        if not accepted(element) then
            WF.Log("quest_absent", { st = rec.st, sid = rec.sid, q = element.questId, s = seconds, how = outcome,
                m = snap.m, x = snap.x, y = snap.y, lv = snap.lv }, snap.at)
        end
    end
end

local function openRecord(step, guide)
    local st, sid, index = identity(step, guide)
    if not st then return end
    local kind, quest, accepts, target, gotos = describe(step)
    local rec = { step = step, guide = guide, st = st, sid = sid, si = index, since = now(), acc = 0,
        accepts = accepts }
    if CONTACT_KINDS[kind] then
        -- The quests whose accept (or turn-in) completes this step.
        rec.contactQuests = {}
        for _, element in ipairs(elementsOf(step)) do
            if type(element) == "table" and element.tag == kind and number(element.questId) then
                rec.contactQuests[#rec.contactQuests + 1] = element.questId
            end
        end
    end
    if target then
        rec.wx, rec.wy, rec.instance = number(target.wx), number(target.wy), number(target.instance)
    end
    open[step] = rec
    local saved = restore and restore[st]
    if saved and saved.sid == sid then
        -- Same visit before a /reload (or the module being off): no second
        -- step_show, and the clock goes on from the saved seconds.
        restore[st] = nil
        rec.acc = number(saved.a) or 0
        rec.rl = true
        return
    end
    local fields = { st = st, sid = sid, lb = step.label, kd = kind, q = quest, gn = gotos,
        sk = step.sticky == true or nil }
    if target then
        local gx, gy = number(target.x), number(target.y)
        fields.gm = number(target.zone)
        if gx and gy then fields.gx, fields.gy = round1(gx), round1(gy) end
    end
    WF.Log("step_show", fields)
end

-- True while a step whose visit just closed is still marked active by the
-- engine (its queued completion came before the next activation): it is
-- not opened again until the engine clears active or CLOSED_HOLD_SECONDS pass.
local function recentlyClosed(step)
    local at = closed[step]
    if not at then return false end
    if step.active == true and now() - at <= CLOSED_HOLD_SECONDS then return true end
    closed[step] = nil
    return false
end

-- Open a record for every active step of guide that has none, and keep a
-- step re-activated within its grace period as the same visit.
local function reconcile(guide)
    if type(guide) ~= "table" or type(guide.steps) ~= "table" then return end
    if addon.currentGuide ~= nil and guide ~= addon.currentGuide then return end
    local found = false
    for _, step in ipairs(guide.steps) do
        if type(step) == "table" and step.active == true and not step.tip then
            found = true
            local rec = open[step]
            if rec then
                rec.closing = nil
            elseif not recentlyClosed(step) then
                openRecord(step, guide)
            end
        elseif type(step) == "table" then
            closed[step] = nil
        end
    end
    -- Saved visits that did not come back are dropped, unlogged.
    if found then restore = nil end
end

local function onActivated(step, guide)
    reconcile(type(guide) == "table" and guide or addon.currentGuide)
    if type(step) == "table" and step.active == true and open[step] then current = open[step] end
end

local function onDeactivated(step)
    if type(step) == "table" and step.active ~= true then closed[step] = nil end
    local rec = type(step) == "table" and open[step]
    if not rec or rec.closing then return end
    local snap = snapshot(rec)
    if allDone(step) then
        finish(rec, "done", snap)
        return
    end
    rec.closing = snap
    local gen = generation
    C_Timer.After(GRACE_SECONDS, WF:Guard(MODULE_ID, function()
        if gen == generation and rec.closing == snap then finish(rec, "skip", snap) end
    end))
end

local function onComplete(step)
    local rec = type(step) == "table" and open[step]
    if not rec then return end
    local snap = rec.closing or snapshot(rec)
    snap.how = howOf(step)
    finish(rec, "done", snap)
end

-- ---------------------------------------------------------------------------
-- Travel and death

local function onObjective(element)
    if type(element) ~= "table" or not HEARTH_TAGS[element.tag] then return end
    local ok, bind = call("GetBindLocation")
    local fields = { kd = "hearth" }
    if ok and not isSecret(bind) and type(bind) == "string" and bind ~= "" then fields.to = bind end
    local rec = type(element.step) == "table" and open[element.step] or nil
    if rec then fields.st, fields.sid = rec.st, rec.sid end
    WF.Log("travel", fields)
end

local function cancelFlightRetry()
    if flight and flight.retry then
        flight.retry:Cancel()
        flight.retry = nil
    end
end

-- Forget the flight without a travel event; a probe says why.
local function dropFlight(why)
    local leg = flight
    if not leg then return end
    cancelFlightRetry()
    flight = nil
    WF.Log("probe", { id = "fieldlog.flight", st = "info", dt = ("flight %s -> %s dropped after %ds: %s; no travel "
        .. "event"):format(tostring(leg.fr), tostring(leg.to), math.floor(now() - leg.at), why) })
end

-- True (and the flight dropped) once it has outlived its limit.
local function flightExpired()
    if flight and now() - flight.at > flight.limit then
        dropFlight("no landing seen")
        return true
    end
    return false
end

local function onFlightStart(fromNode, toNode, seconds)
    if not flightExpired() then dropFlight("another flight started") end
    local es = number(seconds)
    flight = { at = now(), fr = number(fromNode), to = number(toNode), es = es,
        limit = es and es > 0 and es * 2 + FLIGHT_MARGIN or FLIGHT_CEILING }
end

-- Landing test for a PLAYER_CONTROL_GAINED at time at: UnitOnTaxi false
-- closes the leg; unreadable closes it unconfirmed (uc); still true (it can
-- lag on the landing frame) is asked again a few times.
local function checkLanding(leg, at, retries)
    if flight ~= leg or flightExpired() then return end
    leg.retry = nil
    local onTaxi = EventWriter.OnTaxi()
    if onTaxi == true then
        if retries <= 0 then return end
        local gen = generation
        leg.retry = C_Timer.NewTimer(FLIGHT_RETRY_SECONDS, WF:Guard(MODULE_ID, function()
            if gen == generation then checkLanding(leg, at, retries - 1) end
        end))
        return
    end
    flight = nil
    WF.Log("travel", { kd = "flight", fr = leg.fr, to = leg.to, s = round1(at - leg.at), es = leg.es,
        uc = onTaxi == nil or nil }, at)
end

local function onControlGained()
    if not flight or flightExpired() then return end
    cancelFlightRetry()
    checkLanding(flight, now(), FLIGHT_RETRIES)
end

local function onDead()
    local rec = current and open[current.step] == current and current or nil
    WF.Log("death", { st = rec and rec.st, sid = rec and rec.sid })
end

-- ---------------------------------------------------------------------------
-- Saved open steps

local function sortedOpen()
    local list = {}
    for _, rec in pairs(open) do list[#list + 1] = rec end
    table.sort(list, function(a, b)
        if a.st ~= b.st then return a.st < b.st end
        return (a.si or 0) < (b.si or 0)
    end)
    return list
end

-- Close visits still in their grace period, then save the others.
local function saveState()
    for _, rec in ipairs(sortedOpen()) do
        if rec.closing then finish(rec, "skip", rec.closing) end
    end
    local list = {}
    for _, rec in ipairs(sortedOpen()) do
        if #list >= MAX_SAVED_OPEN then break end
        list[#list + 1] = { st = rec.st, sid = rec.sid, a = round1(rec.acc + math.max(0, now() - rec.since)) }
    end
    local charDb = WF.charDb
    if type(charDb) == "table" then charDb[STATE_KEY] = { v = STATE_VERSION, open = list } end
end

local function loadState()
    local charDb = WF.charDb
    restore = {}
    if type(charDb) ~= "table" then return end
    local saved = charDb[STATE_KEY]
    charDb[STATE_KEY] = nil -- consumed; written again at logout or when turned off
    if type(saved) ~= "table" or saved.v ~= STATE_VERSION or type(saved.open) ~= "table" then return end
    for _, entry in ipairs(saved.open) do
        if type(entry) == "table" and type(entry.st) == "string" then restore[entry.st] = entry end
    end
end

-- ---------------------------------------------------------------------------
-- Registration

local part = {
    events = { "PLAYER_DEAD", "PLAYER_CONTROL_GAINED", "PLAYER_ENTERING_WORLD", "PLAYER_LOGOUT" },
    messages = { MSG_ACTIVATED, MSG_DEACTIVATED, MSG_COMPLETE, MSG_OBJECTIVE, MSG_FLIGHT },
}

function part.OnEnable()
    generation = generation + 1
    cancelFlightRetry()
    open, closed, current, flight = {}, {}, nil, nil
    loadState()
    reconcile(addon.currentGuide)
    local guide = addon.currentGuide
    if type(guide) == "table" and type(guide.steps) == "table" then
        for _, step in ipairs(guide.steps) do
            if type(step) == "table" and open[step] and not step.sticky then current = open[step] end
        end
    end
end

function part.OnDisable()
    saveState()
    generation = generation + 1
    cancelFlightRetry()
    open, closed, current, flight, restore = {}, {}, nil, nil, nil
end

function part.OnEvent(event)
    if event == "PLAYER_DEAD" then
        onDead()
    elseif event == "PLAYER_CONTROL_GAINED" then
        onControlGained()
    elseif event == "PLAYER_ENTERING_WORLD" then
        dropFlight("loading screen")
    elseif event == "PLAYER_LOGOUT" then
        saveState()
    end
end

function part.OnMessage(message, ...)
    if message == MSG_ACTIVATED then
        onActivated(...)
    elseif message == MSG_DEACTIVATED then
        onDeactivated(...)
    elseif message == MSG_COMPLETE then
        onComplete(...)
    elseif message == MSG_OBJECTIVE then
        onObjective(...)
    elseif message == MSG_FLIGHT then
        onFlightStart(...)
    end
end

Steps.part = part
Steps.MESSAGES = part.messages
Steps.EVENTS = part.events
Steps.GRACE_SECONDS = GRACE_SECONDS

FieldLog.AddPart(part)
