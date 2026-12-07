-- Specs for Modules/FieldLogSteps.lua: step_show, step_done, step_skip,
-- quest_absent, travel and death events. The engine is simulated by a fake
-- addon whose RegisterMessage wrapper behaves like RXPGuides.lua:71-87 and a
-- made-up guide; all IDs, names and coordinates are fixtures.

local wow = require("wow-api")
local loader = require("support.addon_loader")

local FILES = { "Modules/Core.lua", "Modules/EventWriter.lua", "Modules/FieldLog.lua", "Modules/FieldLogSteps.lua" }
local GUIDE_KEY = "Test|Sub|1-10 Test"

local SECRET = setmetatable({}, { __tostring = function() return "<secret>" end })

describe("Modules/FieldLogSteps.lua", function()
  local addon, WF, FieldLog, s, listeners, guide

  -- The engine's multiplexing wrapper: callback(message, ...), set semantics.
  local function fake_addon()
    listeners = {}
    return {
      RegisterMessage = function(_, message, fn)
        assert(type(fn) == "function", "the wrapper needs a function")
        listeners[message] = listeners[message] or {}
        listeners[message][fn] = true
      end,
      UnregisterMessage = function(_, message, fn)
        if listeners[message] then listeners[message][fn] = nil end
      end,
    }
  end

  local function send(message, ...)
    for fn in pairs(listeners[message] or {}) do fn(message, ...) end
  end

  local function listener_count()
    local n = 0
    for _, set in pairs(listeners) do
      for _ in pairs(set) do n = n + 1 end
    end
    return n
  end

  local function make_guide(key)
    local steps = {
      { index = 1, stepId = 5001, label = "start", elements = {
        { tag = "accept", questId = 99001 },
        { tag = "goto", zone = 9001, x = 40.04, y = 50.06, wx = 100, wy = 200, instance = 0, textOnly = true },
      } },
      { index = 2, stepId = 5002, elements = { { tag = "complete", questId = 99001, obj = 1 } } },
      { index = 3, stepId = 5003, elements = { { tag = "turnin", questId = 99001 } } },
      { index = 4, stepId = 5004, completewith = "next", sticky = true, elements = { { tag = "hs", text = "x" } } },
    }
    for _, step in ipairs(steps) do
      for _, element in ipairs(step.elements) do element.step = step end
    end
    return { key = key or GUIDE_KEY, steps = steps }
  end

  local function client_api()
    return {
      UnitLevel = function() return s.level end,
      UnitXP = function() return 0 end,
      UnitXPMax = function() return 1000 end,
      C_Map = { GetBestMapForUnit = function() return s.map end },
      C_QuestLog = {
        IsOnQuest = function(id) return s.onQuest[id] end,
        IsQuestFlaggedCompleted = function(id) return s.turnedIn[id] end,
      },
      GetBindLocation = function() return s.bind end,
      UnitOnTaxi = function() return s.onTaxi end,
      issecretvalue = function(value) return value == SECRET end,
      LibStub = function(name)
        if name ~= "HereBeDragons-2.0" then return nil end
        return {
          GetPlayerWorldPosition = function() return s.wx, s.wy, s.instance end,
          GetPlayerZonePosition = function() return s.zx, s.zy, s.map end,
        }
      end,
    }
  end

  local function load(options)
    options = options or {}
    s = { level = 5, map = 9001, zx = 0.4, zy = 0.5, onQuest = {}, turnedIn = {}, bind = "Test Inn",
      onTaxi = false }
    wow.install(client_api())
    if options.release then wow.set_metadata({ Version = "1.0.0" }) end
    addon = loader.load(FILES, fake_addon(), wow)
    WF = addon.WF
    FieldLog = WF.FieldLog
    for name, value in pairs(options.saved or {}) do rawset(_G, name, value) end
    guide = options.guide or make_guide()
    if options.guideLoaded ~= false then addon.currentGuide = guide end
    WF:Initialize()
    WF:Start()
  end

  local function events(kind)
    local out = {}
    for _, event in ipairs(FieldLog.Linearize(FieldLog.GetLog())) do
      if kind == nil or event.k == kind then out[#out + 1] = event end
    end
    return out
  end

  -- The engine's SetStep: the step becomes active, the message comes a frame later.
  local function activate(step)
    step.active = true
    send("RXP_STEP_ACTIVATED", step, guide)
  end

  local function deactivate(step)
    step.active = nil
    send("RXP_STEP_DEACTIVATED", step, guide)
  end

  local function st(index) return GUIDE_KEY .. "#" .. index end

  before_each(function() wow.install() end)
  after_each(function() wow.uninstall() end)

  describe("registration", function()
    it("is off in a release build: no frames, no events, no messages", function()
      load({ release = true })
      assert.are.equal(0, #wow.frames())
      assert.are.equal(0, wow.registered_count())
      assert.are.equal(0, listener_count())
    end)

    it("is on with the field log: its events on the field log's frame, its messages, and no combat events", function()
      load()
      assert.are.equal(1, #wow.frames())
      local frame = wow.frames()[1]
      for _, event in ipairs({ "PLAYER_DEAD", "PLAYER_CONTROL_GAINED", "PLAYER_LOGOUT" }) do
        assert.is_true(frame:IsEventRegistered(event), event)
      end
      -- The field log's own combat-time events (its fieldlogCombat option) are
      -- the only PLAYER_REGEN_* on the shared frame; the steps part adds none.
      local combatEvents = {}
      for _, event in ipairs(FieldLog.COMBAT_EVENTS) do combatEvents[event] = true end
      for event in pairs(frame._events) do
        if combatEvents[event] then event = "" end
        assert.is_nil(event:find("REGEN", 1, true), event)
        assert.is_nil(event:find("COMBAT", 1, true), event)
        assert.is_nil(event:find("AURA", 1, true), event)
        assert.is_nil(event:find("HEALTH", 1, true), event)
      end
      for _, message in ipairs({ "RXP_STEP_ACTIVATED", "RXP_STEP_DEACTIVATED", "RXP_STEP_COMPLETE",
        "RXP_OBJECTIVE_COMPLETE", "RXP_FLIGHT_START", "RXP_GUIDE_LOADED" }) do
        assert.is_truthy(listeners[message] and next(listeners[message]), message)
      end
      WF:SetEnabled("fieldlog", false)
      assert.are.equal(0, listener_count())
      assert.are.equal(0, wow.registered_count())
    end)

    it("leaks no globals beyond its saved variables", function()
      wow.install(client_api())
      local before = loader.global_keys()
      load()
      local added = {}
      for _, key in ipairs(loader.new_globals(before, loader.global_keys())) do
        if not client_api()[key] then added[#added + 1] = key end
      end
      assert.are.same({ "WayfinderCharData", "WayfinderData" }, added)
    end)
  end)

  describe("step_show", function()
    it("records step id, engine id, label, kind, quest and the goto target", function()
      load()
      activate(guide.steps[1])
      local show = events("step_show")
      assert.are.equal(1, #show)
      local e = show[1]
      assert.are.same({ st(1), 5001, "start", "accept", 99001, 9001, 40, 50.1, 1 },
        { e.st, e.sid, e.lb, e.kd, e.q, e.gm, e.gx, e.gy, e.gn })
      assert.is_nil(e.sk)
    end)

    it("ignores a late activation of a step that is no longer active, and never logs a step twice", function()
      load()
      local step = guide.steps[2]
      send("RXP_STEP_ACTIVATED", step, guide) -- step.active is not set: spurious
      assert.are.equal(0, #events("step_show"))
      activate(step)
      activate(step) -- a rebuild of the same step
      assert.are.equal(1, #events("step_show"))
    end)

    it("opens sticky steps that are active without a message of their own", function()
      load()
      guide.steps[4].active = true
      activate(guide.steps[2])
      local show = events("step_show")
      assert.are.equal(2, #show)
      assert.are.same({ st(2), st(4) }, { show[1].st, show[2].st })
      assert.is_true(show[2].sk)
      assert.are.equal("hs", show[2].kd)
    end)

    it("ignores steps of a guide without a key", function()
      load({ guide = { steps = { { index = 1, elements = {} } } } })
      activate(guide.steps[1])
      assert.are.equal(0, #events("step_show"))
    end)
  end)

  describe("step_done", function()
    it("logs seconds, distance from the target and auto completion at the complete message", function()
      load()
      local step = guide.steps[1]
      activate(step)
      wow.advance(42)
      s.wx, s.wy, s.instance = 130, 240, 0 -- 50 yards from (100, 200)
      step.elements[1].completed, step.elements[1].skip = true, true
      send("RXP_STEP_COMPLETE", step, guide)
      wow.advance(1)
      deactivate(step) -- already closed: ignored
      local done = events("step_done")
      assert.are.equal(1, #done)
      assert.are.same({ st(1), 5001, 42, 50, "auto", 42 }, { done[1].st, done[1].sid, done[1].s, done[1].d,
        done[1].how, done[1].t })
      assert.are.same({ 9001, 40, 50 }, { done[1].m, done[1].x, done[1].y })
      assert.are.equal(0, #events("quest_absent"))
    end)

    it("does not reopen a completed step the engine still marks active when the next step activates", function()
      load()
      local step, nextStep = guide.steps[2], guide.steps[3]
      activate(step)
      wow.advance(10)
      step.elements[1].completed = true
      send("RXP_STEP_COMPLETE", step, guide) -- the queued completion; step.active is still true
      nextStep.active = true
      send("RXP_STEP_ACTIVATED", nextStep, guide)
      wow.advance(1)
      deactivate(step) -- the engine clears active only now
      wow.advance(5)
      assert.are.same({ st(2), st(3) }, { events("step_show")[1].st, events("step_show")[2].st })
      assert.are.equal(2, #events("step_show"))
      assert.are.equal(1, #events("step_done"))
      assert.are.equal(0, #events("step_skip"))
      -- A real revisit later is a new visit.
      step.elements[1].completed = nil
      activate(step)
      assert.are.equal(3, #events("step_show"))
    end)

    it("dates a completion from the deactivation when the queued complete message comes later", function()
      load()
      local step = guide.steps[2]
      activate(step)
      wow.advance(10)
      step.completed = true -- set directly by a handler; elements stay unticked
      deactivate(step)
      wow.advance(1)
      send("RXP_STEP_COMPLETE", step, guide)
      wow.advance(10)
      local done = events("step_done")
      assert.are.equal(1, #done)
      assert.are.same({ 10, 10 }, { done[1].s, done[1].t })
      assert.are.equal(0, #events("step_skip"))
    end)

    it("calls a hand-ticked step manual and logs no distance without a world position in the same instance", function()
      load()
      local step = guide.steps[1]
      activate(step)
      s.wx, s.wy, s.instance = 130, 240, 1 -- another instance
      step.elements[1].skip = true -- the checkbox: skip only
      deactivate(step)
      local done = events("step_done")
      assert.are.equal(1, #done)
      assert.are.equal("manual", done[1].how)
      assert.is_nil(done[1].d)
      -- The accept was ticked, never accepted: the quest is absent.
      local absent = events("quest_absent")
      assert.are.equal(1, #absent)
      assert.are.same({ st(1), 99001, "done" }, { absent[1].st, absent[1].q, absent[1].how })
    end)

    it("marks an accept step done at the quest giver's frame (fo) and keeps the world position", function()
      load()
      local shown = false
      rawset(_G, "QuestFrame", { IsShown = function() return shown end })
      wow.track("QuestFrame")
      local step = guide.steps[1]
      activate(step)
      wow.advance(30)
      s.wx, s.wy, s.instance = 130.04, 240.06, 0
      shown = true
      wow.fire_event("QUEST_ACCEPTED", 99001)
      shown = false -- the frame closes on accept, before the queued completion
      step.elements[1].completed = true
      wow.advance(0.5)
      send("RXP_STEP_COMPLETE", step, guide)
      local done = events("step_done")[1]
      assert.is_true(done.fo)
      assert.are.same({ 130, 240.1, 50 }, { done.wx, done.wy, done.d })
    end)

    it("with fo, reports the position taken at the giver frame (A), not where the step closed (B)", function()
      load()
      local shown = false
      rawset(_G, "QuestFrame", { IsShown = function() return shown end })
      wow.track("QuestFrame")
      local step = guide.steps[1]
      activate(step)
      s.wx, s.wy, s.instance, s.zx, s.zy = 103, 204, 0, 0.401, 0.502 -- A: 5 yards from the target
      shown = true
      wow.fire_event("QUEST_ACCEPTED", 99001)
      shown = false
      s.wx, s.wy, s.zx, s.zy = 400, 600, 0.7, 0.8 -- B: mounted and rode off before the step closed
      wow.advance(8)
      step.elements[1].completed = true
      send("RXP_STEP_COMPLETE", step, guide)
      local done = events("step_done")[1]
      assert.is_true(done.fo)
      assert.are.same({ 5, 103, 204, 40.1, 50.2, 9001 }, { done.d, done.wx, done.wy, done.x, done.y, done.m })
      -- Without a contact the position is the one at the close.
      deactivate(step)
      step.elements[1].completed = nil
      wow.advance(20)
      activate(step)
      step.elements[1].completed = true
      send("RXP_STEP_COMPLETE", step, guide)
      local later = events("step_done")[2]
      assert.is_nil(later.fo)
      assert.are.same({ 400, 600, 70 }, { later.wx, later.wy, later.x })
    end)

    it("leaves fo out without a giver frame, after the contact window, and for other step kinds", function()
      load()
      local shown = false
      rawset(_G, "QuestFrame", { IsShown = function() return shown end })
      wow.track("QuestFrame")
      local accept, complete = guide.steps[1], guide.steps[2]
      activate(accept)
      wow.fire_event("QUEST_ACCEPTED", 99001) -- no frame shown: a shared or item quest
      accept.elements[1].completed = true
      send("RXP_STEP_COMPLETE", accept, guide)
      assert.is_nil(events("step_done")[1].fo)
      deactivate(accept)
      -- A contact older than the window does not count.
      accept.elements[1].completed = nil
      activate(accept)
      shown = true
      wow.fire_event("QUEST_ACCEPTED", 99001)
      shown = false
      wow.advance(11)
      accept.elements[1].completed = true
      send("RXP_STEP_COMPLETE", accept, guide)
      assert.is_nil(events("step_done")[2].fo)
      deactivate(accept)
      -- A complete step never carries fo, even right after a contact for its quest.
      activate(complete)
      shown = true
      wow.fire_event("QUEST_ACCEPTED", 99001)
      shown = false
      complete.elements[1].completed = true
      send("RXP_STEP_COMPLETE", complete, guide)
      assert.is_nil(events("step_done")[3].fo)
    end)
  end)

  describe("step_skip and quest_absent", function()
    it("logs a skip after the grace period, with the step the engine moved to", function()
      load()
      activate(guide.steps[1])
      wow.advance(20)
      deactivate(guide.steps[1])
      activate(guide.steps[3])
      wow.advance(2)
      assert.are.equal(0, #events("step_skip")) -- still in the grace period
      wow.advance(2)
      local skip = events("step_skip")
      assert.are.equal(1, #skip)
      assert.are.same({ st(1), 20, 3, 20 }, { skip[1].st, skip[1].s, skip[1].to, skip[1].t })
      assert.is_nil(skip[1].rs)
      local absent = events("quest_absent")
      assert.are.same({ 99001, 20, "skip" }, { absent[1].q, absent[1].s, absent[1].how })
    end)

    it("logs no quest_absent when the quest is in the log or already turned in", function()
      load()
      s.onQuest[99001] = true
      activate(guide.steps[1])
      deactivate(guide.steps[1])
      wow.advance(5)
      assert.are.equal(1, #events("step_skip"))
      assert.are.equal(0, #events("quest_absent"))
      s.onQuest[99001] = SECRET
      s.turnedIn[99001] = true
      guide.steps[1].elements[1].completed = nil
      activate(guide.steps[1])
      deactivate(guide.steps[1])
      wow.advance(5)
      assert.are.equal(0, #events("quest_absent"))
    end)

    it("keeps a step re-activated within the grace period as the same visit", function()
      load()
      guide.steps[4].active = true
      activate(guide.steps[2])
      deactivate(guide.steps[4]) -- a sticky step dropped for a moment
      wow.advance(1)
      guide.steps[4].active = true
      activate(guide.steps[3])
      wow.advance(10)
      assert.are.equal(0, #events("step_skip"))
      assert.are.equal(3, #events("step_show"))
    end)

    it("gives the reason \"guide\" when another guide was loaded", function()
      load()
      activate(guide.steps[1])
      local old = guide
      addon.currentGuide = make_guide("Test|Sub|10-20 Test")
      deactivate(old.steps[1])
      wow.advance(5)
      assert.are.equal("guide", events("step_skip")[1].rs)
    end)
  end)

  describe("/reload", function()
    it("does not log the step again, counts the seconds before and after, and flags the event", function()
      load()
      local step = guide.steps[2]
      activate(step)
      wow.advance(30)
      wow.fire_event("PLAYER_LOGOUT")
      local saved = rawget(_G, "WayfinderCharData")
      local account = rawget(_G, "WayfinderData")
      assert.are.same({ { st = st(2), sid = 5002, a = 30 } }, saved.fieldlogSteps.open)
      -- The new load: the guide is loaded after login and re-activates the step.
      load({ saved = { WayfinderCharData = saved, WayfinderData = account }, guideLoaded = false })
      assert.is_nil(rawget(_G, "WayfinderCharData").fieldlogSteps) -- consumed
      wow.advance(5)
      addon.currentGuide = guide
      step = guide.steps[2]
      activate(step)
      wow.advance(20)
      step.elements[1].completed = true
      send("RXP_STEP_COMPLETE", step, guide)
      assert.are.equal(1, #events("step_show"))
      local done = events("step_done")[1]
      assert.are.same({ 50, true }, { done.s, done.rl })
    end)

    it("logs the step again when the saved visit belongs to another guide version", function()
      load()
      activate(guide.steps[2])
      wow.fire_event("PLAYER_LOGOUT")
      local saved = rawget(_G, "WayfinderCharData")
      saved.fieldlogSteps.open[1].sid = 4999
      load({ saved = { WayfinderCharData = saved } })
      activate(guide.steps[2])
      assert.are.equal(2, #events("step_show"))
    end)

    it("pauses the clock while the module is off", function()
      load()
      activate(guide.steps[2])
      wow.advance(10)
      WF:SetEnabled("fieldlog", false)
      wow.advance(100)
      WF:SetEnabled("fieldlog", true)
      wow.advance(5)
      guide.steps[2].elements[1].completed = true
      deactivate(guide.steps[2])
      assert.are.equal(1, #events("step_show"))
      assert.are.same({ 15, true }, { events("step_done")[1].s, events("step_done")[1].rl })
    end)
  end)

  describe("travel and death", function()
    it("logs a flight from the engine's flight start to landing", function()
      load()
      send("RXP_FLIGHT_START", 11, 22, 90)
      wow.advance(10)
      s.onTaxi = true
      wow.fire_event("PLAYER_CONTROL_GAINED") -- still on the taxi: not a landing
      wow.advance(85)
      s.onTaxi = false
      wow.fire_event("PLAYER_CONTROL_GAINED")
      wow.fire_event("PLAYER_CONTROL_GAINED")
      local travel = events("travel")
      assert.are.equal(1, #travel)
      assert.are.same({ "flight", 11, 22, 95, 90 }, { travel[1].kd, travel[1].fr, travel[1].to, travel[1].s,
        travel[1].es })
      assert.is_nil(travel[1].uc)
    end)

    it("re-checks a landing while UnitOnTaxi still reads true, and dates the leg from the event", function()
      load()
      send("RXP_FLIGHT_START", 11, 22, 90)
      s.onTaxi = true
      wow.advance(80)
      wow.fire_event("PLAYER_CONTROL_GAINED")
      assert.are.equal(0, #events("travel"))
      s.onTaxi = false
      wow.advance(2)
      local travel = events("travel")
      assert.are.equal(1, #travel)
      assert.are.equal(80, travel[1].s)
      wow.fire_event("PLAYER_CONTROL_GAINED")
      assert.are.equal(1, #events("travel"))
    end)

    it("closes the leg unconfirmed when UnitOnTaxi is secret or missing", function()
      load()
      s.onTaxi = SECRET
      send("RXP_FLIGHT_START", 11, 22, 90)
      wow.advance(30)
      wow.fire_event("PLAYER_CONTROL_GAINED")
      rawset(_G, "UnitOnTaxi", nil)
      send("RXP_FLIGHT_START", 22, 11, nil)
      wow.advance(40)
      wow.fire_event("PLAYER_CONTROL_GAINED")
      local travel = events("travel")
      assert.are.same({ 30, true, 40, true }, { travel[1].s, travel[1].uc, travel[2].s, travel[2].uc })
    end)

    it("drops a flight with no landing at its limit, with a probe and no travel event", function()
      load()
      send("RXP_FLIGHT_START", 11, 22, 90)
      s.onTaxi = true
      wow.advance(10)
      wow.fire_event("PLAYER_CONTROL_GAINED") -- still flying; the re-checks run out
      wow.advance(400) -- past 2 x 90 + 120 s
      s.onTaxi = false
      wow.fire_event("PLAYER_CONTROL_GAINED") -- unrelated, much later
      assert.are.equal(0, #events("travel"))
      local probe = events("probe")
      assert.are.equal(1, #probe)
      assert.are.same({ "fieldlog.flight", "info" }, { probe[1].id, probe[1].st })
      -- Without an estimate the limit is the fixed ceiling.
      send("RXP_FLIGHT_START", 11, 22, nil)
      wow.advance(1199)
      wow.fire_event("PLAYER_CONTROL_GAINED")
      assert.are.equal(1, #events("travel"))
      send("RXP_FLIGHT_START", 11, 22, nil)
      wow.advance(1201)
      wow.fire_event("PLAYER_CONTROL_GAINED")
      assert.are.equal(1, #events("travel"))
    end)

    it("drops a flight at a loading screen and cancels its re-check when turned off", function()
      load()
      send("RXP_FLIGHT_START", 11, 22, 90)
      wow.fire_event("PLAYER_ENTERING_WORLD")
      wow.fire_event("PLAYER_CONTROL_GAINED")
      assert.are.equal(0, #events("travel"))
      assert.are.equal(1, #events("probe"))
      send("RXP_FLIGHT_START", 11, 22, 90)
      s.onTaxi = true
      wow.fire_event("PLAYER_CONTROL_GAINED")
      WF:SetEnabled("fieldlog", false)
      s.onTaxi = false
      wow.advance(10)
      WF:SetEnabled("fieldlog", true)
      assert.are.equal(0, #events("travel"))
    end)

    it("logs a hearth when the engine completes a hearth element, with the bind location", function()
      load()
      guide.steps[4].active = true
      activate(guide.steps[2])
      send("RXP_OBJECTIVE_COMPLETE", guide.steps[2].elements[1], guide) -- not a hearth
      send("RXP_OBJECTIVE_COMPLETE", guide.steps[4].elements[1], guide)
      s.bind = SECRET
      send("RXP_OBJECTIVE_COMPLETE", guide.steps[4].elements[1], guide)
      local travel = events("travel")
      assert.are.equal(2, #travel)
      assert.are.same({ "hearth", "Test Inn", st(4) }, { travel[1].kd, travel[1].to, travel[1].st })
      assert.is_nil(travel[2].to)
    end)

    it("logs a death with the step the engine last activated", function()
      load()
      guide.steps[4].active = true
      activate(guide.steps[3])
      wow.fire_event("PLAYER_DEAD")
      assert.are.equal(st(3), events("death")[1].st)
      guide.steps[3].elements[1].completed = true
      deactivate(guide.steps[3])
      wow.fire_event("PLAYER_DEAD")
      assert.is_nil(events("death")[2].st)
    end)
  end)
end)
