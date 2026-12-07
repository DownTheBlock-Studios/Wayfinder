-- Specs for Modules/EventWriter.lua: the shared event writer (streams,
-- overflow policies, stamping, repair, helpers). All values are made-up
-- fixtures.

local wow = require("wow-api")
local loader = require("support.addon_loader")

local FILES = { "Modules/Core.lua", "Modules/EventWriter.lua" }

-- A value the stub's issecretvalue reports as secret.
local SECRET = setmetatable({}, { __tostring = function() return "<secret>" end })

describe("Modules/EventWriter.lua", function()
  local addon, WF, EW, s

  local function client_api()
    return {
      UnitLevel = function() return s.level end,
      C_Map = { GetBestMapForUnit = function() return s.map end },
      issecretvalue = function(value) return value == SECRET end,
    }
  end

  local function load(saved)
    s = { level = 7, map = 9001 }
    wow.install(client_api())
    addon = loader.load(FILES, {}, wow)
    WF = addon.WF
    EW = WF.EventWriter
    for name, value in pairs(saved or {}) do rawset(_G, name, value) end
    WF:Initialize()
  end

  before_each(function() wow.install() end)
  after_each(function() wow.uninstall() end)

  it("creates no frames, registers no events and leaks no globals", function()
    wow.install(client_api())
    local before = loader.global_keys()
    load()
    local stream = EW.Open("test", { version = 1 })
    stream:Write("a", {})
    assert.are.equal(0, #wow.frames())
    assert.are.equal(0, wow.registered_count())
    local added = {}
    for _, key in ipairs(loader.new_globals(before, loader.global_keys())) do
      if not client_api()[key] then added[#added + 1] = key end
    end
    assert.are.same({ "WayfinderCharData", "WayfinderData" }, added)
  end)

  it("returns nil before the saved variables are loaded and checks its arguments", function()
    wow.install(client_api())
    addon = loader.load(FILES, {}, wow)
    assert.is_nil(addon.WF.EventWriter.Open("test", { version = 1 }))
    assert.has_error(function() addon.WF.EventWriter.Open("bad key", { version = 1 }) end)
    assert.has_error(function() addon.WF.EventWriter.Open("test", {}) end)
    assert.has_error(function() addon.WF.EventWriter.Open("test", { version = 1, policy = "drop" }) end)
  end)

  describe("ring policy", function()
    it("drops the oldest event at the cap, keeps order and counts what it dropped", function()
      load()
      local stream = EW.Open("test", { version = 1, defaultCap = 5, minCap = 2, maxCap = 10 })
      for i = 1, 8 do stream:Write("e", { i = i }) end
      local saved = rawget(_G, "WayfinderCharData").test
      assert.are.equal(stream.saved, saved)
      assert.are.same({ 5, 5, 3, 8 }, { saved.count, saved.cap, saved.dropped, saved.seq })
      local list = stream:Events()
      local is = {}
      for i, event in ipairs(list) do is[i] = event.i end
      assert.are.same({ 4, 5, 6, 7, 8 }, is)
      assert.is_false(stream:Status().full)
      assert.is_true(stream:Contains(list[1]))
      assert.is_false(stream:Contains({ n = 1 }))
    end)
  end)

  describe("stop policy", function()
    it("refuses events at the cap, sets full and notifies once", function()
      load()
      local fired, called = {}, 0
      WF:On("writerfull", function(key) fired[#fired + 1] = key end)
      local stream = EW.Open("rec", { version = 2, policy = "stop", defaultCap = 3, minCap = 2, maxCap = 10,
        onFull = function() called = called + 1 end })
      for i = 1, 3 do assert.are.equal(i, (stream:Write("e", { i = i }))) end
      assert.is_false(stream:Write("e", { i = 4 }))
      assert.is_false(stream:Write("e", { i = 5 }))
      assert.are.same({ "rec" }, fired)
      assert.are.equal(1, called)
      assert.is_true(stream.saved.full)
      assert.are.same({ 3, 0, 3 }, { stream.saved.count, stream.saved.dropped, stream.saved.seq })
      assert.are.equal(1, stream:Events()[1].i) -- the start is kept
    end)

    it("stays full across a reload without notifying again, and writes again after a larger cap", function()
      load()
      local stream = EW.Open("rec", { version = 2, policy = "stop", defaultCap = 2, minCap = 2, maxCap = 10 })
      stream:Write("e", {})
      stream:Write("e", {})
      stream:Write("e", {})
      local saved = rawget(_G, "WayfinderCharData")
      load({ WayfinderCharData = saved })
      local fired = 0
      WF:On("writerfull", function() fired = fired + 1 end)
      stream = EW.Open("rec", { version = 2, policy = "stop", defaultCap = 2, minCap = 2, maxCap = 10 })
      assert.is_true(stream:Status().full)
      assert.is_false(stream:Write("e", {}))
      assert.are.equal(0, fired)
      local cap, kept, removed = stream:SetCap(4)
      assert.are.same({ 4, 2, 0 }, { cap, kept, removed })
      assert.is_false(stream:Status().full)
      assert.are.equal(3, (stream:Write("e", {})))
    end)

    it("keeps the oldest events when the cap is lowered", function()
      load()
      local stream = EW.Open("rec", { version = 1, policy = "stop", defaultCap = 5, minCap = 2, maxCap = 10 })
      for i = 1, 5 do stream:Write("e", { i = i }) end
      local cap, kept, removed = stream:SetCap(3)
      assert.are.same({ 3, 3, 2 }, { cap, kept, removed })
      assert.are.same({ 1, 2, 3 }, { stream:Events()[1].i, stream:Events()[2].i, stream:Events()[3].i })
    end)
  end)

  describe("stamp", function()
    it("gives n, k, t from the origin (or at), lv and m unless the caller set them", function()
      load()
      wow.advance(10)
      local stream = EW.Open("test", { version = 1 })
      wow.advance(2.34)
      local n, event = stream:Write("e", { a = 1 })
      assert.are.same({ 1, "e", 2.3, 7, 9001 }, { n, event.k, event.t, event.lv, event.m })
      n, event = stream:Write("e", { lv = 3, m = 42 }, 11)
      assert.are.same({ 2, 1, 3, 42 }, { n, event.t, event.lv, event.m })
      stream.origin = 0
      n, event = stream:Write("e", {})
      assert.are.same({ 3, 12.3 }, { n, event.t })
    end)

    it("copies fields through Clean: secret values become the text \"secret\"", function()
      load()
      local stream = EW.Open("test", { version = 1 })
      local _, event = stream:Write("e", { a = SECRET, b = { c = SECRET, d = { e = { f = 1 } } }, [1] = "x",
        g = function() end, h = 0 / 0 })
      assert.are.equal("secret", event.a)
      assert.are.equal("secret", event.b.c)
      assert.is_nil(event.b.d.e) -- two levels deep only
      assert.is_nil(event[1]) -- string keys only
      assert.is_nil(event.g)
      assert.is_string(event.h)
    end)
  end)

  describe("saved data", function()
    it("loads a field log saved by the earlier FieldLog.lua unchanged", function()
      local old = { v = 1, id = "0a1b2c3d4e5f", sessions = 3, cap = 1000, head = 1, count = 2, dropped = 4, seq = 6,
        events = { { n = 5, k = "session", t = 0 }, { n = 6, k = "note", t = 1, tx = "x" } } }
      load({ WayfinderCharData = { log = old } })
      local stream = EW.Open("log", { version = 1, label = "field log" })
      assert.are.equal(old, stream.saved)
      assert.are.same({ "0a1b2c3d4e5f", 3, 1000, 2, 4, 6 }, { old.id, old.sessions, old.cap, old.count, old.dropped,
        old.seq })
      assert.are.equal(7, (stream:Write("note", {})))
    end)

    it("repairs a damaged buffer, counts lost entries and never reuses a sequence number", function()
      load({ WayfinderCharData = { test = { v = 1, cap = 1000, head = 7, count = 3, seq = 1,
        events = { { n = 3, k = "a" }, { n = 1, k = "b" }, { n = 9, k = "c" }, { bad = true } } } } })
      local stream = EW.Open("test", { version = 1 })
      local ns = {}
      for i, event in ipairs(stream:Events()) do ns[i] = event.n end
      assert.are.same({ 1, 3, 9 }, ns)
      assert.are.equal(1, stream.saved.dropped)
      assert.are.equal(10, (stream:Write("e", {})))
    end)

    it("discards a saved stream of another format and says so", function()
      load({ WayfinderCharData = { test = { v = 9, events = {} } } })
      local stream = EW.Open("test", { version = 1, label = "test stream" })
      assert.is_true(wow.chat_contains("test stream: the saved log (format 9)"))
      assert.are.equal(1, stream.saved.v)
      assert.are.equal(0, stream.saved.count)
    end)

    it("clears events but keeps counting sequence numbers", function()
      load()
      local stream = EW.Open("test", { version = 1 })
      stream:Write("e", {})
      stream:Write("e", {})
      stream:Clear()
      assert.are.same({ 0, 0 }, { stream:Status().count, stream:Status().dropped })
      assert.are.equal(3, (stream:Write("e", {})))
    end)
  end)

  describe("helpers", function()
    it("parses creature and object GUIDs by position only", function()
      load()
      assert.are.same({ "c", 99901 }, { EW.ParseGuid("Creature-0-1111-0-2222-99901-0000ABCDEF") })
      assert.are.same({ "o", 99902 }, { EW.ParseGuid("GameObject-0-1111-0-2222-99902-0000ABCDEF") })
      assert.is_nil(EW.ParseGuid("Player-1111-0ABCDEF0"))
      assert.is_nil(EW.ParseGuid(SECRET))
    end)

    it("reads the world position from HereBeDragons and nothing secret", function()
      local hbd = { GetPlayerWorldPosition = function() return 10.5, -20.25, 0 end }
      load()
      rawset(_G, "LibStub", function(name) return name == "HereBeDragons-2.0" and hbd or nil end)
      wow.track("LibStub")
      assert.are.same({ 10.5, -20.25, 0 }, { EW.WorldPosition() })
      hbd.GetPlayerWorldPosition = function() return SECRET, 1, 0 end
      assert.is_nil(EW.WorldPosition())
      hbd.GetPlayerWorldPosition = function() return nil, nil, 0 end
      assert.is_nil(EW.WorldPosition())
    end)

    it("reads the taxi state, and nothing secret", function()
      load()
      assert.is_nil(EW.OnTaxi()) -- UnitOnTaxi missing
      local value
      rawset(_G, "UnitOnTaxi", function() return value end)
      wow.track("UnitOnTaxi")
      value = true
      assert.is_true(EW.OnTaxi())
      value = false
      assert.is_false(EW.OnTaxi())
      value = nil
      assert.is_false(EW.OnTaxi())
      value = SECRET
      assert.is_nil(EW.OnTaxi())
      value = 1
      assert.is_nil(EW.OnTaxi())
    end)

    it("reads numbers and cuts strings safely", function()
      load()
      assert.is_nil(EW.Number(SECRET))
      assert.is_nil(EW.Number(0 / 0))
      assert.are.equal(3, EW.Number(3))
      assert.are.equal("ab", EW.TrimUtf8("ab\226\130\172", 4))
      assert.is_true(EW.IsSecret(SECRET))
      assert.is_false(EW.IsSecret(1))
    end)

    it("names the first active step that is not sticky or a tip", function()
      load()
      assert.is_nil(EW.ActiveStep(nil))
      local guide = { key = "Test|Sub|1-10 Test", steps = {
        { index = 1, stepId = 5001 },
        { index = 2, stepId = 5002, active = true, sticky = true },
        { index = 3, stepId = 5003, active = true, tip = true },
        { index = 4, stepId = 5004, active = true },
        { index = 5, stepId = 5005, active = true },
      } }
      local st, sid = EW.ActiveStep(guide)
      assert.are.equal("Test|Sub|1-10 Test#4", st)
      assert.are.equal(5004, sid)
      guide.steps[4].active, guide.steps[5].active = nil, nil
      assert.is_nil(EW.ActiveStep(guide))
      guide.key = nil
      guide.steps[1].active = true
      assert.is_nil(EW.ActiveStep(guide))
    end)
  end)

  describe("combat clock", function()
    it("gives start and seconds of a pull, keeps the first start, and forgets on Reset", function()
      load()
      local clock = EW.CombatClock(1800)
      assert.is_nil(clock:Stop(10)) -- no open pull: nothing
      clock:Start(100)
      clock:Start(105) -- a second start keeps the first
      assert.are.equal(100, clock:Open())
      local start, seconds, tooLong = clock:Stop(112.34)
      assert.are.same({ 100, 12.3 }, { start, seconds })
      assert.is_nil(tooLong)
      assert.is_nil(clock:Open())
      assert.is_nil(clock:Stop(120)) -- closed once only
      clock:Start(200)
      clock:Reset()
      assert.is_nil(clock:Stop(210))
    end)

    it("gives no duration for a pull over its limit, and ignores secret times", function()
      load()
      local clock = EW.CombatClock(60)
      clock:Start(0)
      local start, seconds, tooLong = clock:Stop(61)
      assert.are.same({ 0, true }, { start, tooLong })
      assert.is_nil(seconds)
      clock:Start(SECRET)
      assert.is_nil(clock:Open())
      clock:Start(5)
      assert.is_nil(clock:Stop(SECRET))
    end)
  end)
end)
