-- Specs for Modules/Recorder.lua: the route recorder. The engine is
-- simulated by a fake addon whose RegisterMessage wrapper behaves like
-- RXPGuides.lua:71-87; the client by stubs. All IDs, names and coordinates
-- are fixtures, not game data.

local wow = require("wow-api")
local loader = require("support.addon_loader")

local FILES = { "Modules/Core.lua", "Modules/EventWriter.lua", "Modules/RewardHook.lua", "Modules/FieldLog.lua",
  "Modules/Recorder.lua" }
local SECRET = setmetatable({}, { __tostring = function() return "<secret>" end })
-- Fixture GUIDs: the server (3rd) and spawn (5th, 7th) segments must never be kept.
local NPC_GUID = "Creature-0-3131-0-4242-90001-00000ABCDE"
local OBJECT_GUID = "GameObject-0-3131-0-4242-90002-00000ABCDE"
local PLAYER_GUID = "Player-3131-0ABCDEF0"

describe("Modules/Recorder.lua", function()
  local addon, WF, Recorder, s, listeners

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

  local function shown(value)
    return { IsShown = function() return value end }
  end

  local function client_api()
    return {
      UnitLevel = function() return s.level end,
      UnitXP = function() return s.xp end,
      UnitXPMax = function() return s.xpMax end,
      UnitClass = function() return "Warrior", "WARRIOR", 1 end,
      UnitRace = function() return "Troll", "Troll", 8 end,
      UnitFactionGroup = function() return "Horde", "Horde" end,
      UnitName = function(unit) return unit == "npc" and s.npcName or "PlayerName" end,
      GetRealmName = function() return "RealmName" end,
      UnitGUID = function(unit) return unit == "npc" and s.npcGuid or PLAYER_GUID end,
      GetBuildInfo = function() return "1.60.1", "99999", "Nov 1 2026", 16001 end,
      GetZoneText = function() return s.zone end,
      GetSubZoneText = function() return s.subzone end,
      IsInInstance = function() return s.inInstance, s.inInstance and "party" or "none" end,
      GetBindLocation = function() return s.bind end,
      UnitOnTaxi = function() return s.onTaxi end,
      GetQuestID = function() return s.rewardQuest end,
      GetNumQuestChoices = function() return #s.choices end,
      GetNumQuestRewards = function() return #s.rewards end,
      GetQuestItemLink = function(kind, i)
        local id = (kind == "choice" and s.choices or s.rewards)[i]
        return id and ("|cffffffff|Hitem:%d::::::::5:::::::|h[Fixture]|h|r"):format(id) or nil
      end,
      GetQuestReward = function() end,
      time = function() return 1800000000 end,
      C_Map = { GetBestMapForUnit = function() return s.map end },
      C_QuestLog = {
        GetNumQuestLogEntries = function() return #s.log end,
        GetInfo = function(i) return s.log[i] end,
        GetLogIndexForQuestID = function(id)
          for i, info in ipairs(s.log) do
            if info.questID == id then return i end
          end
          return nil
        end,
        GetTitleForQuestID = function(id) return s.titles[id] end,
        GetQuestObjectives = function(id) return s.objectives[id] end,
      },
      issecretvalue = function(value) return value == SECRET end,
      LibStub = function(name)
        if name ~= "HereBeDragons-2.0" then return nil end
        return {
          GetPlayerWorldPosition = function() return s.wx, s.wy, s.instance end,
          GetPlayerZonePosition = function() return s.zx, s.zy, s.map end,
        }
      end,
      QuestFrame = shown(false),
      GossipFrame = shown(false),
    }
  end

  local function load(options)
    options = options or {}
    s = { level = 5, xp = 100, xpMax = 1000, map = 9001, zx = 0.4, zy = 0.5, wx = -100.04, wy = 200.06,
      instance = 1, zone = "Test Zone", subzone = "Test Camp", inInstance = false, bind = "Test Inn",
      onTaxi = false, npcGuid = NPC_GUID, npcName = "Fixture Giver", log = {}, titles = {}, objectives = {},
      choices = {}, rewards = {} }
    wow.install(client_api())
    if options.release then wow.set_metadata({ Version = "1.0.0" }) end
    addon = loader.load(FILES, fake_addon(), wow)
    WF = addon.WF
    Recorder = WF.Recorder
    for name, value in pairs(options.saved or {}) do rawset(_G, name, value) end
    WF:Initialize()
    if options.toggles then
      for id, on in pairs(options.toggles) do WF.db.toggles[id] = on end
    end
    WF:Start()
  end

  local function slash(text) return WF:HandleSlash(text) end

  local function events(kind)
    local out = {}
    local stream = Recorder.GetStream()
    for _, event in ipairs(stream and stream:Events() or {}) do
      if kind == nil or event.k == kind then out[#out + 1] = event end
    end
    return out
  end

  local function quest(id, title, objectives)
    s.log[#s.log + 1] = { questID = id, title = title, level = 6, isHeader = false }
    s.objectives[id] = objectives
  end

  local function recorder_frames()
    local n = 0
    for _, frame in ipairs(wow.frames()) do
      if frame._events.QUEST_LOG_UPDATE then n = n + 1 end
    end
    return n
  end

  before_each(function() wow.install() end)
  after_each(function() wow.uninstall() end)

  describe("off and idle", function()
    it("is off by default in development and release builds: no frames, events, messages or timers", function()
      for _, release in ipairs({ false, true }) do
        load({ release = release, toggles = { fieldlog = false } })
        assert.is_false(WF:IsEnabled("recorder"))
        assert.are.equal(0, #wow.frames())
        assert.are.equal(0, wow.registered_count())
        assert.are.equal(0, listener_count())
        assert.are.equal(0, wow.pending_timers())
        assert.is_nil(_G.WayfinderCharData.recorder)
      end
    end)

    it("on but not recording: only the /wf record command, no frames, events, messages or timers", function()
      load({ toggles = { fieldlog = false, recorder = true } })
      assert.is_true(WF:IsEnabled("recorder"))
      assert.are.equal(0, #wow.frames())
      assert.are.equal(0, listener_count())
      assert.are.equal(0, wow.pending_timers())
      assert.is_true(slash("record status"))
      assert.is_true(wow.chat_contains("recorder: stopped; 0 of 30000 events"))
    end)

    it("says it is off when the module is off", function()
      load({ toggles = { fieldlog = false } })
      assert.is_true(slash("record on"))
      assert.is_true(wow.chat_contains("Recorder is off"))
      assert.are.equal(0, #wow.frames())
    end)

    it("creates no globals", function()
      local before = loader.global_keys()
      load({ toggles = { fieldlog = false, recorder = true } })
      slash("record on")
      slash("record off")
      local added = loader.new_globals(before, loader.global_keys())
      for _, name in ipairs(added) do
        assert.is_true(name == "WayfinderData" or name == "WayfinderCharData" or client_api()[name] ~= nil
          or name == "issecretvalue", "unexpected global " .. name)
      end
    end)
  end)

  describe("recording", function()
    before_each(function()
      load({ toggles = { fieldlog = false, recorder = true } })
    end)

    it("starts with rec_start (no name or realm) and registers no combat events", function()
      slash("record on")
      assert.is_true(Recorder.IsRecording())
      local start = events("rec_start")[1]
      assert.are.equal("WARRIOR", start.cl)
      assert.are.equal("Troll", start.r)
      assert.are.equal("Horde", start.f)
      assert.are.equal("99999", start.b)
      assert.are.equal(1800000000, start.ep)
      assert.are.equal("Test Zone", start.zn)
      assert.are.equal(-100, start.wx)
      assert.are.equal(200.1, start.wy)
      assert.are.equal(1, start.wi)
      assert.are.equal(0, start.xt)
      for _, event in ipairs(events()) do
        for _, value in pairs(event) do
          assert.are_not.equal("PlayerName", value)
          assert.are_not.equal("RealmName", value)
        end
      end
      assert.are.equal(1, recorder_frames())
      -- PLAYER_REGEN_* are the combat-time option's (G2) and nothing else.
      local combatEvents = {}
      for _, event in ipairs(Recorder.COMBAT_EVENTS) do combatEvents[event] = true end
      for event in pairs(wow.frames()[1]._events) do
        if combatEvents[event] then event = "" end
        assert.is_nil(event:find("REGEN", 1, true), event)
        assert.is_nil(event:find("COMBAT", 1, true), event)
        assert.is_nil(event:find("AURA", 1, true), event)
        assert.is_nil(event:find("TARGET", 1, true), event)
        assert.is_nil(event:find("CHAT", 1, true), event)
        assert.is_nil(event:find("SPELLCAST", 1, true), event)
      end
      assert.are.equal(3, listener_count())
    end)

    it("stops: rec_stop, nothing left registered, the sampler cancelled", function()
      slash("record on")
      assert.are.equal(1, wow.active_tickers())
      slash("record off")
      assert.is_false(Recorder.IsRecording())
      assert.are.equal("player", events("rec_stop")[1].why)
      assert.are.equal(0, wow.registered_count())
      assert.are.equal(0, listener_count())
      assert.are.equal(0, wow.active_tickers())
      wow.advance(5)
      assert.are.equal(3, #events()) -- rec_start, the first path sample, rec_stop
    end)

    it("turning the module off stops the recording and does not resume it", function()
      slash("record on")
      WF:SetEnabled("recorder", false)
      assert.are.equal("off", _G.WayfinderCharData.recorder.events[3].why)
      assert.are.equal(0, wow.registered_count())
      assert.are.equal(0, wow.active_tickers())
      assert.is_nil(_G.WayfinderCharData.recorder.rec)
    end)

    it("resumes after logout or /reload with rs = true", function()
      slash("record on")
      wow.fire_event("PLAYER_LOGOUT")
      assert.are.equal("logout", events("rec_stop")[1].why)
      local saved = wow.write_saved_variables({ "WayfinderData", "WayfinderCharData" })
      wow.uninstall()
      wow.install()
      load({ saved = saved })
      assert.is_true(Recorder.IsRecording())
      local starts = events("rec_start")
      assert.are.equal(2, #starts)
      assert.is_true(starts[2].rs)
    end)

    local function resume()
      slash("record on")
      wow.fire_event("PLAYER_LOGOUT")
      local saved = wow.write_saved_variables({ "WayfinderData", "WayfinderCharData" })
      wow.uninstall()
      wow.install()
      load({ saved = saved })
      assert.is_true(Recorder.IsRecording())
    end

    it("resumed: the quest baseline waits for PLAYER_ENTERING_WORLD and a filled quest log", function()
      resume()
      -- At login the row is there but its counts are not filled in yet.
      quest(70001, "Fixture Quest", { { type = "item", text = "b", numFulfilled = 0, numRequired = 4,
        finished = false } })
      wow.fire_event("QUEST_LOG_UPDATE")
      wow.advance(1)
      s.objectives[70001][1].numFulfilled = 3
      wow.fire_event("PLAYER_ENTERING_WORLD")
      wow.fire_event("QUEST_LOG_UPDATE")
      wow.advance(1)
      assert.are.equal(0, #events("quest_progress"))
      s.objectives[70001][1].numFulfilled = 4
      wow.fire_event("QUEST_LOG_UPDATE")
      wow.advance(1)
      local progress = events("quest_progress")
      assert.are.equal(1, #progress)
      assert.are.equal(4, progress[1].f)
    end)

    it("resumed: without PLAYER_ENTERING_WORLD the baseline is taken after a bounded wait", function()
      resume()
      quest(70001, "Fixture Quest", { { type = "item", text = "b", numFulfilled = 3, numRequired = 4,
        finished = false } })
      wow.advance(19)
      wow.fire_event("QUEST_LOG_UPDATE") -- the world is not known yet: no baseline, no diff
      wow.advance(1)
      assert.are.equal(0, #events("quest_progress"))
      wow.advance(1) -- the fallback baseline
      s.objectives[70001][1].numFulfilled = 4
      wow.fire_event("QUEST_LOG_UPDATE")
      wow.advance(1)
      local progress = events("quest_progress")
      assert.are.equal(1, #progress)
      assert.are.equal(4, progress[1].f)
    end)

    it("quest_accept: title, level, giver creature ID and name while a giver frame is shown", function()
      slash("record on")
      quest(70001, "Fixture Quest", { { type = "monster", text = "Fixture slain: 0/4", numFulfilled = 0,
        numRequired = 4, finished = false } })
      _G.QuestFrame._shown = true
      _G.QuestFrame.IsShown = function() return true end
      wow.fire_event("QUEST_ACCEPTED", 70001)
      local accept = events("quest_accept")[1]
      assert.are.equal(70001, accept.q)
      assert.are.equal("Fixture Quest", accept.tl)
      assert.are.equal(6, accept.ql)
      assert.are.equal(90001, accept.c)
      assert.are.equal("Fixture Giver", accept.nm)
      assert.are.equal(-100, accept.wx)
    end)

    it("quest_accept: an object giver keeps only its object ID", function()
      slash("record on")
      s.npcGuid = OBJECT_GUID
      _G.GossipFrame.IsShown = function() return true end
      wow.fire_event("QUEST_ACCEPTED", 70002)
      local accept = events("quest_accept")[1]
      assert.are.equal(90002, accept.o)
      assert.is_nil(accept.c)
      for _, value in pairs(accept) do
        assert.is_nil(tostring(value):find("3131", 1, true))
        assert.is_nil(tostring(value):find("ABCDE", 1, true))
      end
    end)

    it("quest_accept: no giver without a giver frame, for a player, or for a secret GUID", function()
      slash("record on")
      wow.fire_event("QUEST_ACCEPTED", 70003)
      _G.QuestFrame.IsShown = function() return true end
      s.npcGuid = PLAYER_GUID
      s.npcName = "OtherPlayer"
      wow.fire_event("QUEST_ACCEPTED", 70004)
      s.npcGuid = SECRET
      wow.fire_event("QUEST_ACCEPTED", 70005)
      for _, accept in ipairs(events("quest_accept")) do
        assert.is_nil(accept.c)
        assert.is_nil(accept.o)
        assert.is_nil(accept.nm)
      end
      assert.are.equal(3, #events("quest_accept"))
    end)

    it("quest_progress: one event per changed objective, coalesced to one diff per second", function()
      quest(70001, "Fixture Quest", {
        { type = "monster", text = "a", numFulfilled = 0, numRequired = 4, finished = false },
        { type = "item", text = "b", numFulfilled = 0, numRequired = 2, finished = false },
      })
      slash("record on")
      local objs = s.objectives[70001]
      for i = 1, 3 do
        objs[1].numFulfilled = i
        wow.fire_event("QUEST_LOG_UPDATE")
        wow.advance(0.2)
      end
      assert.are.equal(0, #events("quest_progress"))
      wow.advance(1)
      local progress = events("quest_progress")
      assert.are.equal(1, #progress)
      assert.are.same({ 70001, 1, "monster", 3, 4, "a" },
        { progress[1].q, progress[1].o, progress[1].ty, progress[1].f, progress[1].r, progress[1].tx })
      assert.is_number(progress[1].xt)
      wow.fire_event("QUEST_LOG_UPDATE")
      wow.advance(1.5)
      assert.are.equal(1, #events("quest_progress"))
    end)

    it("quest_complete_ready once every objective is finished; a new quest counts from zero", function()
      slash("record on")
      quest(70001, "Fixture Quest", { { type = "item", text = "b", numFulfilled = 2, numRequired = 2,
        finished = true } })
      wow.fire_event("QUEST_ACCEPTED", 70001)
      wow.fire_event("QUEST_LOG_UPDATE")
      wow.advance(1)
      assert.are.equal(1, #events("quest_progress"))
      assert.are.equal(70001, events("quest_complete_ready")[1].q)
      wow.fire_event("QUEST_LOG_UPDATE")
      wow.advance(1)
      assert.are.equal(1, #events("quest_complete_ready"))
    end)

    it("quests already in the log at the start are a baseline, and secret counts are skipped", function()
      quest(70001, "Fixture Quest", { { type = "item", text = "b", numFulfilled = 2, numRequired = 2,
        finished = true } })
      slash("record on")
      s.objectives[70001][1].numFulfilled = SECRET
      wow.fire_event("QUEST_LOG_UPDATE")
      wow.advance(1)
      assert.are.equal(0, #events("quest_progress"))
      assert.are.equal(0, #events("quest_complete_ready"))
    end)

    it("quest_turnin: xp, money, the NPC and rewards seen at QUEST_COMPLETE, and the engine's choice", function()
      slash("record on")
      s.rewardQuest, s.choices, s.rewards = 70001, { 80001, 80002 }, { 80003 }
      _G.QuestFrame.IsShown = function() return true end
      wow.fire_event("QUEST_COMPLETE")
      send("RXP_QUEST_TURNIN", 70001, 2, 2)
      _G.QuestFrame.IsShown = function() return false end
      wow.fire_event("QUEST_TURNED_IN", 70001, 450, 120)
      local turnin = events("quest_turnin")[1]
      assert.are.same({ 70001, 450, 120, 90001, "Fixture Giver" },
        { turnin.q, turnin.xp, turnin.mo, turnin.c, turnin.nm })
      assert.are.same({ 80001, 80002 }, turnin.ro)
      assert.are.same({ 80003 }, turnin.rf)
      assert.are.equal(2, turnin.ch)
      assert.are.equal(80002, turnin.ci)
    end)

    it("quest_turnin: no choice when GetQuestReward was not seen", function()
      slash("record on")
      s.rewardQuest, s.choices = 70001, { 80001, 80002 }
      wow.fire_event("QUEST_COMPLETE")
      wow.fire_event("QUEST_TURNED_IN", 70001, 450, 0)
      local turnin = events("quest_turnin")[1]
      assert.is_nil(turnin.ch)
      assert.is_nil(turnin.c)
      assert.are.same({ 80001, 80002 }, turnin.ro)
    end)

    it("quest_turnin: a choice picked by hand comes from the GetQuestReward post-hook", function()
      slash("record on")
      s.rewardQuest, s.choices = 70001, { 80001, 80002, 80003 }
      wow.fire_event("QUEST_COMPLETE")
      _G.GetQuestReward(3)
      wow.fire_event("QUEST_TURNED_IN", 70001, 450, 0)
      local turnin = events("quest_turnin")[1]
      assert.are.same({ 3, 80003 }, { turnin.ch, turnin.ci })
    end)

    it("quest_turnin: the hook's record wins over the engine's message for the same quest", function()
      slash("record on")
      s.rewardQuest, s.choices = 70001, { 80001, 80002 }
      wow.fire_event("QUEST_COMPLETE")
      _G.GetQuestReward(2)
      send("RXP_QUEST_TURNIN", 70001, 2, 1)
      wow.fire_event("QUEST_TURNED_IN", 70001, 450, 0)
      assert.are.same({ 2, 80002 }, { events("quest_turnin")[1].ch, events("quest_turnin")[1].ci })
    end)

    it("quest_turnin: no choice from the hook when the quest offered one item or none", function()
      slash("record on")
      s.rewardQuest, s.choices = 70001, { 80001 }
      _G.GetQuestReward(1)
      wow.fire_event("QUEST_TURNED_IN", 70001, 450, 0)
      assert.is_nil(events("quest_turnin")[1].ch)
    end)

    it("the reward hook does nothing while not recording", function()
      slash("record on")
      slash("record off")
      local reads = 0
      rawset(_G, "GetQuestID", function() reads = reads + 1 return 70001 end)
      _G.GetQuestReward(1)
      assert.are.equal(0, reads)
      assert.are.same({ "GetQuestReward" }, wow.hooks())
    end)

    it("combat: one event at the end with seconds and start, only while recording", function()
      wow.set_combat(true)
      wow.set_combat(false)
      slash("record on")
      wow.advance(10)
      wow.set_combat(true)
      wow.advance(7.25)
      wow.set_combat(false)
      local list = events("combat")
      assert.are.equal(1, #list)
      assert.are.same({ 7.3, 10, 17.3 }, { list[1].s, list[1].cs, list[1].t })
      assert.is_nil(list[1].ct)
      assert.is_number(list[1].xt)
      slash("record off")
      wow.set_combat(true)
      wow.set_combat(false)
      assert.are.equal(1, #events("combat"))
    end)

    it("combat: a pull open at logout is written cut (ct) before rec_stop; other stops drop it", function()
      slash("record on")
      wow.set_combat(true)
      wow.advance(4)
      wow.fire_event("PLAYER_LOGOUT")
      local all = events()
      assert.are.same({ "combat", "rec_stop" }, { all[#all - 1].k, all[#all].k })
      assert.are.same({ 4, true }, { all[#all - 1].s, all[#all - 1].ct })
      wow.set_combat(false)
      slash("record clear")
      slash("record on")
      wow.set_combat(true)
      slash("record off")
      assert.are.equal(0, #events("combat"))
    end)

    it("combat: the option off registers no combat events; switching it applies while recording", function()
      local function regen()
        return wow.registered_count("PLAYER_REGEN_DISABLED") + wow.registered_count("PLAYER_REGEN_ENABLED")
      end
      WF:SetOption("recorderCombat", false)
      slash("record on")
      assert.are.equal(0, regen())
      wow.set_combat(true)
      wow.set_combat(false)
      assert.are.equal(0, #events("combat"))
      WF:SetOption("recorderCombat", true)
      assert.are.equal(2, regen())
      WF:SetOption("recorderCombat", false)
      assert.are.equal(0, regen())
      slash("record off")
      WF:SetOption("recorderCombat", true) -- not recording: still nothing registered
      assert.are.equal(0, regen())
    end)

    it("Mark: writes a mark with the note's fields while recording, false otherwise", function()
      assert.is_false(Recorder.Mark({ tx = "x" }))
      slash("record on")
      local n = Recorder.Mark({ tx = ("y"):rep(400), tg = "bug", st = "K#2", sid = 5002, c = 90001 })
      local mark = events("mark")[1]
      assert.are.equal(n, mark.n)
      assert.are.same({ 300, "bug", "K#2", 5002, 90001 }, { #mark.tx, mark.tg, mark.st, mark.sid, mark.c })
      assert.are.equal(-100, mark.wx)
    end)

    it("level, zone (deduplicated), death, bind, mark", function()
      slash("record on")
      wow.fire_event("PLAYER_LEVEL_UP", 6)
      assert.are.equal(6, events("level")[1].nl)
      wow.fire_event("ZONE_CHANGED")
      assert.are.equal(0, #events("zone"))
      s.subzone = "Other Camp"
      wow.fire_event("ZONE_CHANGED")
      wow.fire_event("ZONE_CHANGED_INDOORS")
      local zones = events("zone")
      assert.are.equal(1, #zones)
      assert.are.equal("Other Camp", zones[1].sz)
      wow.fire_event("PLAYER_DEAD")
      assert.are.equal(1, #events("death"))
      s.bind = "Other Inn"
      wow.fire_event("HEARTHSTONE_BOUND")
      assert.are.equal("Other Inn", events("bind")[1].to)
      slash("record mark  boss camp here ")
      assert.are.equal("boss camp here", events("mark")[1].tx)
    end)

    it("xt counts experience across a level-up", function()
      slash("record on")
      s.xp = 900
      wow.fire_event("PLAYER_XP_UPDATE", "player")
      s.xp, s.xpMax = 50, 1200
      wow.fire_event("PLAYER_XP_UPDATE", "player")
      wow.fire_event("PLAYER_LEVEL_UP", 6)
      assert.are.equal(800 + 100 + 50, events("level")[1].xt)
    end)

    it("flight: nodes, names from the engine's table, seconds and the start position", function()
      _G.RXPCData = { flightPaths = { [501] = "Fixture Field, Test Zone", [502] = "Fixture Port" } }
      wow.track("RXPCData")
      slash("record on")
      send("RXP_FLIGHT_START", 501, 502, 60)
      s.wx, s.wy = -900, 900
      s.onTaxi = true
      wow.advance(30)
      wow.fire_event("PLAYER_CONTROL_GAINED")
      wow.advance(20)
      assert.are.equal(0, #events("flight"))
      s.onTaxi = false
      wow.fire_event("PLAYER_CONTROL_GAINED")
      local leg = events("flight")[1]
      assert.are.same({ 501, 502, "Fixture Field, Test Zone", "Fixture Port", 50, 60, -100, 200.1, 1, 9001, -900 },
        { leg.fr, leg.to, leg.frn, leg.ton, leg.s, leg.es, leg.sx, leg.sy, leg.si, leg.sm, leg.wx })
      assert.is_nil(leg.uc)
      assert.are.equal(0, #events("p") - 1) -- only the first sample: none while flying
    end)

    it("flight: UnitOnTaxi still true on the landing frame is re-checked, and the leg ends at the event", function()
      slash("record on")
      send("RXP_FLIGHT_START", 501, 502, 60)
      s.onTaxi = true
      wow.advance(55)
      wow.fire_event("PLAYER_CONTROL_GAINED") -- the landing; UnitOnTaxi lags one frame
      assert.are.equal(0, #events("flight"))
      s.onTaxi = false
      wow.advance(1)
      local legs = events("flight")
      assert.are.equal(1, #legs)
      assert.are.equal(55, legs[1].s)
      assert.are.equal(55, legs[1].t)
      wow.advance(10)
      wow.fire_event("PLAYER_CONTROL_GAINED")
      assert.are.equal(1, #events("flight"))
    end)

    it("flight: UnitOnTaxi missing or secret closes the leg at control gained, marked unconfirmed", function()
      slash("record on")
      send("RXP_FLIGHT_START", 501, 502, 60)
      s.onTaxi = SECRET
      wow.advance(40)
      wow.fire_event("PLAYER_CONTROL_GAINED")
      local leg = events("flight")[1]
      assert.are.same({ 40, true }, { leg.s, leg.uc })
    end)

    it("flight: no landing seen -> dropped at its limit without a leg; samples resume when off the taxi", function()
      slash("record on")
      send("RXP_FLIGHT_START", 501, 502, 60)
      s.onTaxi = true
      s.wx = s.wx + 100
      wow.advance(30)
      assert.are.equal(1, #events("p"))
      s.onTaxi = false -- landed; PLAYER_CONTROL_GAINED never came
      wow.advance(2)
      assert.are.equal(2, #events("p"))
      s.onTaxi = SECRET -- unreadable: the stuck flight still holds samples back...
      s.wx = s.wx + 100
      wow.advance(200)
      assert.are.equal(2, #events("p"))
      -- ...until its limit (2 x 60 + 120 s) passes.
      wow.advance(60)
      assert.are.equal(3, #events("p"))
      wow.fire_event("PLAYER_CONTROL_GAINED") -- unrelated, much later
      assert.are.equal(0, #events("flight"))
    end)

    it("flight: a loading screen clears it, and stopping cancels a pending re-check", function()
      slash("record on")
      send("RXP_FLIGHT_START", 501, 502, 60)
      wow.fire_event("PLAYER_ENTERING_WORLD")
      wow.fire_event("PLAYER_CONTROL_GAINED")
      assert.are.equal(0, #events("flight"))
      send("RXP_FLIGHT_START", 501, 502, 60)
      s.onTaxi = true
      wow.fire_event("PLAYER_CONTROL_GAINED")
      slash("record off")
      s.onTaxi = false
      wow.advance(10)
      assert.are.equal(0, #events("flight"))
    end)

    it("quests under a collapsed header keep their counts and are not logged again when shown", function()
      quest(70001, "Fixture Quest", { { type = "monster", text = "a", numFulfilled = 1, numRequired = 4,
        finished = false } })
      quest(70002, "Other Quest", { { type = "item", text = "b", numFulfilled = 0, numRequired = 2,
        finished = false } })
      slash("record on")
      local hidden = table.remove(s.log, 1) -- 70001's header is collapsed
      wow.fire_event("QUEST_LOG_UPDATE")
      wow.advance(1)
      assert.are.equal(0, #events("quest_progress"))
      table.insert(s.log, 1, hidden) -- expanded again, nothing changed
      wow.fire_event("QUEST_LOG_UPDATE")
      wow.advance(1)
      assert.are.equal(0, #events("quest_progress"))
      -- Progress made while hidden is read by quest ID when the client says it is still on the quest.
      table.remove(s.log, 1)
      rawset(_G.C_QuestLog, "IsOnQuest", function(id) return id == 70001 end)
      s.objectives[70001][1].numFulfilled = 2
      wow.fire_event("QUEST_LOG_UPDATE")
      wow.advance(1)
      local progress = events("quest_progress")
      assert.are.equal(1, #progress)
      assert.are.same({ 70001, 2 }, { progress[1].q, progress[1].f })
      table.insert(s.log, 1, hidden)
      wow.fire_event("QUEST_LOG_UPDATE")
      wow.advance(1)
      assert.are.equal(1, #events("quest_progress"))
    end)

    it("a quest is forgotten only on QUEST_REMOVED or a turn-in; accepted again, it counts from zero", function()
      quest(70001, "Fixture Quest", { { type = "item", text = "b", numFulfilled = 1, numRequired = 2,
        finished = false } })
      slash("record on")
      wow.fire_event("QUEST_REMOVED", 70001)
      wow.fire_event("QUEST_ACCEPTED", 70001)
      wow.fire_event("QUEST_LOG_UPDATE")
      wow.advance(1)
      local progress = events("quest_progress")
      assert.are.equal(1, #progress)
      assert.are.same({ 70001, 1 }, { progress[1].q, progress[1].f })
    end)

    it("hearth: from the engine's .hs objective message only", function()
      slash("record on")
      send("RXP_OBJECTIVE_COMPLETE", { tag = "accept" })
      send("RXP_OBJECTIVE_COMPLETE", { tag = "hs" })
      local hearth = events("hearth")
      assert.are.equal(1, #hearth)
      assert.are.equal("Test Inn", hearth[1].to)
    end)

    it("leaves world coordinates out inside instances and when secret", function()
      s.inInstance = true
      slash("record on")
      local start = events("rec_start")[1]
      assert.is_nil(start.wx)
      assert.is_nil(start.wi)
      s.inInstance = false
      s.wx = SECRET
      wow.fire_event("PLAYER_DEAD")
      assert.is_nil(events("death")[1].wx)
    end)
  end)

  describe("path sampler", function()
    before_each(function()
      load({ toggles = { fieldlog = false, recorder = true } })
    end)

    it("writes p only after the player moved more than the threshold", function()
      slash("record on")
      assert.are.equal(1, #events("p"))
      s.wx = s.wx + 10
      wow.advance(2)
      assert.are.equal(1, #events("p"))
      s.wx = s.wx + 10
      wow.advance(2)
      local p = events("p")
      assert.are.equal(2, #p)
      assert.are.equal(-80, p[2].wx)
      assert.is_nil(p[2].xt)
      wow.advance(10)
      assert.are.equal(2, #events("p"))
    end)

    it("follows every and move, writes nothing in instances, and stops with the recording", function()
      slash("record every 5")
      slash("record move 50")
      slash("record on")
      s.wx = s.wx + 60
      wow.advance(4)
      assert.are.equal(1, #events("p"))
      wow.advance(1)
      assert.are.equal(2, #events("p"))
      s.inInstance = true
      s.wx = s.wx + 500
      wow.advance(5)
      assert.are.equal(2, #events("p"))
      slash("record off")
      s.inInstance = false
      wow.advance(30)
      assert.are.equal(2, #events("p"))
      assert.are.equal(0, wow.pending_timers())
    end)

    it("a change of instance counts as movement", function()
      slash("record on")
      s.instance = 0
      wow.advance(2)
      assert.are.equal(2, #events("p"))
    end)
  end)

  describe("stop at the cap", function()
    it("stops, keeps the beginning, says so once, and status shows it", function()
      load({ toggles = { fieldlog = false, recorder = true } })
      Recorder.GetStream():SetCap(1000)
      slash("record on")
      for _ = 1, 1200 do wow.fire_event("PLAYER_DEAD") end
      assert.is_false(Recorder.IsRecording())
      local all = events()
      assert.are.equal(1000, #all)
      assert.are.equal("rec_start", all[1].k)
      assert.are.equal(0, wow.registered_count())
      assert.are.equal(0, wow.active_tickers())
      local lines = 0
      for _, line in ipairs(wow.chat()) do
        if line:find("recording is full", 1, true) then lines = lines + 1 end
      end
      assert.are.equal(1, lines)
      slash("record status")
      assert.is_true(wow.chat_contains("recorder: full (stopped); 1000 of 1000 events"))
      slash("record on")
      assert.is_false(Recorder.IsRecording())
      slash("record clear")
      assert.are.equal(0, #events())
      slash("record on")
      assert.is_true(Recorder.IsRecording())
    end)

    it("a full recording is not resumed after /reload", function()
      load({ toggles = { fieldlog = false, recorder = true } })
      Recorder.GetStream():SetCap(1000)
      slash("record on")
      for _ = 1, 1000 do wow.fire_event("PLAYER_DEAD") end
      local saved = wow.write_saved_variables({ "WayfinderData", "WayfinderCharData" })
      wow.uninstall()
      wow.install()
      load({ saved = saved })
      assert.is_false(Recorder.IsRecording())
      assert.are.equal(0, recorder_frames())
    end)
  end)
end)
