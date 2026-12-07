-- Modules/FieldLog.lua
-- Purpose: the Field log (docs/FIELD_LOG.md). Writes a structured event log
-- per character into WayfinderCharData.log (written to disk at /reload or
-- logout) so tools/analyze-log can find bugs, wrong guide data and slow
-- routing after a test session. The log is a "ring" stream of the shared
-- event writer (Modules/EventWriter.lua), which it shares with the Recorder.
--   addon.WF.Log(kind, fields, at)   the one writer; returns the event
--                                number, or false when the module is off
--                                (any module may call it unconditionally)
--   /wf log [status|clear|cap <n>]   /wf note <text>   (/wf note alone opens
--                                the Quick notes panel when that module is on)
-- Events produced here: session, probe, error, blocked, quest_accept,
-- quest_turnin, xp, level, note, combat. Modules/FieldLogSteps.lua adds
-- step_show, step_done, step_skip, quest_absent, travel and death through
-- FieldLog.AddPart. Modules/NotePanel.lua writes note events too. The writer
-- already accepts the later kinds (train, talent, equip, opportunity,
-- macro); nothing produces them yet.
--   note         tx (text), st, sid (the active guide step, when a guide is
--                loaded); panel notes add tg (preset tag) and c or o (the
--                target's creature or object ID)
--   quest_turnin q, xp, mo, g, and ch, ci, ro when GetQuestReward was seen
--                (Modules/RewardHook.lua): chosen index, chosen item ID,
--                item IDs offered
--   combat       s (seconds in combat), cs (t when it began), ct (true: cut
--                by a logout or /reload, so s ends there); written at combat
--                end. Only with the fieldlogCombat option (default on); off,
--                PLAYER_REGEN_* are not registered.
-- Rules this file keeps (CLAUDE.md, FIELD_LOG section 2):
--   * No combat state: no health, auras, cooldowns, threat, target or enemy
--     data, no combat-log or chat parsing. The one exception (G2, approved
--     2026-12-07) is combat start and end times from PLAYER_REGEN_DISABLED /
--     PLAYER_REGEN_ENABLED, written as the combat event and used for nothing
--     else: no behaviour of the addon depends on them.
--   * Privacy: no chat, no other players' names, no character name or realm
--     unless the player turns on the fieldlogIncludeName option (session
--     fields pn, pr; turning the option off removes them from the stored
--     log). The session event carries a random per-install ID instead.
--   * One session per addon load: toggling the module keeps it.
--   * Every value the client may mark "secret" passes the issecretvalue check
--     (when the client has it) before anything else touches it.
--   * Off: no frames, no events, no messages, WF.Log is a no-op. On: one
--     frame registered for exactly the events in EVENTS (plus those of any
--     part), plus the engine's guide-loaded message (plus the parts' ones).
-- Licence: CC BY-NC-SA 4.0, Wayfinder contributors
-- Date: 2026-11-17; writer moved to Modules/EventWriter.lua and parts added 2026-12-07;
-- combat time, reward choice, giver-frame contacts and note context added 2026-12-07

local addonName, addon = ...

local WF = addon.WF
if not WF then return end
local EventWriter = WF.EventWriter
if not EventWriter then return end

local MODULE_ID = "fieldlog"
local LOG_KEY = "log" -- WayfinderCharData.log
local LOG_VERSION = 1
local DEFAULT_CAP = 20000
local MIN_CAP, MAX_CAP = 1000, 50000
local MAX_NOTE = 500
local MAX_MESSAGE = 1000
local MAX_STACK = 2000
local MAX_DETAIL = 200
local MAX_SETTING_STRING = 32
local MAX_GUIDES_PER_SESSION = 20
local XP_COALESCE_SECONDS = 1
-- QUEST_TURNED_IN and PLAYER_XP_UPDATE arrive in the same or adjacent frames,
-- in either order; an XP gain this close to a turn-in counts as quest XP.
local QUEST_XP_WINDOW = 0.5
local INCLUDE_NAME_OPTION = "fieldlogIncludeName"
local COMBAT_OPTION = "fieldlogCombat"
-- Registered only while the combat option is on.
local COMBAT_EVENTS = { "PLAYER_REGEN_DISABLED", "PLAYER_REGEN_ENABLED" }
-- A pull longer than this is not written (a missed PLAYER_REGEN_ENABLED
-- must not become a bogus duration); a probe says so instead.
local MAX_COMBAT_SECONDS = 1800
-- A GetQuestReward choice is attached to the QUEST_TURNED_IN that follows
-- within this many seconds.
local REWARD_KEEP_SECONDS = 120
-- Quest events seen with a quest-giver frame shown are kept this long for
-- the step events (FieldLog.ContactAt).
local CONTACT_KEEP_SECONDS = 60
local GUIDE_LOADED_MESSAGE = "RXP_GUIDE_LOADED" -- GuideWindow.lua:2158 (queued; payload: guide)

-- PLAYER_LOGOUT only flushes XP still waiting to be coalesced.
local EVENTS = {
    "QUEST_ACCEPTED", "QUEST_TURNED_IN", "PLAYER_XP_UPDATE", "PLAYER_LEVEL_UP",
    "ADDON_ACTION_BLOCKED", "ADDON_ACTION_FORBIDDEN", "PLAYER_LOGOUT",
}

