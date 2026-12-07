-- Modules/Recorder.lua
-- Purpose: the route recorder (docs/DESIGN.md section 5.2, PIPELINE P4). It
-- turns a real play session into data that tools/compile-recording makes into
-- a DRAFT guide, so nobody guesses quest IDs, quest givers or coordinates.
-- Off by default in every build. While the module is on but not recording it
-- has only its /wf record command: no frames, no events, no timers.
--   /wf record on|off|status|clear|mark <text>|every <1-10>|move <5-100>
-- Events go to WayfinderCharData.recorder, a "stop" stream of the shared
-- writer (Modules/EventWriter.lua): at its cap the recording stops instead of
-- losing its beginning, says so once in chat, and status shows it.
--
-- Every event is stamped by the writer (n, k, t, lv, m, x, y) and, where the
-- client gives a world position, carries wx, wy, wi: HereBeDragons-2.0
-- GetPlayerWorldPosition (EventWriter.WorldPosition), the same values, axis
-- order and instance number a ".goto <map>/<instance>,wx,wy" guide line holds
-- (functions.lua:1890-1910 stores them as element.wx, wy, instance;
-- map.lua:1253 compares them with GetPlayerWorldPosition). Inside instances
-- (IsInInstance) and where the client gives no position, wx, wy, wi are left
-- out. Events other than path samples also carry xt, the experience gained
-- since the recording (re)started.
--
--   rec_start   cl, r, f (class, race, faction tokens), cv, b (client version,
--               build), av (addon version), gk (active guide key), d (date),
--               ep (time()), id (install id), rs (true when resumed after a
--               /reload or login), ev, mv (sampler seconds and yards), zn, sz
--   rec_stop    why ("player", "off" = module turned off, "logout")
--   quest_accept  q, tl (title), ql (quest level), c or o (giver creature or
--               object ID), nm (giver name): giver only while a quest-giver
--               frame is shown
--   quest_progress q, o (objective index), ty (objective type), f, r
--               (fulfilled, required), tx (objective text); none before the
--               quest baseline (deferred on a resumed recording, see
--               BASELINE_FALLBACK_SECONDS)
--   quest_complete_ready q (every objective finished)
--   quest_turnin  q, xp, mo (money), tl, c or o, nm (NPC or object seen at
--               QUEST_COMPLETE while its frame was shown), ro (choice item
--               IDs offered), rf (fixed reward item IDs), ch, ci (chosen
--               choice index and item ID: from the GetQuestReward post-hook
--               of Modules/RewardHook.lua, whoever clicked; without it, from
--               the engine's own RXP_QUEST_TURNIN when its automation picked)
--   combat      s (seconds in combat), cs (recording t when it began), ct
--               (true: cut by a logout or /reload); written at combat end,
--               only with the recorderCombat option (default on). Off, the
--               PLAYER_REGEN_* events are not registered.
--   level       nl (new level)
--   zone        zn, sz (zone and subzone text) when either or the map changes
--   flight      fr, to (taxi node IDs), frn, ton (node names the engine
--               stored at TAXIMAP_OPENED), s (seconds), es (engine estimate),
--               sx, sy, si, sm (world position and UiMapID where the
--               flight started), uc (true: UnitOnTaxi unreadable, landing
--               unconfirmed). A flight with no landing within its limit, or
--               cut by a loading screen, is dropped with no event.
--   hearth      to (bind location)   bind  to (new bind location)
--   death       (PLAYER_DEAD only)
--   mark        tx (the player's text); from the Quick notes panel also tg
--               (tag), st, sid (active guide step), c or o (target's
--               creature or object ID), through Recorder.Mark
--   p           wx, wy, wi: a path sample, written only when the player moved
--               more than the threshold since the last one
-- Rules: no combat state (health, auras, cooldowns, threat, target or enemy
-- data, combat log, chat); the one exception (G2, approved 2026-12-07) is
-- combat start and end times from PLAYER_REGEN_DISABLED / _ENABLED, written
-- as the combat event and used for nothing else. No character name or
-- realm; no other players: a GUID only counts when it parses as a creature
-- or object, and only its ID is kept (EventWriter.ParseGuid). Every value
-- the client may mark "secret" is checked before use.
-- Licence: CC BY-NC-SA 4.0, Wayfinder contributors
-- Date: 2026-12-07

local _, addon = ...

local WF = addon.WF
if not WF then return end
local EventWriter = WF.EventWriter
if not EventWriter then return end

local MODULE_ID = "recorder"
local STREAM_KEY = "recorder" -- WayfinderCharData.recorder
local STREAM_VERSION = 1
local DEFAULT_CAP, MIN_CAP, MAX_CAP = 30000, 1000, 50000
local DEFAULT_EVERY, MIN_EVERY, MAX_EVERY = 2, 1, 10
local DEFAULT_MOVE, MIN_MOVE, MAX_MOVE = 15, 5, 100
local DIFF_SECONDS = 1 -- quest log diffs run at most once per second
-- A resumed recording takes its quest baseline at the first QUEST_LOG_UPDATE
-- after PLAYER_ENTERING_WORLD (the log may still be empty at login), or after
-- this many seconds at the latest.
local BASELINE_FALLBACK_SECONDS = 20
-- Flights: see FieldLogSteps.lua (the same rules, no probe event here).
local FLIGHT_RETRY_SECONDS, FLIGHT_RETRIES = 1, 5
local FLIGHT_MARGIN, FLIGHT_CEILING = 120, 1200
local TURNIN_KEEP_SECONDS = 120 -- QUEST_COMPLETE data waits this long for QUEST_TURNED_IN
local MAX_MARK = 300
local MAX_TEXT = 200
local COMBAT_OPTION = "recorderCombat"
-- Registered only while recording with the combat option on.
local COMBAT_EVENTS = { "PLAYER_REGEN_DISABLED", "PLAYER_REGEN_ENABLED" }
-- A pull longer than this is not written (no bogus duration from a missed end).
local MAX_COMBAT_SECONDS = 1800

-- Upstream messages, spelled as upstream sends them (the build renames them
-- together with the engine).
local MSG_FLIGHT = "RXP_FLIGHT_START" -- Timers.lua:229 (fromNode, toNode, seconds)
local MSG_OBJECTIVE = "RXP_OBJECTIVE_COMPLETE" -- functions.lua:948, queued (element, guide)
local MSG_TURNIN = "RXP_QUEST_TURNIN" -- RXPGuides.lua:954-1016 (questId, numChoices, chosen)
local MESSAGES = { MSG_FLIGHT, MSG_OBJECTIVE, MSG_TURNIN }

local EVENTS = {
    "QUEST_ACCEPTED", "QUEST_COMPLETE", "QUEST_TURNED_IN", "QUEST_LOG_UPDATE", "PLAYER_XP_UPDATE",
    "PLAYER_LEVEL_UP", "ZONE_CHANGED_NEW_AREA", "ZONE_CHANGED", "ZONE_CHANGED_INDOORS", "PLAYER_CONTROL_GAINED",
    "HEARTHSTONE_BOUND", "PLAYER_DEAD", "PLAYER_LOGOUT", "PLAYER_ENTERING_WORLD", "QUEST_REMOVED",
}

-- Element tags of the engine's hearth steps (functions.lua:2544, 2582).
local HEARTH_TAGS = { hs = true, hsbatching = true }
-- Quest-giving frames the engine itself checks (RXPGuides.lua:1079-1090),
-- the same subset the field log uses: the "npc" unit is only trusted while
-- one of them is shown.
local GIVER_FRAMES = { "QuestFrame", "GossipFrame" }

local isSecret = EventWriter.IsSecret
local call = EventWriter.Call
local number = EventWriter.Number
local first = EventWriter.First
local now = EventWriter.Now
local round1 = EventWriter.Round1
local trimUtf8 = EventWriter.TrimUtf8

local Recorder = {}
WF.Recorder = Recorder

local stream -- the writer stream while the module is on
local recording = false
local frame -- created on the first recording start, reused after
local ticker -- the path sampler (C_Timer.NewTicker) while recording
local messageCallback -- the function registered for MESSAGES
local generation = 0 -- bumped on start and stop; stale timers compare it
local quests = {} -- questId -> { objs = { [i] = { f, r, fin } }, ready }: tracked until removed or turned in
local accepted = {} -- questId -> true: accepted while recording, not yet seen by a diff
local titles = {} -- questId -> title seen in the quest log
local diffPending = false
local baselined = false -- the quest baseline exists; no progress is written before it
local worldSeen = false -- PLAYER_ENTERING_WORLD came (or the fallback ran) since the start
local baselineTimer -- the fallback timer of a resumed recording
local turnins = {} -- questId -> { at, c, o, nm, ro, rf } from QUEST_COMPLETE
local choices = {} -- questId -> { at, ch } from RXP_QUEST_TURNIN
local flight -- { at, fr, to, es, sx, sy, si, sm } from RXP_FLIGHT_START to landing
local lastSample -- { wx, wy, wi } of the last path sample
local lastZone -- "map|zone|subzone" of the last zone event
local xp = {} -- { cur, max, total }
local combat = EventWriter.CombatClock(MAX_COMBAT_SECONDS)
local combatOn = false -- the combat events are registered

-- ---------------------------------------------------------------------------
-- Readers (secret-safe)

local function text(value, limit)
    if isSecret(value) or type(value) ~= "string" or value == "" then return nil end
    return trimUtf8(value, limit or MAX_TEXT)
end

local function flag(value)
    return not isSecret(value) and value == true
end

local function inInstance()
    local ok, inside = call("IsInInstance")
    return ok and flag(inside)
end

-- World position (yards, 0.1) and instance, or nil inside instances and
-- where the client gives none.
local function worldPosition()
    if inInstance() then return nil end
    local wx, wy, wi = EventWriter.WorldPosition()
    if not wx then return nil end
    return round1(wx), round1(wy), wi
end

local function readXp()
    local okCur, cur = call("UnitXP", "player")
    local okMax, max = call("UnitXPMax", "player")
    if not (okCur and okMax) then return nil end
    return number(cur), number(max)
end

-- Experience gained since the recording started: the sum of the rises of
-- UnitXP, where a drop means a level-up (what was left of the old level plus
-- the new value). Several levels between two samples are undercounted.
local function sampleXp(baseline)
    local cur, max = readXp()
    if not (cur and max) then return end
    if baseline or not xp.cur then
        xp.cur, xp.max, xp.total = cur, max, baseline and 0 or (xp.total or 0)
        return
    end
    local delta = cur >= xp.cur and cur - xp.cur or (xp.max - xp.cur) + cur
    if delta > 0 then xp.total = (xp.total or 0) + delta end
    xp.cur, xp.max = cur, max
end

local function itemIdOf(link)
    if isSecret(link) or type(link) ~= "string" then return nil end
    return tonumber(link:match("item:(%d+)"))
end

local function giverFrameOpen()
    for _, name in ipairs(GIVER_FRAMES) do
        local f = _G[name]
        if type(f) == "table" and type(f.IsShown) == "function" then
            local ok, shown = pcall(f.IsShown, f)
            if ok and flag(shown) then return true end
        end
    end
    return false
end

-- The quest giver (or turn-in NPC / object): kind "c" or "o", its ID and
-- name, only while a quest-giver frame is shown and the GUID parses as a
-- creature or object (never a player).
local function giver(fields)
    if not giverFrameOpen() then return fields end
    local ok, guid = call("UnitGUID", "npc")
    local kind, id
    if ok then kind, id = EventWriter.ParseGuid(guid) end
    if not kind then return fields end
    fields[kind] = id
    local nameOk, name = call("UnitName", "npc")
    if nameOk then fields.nm = text(name) end
    return fields
end

-- Title and level of a quest in the log, as far as the client gives them.
local function questInfo(questId)
    local title, level
    local ok, index = call("C_QuestLog.GetLogIndexForQuestID", questId)
    index = ok and number(index)
    if index then
        local infoOk, info = call("C_QuestLog.GetInfo", index)
        if infoOk and not isSecret(info) and type(info) == "table" then
            title, level = text(info.title), number(info.level)
        end
    end
    title = title or text(first("C_QuestLog.GetTitleForQuestID", questId))
    if title then titles[questId] = title end
    return title or titles[questId], level
end

-- ---------------------------------------------------------------------------
-- Writing

local function write(kind, fields, withXp, at)
    if not recording or not stream then return false end
    fields = fields or {}
    if fields.wx == nil then fields.wx, fields.wy, fields.wi = worldPosition() end
    if withXp ~= false then fields.xt = xp.total end
    return stream:Write(kind, fields, at)
end

local function zoneFields(fields)
    fields.zn = text(first("GetZoneText"))
    fields.sz = text(first("GetSubZoneText"))
    return fields
end

-- ---------------------------------------------------------------------------
-- Quest log diff

local function readObjectives(questId)
    local ok, list = call("C_QuestLog.GetQuestObjectives", questId)
    local objs = {}
    if not ok or isSecret(list) or type(list) ~= "table" then return objs end
    for i, entry in ipairs(list) do
        if not isSecret(entry) and type(entry) == "table" then
            objs[i] = { f = number(entry.numFulfilled), r = number(entry.numRequired), fin = flag(entry.finished),
                ty = text(entry.type, 32), tx = text(entry.text) }
        else
            objs[i] = {}
        end
    end
    return objs
end

-- questId -> true for every quest row the quest log shows (headers skipped;
-- quests under a collapsed header are not among them), or nil when the log
-- cannot be read.
local function readQuestLog()
    local ok, count = call("C_QuestLog.GetNumQuestLogEntries")
    count = ok and number(count)
    if not count then return nil end
    local visible = {}
    for i = 1, count do
        local infoOk, info = call("C_QuestLog.GetInfo", i)
        if infoOk and not isSecret(info) and type(info) == "table" then
            local questId = number(info.questID)
            local header = info.isHeader
            if questId and questId > 0 and not isSecret(header) and header ~= true then
                local title = text(info.title)
                if title then titles[questId] = title end
                visible[questId] = true
            end
        end
    end
    return visible
end

local function onQuest(questId)
    local ok, value = call("C_QuestLog.IsOnQuest", questId)
    return ok and flag(value)
end

local function allFinished(objs)
    if #objs == 0 then return false end
    for _, obj in ipairs(objs) do
        if not obj.fin then return false end
    end
    return true
end

local function sortedKeys(map)
    local keys = {}
    for key in pairs(map) do keys[#keys + 1] = key end
    table.sort(keys)
    return keys
end

-- Compare the quest log with what was seen last. baseline: remember only.
-- Visible log rows only discover quests; objectives are read by quest ID for
-- every tracked quest, so a quest under a collapsed header keeps its last
-- counts (it is refreshed only while C_QuestLog.IsOnQuest says it is still
-- in the log) and is never taken for removed: only QUEST_REMOVED and
-- QUEST_TURNED_IN remove it. A quest accepted while recording counts from
-- zero, so progress made before accepting it (items already carried) is
-- written; any other quest seen for the first time is a baseline. Returns
-- true when the log could be read.
local function diffQuests(baseline)
    diffPending = false
    local visible = readQuestLog()
    if not visible then return false end
    local ids = {}
    for questId in pairs(visible) do ids[questId] = true end
    for questId in pairs(quests) do ids[questId] = true end
    for _, questId in ipairs(sortedKeys(ids)) do
        local known = quests[questId]
        local objs = (visible[questId] or onQuest(questId)) and readObjectives(questId) or nil
        -- Unreadable objectives keep what was seen last.
        if objs and #objs == 0 and known and #known.objs > 0 then objs = nil end
        if objs then
            local fresh = accepted[questId]
            accepted[questId] = nil
            local ready = allFinished(objs)
            if not baseline and (known or fresh) then
                for i, obj in ipairs(objs) do
                    local old = known and known.objs[i]
                    local before = old and old.f or (not known and 0) or nil
                    if obj.f and obj.f ~= before then
                        write("quest_progress", { q = questId, o = i, ty = obj.ty, f = obj.f, r = obj.r, tx = obj.tx })
                    end
                end
                if ready and not (known and known.ready) then write("quest_complete_ready", { q = questId }) end
            end
            quests[questId] = { objs = objs, ready = ready }
        end
    end
    return true
end

-- The quest baseline, once the quest log can be trusted to be filled.
local function takeBaseline()
    if baselined or not worldSeen then return end
    if diffQuests(true) then
        baselined = true
        if baselineTimer then
            baselineTimer:Cancel()
            baselineTimer = nil
        end
    end
end

local function onQuestLogUpdate()
    if not baselined then
        takeBaseline()
        return
    end
    if diffPending then return end
    diffPending = true
    local gen = generation
    C_Timer.After(DIFF_SECONDS, WF:Guard(MODULE_ID, function()
        if gen == generation and recording and baselined then diffQuests(false) end
    end))
end

-- QUEST_REMOVED (questID) and QUEST_TURNED_IN: the quest is no longer tracked.
local function forgetQuest(questId)
    quests[questId], accepted[questId] = nil, nil
end

-- ---------------------------------------------------------------------------
-- Quests

local function onQuestAccepted(arg1, arg2)
    -- Retail-family clients send (questID); older ones (logIndex, questID),
    -- read as the engine does (RXPGuides.lua:1191).
    local questId = number(arg2) or number(arg1)
    if not questId then return end
    -- The next diff counts this quest from zero.
    quests[questId], accepted[questId] = nil, true
    local title, level = questInfo(questId)
    write("quest_accept", giver({ q = questId, tl = title, ql = level }))
end

-- QUEST_COMPLETE: the reward panel is open, so the NPC or object and the
-- offered rewards are read now and kept for QUEST_TURNED_IN.
local function onQuestComplete()
    local questId = number(first("GetQuestID"))
    if not questId then return end
    local entry = giver({ at = now() })
    for _, kind in ipairs({ { "choice", "GetNumQuestChoices", "ro" }, { "reward", "GetNumQuestRewards", "rf" } }) do
        local count = number(first(kind[2])) or 0
        local list = {}
        for i = 1, math.min(count, 10) do
            local ok, link = call("GetQuestItemLink", kind[1], i)
            list[i] = ok and itemIdOf(link) or 0
        end
        if #list > 0 then entry[kind[3]] = list end
    end
    turnins[questId] = entry
end

-- RXP_QUEST_TURNIN: the engine picked the reward itself (RXPGuides.lua:945-1020).
-- The engine calls GetQuestReward just before it, so a hook record of the
-- same quest is kept (it also has the item IDs).
local function onEngineTurnIn(questId, numChoices, chosen)
    questId, numChoices, chosen = number(questId), number(numChoices), number(chosen)
    if not (questId and numChoices and numChoices > 1 and chosen) then return end
    local seen = choices[questId]
    if seen and seen.hook and now() - seen.at <= TURNIN_KEEP_SECONDS then return end
    choices[questId] = { at = now(), ch = chosen }
end

-- RewardHook: GetQuestReward was called (the player's click or the engine's
-- automation) for info.q; only a real choice (two or more offered) counts.
local function onReward(info)
    if not recording or type(info) ~= "table" or not number(info.q) then return end
    if not (info.ch and type(info.ro) == "table" and #info.ro > 1) then return end
    choices[info.q] = { at = info.at or now(), ch = info.ch, ci = info.ci, hook = true }
end

-- QUEST_TURNED_IN (questID, xpReward, moneyReward).
local function onQuestTurnedIn(questId, xpReward, moneyReward)
    questId = number(questId)
    if not questId then return end
    forgetQuest(questId)
    local fields = { q = questId, xp = number(xpReward), mo = number(moneyReward), tl = titles[questId] }
    local t = now()
    local seen = turnins[questId]
    turnins[questId] = nil
    if seen and t - seen.at <= TURNIN_KEEP_SECONDS then
        fields.c, fields.o, fields.nm, fields.ro, fields.rf = seen.c, seen.o, seen.nm, seen.ro, seen.rf
    end
    local choice = choices[questId]
    choices[questId] = nil
    if choice and t - choice.at <= TURNIN_KEEP_SECONDS then
        fields.ch = choice.ch
        local offered = seen and seen.ro
        if choice.ci then
            fields.ci = choice.ci
        elseif offered and offered[choice.ch] and offered[choice.ch] > 0 then
            fields.ci = offered[choice.ch]
        end
    end
    write("quest_turnin", fields)
end

-- ---------------------------------------------------------------------------
-- Level, zone, travel, death

local function onZone()
    local fields = zoneFields({})
    local m = EventWriter.Position()
    local key = tostring(m) .. "|" .. tostring(fields.zn) .. "|" .. tostring(fields.sz)
    if key == lastZone then return end
    lastZone = key
    write("zone", fields)
end

local function flightPathName(nodeId)
    -- RXPCData.flightPaths[nodeID] = name, set by the engine at TAXIMAP_OPENED
    -- (Timers.lua:203) from the client's taxi node list.
    local charData = _G.RXPCData
    local paths = type(charData) == "table" and charData.flightPaths
    if nodeId and type(paths) == "table" then return text(paths[nodeId]) end
    return nil
end

-- Forget the flight without a flight event.
local function dropFlight()
    if flight and flight.retry then flight.retry:Cancel() end
    flight = nil
end

-- True (and the flight dropped) once it has outlived its limit.
local function flightExpired()
    if flight and now() - flight.at > flight.limit then
        dropFlight()
        return true
    end
    return false
end

local function onFlightStart(fromNode, toNode, seconds)
    dropFlight()
    local sx, sy, si = worldPosition()
    fromNode, toNode = number(fromNode), number(toNode)
    local es = number(seconds)
    flight = { at = now(), fr = fromNode, to = toNode, es = es, sx = sx, sy = sy, si = si,
        sm = sx and EventWriter.Position() or nil, frn = flightPathName(fromNode), ton = flightPathName(toNode),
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
            if gen == generation and recording then checkLanding(leg, at, retries - 1) end
        end))
        return
    end
    flight = nil
    write("flight", { fr = leg.fr, to = leg.to, frn = leg.frn, ton = leg.ton, s = round1(at - leg.at),
        es = leg.es, sx = leg.sx, sy = leg.sy, si = leg.si, sm = leg.sm, uc = onTaxi == nil or nil }, nil, at)
end

local function onControlGained()
    if not flight or flightExpired() then return end
    if flight.retry then flight.retry:Cancel() end
    checkLanding(flight, now(), FLIGHT_RETRIES)
end

local function bindLocation()
    local ok, bind = call("GetBindLocation")
    return ok and text(bind) or nil
end

-- RXP_OBJECTIVE_COMPLETE for an .hs / .hsbatching element: the engine's own
-- hearth detection (functions.lua:2568-2579), so no spell ID is copied here.
local function onObjective(element)
    if type(element) ~= "table" or not HEARTH_TAGS[element.tag] then return end
    write("hearth", { to = bindLocation() })
end

-- ---------------------------------------------------------------------------
-- Combat time (G2: start and end times only)

-- Close the open pull at time at and write it; cut: ended by a logout or
-- /reload rather than by PLAYER_REGEN_ENABLED. A pull over the limit is
-- dropped.
local function closeCombat(at, cut)
    local start, seconds = combat:Stop(at)
    if not (start and seconds) then return end
    write("combat", { s = seconds, cs = round1(start - stream.origin), ct = cut or nil }, nil, at)
end

-- Register or unregister the combat events (only while recording);
-- turning them off forgets an open pull.
local function setCombat(on)
    on = (on and recording and frame ~= nil) and true or false
    if on == combatOn then return end
    combatOn = on
    for _, event in ipairs(COMBAT_EVENTS) do
        if on then frame:RegisterEvent(event) else frame:UnregisterEvent(event) end
    end
    combat:Reset()
end

-- Core's "option" notification (subscribed while the module is on).
local function onOption(key, value)
    if key == COMBAT_OPTION then setCombat(value) end
end

-- ---------------------------------------------------------------------------
-- Path sampler

local function distance(a, wx, wy, wi)
    if not a or a.wi ~= wi then return math.huge end
    return math.sqrt((a.wx - wx) ^ 2 + (a.wy - wy) ^ 2)
end

local function sample()
    if not recording then return end
    -- No samples in flight; they resume by themselves once UnitOnTaxi reads
    -- false, even when the landing was never seen.
    if flight and not flightExpired() and EventWriter.OnTaxi() ~= false then return end
    local wx, wy, wi = worldPosition()
    if not wx then return end
    if distance(lastSample, wx, wy, wi) <= (stream.saved.mv or DEFAULT_MOVE) then return end
    lastSample = { wx = wx, wy = wy, wi = wi }
    write("p", { wx = wx, wy = wy, wi = wi }, false)
end

local function stopTicker()
    if ticker then
        ticker:Cancel()
        ticker = nil
    end
end

local function startTicker()
    stopTicker()
    local newTicker = C_Timer and C_Timer.NewTicker
    if type(newTicker) ~= "function" then
        WF.Print("recorder: C_Timer.NewTicker is missing; no path samples this session.")
        return
    end
    ticker = newTicker(stream.saved.ev or DEFAULT_EVERY, WF:Guard(MODULE_ID, sample))
end

-- ---------------------------------------------------------------------------
-- Start and stop

local function onEvent(_, event, ...)
    if event == "QUEST_ACCEPTED" then
        onQuestAccepted(...)
    elseif event == "QUEST_COMPLETE" then
        onQuestComplete()
    elseif event == "QUEST_TURNED_IN" then
        onQuestTurnedIn(...)
    elseif event == "QUEST_LOG_UPDATE" then
        onQuestLogUpdate()
    elseif event == "PLAYER_XP_UPDATE" then
        local unit = ...
        if not isSecret(unit) and (unit == nil or unit == "player") then sampleXp(false) end
    elseif event == "PLAYER_LEVEL_UP" then
        local newLevel = number((...))
        write("level", { nl = newLevel, lv = newLevel })
    elseif event == "ZONE_CHANGED_NEW_AREA" or event == "ZONE_CHANGED" or event == "ZONE_CHANGED_INDOORS" then
        onZone()
    elseif event == "PLAYER_CONTROL_GAINED" then
        onControlGained()
    elseif event == "PLAYER_ENTERING_WORLD" then
        dropFlight()
        worldSeen = true
    elseif event == "QUEST_REMOVED" then
        local questId = number((...))
        if questId then forgetQuest(questId) end
    elseif event == "HEARTHSTONE_BOUND" then
        write("bind", { to = bindLocation() })
    elseif event == "PLAYER_DEAD" then
        write("death", {})
    elseif event == "PLAYER_REGEN_DISABLED" then
        if combatOn then combat:Start(now()) end
    elseif event == "PLAYER_REGEN_ENABLED" then
        if combatOn then closeCombat(now()) end
    elseif event == "PLAYER_LOGOUT" then
        Recorder.Stop("logout")
    end
end

local function onMessage(message, ...)
    if not recording then return end
    if message == MSG_FLIGHT then
        onFlightStart(...)
    elseif message == MSG_OBJECTIVE then
        onObjective(...)
    elseif message == MSG_TURNIN then
        onEngineTurnIn(...)
    end
end

local function unregister()
    stopTicker()
    dropFlight()
    combatOn = false
    combat:Reset()
    if WF.RewardHook then WF.RewardHook.Unsubscribe(MODULE_ID) end
    if baselineTimer then
        baselineTimer:Cancel()
        baselineTimer = nil
    end
    if frame then
        frame:UnregisterAllEvents()
        frame:SetScript("OnEvent", nil)
    end
    if messageCallback and type(addon.UnregisterMessage) == "function" then
        for _, message in ipairs(MESSAGES) do addon:UnregisterMessage(message, messageCallback) end
    end
end

-- The stream refused an event: the recording is full and stops.
local function onFull(full)
    if full ~= stream or not recording then return end
    recording = false
    generation = generation + 1
    stream.saved.rec = nil
    unregister()
    WF.Print(("recorder: the recording is full (%d events) and has stopped. /reload to save it, export it, "
        .. "then /wf record clear."):format(stream.saved.count))
end

local function installId()
    local fieldLog = WF.FieldLog
    if type(fieldLog) == "table" and type(fieldLog.InstallId) == "function" then return fieldLog.InstallId() end
    return nil
end

--- Start recording. resume: continuing a recording across /reload or login.
--- Returns false (with a chat line) when the stream is full.
function Recorder.Start(resume)
    if recording or not stream then return false end
    local saved = stream.saved
    if saved.full then
        WF.Print("recorder: the recording is full. /reload to save it, export it, then /wf record clear.")
        return false
    end
    generation = generation + 1
    recording = true
    saved.rec = true
    stream.origin = now()
    dropFlight()
    quests, accepted, turnins, choices, lastSample, lastZone, xp = {}, {}, {}, {}, nil, nil, {}
    diffPending, baselined, worldSeen = false, false, not resume
    sampleXp(true)
    if not frame then frame = CreateFrame("Frame") end
    frame:SetScript("OnEvent", WF:Guard(MODULE_ID, onEvent))
    for _, event in ipairs(EVENTS) do frame:RegisterEvent(event) end
    combatOn = false
    setCombat(WF:GetOption(COMBAT_OPTION))
    if WF.RewardHook then WF.RewardHook.Subscribe(MODULE_ID, onReward) end
    if type(addon.RegisterMessage) == "function" then
        -- The engine's wrapper calls fn(message, ...) and needs a function
        -- (RXPGuides.lua:64-77).
        messageCallback = messageCallback or WF:Guard(MODULE_ID, onMessage)
        for _, message in ipairs(MESSAGES) do addon:RegisterMessage(message, messageCallback) end
    end
    local _, version, build = call("GetBuildInfo")
    local _, _, classToken = call("UnitClass", "player")
    local _, _, raceToken = call("UnitRace", "player")
    local guide = addon.currentGuide
    local dateOk, date = call("date", "%Y-%m-%d %H:%M:%S")
    local fields = zoneFields({
        cl = classToken, r = raceToken, f = first("UnitFactionGroup", "player"), cv = version, b = build,
        av = WF.version, gk = type(guide) == "table" and text(guide.key) or nil, d = dateOk and text(date) or nil,
        ep = number(first("time")), id = installId(), rs = resume and true or nil, ev = saved.ev or DEFAULT_EVERY,
        mv = saved.mv or DEFAULT_MOVE,
    })
    lastZone = tostring(EventWriter.Position()) .. "|" .. tostring(fields.zn) .. "|" .. tostring(fields.sz)
    write("rec_start", fields)
    if not recording then return false end -- full at the first event
    takeBaseline()
    if not baselined then
        -- Resumed at login or /reload: the quest log may not be filled yet.
        local gen = generation
        baselineTimer = C_Timer.NewTimer(BASELINE_FALLBACK_SECONDS, WF:Guard(MODULE_ID, function()
            baselineTimer = nil
            if gen ~= generation or not recording then return end
            worldSeen = true
            takeBaseline()
        end))
    end
    startTicker()
    sample()
    return true
end

--- Stop recording. why: "player", "off" or "logout" (a logout keeps the
--- recording on, so the next login or /reload resumes it).
function Recorder.Stop(why)
    if not recording then return false end
    -- A pull still open at a logout or /reload ends here (ct); otherwise it
    -- is dropped with the recording's stop.
    if why == "logout" and combatOn then closeCombat(now(), true) end
    if not recording then return false end -- the recording filled up
    write("rec_stop", { why = why })
    recording = false
    generation = generation + 1
    if stream and why ~= "logout" then stream.saved.rec = nil end
    unregister()
    return true
end

function Recorder.IsRecording()
    return recording
end

--- Write a mark (the Quick notes panel): fields tx (text, cut to the mark
--- limit), tg, st, sid, c or o. Returns the event number, or false when not
--- recording (or the recording is full).
function Recorder.Mark(fields)
    if not recording or type(fields) ~= "table" then return false end
    local copy = {}
    for key, value in pairs(fields) do copy[key] = value end
    if type(copy.tx) == "string" then copy.tx = trimUtf8(copy.tx, MAX_MARK) end
    return write("mark", copy)
end

--- The writer stream while the module is on (for specs and commands).
function Recorder.GetStream()
    return stream
end

-- ---------------------------------------------------------------------------
-- Commands

local function printStatus()
    local saved = stream.saved
    local state = recording and "recording" or (saved.full and "full (stopped)" or "stopped")
    WF.Print(("recorder: %s; %d of %d events (last #%d); path sample every %ds after %d yards."):format(state,
        saved.count, saved.cap, saved.seq, saved.ev or DEFAULT_EVERY, saved.mv or DEFAULT_MOVE))
    WF.Print("  /wf record on|off|status|clear|mark <text>|every <" .. MIN_EVERY .. "-" .. MAX_EVERY .. ">|move <"
        .. MIN_MOVE .. "-" .. MAX_MOVE .. ">. /reload writes the recording to disk.")
end

local function setNumber(key, argument, low, high, default, label)
    local value = tonumber(argument)
    if not value then
        WF.Print(("usage: /wf record %s <%d-%d> (now %d)"):format(label, low, high, stream.saved[key] or default))
        return
    end
    value = math.max(low, math.min(high, math.floor(value + 0.5)))
    stream.saved[key] = value
    if recording and key == "ev" then startTicker() end
    WF.Print(("recorder: %s set to %d."):format(label, value))
end

local function slashRecord(rest)
    local word, argument = (type(rest) == "string" and rest or ""):match("^%s*(%S*)%s*(.-)%s*$")
    word = (word or ""):lower()
    if word == "" or word == "status" then
        printStatus()
    elseif word == "on" then
        if recording then
            WF.Print("recorder: already recording.")
        elseif Recorder.Start(false) then
            WF.Print("recorder: recording. /wf record off stops; /reload writes it to disk.")
        end
    elseif word == "off" then
        if Recorder.Stop("player") then
            WF.Print("recorder: stopped. /reload writes the recording to disk.")
        else
            WF.Print("recorder: not recording.")
        end
    elseif word == "clear" then
        if recording then
            WF.Print("recorder: stop the recording first (/wf record off).")
            return
        end
        stream:Clear()
        WF.Print("recorder: recording cleared. /reload to write the change to disk.")
    elseif word == "mark" then
        local note = argument ~= "" and trimUtf8(argument, MAX_MARK) or nil
        if not note then
            WF.Print("usage: /wf record mark <text>")
        elseif not recording then
            WF.Print("recorder: not recording.")
        else
            local n = write("mark", { tx = note })
            if n then WF.Print(("recorder: mark saved as event #%d."):format(n)) end
        end
    elseif word == "every" then
        setNumber("ev", argument, MIN_EVERY, MAX_EVERY, DEFAULT_EVERY, "every")
    elseif word == "move" then
        setNumber("mv", argument, MIN_MOVE, MAX_MOVE, DEFAULT_MOVE, "move")
    else
        WF.Print("usage: /wf record on|off|status|clear|mark <text>|every <seconds>|move <yards>")
    end
end

Recorder.EVENTS = EVENTS
Recorder.COMBAT_EVENTS = COMBAT_EVENTS
Recorder.MESSAGES = MESSAGES
Recorder.DEFAULT_EVERY = DEFAULT_EVERY
Recorder.DEFAULT_MOVE = DEFAULT_MOVE

WF:RegisterModule(MODULE_ID, {
    title = "Recorder",
    desc = "For contributors: /wf record on records quests (with their givers and coordinates), objective "
        .. "progress, flights, hearths, zones, levels, deaths and your path into the saved variables, so "
        .. "tools/compile-recording can turn the session into a draft guide. Nothing leaves your computer; no "
        .. "chat, character name or other players are recorded; of combat, only when fights start and end.",
    default = false,
    options = {
        {
            key = COMBAT_OPTION,
            title = "Record time in combat",
            desc = "While recording, records when each fight starts and ends (nothing else about it). Off: the "
                .. "combat events are not registered.",
            default = true,
        },
    },
    OnEnable = function()
        stream = EventWriter.Open(STREAM_KEY, { version = STREAM_VERSION, label = "recorder", policy = "stop",
            defaultCap = DEFAULT_CAP, minCap = MIN_CAP, maxCap = MAX_CAP, onFull = onFull })
        if not stream then error("recorder: saved variables are not loaded", 0) end
        WF:On("option", onOption)
        -- A recording that was on at logout or /reload goes on.
        if stream.saved.rec == true then
            if stream.saved.full then
                stream.saved.rec = nil
            else
                Recorder.Start(true)
            end
        end
    end,
    OnDisable = function()
        WF:Off("option", onOption)
        Recorder.Stop("off")
        recording = false
        unregister()
        stream = nil
    end,
    slash = {
        record = slashRecord,
    },
})
