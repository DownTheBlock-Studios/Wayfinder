-- Modules/EventWriter.lua
-- Purpose: the one event writer shared by the Field log and, later, the
-- Recorder (docs/FIELD_LOG.md section 1: "They share one event writer").
-- A stream is a named table under WayfinderCharData that holds events in an
-- indexed buffer:
--   { v, cap, events, head, count, dropped, seq, full }
-- events[head] is the oldest event; the next one goes to
-- ((head - 1 + count) % cap) + 1. While count < cap, head is 1, so events is
-- always a gap-free array of count entries. Overflow policy per stream:
--   "ring"  drop the oldest event (the field log, key "log");
--   "stop"  refuse new events at the cap, set full = true and notify once
--           (WF:Fire("writerfull", key, stream) and opts.onFull(stream)).
-- Clients may keep their own extra fields in the saved table (the field log
-- keeps id and sessions there); the writer leaves them alone.
--
--   EventWriter.Open(key, opts) -> stream | nil
--   stream:Write(kind, fields, at) -> n, event | false
--   stream:Clear()   stream:SetCap(n) -> cap, kept, removed
--   stream:Status() -> { count, cap, dropped, seq, full, policy }
--   stream:Events() -> events oldest first   stream:Contains(event) -> bool
-- Helpers (secret-safe): IsSecret, Call, Clean, Number, First, TrimUtf8,
-- Now, Round1, Level, Position, WorldPosition, OnTaxi, ParseGuid,
-- ActiveStep, Linearize; CombatClock(limit), a start/stop clock its owner
-- feeds with PLAYER_REGEN_* times (it reads nothing itself).
--
-- Rules this file keeps: it creates no frames and registers no events; it
-- reads no combat state; every value the client may mark "secret" passes the
-- issecretvalue check (when the client has it) before anything else touches
-- it, and is stored as the text "secret" or not at all.
-- Licence: CC BY-NC-SA 4.0, Wayfinder contributors
-- Date: 2026-12-07

local _, addon = ...

local WF = addon.WF
if not WF then return end

local MAX_STRING = 2000
local MAX_DEPTH = 2

local EventWriter = {}
WF.EventWriter = EventWriter

-- ---------------------------------------------------------------------------
-- Helpers

local function resolve(path)
    local value = _G
    for part in path:gmatch("[^%.]+") do
        if type(value) ~= "table" then return nil end
        value = value[part]
    end
    return value
end

--- True only when the client says the value is secret. Never reads the value.
function EventWriter.IsSecret(value)
    local check = resolve("issecretvalue")
    if type(check) ~= "function" then return false end
    local ok, secret = pcall(check, value)
    return ok and secret == true
end

local isSecret = EventWriter.IsSecret

--- pcall of the global function at path ("C_Map.GetBestMapForUnit"):
--- false, "missing" when it does not exist.
function EventWriter.Call(path, ...)
    local fn = resolve(path)
    if type(fn) ~= "function" then return false, "missing" end
    return pcall(fn, ...)
end

local call = EventWriter.Call

--- text cut to at most limit bytes without splitting a UTF-8 character.
function EventWriter.TrimUtf8(text, limit)
    if #text <= limit then return text end
    text = text:sub(1, limit)
    local lead = text:find("[\192-\255][\128-\191]*$")
    if lead then
        local byte = text:byte(lead)
        local size = byte >= 240 and 4 or byte >= 224 and 3 or 2
        if #text - lead + 1 < size then text = text:sub(1, lead - 1) end
    end
    return text
end

local trimUtf8 = EventWriter.TrimUtf8

