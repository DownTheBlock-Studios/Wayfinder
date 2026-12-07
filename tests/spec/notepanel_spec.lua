-- Specs for Modules/NotePanel.lua: the Quick notes button and panel. All
-- IDs, names and GUIDs are made-up fixtures.

local wow = require("wow-api")
local loader = require("support.addon_loader")

local FILES = { "Modules/Core.lua", "Modules/EventWriter.lua", "Modules/RewardHook.lua", "Modules/FieldLog.lua",
  "Modules/Recorder.lua", "Modules/NotePanel.lua" }
local SECRET = setmetatable({}, { __tostring = function() return "<secret>" end })
local NPC_GUID = "Creature-0-3131-0-4242-90001-00000ABCDE"
local OBJECT_GUID = "GameObject-0-3131-0-4242-90002-00000ABCDE"
local PLAYER_GUID = "Player-3131-0ABCDEF0"
local GUIDE_KEY = "Test|Sub|1-10 Test"

describe("Modules/NotePanel.lua", function()
  local addon, WF, NotePanel, s

  local function client_api()
    return {
      UIParent = { name = "UIParent" },
      UnitLevel = function() return 5 end,
      UnitXP = function() return 0 end,
      UnitXPMax = function() return 1000 end,
      UnitGUID = function(unit)
        if unit == "target" then return s.target end
        return PLAYER_GUID
      end,
      UnitName = function() return "Someone" end,
      UnitHealth = function() s.healthReads = s.healthReads + 1 return 100 end,
      C_Map = { GetBestMapForUnit = function() return 9001 end },
      issecretvalue = function(value) return value == SECRET end,
    }
  end

  local function load(options)
    options = options or {}
    s = { target = nil, healthReads = 0 }
    wow.install(client_api())
    if options.release then wow.set_metadata({ Version = "1.0.0" }) end
    addon = loader.load(FILES, {}, wow)
    WF = addon.WF
    NotePanel = WF.NotePanel
    for name, value in pairs(options.saved or {}) do rawset(_G, name, value) end
    addon.currentGuide = { key = GUIDE_KEY, steps = { { index = 1, stepId = 5001 },
      { index = 2, stepId = 5002, active = true } } }
    WF:Initialize()
    for id, on in pairs(options.toggles or {}) do WF.db.toggles[id] = on end
    WF:Start()
  end

  local function log_events(kind)
    local out = {}
    local log = WF.FieldLog.GetLog()
    for _, event in ipairs(log and WF.FieldLog.Linearize(log) or {}) do
      if event.k == kind then out[#out + 1] = event end
    end
    return out
  end

  local function marks()
    local out = {}
    local stream = WF.Recorder.GetStream()
    for _, event in ipairs(stream and stream:Events() or {}) do
      if event.k == "mark" then out[#out + 1] = event end
    end
    return out
  end

  -- The tag button with this label, found among the panel's children.
  local function tag_button(label)
    for _, frame in ipairs(wow.frames()) do
      if frame._type == "Button" and frame._text == label then return frame end
    end
    error("no tag button " .. label)
  end

  before_each(function() wow.install() end)
  after_each(function() wow.uninstall() end)

  describe("off", function()
    it("is off by default in a release build: no frames, no events", function()
      load({ release = true })
      assert.is_false(WF:IsEnabled("notepanel"))
      assert.are.equal(0, #wow.frames())
      assert.are.equal(0, wow.registered_count())
      assert.is_false(NotePanel.Open())
    end)

    it("says it is off for /wf notes, and /wf note alone prints the usage", function()
      load({ toggles = { notepanel = false } })
      local before = #wow.frames()
      assert.is_true(WF:HandleSlash("notes"))
      assert.is_true(wow.chat_contains("Quick notes is off"))
      WF:HandleSlash("note")
      assert.is_true(wow.chat_contains("usage: /wf note <text>"))
      assert.are.equal(before, #wow.frames())
    end)
  end)

  describe("on", function()
    it("is on by default in a development build", function()
      load()
      assert.is_true(WF:IsEnabled("notepanel"))
    end)

    it("on: a shown button and a hidden panel, plain frames, no events registered", function()
      load({ toggles = { notepanel = false } })
      local frames, registered = #wow.frames(), wow.registered_count()
      WF:SetEnabled("notepanel", true)
      assert.is_true(#wow.frames() > frames)
      assert.are.equal(registered, wow.registered_count())
      for i = frames + 1, #wow.frames() do
        local frame = wow.frames()[i]
        assert.is_nil(next(frame._events))
        assert.is_nil(frame._template and frame._template:find("Secure", 1, true), frame._template)
      end
      local button, panel, edit = NotePanel.Frames()
      assert.is_true(button:IsShown())
      assert.is_false(panel:IsShown())
      assert.are.equal("EditBox", edit._type)
    end)

    it("turning it off hides both frames and closes the panel", function()
      load()
      NotePanel.Open()
      WF:SetEnabled("notepanel", false)
      local button, panel = NotePanel.Frames()
      assert.is_false(button:IsShown())
      assert.is_false(panel:IsShown())
      local count = #wow.frames()
      WF:SetEnabled("notepanel", true) -- frames are reused
      assert.are.equal(count, #wow.frames())
      assert.is_true(button:IsShown())
    end)

    it("the button toggles the panel, which opens with an empty, focused text box", function()
      load()
      local button, panel, edit = NotePanel.Frames()
      edit:SetText("old")
      wow.run_script(button, "OnClick")
      assert.is_true(panel:IsShown())
      assert.are.equal("", edit:GetText())
      assert.is_true(edit:HasFocus())
      wow.run_script(button, "OnClick")
      assert.is_false(panel:IsShown())
      assert.is_false(edit:HasFocus())
    end)

    it("opens in combat too (nothing protected)", function()
      load()
      wow.set_combat(true)
      assert.is_true(NotePanel.Open())
      assert.is_true(NotePanel.IsOpen())
    end)
  end)

  describe("notes", function()
    it("a tag click writes a field-log note with tag, text, step and target creature ID, and closes", function()
      load()
      s.target = NPC_GUID
      NotePanel.Open()
      local _, _, edit = NotePanel.Frames()
      edit:SetText("  arrow points at the hut  ")
      wow.run_script(tag_button("Wrong spot"), "OnClick")
      local note = log_events("note")[1]
      assert.are.same({ "arrow points at the hut", "spot", GUIDE_KEY .. "#2", 5002, 90001 },
        { note.tx, note.tg, note.st, note.sid, note.c })
      assert.are.equal(9001, note.m)
      assert.is_false(NotePanel.IsOpen())
      assert.is_true(wow.chat_contains("note saved as field log event #" .. note.n))
      -- Never a name, a GUID segment or unit state.
      for _, value in pairs(note) do
        assert.are_not.equal("Someone", value)
        assert.is_nil(tostring(value):find("3131", 1, true))
      end
      assert.are.equal(0, s.healthReads)
    end)

    it("Enter writes the text alone; an empty Enter writes nothing; Escape closes", function()
      load()
      NotePanel.Open()
      local _, _, edit = NotePanel.Frames()
      edit:SetText("   ")
      wow.run_script(edit, "OnEnterPressed")
      assert.are.equal(0, #log_events("note"))
      assert.is_true(NotePanel.IsOpen())
      edit:SetText("too many mobs")
      wow.run_script(edit, "OnEnterPressed")
      local note = log_events("note")[1]
      assert.are.equal("too many mobs", note.tx)
      assert.is_nil(note.tg)
      assert.is_false(NotePanel.IsOpen())
      NotePanel.Open()
      wow.run_script(edit, "OnEscapePressed")
      assert.is_false(NotePanel.IsOpen())
    end)

    it("losing the focus by a click in the world closes the panel and saves nothing", function()
      load()
      NotePanel.Open()
      local _, _, edit = NotePanel.Frames()
      edit:SetText("half a thought")
      edit:ClearFocus() -- the client drops the focus on the world click
      wow.run_script(edit, "OnEditFocusLost")
      assert.is_true(NotePanel.IsOpen()) -- deferred a moment
      wow.advance(0.2)
      assert.is_false(NotePanel.IsOpen())
      assert.is_false(edit:HasFocus())
      assert.are.equal(0, #log_events("note"))
    end)

    it("losing the focus to a click on a tag button still saves the note with the typed text", function()
      load()
      NotePanel.Open()
      local _, panel, edit = NotePanel.Frames()
      edit:SetText("mobs respawn too fast")
      panel._mouseOver = true -- the pointer is on the panel's tag button
      edit:ClearFocus() -- mouse down on the button takes the focus
      wow.run_script(edit, "OnEditFocusLost")
      wow.advance(0.2)
      assert.is_true(NotePanel.IsOpen(), "not pre-empted by the focus-lost close")
      wow.run_script(tag_button("Too hard"), "OnClick") -- mouse up
      local note = log_events("note")[1]
      assert.are.same({ "mobs respawn too fast", "hard" }, { note.tx, note.tg })
      assert.is_false(NotePanel.IsOpen())
    end)

    it("a focus-lost close does not shut a panel that was opened again in between", function()
      load()
      NotePanel.Open()
      local _, _, edit = NotePanel.Frames()
      edit:ClearFocus()
      wow.run_script(edit, "OnEditFocusLost")
      NotePanel.Close()
      NotePanel.Open() -- focused again
      wow.advance(0.2)
      assert.is_true(NotePanel.IsOpen())
    end)

    it("an object target keeps its object ID; a player, secret or missing target gives nothing", function()
      load()
      s.target = OBJECT_GUID
      NotePanel.Save("", "bug")
      assert.are.equal(90002, log_events("note")[1].o)
      for i, target in ipairs({ PLAYER_GUID, SECRET, false }) do
        s.target = target or nil
        NotePanel.Save("x", "hard")
        local note = log_events("note")[i + 1]
        assert.is_nil(note.c)
        assert.is_nil(note.o)
      end
    end)

    it("also goes to a running recording as a mark", function()
      load({ toggles = { recorder = true } })
      WF:HandleSlash("record on")
      s.target = NPC_GUID
      NotePanel.Save("camp is empty", "missing")
      local mark = marks()[1]
      assert.are.same({ "camp is empty", "missing", GUIDE_KEY .. "#2", 90001 }, { mark.tx, mark.tg, mark.st, mark.c })
      assert.are.equal(1, #log_events("note"))
      assert.is_true(wow.chat_contains("note saved: field log #"))
    end)

    it("with the field log off, goes to the recording only, or says it was not saved", function()
      load({ toggles = { fieldlog = false, recorder = true } })
      NotePanel.Save("x", "bug")
      assert.is_true(wow.chat_contains("note not saved"))
      WF:HandleSlash("record on")
      NotePanel.Save("y", "bug")
      assert.are.equal(1, #marks())
      assert.is_true(wow.chat_contains("note saved as recording mark #"))
    end)

    it("/wf note alone opens the panel; /wf notes <text> writes; /wf notes toggles", function()
      load()
      WF:HandleSlash("note")
      assert.is_true(NotePanel.IsOpen())
      WF:HandleSlash("notes")
      assert.is_false(NotePanel.IsOpen())
      WF:HandleSlash("notes faster to go north first")
      assert.are.equal("faster to go north first", log_events("note")[1].tx)
    end)
  end)

  describe("position", function()
    it("saves where the button was dragged and restores it after a reload; reset puts it back", function()
      load()
      local button = NotePanel.Frames()
      wow.run_script(button, "OnDragStart")
      button:ClearAllPoints()
      button:SetPoint("CENTER", _G.UIParent, "CENTER", 120.4, -80.6)
      wow.run_script(button, "OnDragStop")
      assert.are.same({ p = "CENTER", rp = "CENTER", x = 120, y = -81 }, WF.db.notePanel)
      local saved = wow.write_saved_variables({ "WayfinderData", "WayfinderCharData" })
      wow.uninstall()
      wow.install()
      load({ saved = saved })
      button = NotePanel.Frames()
      local point, relative, relativePoint, x, y = button:GetPoint(1)
      assert.are.same({ "CENTER", _G.UIParent, "CENTER", 120, -81 }, { point, relative, relativePoint, x, y })
      WF:HandleSlash("notes reset")
      point = button:GetPoint(1)
      assert.are.equal("TOPRIGHT", point)
      assert.is_nil(WF.db.notePanel.p)
    end)

    it("falls back to the default place for a saved anchor that is not an anchor name", function()
      local cases = {
        { p = "NOWHERE", rp = "CENTER", x = 1, y = 2 },
        { p = "CENTER", rp = "middle", x = 1, y = 2 },
        { p = "CENTER", rp = "CENTER", x = 0 / 0, y = 2 },
      }
      for _, bad in ipairs(cases) do
        local strict = function(self, point, relative, relativePoint, x, y)
          assert(point ~= "NOWHERE" and relativePoint ~= "middle", "SetPoint: bad anchor")
          self._points[#self._points + 1] = { point, relative, relativePoint, x, y }
        end
        wow.uninstall()
        wow.install()
        load({ saved = { WayfinderData = { notePanel = bad, toggles = { notepanel = false } } } })
        WF:SetEnabled("notepanel", true)
        local button = NotePanel.Frames()
        button.SetPoint = strict -- throws on a bad anchor, as the client does
        WF:SetEnabled("notepanel", false)
        WF:SetEnabled("notepanel", true) -- placeButton runs on every enable
        assert.is_true(WF:IsEnabled("notepanel"))
        assert.are.equal(0, #wow.errors())
        local point, _, relativePoint, x, y = button:GetPoint(1)
        assert.are.same({ "TOPRIGHT", "TOPRIGHT", -260, -220 }, { point, relativePoint, x, y })
      end
    end)
  end)
end)