-- Every kind of docs/FIELD_LOG.md section 3. Adding a producer later is one
-- WF.Log(kind, fields) call.
local KINDS = {
    session = true, probe = true, error = true, blocked = true, quest_accept = true, quest_turnin = true,
    xp = true, level = true, note = true, combat = true,
    step_show = true, step_done = true, step_skip = true, quest_absent = true, travel = true, death = true,
    train = true, talent = true, equip = true, opportunity = true, macro = true,
}

-- Upstream settings that change routing or automation (names from the
-- defaults table in SettingsPanel.lua). Only booleans, numbers and short
-- strings are copied. dungeonsOn (count of enabled dungeons) is added.
local SETTING_KEYS = {
    "enableQuestAutomation", "enableQuestRewardAutomation", "enableQuestChoiceAutomation",
    "enableFPAutomation", "enableGossipAutomation", "enableXpStepSkipping", "enableAutomaticXpRate",
    "xprate", "phase", "season", "hardcore",
}

local FieldLog = {}
WF.FieldLog = FieldLog

local frame -- event frame, created on first enable
local active = false
local stream -- the writer stream while active
local log -- WayfinderCharData.log (stream.saved) while active
-- One session per addon load (login or /reload): toggling the module off and
-- on again keeps the session, its start time and its session event.
local sessionStarted = false
local sessionStart = 0
local sessionEvent -- this session's session event (guide fields are filled in on load)
local generation = 0 -- bumped on enable and disable; stale timers compare it
local guideSet, guideSetFor -- quest ID set and the guide table it was built from
local xp = {} -- { cur, max, lv, disabled }
local turnIns = {} -- GetTime() of recent QUEST_TURNED_IN events
local held = {} -- XP samples waiting QUEST_XP_WINDOW for a turn-in on either side
local pending = {} -- source -> { a = amount, s = samples, lv = level, ap = approximate }
local loggedErrors = {} -- Core error record -> its logged event
local blockedIndex = {} -- event .. "\0" .. function -> its logged event
local blockedEntries = 0
local MAX_BLOCKED_INDEX = 200
local guideCallback -- the function registered for GUIDE_LOADED_MESSAGE
local parts = {} -- producers added with FieldLog.AddPart, in order
local combat = EventWriter.CombatClock(MAX_COMBAT_SECONDS)
local combatOn = false -- the combat events are registered
local rewards = {} -- questId -> RewardHook info, until its QUEST_TURNED_IN
local contacts = {} -- questId -> { at, m, x, y, wx, wy, wi } of a quest event seen with a giver frame shown

-- ---------------------------------------------------------------------------
-- Helpers: the shared writer's secret-safe helpers (Modules/EventWriter.lua)

local isSecret = EventWriter.IsSecret
local call = EventWriter.Call
local clean = EventWriter.Clean
local number = EventWriter.Number
local first = EventWriter.First
local now = EventWriter.Now
local level = EventWriter.Level

--- text cut to at most limit bytes without splitting a UTF-8 character.
FieldLog.TrimUtf8 = EventWriter.TrimUtf8
local trimUtf8 = FieldLog.TrimUtf8

local function resolve(path)
    local value = _G
    for part in path:gmatch("[^%.]+") do
        if type(value) ~= "table" then return nil end
        value = value[part]
    end
    return value
end

local function dateString()
    local fn = resolve("date")
    if type(fn) ~= "function" then return nil end
    local ok, text = pcall(fn, "%Y-%m-%d %H:%M:%S")
    return ok and type(text) == "string" and text or nil
end