--- A plain copy of value: "secret", a capped string, a finite number (NaN
--- and infinities as text), a boolean, or a table of those (two levels
--- deep). Anything else is nil.
function EventWriter.Clean(value, depth)
    if isSecret(value) then return "secret" end
    local kind = type(value)
    if kind == "string" then
        return trimUtf8(value, MAX_STRING)
    elseif kind == "number" then
        if value ~= value or value == math.huge or value == -math.huge then return tostring(value) end
        return value
    elseif kind == "boolean" then
        return value
    elseif kind == "table" and (depth or 0) < MAX_DEPTH then
        local out = {}
        for key, entry in pairs(value) do
            if not isSecret(key) and (type(key) == "string" or type(key) == "number") then
                out[key] = EventWriter.Clean(entry, (depth or 0) + 1)
            end
        end
        return out
    end
    return nil
end

local clean = EventWriter.Clean

--- A readable number, or nil (secret values, NaN and non-numbers give nil).
function EventWriter.Number(value)
    if isSecret(value) or type(value) ~= "number" or value ~= value then return nil end
    return value
end

local number = EventWriter.Number

--- First return of a global function as a plain scalar, or nil.
function EventWriter.First(path, ...)
    local ok, value = call(path, ...)
    if not ok then return nil end
    value = clean(value)
    if type(value) == "table" then return nil end
    return value
end

local first = EventWriter.First

function EventWriter.Now()
    local getTime = resolve("GetTime")
    return type(getTime) == "function" and getTime() or 0
end

local now = EventWriter.Now

function EventWriter.Round1(value)
    return math.floor(value * 10 + 0.5) / 10
end

local round1 = EventWriter.Round1

function EventWriter.Level()
    return number(first("UnitLevel", "player"))
end

local level = EventWriter.Level

-- HereBeDragons-2.0, the library the engine's own player position comes from
-- (map.lua:5, 123), or nil.
local function hereBeDragons()
    local libStub = resolve("LibStub")
    if libStub == nil then return nil end
    local ok, lib = pcall(libStub, "HereBeDragons-2.0", true)
    if ok and type(lib) == "table" then return lib end
    return nil
end

--- UiMapID and zone-map coordinates (percent, 0-100, the space guide .goto
--- coordinates use), rounded to 0.1, from HereBeDragons-2.0
--- GetPlayerZonePosition. Without it (or without a readable position) only
--- the UiMapID from C_Map.GetBestMapForUnit is returned.
function EventWriter.Position()
    local hbd = hereBeDragons()
    if hbd and type(hbd.GetPlayerZonePosition) == "function" then
        local ok, x, y, mapId = pcall(hbd.GetPlayerZonePosition, hbd)
        x, y, mapId = ok and number(x), ok and number(y), ok and number(mapId)
        if mapId then
            if x and y then return mapId, round1(x * 100), round1(y * 100) end
            return mapId
        end
    end
    return number(first("C_Map.GetBestMapForUnit", "player"))
end

--- World position in yards and the instance (continent) ID, from
--- HereBeDragons-2.0 GetPlayerWorldPosition: the same space as a guide goto
--- element's wx, wy and instance (functions.lua:1879-1931; the engine's
--- arrival check compares them, map.lua:1253). nil when unavailable (in an
--- instance, without the library, or when the client marks it secret).
function EventWriter.WorldPosition()
    local hbd = hereBeDragons()
    if not (hbd and type(hbd.GetPlayerWorldPosition) == "function") then return nil end
    local ok, x, y, instance = pcall(hbd.GetPlayerWorldPosition, hbd)
    if not ok then return nil end
    x, y, instance = number(x), number(y), number(instance)
    if x and y and instance then return x, y, instance end
    return nil
end

--- The player's taxi state from UnitOnTaxi("player"): true or false, or nil
--- when the client cannot say (function missing or failing, a secret or
--- non-boolean value). An old-style nil return counts as false.
function EventWriter.OnTaxi()
    local ok, onTaxi = call("UnitOnTaxi", "player")
    if not ok or isSecret(onTaxi) then return nil end
    if onTaxi == nil then return false end
    if type(onTaxi) ~= "boolean" then return nil end
    return onTaxi
end

--- Kind and ID from a unit GUID: "c" and the creature ID for Creature- and
--- Vehicle- GUIDs, "o" and the object ID for GameObject- GUIDs, nil for
--- anything else (players, pets, secret values). The ID is the sixth
--- segment, taken by position; server and spawn segments are never kept.
function EventWriter.ParseGuid(guid)
    if isSecret(guid) or type(guid) ~= "string" then return nil end
    local unitType, id = guid:match("^(%a+)%-[^%-]*%-[^%-]*%-[^%-]*%-[^%-]*%-(%d+)%-[^%-]*$")
    if unitType == "Creature" or unitType == "Vehicle" then return "c", tonumber(id) end
    if unitType == "GameObject" then return "o", tonumber(id) end
    return nil
end

--- The guide step a note refers to: st ("<guide key>#<step index>", the
--- step id of Modules/FieldLogSteps.lua) and sid (the engine's step.stepId)
--- of the first step of guide that the engine marks active and that is
--- neither sticky nor a tip. nil without a guide or an active step.
function EventWriter.ActiveStep(guide)
    if type(guide) ~= "table" or type(guide.steps) ~= "table" or type(guide.key) ~= "string" then return nil end
    for _, step in ipairs(guide.steps) do
        if type(step) == "table" and step.active == true and not step.sticky and not step.tip
                and type(step.index) == "number" then
            return guide.key .. "#" .. step.index, number(step.stepId)
        end
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- Combat clock (docs/OPEN_QUESTIONS.md G2, approved by the owner 2026-12-07:
-- combat start and end times only, for logging). The clock reads nothing:
-- its owner feeds it the GetTime() of PLAYER_REGEN_DISABLED (Start) and
-- PLAYER_REGEN_ENABLED (Stop). Nothing may branch on it but the writing of
-- the combat event itself.

local Clock = {}
Clock.__index = Clock

--- Open a pull at time at. A second Start while one is open keeps the first.
function Clock:Start(at)
    if self.start == nil then self.start = number(at) end
end

--- Close the open pull at time at. Returns its start and its seconds (0.1),
--- and true as a third value when it ran longer than the clock's limit
--- (seconds is then nil). Returns nil without an open pull.
function Clock:Stop(at)
    local start = self.start
    self.start = nil
    at = number(at)
    if start == nil or at == nil then return nil end
    local seconds = round1(math.max(0, at - start))
    if seconds > self.limit then return start, nil, true end
    return start, seconds
end

--- Forget an open pull without a result.
function Clock:Reset()
    self.start = nil
end

--- The start of the open pull, or nil.
function Clock:Open()
    return self.start
end

--- A new combat clock; a pull longer than limit seconds gives no duration.
function EventWriter.CombatClock(limit)
    return setmetatable({ limit = tonumber(limit) or math.huge }, Clock)
end

-- ---------------------------------------------------------------------------
-- Saved buffer

local function isWhole(value, low, high)
    return type(value) == "number" and value == math.floor(value) and value >= low and value <= high
end

local function isValidRing(saved, minCap, maxCap)
    local cap, count, head, events = saved.cap, saved.count, saved.head, saved.events
    if type(events) ~= "table" then return false end
    if not (isWhole(cap, minCap, maxCap) and isWhole(count, 0, cap) and isWhole(head, 1, cap)) then return false end
    if count < cap and head ~= 1 then return false end
    for i = 1, count do
        if type(events[i]) ~= "table" then return false end
    end
    return events[count + 1] == nil
end

--- The events of a saved stream in order, oldest first. A damaged buffer
--- gives every entry that has a sequence number, sorted by it.
function EventWriter.Linearize(saved)
    local out = {}
    if type(saved) ~= "table" or type(saved.events) ~= "table" then return out end
    if isValidRing(saved, 1, math.huge) then
        for i = 0, saved.count - 1 do
            out[#out + 1] = saved.events[((saved.head - 1 + i) % saved.cap) + 1]
        end
        return out
    end
    for _, event in pairs(saved.events) do
        if type(event) == "table" and type(event.n) == "number" then out[#out + 1] = event end
    end
    table.sort(out, function(a, b) return a.n < b.n end)
    return out
end

local linearize = EventWriter.Linearize

-- Rebuild saved from an ordered list with a new cap. "ring" drops the
-- oldest events, "stop" the newest (a recording keeps its start).
local function rebuild(saved, list, cap, policy)
    local from, to = math.max(1, #list - cap + 1), #list
    if policy == "stop" then from, to = 1, math.min(#list, cap) end
    local events = {}
    for i = from, to do events[#events + 1] = list[i] end
    saved.dropped = (tonumber(saved.dropped) or 0) + (#list - #events)
    saved.events, saved.head, saved.count, saved.cap = events, 1, #events, cap
end

local Stream = {}
Stream.__index = Stream

local function clampCap(self, value)
    local opts = self.opts
    value = math.floor(tonumber(value) or opts.defaultCap)
    if value < opts.minCap then return opts.minCap end
    if value > opts.maxCap then return opts.maxCap end
    return value
end

local function newSaved(opts)
    return { v = opts.version, cap = opts.defaultCap, events = {}, head = 1, count = 0, dropped = 0, seq = 0 }
end

-- Bring a saved table into shape: discard another format (saying so),
-- repair a damaged buffer (counting what it lost), never reuse a sequence
-- number.
local function repair(self, charDb)
    local opts, key = self.opts, self.key
    local saved = charDb[key]
    if type(saved) ~= "table" or saved.v ~= opts.version or type(saved.events) ~= "table" then
        if type(saved) == "table" then
            WF.Print(("%s: the saved log (format %s) cannot be read by this version and was discarded.")
                :format(opts.label, tostring(saved.v)))
        end
        saved = newSaved(opts)
        charDb[key] = saved
    elseif not isValidRing(saved, opts.minCap, opts.maxCap) then
        local list = linearize(saved)
        local entries = 0
        for _ in pairs(saved.events) do entries = entries + 1 end
        saved.dropped = (tonumber(saved.dropped) or 0) + (entries - #list)
        rebuild(saved, list, clampCap(self, saved.cap), opts.policy)
    end
    saved.dropped = tonumber(saved.dropped) or 0
    saved.seq = tonumber(saved.seq) or 0
    local newest = saved.count > 0 and saved.events[((saved.head - 2 + saved.count) % saved.cap) + 1]
    if type(newest) == "table" and type(newest.n) == "number" and newest.n > saved.seq then saved.seq = newest.n end
    -- full stays set only on a "stop" stream that is still at its cap.
    if opts.policy ~= "stop" or saved.full ~= true or saved.count < saved.cap then saved.full = nil end
    return saved
end

--- Open (create or repair) the stream WayfinderCharData[key]. opts:
---   version (number, required): the saved format; another format is discarded
---   label (string): how chat messages name the stream (default key)
---   policy "ring" (default) or "stop"
---   defaultCap, minCap, maxCap (default 20000, 1000, 50000)
---   origin: GetTime() value t counts from (default: now; stream.origin may
---           be changed later)
---   onFull(stream): called once when a "stop" stream first refuses an event
--- Returns the stream, or nil when the saved variables are not loaded.
function EventWriter.Open(key, opts)
    assert(type(key) == "string" and key:match("^%a[%w_]*$"), "EventWriter.Open: key must be a plain word")
    assert(type(opts) == "table" and type(opts.version) == "number", "EventWriter.Open: opts.version is required")
    local policy = opts.policy or "ring"
    assert(policy == "ring" or policy == "stop", "EventWriter.Open: policy must be \"ring\" or \"stop\"")
    local charDb = WF.charDb
    if type(charDb) ~= "table" then return nil end
    local minCap = math.max(1, math.floor(tonumber(opts.minCap) or 1000))
    local maxCap = math.max(minCap, math.floor(tonumber(opts.maxCap) or 50000))
    local defaultCap = math.floor(tonumber(opts.defaultCap) or 20000)
    if defaultCap < minCap then defaultCap = minCap elseif defaultCap > maxCap then defaultCap = maxCap end
    local self = setmetatable({
        key = key,
        opts = { version = opts.version, label = opts.label or key, policy = policy, defaultCap = defaultCap,
            minCap = minCap, maxCap = maxCap, onFull = opts.onFull },
        policy = policy,
        origin = tonumber(opts.origin) or now(),
    }, Stream)
    self.saved = repair(self, charDb)
    return self
end

local function push(saved, event)
    local cap = saved.cap
    if saved.count < cap then
        saved.events[((saved.head - 1 + saved.count) % cap) + 1] = event
        saved.count = saved.count + 1
    else
        saved.events[saved.head] = event
        saved.head = saved.head % cap + 1
        saved.dropped = saved.dropped + 1
    end
end

local function notifyFull(self)
    local saved = self.saved
    if saved.full then return end
    saved.full = true
    WF:Fire("writerfull", self.key, self)
    if type(self.opts.onFull) == "function" then WF:Call("writer", self.opts.onFull, self) end
end

--- Write one event. fields: short string keys, plain values (copied through
--- Clean). Every event also gets n (sequence number), k (kind), t (seconds
--- since stream.origin, 0.1 resolution; at, a GetTime() value, replaces
--- "now" for an event written after the fact), lv (level), m (UiMapID), x, y
--- (zone-map percent, 0.1) unless fields set lv, or m or x. Returns the
--- event number and the stored event, or false when a "stop" stream is full.
function Stream:Write(kind, fields, at)
    local saved = self.saved
    if self.policy == "stop" and saved.count >= saved.cap then
        notifyFull(self)
        return false
    end
    local event = {}
    if type(fields) == "table" then
        for key, value in pairs(fields) do
            if type(key) == "string" then event[key] = clean(value) end
        end
    end
    saved.seq = saved.seq + 1
    event.n = saved.seq
    event.k = kind
    event.t = round1((number(at) or now()) - self.origin)
    if event.lv == nil then event.lv = level() end
    if event.m == nil and event.x == nil then event.m, event.x, event.y = EventWriter.Position() end
    push(saved, event)
    return event.n, event
end

--- Remove every event. Sequence numbers go on from where they were.
function Stream:Clear()
    local saved = self.saved
    saved.events, saved.head, saved.count, saved.dropped, saved.full = {}, 1, 0, 0, nil
end

--- Set the cap (clamped to the stream's limits). Returns the cap, the
--- number of events kept and the number removed.
function Stream:SetCap(value)
    local saved = self.saved
    local cap = clampCap(self, value)
    local before = saved.count
    rebuild(saved, linearize(saved), cap, self.policy)
    -- Room again: the next refusal notifies again.
    if saved.count < saved.cap then saved.full = nil end
    return cap, saved.count, before - saved.count
end

function Stream:Status()
    local saved = self.saved
    return { count = saved.count, cap = saved.cap, dropped = saved.dropped, seq = saved.seq,
        full = saved.full == true, policy = self.policy, minCap = self.opts.minCap, maxCap = self.opts.maxCap }
end

function Stream:Events()
    return linearize(self.saved)
end

--- True while event is still in the buffer (an event that was evicted or
--- cleared must not be updated in place: the update would be lost).
function Stream:Contains(event)
    local saved = self.saved
    if saved.count == 0 or type(event) ~= "table" then return false end
    local oldest = saved.events[saved.head]
    return type(oldest) == "table" and type(oldest.n) == "number" and type(event.n) == "number"
        and event.n >= oldest.n and event.n <= saved.seq
end