-- ---------------------------------------------------------------------------
-- Saved data: WayfinderCharData.log, a "ring" stream of the shared writer:
--   { v, id, sessions, cap, events, head, count, dropped, seq }
-- (id and sessions are this module's own fields).

--- The per-install random ID (account-wide WayfinderData.installId),
--- created on first use.
function FieldLog.InstallId()
    local db = WF.db
    if type(db) ~= "table" then return nil end
    if type(db.installId) == "string" and db.installId:match("^%x+$") then return db.installId end
    -- math.random as the client seeded it (never math.randomseed: that would
    -- change the shared generator for every addon), mixed with a table's
    -- address text and the clocks.
    local mix = tonumber((tostring({}):match("(%x+)%s*$") or "0"):sub(-7), 16) or 0
    local clock = resolve("time")
    local ok, seconds = false, nil
    if type(clock) == "function" then ok, seconds = pcall(clock) end
    mix = mix + (ok and tonumber(seconds) or 0) % 1000003 + math.floor(now() * 1000) % 1000003
    local profile = resolve("debugprofilestop")
    if type(profile) == "function" then
        local profOk, ms = pcall(profile)
        if profOk then mix = mix + math.floor(tonumber(ms) or 0) % 1000003 end
    end
    local values = {}
    for i = 1, 3 do
        local value = (math.random(0, 65535) + math.floor(mix / (65536 ^ (i - 1)))) % 65536
        values[i] = ("%04x"):format(value)
    end
    db.installId = table.concat(values)
    return db.installId
end

--- The events of a log in order, oldest first.
FieldLog.Linearize = EventWriter.Linearize

-- Open (create or repair) the saved log through the shared writer.
local function openLog()
    local opened = EventWriter.Open(LOG_KEY, { version = LOG_VERSION, label = "field log", policy = "ring",
        defaultCap = DEFAULT_CAP, minCap = MIN_CAP, maxCap = MAX_CAP })
    if not opened then return nil end
    local saved = opened.saved
    saved.id = FieldLog.InstallId()
    saved.sessions = tonumber(saved.sessions) or 0
    return opened
end

--- Write one event. fields: short keys, plain values (copied). Every event
--- also gets n (sequence number), k (kind), t (seconds since session start,
--- 0.1 resolution; at, a GetTime() value, dates an event written after the
--- fact), lv (level), m (UiMapID), x, y (zone-map percent, 0.1) unless
--- fields already set lv, or m or x. Returns the event number and the
--- stored event, or false when the module is off or the kind is unknown.
function WF.Log(kind, fields, at)
    if not active or not stream or not KINDS[kind] then return false end
    return stream:Write(kind, fields, at)
end

-- ---------------------------------------------------------------------------
-- Session

-- Guide identity. The engine keeps no raw guide text on addon.currentGuide
-- (the text lives in GuideLoader's local embeddedGuides), so no content hash
-- is possible here; key, name, group and version identify the guide.
local function guideInfo(guide)
    if type(guide) ~= "table" then return nil end
    return { key = clean(guide.key), name = clean(guide.name), group = clean(guide.group),
        version = clean(guide.version) }
end

local function optionsSnapshot()
    local mods = {}
    for _, id in ipairs(WF.GetModuleIds()) do mods[id] = WF:IsEnabled(id) end
    local out = { mods = mods, includeName = WF:GetOption(INCLUDE_NAME_OPTION) }
    local settings = addon.settings
    local profile = type(settings) == "table" and settings.profile
    if type(profile) == "table" then
        local upstream = {}
        for _, key in ipairs(SETTING_KEYS) do
            local value = profile[key]
            local kind = type(value)
            if kind == "boolean" or kind == "number" or (kind == "string" and #value <= MAX_SETTING_STRING) then
                upstream[key] = value
            end
        end
        if type(profile.dungeons) == "table" then
            local on = 0
            for _, enabled in pairs(profile.dungeons) do
                if enabled == true then on = on + 1 end
            end
            upstream.dungeonsOn = on
        end
        out.up = upstream
    end
    return out
end

local function logSession(newSession)
    if newSession then log.sessions = log.sessions + 1 end
    local _, version, build, _, interface = call("GetBuildInfo")
    local _, _, classToken = call("UnitClass", "player")
    local _, _, raceToken = call("UnitRace", "player")
    local fields = {
        s = log.sessions, id = log.id, av = WF.version, dev = WF.isDevelopment,
        cv = version, b = build, i = interface, loc = first("GetLocale"),
        cl = classToken, r = raceToken, f = first("UnitFactionGroup", "player"),
        d = dateString(), gd = guideInfo(addon.currentGuide), sp = nil, o = optionsSnapshot(),
    }
    -- pn / pr: the player's own name and realm (not nm, the NPC name on quest_accept).
    if WF:GetOption(INCLUDE_NAME_OPTION) then
        fields.pn = first("UnitName", "player")
        fields.pr = first("GetRealmName")
    end
    local _, event = WF.Log("session", fields)
    sessionEvent = event or nil
end

--- Remove the player's name and realm from every stored session event.
function FieldLog.ScrubNames(saved)
    if type(saved) ~= "table" or type(saved.events) ~= "table" then return end
    for _, event in pairs(saved.events) do
        if type(event) == "table" and event.k == "session" then
            event.pn, event.pr = nil, nil
        end
    end
end

-- Core's "option" notification: turning the name option off scrubs the
-- log; the combat option registers or unregisters the combat events.
local function onOption(key, value)
    if key == INCLUDE_NAME_OPTION and not value then
        FieldLog.ScrubNames(log or (type(WF.charDb) == "table" and WF.charDb[LOG_KEY]))
    elseif key == COMBAT_OPTION then
        FieldLog.SetCombat(value)
    end
end

-- RXP_GUIDE_LOADED: fill the session's guide, or list a later guide switch.
local function onGuideLoaded(_, guide)
    guideSet, guideSetFor = nil, nil
    if not active or not sessionEvent then return end
    local info = guideInfo(guide) or guideInfo(addon.currentGuide)
    if not info then return end
    local current = sessionEvent.gd
    if current == nil then
        sessionEvent.gd = info
    elseif current.key ~= info.key then
        local list = sessionEvent.gl or {}
        sessionEvent.gl = list
        local last = list[#list]
        if last ~= info.key and #list < MAX_GUIDES_PER_SESSION then list[#list + 1] = info.key end
    end
end

-- ---------------------------------------------------------------------------
-- Quests

-- true / false whether the active guide has a step element for questId, or
-- nil with no active guide. The set is built once per guide table from its
-- steps' elements (element.questId, set at parse time in functions.lua).
local function questInGuide(questId)
    local guide = addon.currentGuide
    if type(guide) ~= "table" or type(guide.steps) ~= "table" then return nil end
    if guideSetFor ~= guide or not guideSet then
        guideSet, guideSetFor = {}, guide
        for _, step in ipairs(guide.steps) do
            if type(step) == "table" and type(step.elements) == "table" then
                for _, element in ipairs(step.elements) do
                    if type(element) == "table" and type(element.questId) == "number" then
                        guideSet[element.questId] = true
                    end
                end
            end
        end
    end
    return guideSet[questId] == true
end

--- Kind and ID from a unit GUID: "c" and the creature ID for Creature- and
--- Vehicle- GUIDs, "o" and the object ID for GameObject- GUIDs, nil for
--- anything else (players, pets, secret values). Server and spawn segments
--- are never kept. (The shared writer's parser.)
FieldLog.ParseGiver = EventWriter.ParseGuid

-- Quest-giving frames the engine itself checks (RXPGuides.lua:1079-1090).
-- The "npc" unit is only trusted as the giver while one of them is shown:
-- for shared, item-started or auto-accepted quests (the engine hides
-- QuestFrame on auto-accept) it may be stale or empty, so no giver is kept.
local GIVER_FRAMES = { "QuestFrame", "GossipFrame" }

local function giverFrameOpen()
    for _, name in ipairs(GIVER_FRAMES) do
        local f = resolve(name)
        if type(f) == "table" and type(f.IsShown) == "function" then
            local ok, shown = pcall(f.IsShown, f)
            if ok and not isSecret(shown) and shown == true then return true end
        end
    end
    return false
end

-- Remember that questId was accepted or turned in at a quest-giver frame,
-- with where the player stood at that moment (the frame was open, so this
-- is the NPC's or object's spot; the step may close later, elsewhere).
local function contact(questId, at)
    at = at or now()
    for id, seen in pairs(contacts) do
        if at - seen.at > CONTACT_KEEP_SECONDS then contacts[id] = nil end
    end
    local m, x, y = EventWriter.Position()
    local wx, wy, wi = EventWriter.WorldPosition()
    contacts[questId] = { at = at, m = m, x = x, y = y, wx = wx, wy = wy, wi = wi }
end

--- The last accept or turn-in of questId seen with a quest-giver frame shown
--- (QUEST_ACCEPTED or QUEST_TURNED_IN while QuestFrame or GossipFrame was
--- shown, or a GetQuestReward call), within the last CONTACT_KEEP_SECONDS:
--- a copy of { at (GetTime()), m, x, y (UiMapID, map percent), wx, wy, wi
--- (world yards and instance, when known) } taken at that moment; nil
--- otherwise or while the module is off.
function FieldLog.Contact(questId)
    if not active then return nil end
    local seen = contacts[questId]
    if not (seen and now() - seen.at <= CONTACT_KEEP_SECONDS) then return nil end
    local copy = {}
    for key, value in pairs(seen) do copy[key] = value end
    return copy
end

--- GetTime() of FieldLog.Contact(questId), or nil.
function FieldLog.ContactAt(questId)
    local seen = FieldLog.Contact(questId)
    return seen and seen.at or nil
end

local function onQuestAccepted(arg1, arg2)
    -- Retail-family clients send (questID); older ones (logIndex, questID).
    -- The engine reads it the same way (RXPGuides.lua:1191: arg1 and arg2 or arg1).
    local questId = number(arg2) or number(arg1)
    if not questId then return end
    local fields = { q = questId, g = questInGuide(questId) }
    if giverFrameOpen() then
        contact(questId)
        local ok, guid = call("UnitGUID", "npc")
        local giverKind, giverId
        if ok then giverKind, giverId = FieldLog.ParseGiver(guid) end
        if giverKind then
            fields[giverKind] = giverId
            local nameOk, name = call("UnitName", "npc")
            if nameOk and not isSecret(name) and type(name) == "string" and name ~= "" then fields.nm = name end
        end
    end
    WF.Log("quest_accept", fields)
end

-- QUEST_TURNED_IN (questID, xpReward, moneyReward): the order the engine's
-- handlers read (RXPGuides.lua:1876, LevelingTracker.lua:313).
local function onQuestTurnedIn(questId, xpReward, moneyReward)
    questId = number(questId)
    if not questId then return end
    local t = now()
    local kept = {}
    for _, at in ipairs(turnIns) do
        if t - at <= QUEST_XP_WINDOW * 4 then kept[#kept + 1] = at end
    end
    kept[#kept + 1] = t
    turnIns = kept
    if giverFrameOpen() then contact(questId, t) end
    local fields = { q = questId, xp = number(xpReward), mo = number(moneyReward), g = questInGuide(questId) }
    local reward = rewards[questId]
    rewards[questId] = nil
    if reward and t - reward.at <= REWARD_KEEP_SECONDS then
        fields.ch, fields.ci, fields.ro = reward.ch, reward.ci, reward.ro
    end
    WF.Log("quest_turnin", fields)
end

-- RewardHook: GetQuestReward was called (by the player's click or the
-- engine's automation) while the reward panel of info.q was shown.
local function onReward(info)
    if not active or type(info) ~= "table" or not number(info.q) then return end
    rewards[info.q] = info
    contact(info.q, info.at)
end

-- ---------------------------------------------------------------------------
-- Combat time (G2: start and end times only)

-- Close the open pull at time at and write it; cut marks a pull ended by a
-- logout or /reload rather than by PLAYER_REGEN_ENABLED.
local function closeCombat(at, cut)
    local start, seconds, tooLong = combat:Stop(at)
    if not start then return end
    if tooLong then
        WF.Log("probe", { id = "fieldlog.combat", st = "info", dt = ("a pull of over %d s was not written (no "
            .. "combat end seen)"):format(MAX_COMBAT_SECONDS) })
        return
    end
    local origin = stream and stream.origin or sessionStart
    WF.Log("combat", { s = seconds, cs = EventWriter.Round1(start - origin), ct = cut or nil }, at)
end

-- Register or unregister the combat events; turning them off forgets an
-- open pull.
local function setCombat(on)
    on = (on and active and frame ~= nil) and true or false
    if on == combatOn then return end
    combatOn = on
    for _, event in ipairs(COMBAT_EVENTS) do
        if on then frame:RegisterEvent(event) else frame:UnregisterEvent(event) end
    end
    combat:Reset()
end

-- ---------------------------------------------------------------------------
-- XP

local function readXp()
    local okCur, cur = call("UnitXP", "player")
    local okMax, max = call("UnitXPMax", "player")
    if not okCur or not okMax then return nil, "missing" end
    if isSecret(cur) or isSecret(max) then return nil, "secret" end
    if type(cur) ~= "number" or type(max) ~= "number" then return nil, "unreadable" end
    return cur, max
end

local function stopXp(reason)
    if xp.disabled then return end
    xp.disabled = reason
    WF.Log("probe", { id = "fieldlog.xp", st = reason == "secret" and "info" or "fail",
        dt = "UnitXP/UnitXPMax " .. reason .. "; no xp events this session" })
end

-- XP gained since the last sample, and whether that amount is approximate.
-- The level is sampled with the XP. A level-up (a higher level than the last
-- sample, or a drop in UnitXP while UnitLevel still lags) means the gain is
-- what was left of the old level plus the new value. Across more than one
-- level the levels in between are unknown, so the amount is marked
-- approximate. (A drop with the level unchanged moves the expected level up
-- by one, so the later UnitLevel catch-up is not counted twice.)
local function sampleXp(baseline)
    if xp.disabled then return nil end
    local cur, max = readXp()
    if not cur then
        stopXp(max)
        return nil
    end
    local lvNow = level()
    local previous, previousMax, previousLv = xp.cur, xp.max, xp.lv
    xp.cur, xp.max = cur, max
    if baseline or previous == nil then
        xp.lv = lvNow
        return nil
    end
    local jumps = (lvNow and previousLv) and (lvNow - previousLv) or 0
    local delta, approximate
    if jumps > 0 or cur < previous then
        delta = (previousMax - previous) + cur
        approximate = jumps > 1
        if jumps > 0 then
            xp.lv = lvNow
        elseif previousLv then
            xp.lv = previousLv + 1
        else
            xp.lv = lvNow
        end
    else
        delta = cur - previous
        if lvNow and (not previousLv or lvNow > previousLv) then xp.lv = lvNow end
    end
    if delta > 0 then return delta, approximate end
    return nil
end

local function flushSource(source)
    local bucket = pending[source]
    if not bucket then return end
    pending[source] = nil
    WF.Log("xp", { a = bucket.a, src = source, s = bucket.s, lv = bucket.lv, ap = bucket.ap or nil })
end

local function flushAll()
    local sources = {}
    for source in pairs(pending) do sources[#sources + 1] = source end
    table.sort(sources)
    for _, source in ipairs(sources) do flushSource(source) end
end

-- At most one xp event per second per source: the first gain opens a bucket
-- that is written XP_COALESCE_SECONDS later with every gain summed. A gain
-- at another level closes the bucket first, so XP stays with its level.
local function addXp(source, amount, atLevel, approximate)
    local bucket = pending[source]
    if bucket and bucket.lv ~= atLevel then
        flushSource(source)
        bucket = nil
    end
    if bucket then
        bucket.a = bucket.a + amount
        bucket.s = bucket.s + 1
        bucket.ap = bucket.ap or approximate
        return
    end
    pending[source] = { a = amount, s = 1, lv = atLevel, ap = approximate }
    local gen = generation
    C_Timer.After(XP_COALESCE_SECONDS, WF:Guard(MODULE_ID, function()
        if gen == generation and pending[source] and pending[source].lv == atLevel then flushSource(source) end
    end))
end

local function nearTurnIn(at)
    for _, t in ipairs(turnIns) do
        if math.abs(t - at) <= QUEST_XP_WINDOW then return true end
    end
    return false
end

-- Classify a held sample and move it into its bucket.
local function release(sample)
    if not sample.held then return end
    sample.held = false
    for i = #held, 1, -1 do
        if held[i] == sample then table.remove(held, i) end
    end
    addXp(nearTurnIn(sample.at) and "quest" or "other", sample.a, sample.lv, sample.ap)
end

-- Release every held sample (with the turn-ins seen so far) and write the buckets.
local function releaseAll()
    local list = {}
    for i, sample in ipairs(held) do list[i] = sample end
    for _, sample in ipairs(list) do release(sample) end
    flushAll()
end

local function onXpUpdate(unit)
    if isSecret(unit) or (unit ~= nil and unit ~= "player") then return end
    local delta, approximate = sampleXp(false)
    if not delta then return end
    -- Hold the sample for QUEST_XP_WINDOW seconds, then call it quest XP if a
    -- QUEST_TURNED_IN came within the window before or after it, and "other"
    -- otherwise. No chat or combat message is parsed and the engine uses no
    -- non-chat discovery event, so kill and exploration XP are both "other".
    local sample = { a = delta, at = now(), lv = level(), ap = approximate, held = true }
    held[#held + 1] = sample
    local gen = generation
    C_Timer.After(QUEST_XP_WINDOW, WF:Guard(MODULE_ID, function()
        if gen == generation then release(sample) end
    end))
end

-- ---------------------------------------------------------------------------
-- Level

-- /played seconds from upstream's leveling tracker, only if it already holds
-- them: tracker.state.login = { time, totalTimePlayed } from its last
-- TIME_PLAYED_MSG (LevelingTracker.lua:243, 249), plus wall-clock seconds
-- since. RequestTimePlayed is never called here (it prints to chat).
local function playedSeconds()
    local tracker = addon.tracker
    local state = type(tracker) == "table" and tracker.state
    local login = type(state) == "table" and state.login
    if type(login) ~= "table" then return nil end
    local total, at = number(login.totalTimePlayed), number(login.time)
    local clock = resolve("time")
    if not total or not at or type(clock) ~= "function" then return nil end
    local ok, current = pcall(clock)
    if not ok or type(current) ~= "number" then return nil end
    return math.floor(total + (current - at) + 0.5)
end

local function onLevelUp(newLevel)
    newLevel = number(newLevel)
    WF.Log("level", { nl = newLevel, lv = newLevel, pl = playedSeconds() })
end

-- ---------------------------------------------------------------------------
-- Errors, blocked actions, self-test

-- True while event is still in the log (an indexed event that was evicted,
-- or removed by /wf log clear, must not be updated in place: the update
-- would be lost).
local function inRing(event)
    return stream ~= nil and stream:Contains(event)
end

local function logError(record)
    if type(record) ~= "table" then return end
    local existing = loggedErrors[record]
    if existing and inRing(existing) then
        existing.c = record.count
        return
    end
    local stack = type(record.stack) == "string" and trimUtf8(record.stack, MAX_STACK) or nil
    local _, event = WF.Log("error", { msg = trimUtf8(tostring(record.message), MAX_MESSAGE), st = stack,
        mod = record.module, c = record.count })
    loggedErrors[record] = event or nil
end

local function drainErrors()
    for _, record in ipairs(WF:GetErrors()) do logError(record) end
    if WF.droppedRecord then logError(WF.droppedRecord) end
end

-- ADDON_ACTION_BLOCKED / ADDON_ACTION_FORBIDDEN (addonName, functionName):
-- only ours. Repeats of the same function raise the count of its event while
-- that event is in the ring; otherwise a new event starts. The index is
-- bounded (MAX_BLOCKED_INDEX entries, then it starts over).
local function onBlocked(event, blockedAddon, functionName)
    if isSecret(blockedAddon) or blockedAddon ~= addonName then return end
    local fn = clean(functionName)
    local key = event .. "\0" .. tostring(fn)
    local existing = blockedIndex[key]
    if existing and inRing(existing) then
        existing.c = (existing.c or 1) + 1
        return
    end
    local _, logged = WF.Log("blocked", { fn = fn, ad = blockedAddon,
        ev = event == "ADDON_ACTION_FORBIDDEN" and "forbidden" or "blocked", c = 1 })
    if not logged then return end
    if not existing then
        if blockedEntries >= MAX_BLOCKED_INDEX then
            blockedIndex, blockedEntries = {}, 0
        end
        blockedEntries = blockedEntries + 1
    end
    blockedIndex[key] = logged
end

--- Log a finished self-test report (WayfinderData.selftest's shape): one
--- probe event per result that did not pass, then one summary event.
--- Returns false when the module is off. SelfTest.lua will call it through
--- WF:Fire("selftest", report); until then it can be called directly.
function WF.LogSelfTest(report)
    if not active or type(report) ~= "table" then return false end
    for _, result in ipairs(type(report.results) == "table" and report.results or {}) do
        if type(result) == "table" and result.status ~= "pass" then
            local detail = clean(result.detail)
            if type(detail) == "string" then detail = trimUtf8(detail, MAX_DETAIL) end
            if type(detail) == "table" then detail = nil end
            WF.Log("probe", { id = result.id, st = result.status, dt = detail })
        end
    end
    local counts = type(report.counts) == "table" and report.counts or {}
    WF.Log("probe", { id = "selftest", st = report.status, sum = {
        pass = number(counts.pass), fail = number(counts.fail), missing = number(counts.missing),
        skipped = number(counts.skipped), info = number(counts.info),
    }, ver = report.version })
    return true
end

local function onSelfTest(report)
    WF.LogSelfTest(report)
end

-- ---------------------------------------------------------------------------
-- Commands

local function slashNote(rest)
    local text = type(rest) == "string" and rest:match("^%s*(.-)%s*$") or ""
    if text == "" then
        local panel = WF.NotePanel
        if panel and WF:IsEnabled("notepanel") and type(panel.Open) == "function" then
            panel.Open()
        else
            WF.Print("usage: /wf note <text> (turn on Quick notes in Options for a note panel)")
        end
        return
    end
    local st, sid = EventWriter.ActiveStep(addon.currentGuide)
    local n = WF.Log("note", { tx = trimUtf8(text, MAX_NOTE), st = st, sid = sid })
    if n then WF.Print(("note saved as event #%d. /reload to write it to disk."):format(n)) end
end

local function printStatus()
    local events = stream:Events()
    WF.Print(("field log: %d of %d events, %d dropped, %d sessions, install id %s"):format(
        log.count, log.cap, log.dropped, log.sessions, tostring(log.id)))
    local oldest, newest = events[1], events[#events]
    if oldest then
        WF.Print(("  oldest #%d (%s, t=%ss), newest #%d (%s, t=%ss)"):format(oldest.n or 0, tostring(oldest.k),
            tostring(oldest.t), newest.n or 0, tostring(newest.k), tostring(newest.t)))
    end
    WF.Print("  /wf log clear | /wf log cap <" .. MIN_CAP .. "-" .. MAX_CAP .. "> | /wf note <text>")
end

local function slashLog(rest)
    local word, argument = (type(rest) == "string" and rest or ""):match("^%s*(%S*)%s*(.-)%s*$")
    word = (word or ""):lower()
    if word == "" or word == "status" then
        printStatus()
    elseif word == "clear" then
        stream:Clear()
        loggedErrors, blockedIndex, blockedEntries = {}, {}, 0
        logSession(false)
        WF.Print("field log cleared. /reload to write the change to disk.")
    elseif word == "cap" then
        local requested = tonumber(argument)
        if not requested then
            WF.Print(("usage: /wf log cap <%d-%d> (now %d)"):format(MIN_CAP, MAX_CAP, log.cap))
            return
        end
        local cap, kept, removed = stream:SetCap(requested)
        WF.Print(("field log cap is %d%s; %d events kept, %d dropped."):format(cap,
            cap ~= requested and " (limits " .. MIN_CAP .. "-" .. MAX_CAP .. ")" or "", kept, removed))
    else
        WF.Print("usage: /wf log [status|clear|cap <n>]")
    end
end

-- ---------------------------------------------------------------------------
-- Parts: producers in other files that live and die with this module

--- Add a producer that is on exactly while the field log is on, sharing its
--- frame. part = {
---   events = { "EVENT", ... },      client events (dispatched after ours)
---   messages = { "MESSAGE", ... },  engine AceEvent messages
---   OnEnable(), OnDisable(),        after the log opens / before it closes
---   OnEvent(event, ...), OnMessage(message, ...) }
--- Every entry point runs guarded under this module's ID.
function FieldLog.AddPart(part)
    assert(type(part) == "table", "FieldLog.AddPart: part must be a table")
    for _, existing in ipairs(parts) do
        if existing == part then return end
    end
    parts[#parts + 1] = part
    part.wfEventSet = {}
    for _, event in ipairs(part.events or {}) do part.wfEventSet[event] = true end
    if active then
        if frame then
            for _, event in ipairs(part.events or {}) do frame:RegisterEvent(event) end
        end
        FieldLog.EnablePart(part)
    end
end

-- Register a part's messages and run its OnEnable.
function FieldLog.EnablePart(part)
    if type(addon.RegisterMessage) == "function" and part.messages then
        part.wfCallback = part.wfCallback or WF:Guard(MODULE_ID, function(message, ...)
            if active and type(part.OnMessage) == "function" then part.OnMessage(message, ...) end
        end)
        for _, message in ipairs(part.messages) do addon:RegisterMessage(message, part.wfCallback) end
    end
    if type(part.OnEnable) == "function" then WF:Call(MODULE_ID, part.OnEnable) end
end

local function disablePart(part)
    if type(part.OnDisable) == "function" then WF:Call(MODULE_ID, part.OnDisable) end
    if part.wfCallback and part.messages and type(addon.UnregisterMessage) == "function" then
        for _, message in ipairs(part.messages) do addon:UnregisterMessage(message, part.wfCallback) end
    end
end

-- ---------------------------------------------------------------------------
-- Events and registration

local function onEvent(_, event, ...)
    if event == "QUEST_ACCEPTED" then
        onQuestAccepted(...)
    elseif event == "QUEST_TURNED_IN" then
        onQuestTurnedIn(...)
    elseif event == "PLAYER_XP_UPDATE" then
        onXpUpdate(...)
    elseif event == "PLAYER_LEVEL_UP" then
        onLevelUp(...)
    elseif event == "ADDON_ACTION_BLOCKED" or event == "ADDON_ACTION_FORBIDDEN" then
        onBlocked(event, ...)
    elseif event == "PLAYER_REGEN_DISABLED" then
        if combatOn then combat:Start(now()) end
    elseif event == "PLAYER_REGEN_ENABLED" then
        if combatOn then closeCombat(now()) end
    elseif event == "PLAYER_LOGOUT" then
        if combatOn then closeCombat(now(), true) end
        releaseAll()
    end
    for _, part in ipairs(parts) do
        if part.wfEventSet[event] and type(part.OnEvent) == "function" then
            WF:Call(MODULE_ID, part.OnEvent, event, ...)
        end
    end
end

--- The live log table (nil while off). For specs and /wf commands.
function FieldLog.GetLog()
    return log
end

--- The live writer stream (nil while off).
function FieldLog.GetStream()
    return stream
end

--- Register (on) or unregister the combat events now. Called when the
--- combat option changes; does nothing while the module is off.
function FieldLog.SetCombat(on)
    setCombat(on)
end

FieldLog.EVENTS = EVENTS
FieldLog.COMBAT_EVENTS = COMBAT_EVENTS
FieldLog.KINDS = KINDS
FieldLog.MAX_COMBAT_SECONDS = MAX_COMBAT_SECONDS

WF:RegisterModule(MODULE_ID, {
    title = "Field log",
    desc = "Keeps a log of this character's play (quests, reward choices, XP, levels, guide steps, travel, deaths, "
        .. "time in combat, errors, your notes) in the saved variables so the developers can find wrong guide data "
        .. "and slow routes. Nothing leaves your computer; no chat and no other players' names are recorded. "
        .. "/wf log shows its size.",
    default = false,
    devDefault = true,
    options = {
        {
            key = INCLUDE_NAME_OPTION,
            title = "Include character name and realm",
            desc = "Off: the log names this install only by a random ID. On: each session also records your "
                .. "character's name and realm.",
            default = false,
        },
        {
            key = COMBAT_OPTION,
            title = "Record time in combat",
            desc = "Records when each fight starts and ends (nothing else about it), to measure time per pull. "
                .. "Off: the combat events are not registered.",
            default = true,
        },
    },
    OnEnable = function()
        stream = openLog()
        if not stream then error("field log: saved variables are not loaded", 0) end
        log = stream.saved
        generation = generation + 1
        active = true
        pending, xp, turnIns, held, rewards, contacts = {}, {}, {}, {}, {}, {}
        guideSet, guideSetFor = nil, nil
        combat:Reset()
        -- The name option may have been turned off while this module was off.
        if not WF:GetOption(INCLUDE_NAME_OPTION) then FieldLog.ScrubNames(log) end
        local newSession = not sessionStarted
        if newSession then
            sessionStarted = true
            sessionStart = now()
        end
        stream.origin = sessionStart -- t counts from the session start
        if newSession then logSession(true) end
        sampleXp(true)
        drainErrors()
        WF:On("error", logError)
        WF:On("selftest", onSelfTest)
        WF:On("option", onOption)
        if not frame then frame = CreateFrame("Frame") end
        frame:SetScript("OnEvent", WF:Guard(MODULE_ID, onEvent))
        for _, event in ipairs(EVENTS) do frame:RegisterEvent(event) end
        for _, part in ipairs(parts) do
            for _, event in ipairs(part.events or {}) do frame:RegisterEvent(event) end
        end
        combatOn = false
        setCombat(WF:GetOption(COMBAT_OPTION))
        if WF.RewardHook then WF.RewardHook.Subscribe(MODULE_ID, onReward) end
        if type(addon.RegisterMessage) == "function" then
            -- The engine's wrapper calls fn(message, ...) and needs a function
            -- (RXPGuides.lua:65-77); removing it later names this callback.
            guideCallback = guideCallback or WF:Guard(MODULE_ID, onGuideLoaded)
            addon:RegisterMessage(GUIDE_LOADED_MESSAGE, guideCallback)
        end
        for _, part in ipairs(parts) do FieldLog.EnablePart(part) end
    end,
    OnDisable = function()
        for i = #parts, 1, -1 do disablePart(parts[i]) end
        if active and log then releaseAll() end
        active = false
        generation = generation + 1
        pending, held = {}, {}
        WF:Off("error", logError)
        WF:Off("selftest", onSelfTest)
        WF:Off("option", onOption)
        if WF.RewardHook then WF.RewardHook.Unsubscribe(MODULE_ID) end
        combatOn = false
        combat:Reset()
        rewards, contacts = {}, {}
        if frame then
            frame:UnregisterAllEvents()
            frame:SetScript("OnEvent", nil)
        end
        if guideCallback and type(addon.UnregisterMessage) == "function" then
            addon:UnregisterMessage(GUIDE_LOADED_MESSAGE, guideCallback)
        end
        stream, log = nil, nil
    end,
    slash = {
        log = slashLog,
        note = slashNote,
    },
})
