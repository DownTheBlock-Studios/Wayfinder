-- Specs for the security-audit fixes in upstream's Communications.lua
-- (addon.comms): the announce validator, the party-table cap, the release
-- and guide-version checks (nothing from another player is printed unless it
-- passed a strict pattern), and the opt-in for AnnounceSelf.
--
-- Communications.lua is upstream engine code. It is loaded here with a small
-- local fake of what it touches at load time (LibStub, NewModule, locale);
-- AceComm and AceSerializer are replaced by recording stubs, and "data" is
-- handed to OnCommReceived already deserialized.

local wow = require("wow-api")
local loader = require("support.addon_loader")

describe("Communications.lua (security audit fixes)", function()
  local addon, comms, sent, printed, triggered, partyNames, clock

  local function new_addon()
    local a = {
      locale = { Get = function(s) return s end },
      GetUnitName = function(unit) return partyNames[unit] end,
      v2 = { events = { Trigger = function(_, ...) triggered[#triggered + 1] = { ... } end } },
      player = { name = "Thrall", class = "WARRIOR", level = 10, maxlevel = 60 },
      release = "v1.0.0",
      settings = { profile = { checkVersions = true, announceSelfToParty = false } },
      RXPFrame = { bottomMenu = {} },
    }
    function a.NewModule()
      return {
        Deserialize = function(_, data) return true, data end,
        Serialize = function(_, data) return data end,
        SendCommMessage = function(_, prefix, data, channel)
          sent[#sent + 1] = { prefix = prefix, data = data, channel = channel }
        end,
      }
    end
    return a
  end

  before_each(function()
    sent, printed, triggered, partyNames, clock = {}, {}, {}, {}, 1000
    wow.install({
      time = function() clock = clock + 1; return clock end,
      UnitIsGroupLeader = function() return false end,
      LibStub = function() return {} end,
      COMBATLOG_XPGAIN_FIRSTPERSON_UNNAMED = "You gain %d experience.",
      GetNumGroupMembers = function() return 2 end,
      UnitInBattleground = function() return nil end,
      UnitXP = function() return 50 end,
      UnitXPMax = function() return 100 end,
      UnitClassBase = function() return "MAGE" end,
      floor = math.floor,
    })
    addon = loader.load({ "Communications.lua" }, new_addon())
    comms = addon.comms
    comms.players = {}
    comms.state.rxpGroupDetected = false
    comms.state.updateFound = { guide = false, addon = false }
    comms.PrettyPrint = function(msg, ...) printed[#printed + 1] = string.format(msg, ...) end
  end)
  after_each(function() wow.uninstall() end)

  local function announce(overrides)
    local data = {
      command = "ANNOUNCE",
      player = { name = "Jaina", class = "MAGE", level = 12, xpPercentage = 40 },
      addon = { release = "v1.0.0" },
    }
    for k, v in pairs(overrides or {}) do data[k] = v end
    return data
  end

  local function player(fields)
    local p = { name = "Jaina", class = "MAGE", level = 12, xpPercentage = 40 }
    for k, v in pairs(fields) do p[k] = v end
    return p
  end

  describe("IsValidAnnounce", function()
    it("accepts a well-formed announce from its own sender, bare or with a realm suffix", function()
      assert.is_true(comms:IsValidAnnounce(announce(), "Jaina"))
      assert.is_true(comms:IsValidAnnounce(announce(), "Jaina-Proudmoore"))
    end)

    it("rejects a sender that does not match the announced name", function()
      assert.is_false(comms:IsValidAnnounce(announce(), "Garrosh"))
      assert.is_false(comms:IsValidAnnounce(announce(), "Jainax-Realm"))
      assert.is_false(comms:IsValidAnnounce(announce(), nil))
    end)

    it("rejects wrong shapes and out-of-bound fields without raising", function()
      local nan = 0 / 0
      local bad = {
        "a string",
        announce({ player = "Jaina" }),
        announce({ addon = "v1.0.0" }),
        announce({ player = player({ name = 5 }) }),
        announce({ player = player({ name = "" }) }),
        announce({ player = player({ name = string.rep("a", 49) }) }),
        announce({ player = player({ name = "Jai|cffff0000na" }) }),
        announce({ player = player({ class = "mage" }) }),
        announce({ player = player({ class = string.rep("M", 17) }) }),
        announce({ player = player({ class = {} }) }),
        announce({ player = player({ level = "12" }) }),
        announce({ player = player({ level = 0 }) }),
        announce({ player = player({ level = 61 }) }),
        announce({ player = player({ level = 1.5 }) }),
        announce({ player = player({ level = nan }) }),
        announce({ player = player({ level = math.huge }) }),
      }
      for i, data in ipairs(bad) do
        local ok, result = pcall(comms.IsValidAnnounce, comms, data, "Jaina")
        assert.is_true(ok, "case " .. i .. " raised: " .. tostring(result))
        assert.is_false(result, "case " .. i .. " was accepted")
      end
    end)
  end)

  describe("OnCommReceived", function()
    it("ignores a malformed announce: no error, no stored player, no group flag, no reply", function()
      addon.settings.profile.announceSelfToParty = true
      local malformed = {
        { command = "ANNOUNCE" },
        { command = "ANNOUNCE", player = {}, addon = {} },
        { command = "REPLY", player = "x", addon = 1 },
        announce({ player = player({ name = "Jaina|r" }) }),
      }
      for _, data in ipairs(malformed) do
        assert.has_no.errors(function() comms:OnCommReceived(comms._commPrefix, data, "PARTY", "Jaina") end)
      end
      assert.are.same({}, comms.players)
      assert.is_false(comms.state.rxpGroupDetected)
      assert.are.same({}, sent)
    end)

    it("ignores an announce whose sender is someone else", function()
      comms:OnCommReceived(comms._commPrefix, announce(), "PARTY", "Garrosh")
      assert.is_nil(comms.players.Jaina)
      assert.is_false(comms.state.rxpGroupDetected)
    end)

    it("stores a valid announce under the announced name", function()
      comms:OnCommReceived(comms._commPrefix, announce(), "PARTY", "Jaina-Proudmoore")
      assert.is_true(comms.state.rxpGroupDetected)
      local p = comms.players.Jaina
      assert.are.equal("MAGE", p.class)
      assert.are.equal(12, p.level)
      assert.are.equal(40, p.xpPercentage)
      assert.is_true(p.isRxp)
    end)

    it("stores no XP percentage when it is not a number in 0..100", function()
      for _, xp in ipairs({ 0 / 0, -1, 101, "40" }) do
        comms.players = {}
        comms:OnCommReceived(comms._commPrefix, announce({ player = player({ xpPercentage = xp }) }), "PARTY",
          "Jaina")
        assert.is_table(comms.players.Jaina)
        assert.is_nil(comms.players.Jaina.xpPercentage)
      end
    end)
  end)

  describe("players table cap", function()
    local function count_players()
      local n = 0
      for _ in pairs(comms.players) do n = n + 1 end
      return n
    end

    -- 500 entries: P1 has no seenAt (saved before the change), P2..P500 seen at 2..500
    local function fill()
      comms.players.P1 = { timePlayed = 0 }
      for i = 2, 500 do comms.players["P" .. i] = { timePlayed = 0, seenAt = i } end
    end

    it("evicts the entry seen longest ago (unstamped first) when a new announce arrives", function()
      fill()
      comms:HandleAnnounce(announce())
      assert.is_table(comms.players.Jaina)
      assert.is_nil(comms.players.P1)
      assert.are.equal(500, count_players())

      comms:HandleAnnounce(announce({ player = player({ name = "Anduin" }) }))
      assert.is_table(comms.players.Anduin)
      assert.is_nil(comms.players.P2)
      assert.is_table(comms.players.Jaina)
      assert.are.equal(500, count_players())
    end)

    it("shrinks an over-full table saved before the cap existed", function()
      for i = 1, 510 do comms.players["P" .. i] = { timePlayed = 0, seenAt = i } end
      comms:HandleAnnounce(announce())
      assert.are.equal(500, count_players())
      assert.is_table(comms.players.Jaina)
      assert.is_nil(comms.players.P11)
      assert.is_table(comms.players.P12)
    end)

    it("updates and re-stamps a known name without evicting anyone", function()
      fill()
      comms.players.P1 = nil
      comms.players.Jaina = { timePlayed = 0, level = 5, seenAt = 1 }
      comms:HandleAnnounce(announce())
      assert.are.equal(12, comms.players.Jaina.level)
      assert.is_true(comms.players.Jaina.seenAt > 1000)
      assert.are.equal(500, count_players())
    end)

    it("TallyGroup adds a new party member through the same bounded insert", function()
      fill()
      partyNames.party1 = "Garrosh"
      comms:TallyGroup(100)
      local g = comms.players.Garrosh
      assert.are.equal(100, g.xp)
      assert.are.equal("MAGE", g.class)
      assert.is_true(g.seenAt > 1000)
      assert.is_nil(comms.players.P1)
      assert.are.equal(500, count_players())
    end)

    it("TallyGroup re-stamps a known party member", function()
      comms.players.Garrosh = { xp = 5, timePlayed = 0, seenAt = 1 }
      partyNames.party1 = "Garrosh"
      comms:TallyGroup(100)
      assert.are.equal(105, comms.players.Garrosh.xp)
      assert.is_true(comms.players.Garrosh.seenAt > 1000)
    end)
  end)

  describe("group detection", function()
    local function receive(data, sender)
      assert.has_no.errors(function() comms:OnCommReceived(comms._commPrefix, data, "PARTY", sender) end)
    end

    before_each(function()
      comms.state.group = { members = { Thrall = { partyId = "player" }, Jaina = { partyId = "party1" } } }
    end)

    it("is not set by an unknown command", function()
      receive({ command = "HELLO" }, "Jaina")
      receive({ command = "" }, "Jaina")
      assert.is_false(comms.state.rxpGroupDetected)
      assert.are.same({}, triggered)
    end)

    it("is not set by a STEP without a string payload", function()
      receive({ command = "STEP" }, "Jaina")
      receive({ command = "STEP", encodedPayload = { "x" } }, "Jaina")
      assert.is_false(comms.state.rxpGroupDetected)
      assert.are.same({}, triggered)
    end)

    it("is not set by a STEP from someone outside the group", function()
      receive({ command = "STEP", encodedPayload = "abc" }, "Garrosh")
      receive({ command = "STEP", encodedPayload = "abc" }, "Garrosh-Jaina")
      receive({ command = "STEP", encodedPayload = "abc" }, nil)
      assert.is_false(comms.state.rxpGroupDetected)
      assert.are.same({}, triggered)
    end)

    it("is set by a STEP from a group member, bare or with a realm suffix, and passes it on", function()
      receive({ command = "STEP", encodedPayload = "abc" }, "Jaina")
      receive({ command = "STEP", encodedPayload = "def" }, "Jaina-Proudmoore")
      assert.is_true(comms.state.rxpGroupDetected)
      assert.are.same({ { "UpdateActiveSteps", "abc", "Jaina" }, { "UpdateActiveSteps", "def", "Jaina-Proudmoore" } },
        triggered)
    end)

    it("is set by a valid REPLY", function()
      receive(announce({ command = "REPLY" }), "Jaina")
      assert.is_true(comms.state.rxpGroupDetected)
    end)
  end)

  describe("version checks", function()
    it("prints a newer release only when it matches the strict anchored pattern", function()
      comms:HandleAnnounce(announce({ addon = { release = "v1.0.1" } }))
      assert.are.same({ "There's a new addon version (v1.0.1) available" }, printed)
    end)

    it("never prints or raises on a release with escape codes, junk or the wrong type", function()
      local releases = {
        "|cffff0000v9.9.9|r", "v9.9.9|Hitem:1|h[x]|h", "xv9.9.9", "v9.9.9x1", "v9999.0.0", "Development", 9, {},
      }
      for _, release in ipairs(releases) do
        comms.state.updateFound.addon = false
        assert.has_no.errors(function() comms:HandleAnnounce(announce({ addon = { release = release } })) end)
      end
      assert.are.same({}, printed)
    end)

    it("does not raise when our own release does not parse (0.1.0-dev)", function()
      addon.release = "0.1.0-dev"
      assert.has_no.errors(function() comms:HandleAnnounce(announce({ addon = { release = "v9.9.9" } })) end)
      assert.are.same({}, printed)
    end)

    it("compares guide versions only as bounded numbers and prints our own guide name", function()
      addon.currentGuide = { name = "1-10 Durotar", version = 3 }
      local function guide(name, version)
        comms.state.updateFound.guide = false
        return announce({ guide = { name = name, version = version } })
      end
      assert.has_no.errors(function() comms:HandleAnnounce(guide("1-10 Durotar", "9|cff")) end)
      assert.has_no.errors(function() comms:HandleAnnounce(guide("1-10 Durotar", 1e9)) end)
      assert.has_no.errors(function() comms:HandleAnnounce(announce({ guide = "x" })) end)
      assert.are.same({}, printed)

      comms:HandleAnnounce(guide("1-10 Durotar", 4))
      assert.are.same({ "There's a new version (4) available for 1-10 Durotar" }, printed)
    end)
  end)

  describe("AnnounceSelf", function()
    it("sends nothing while the opt-in setting is off (the default)", function()
      comms:AnnounceSelf("ANNOUNCE")
      assert.are.same({}, sent)
    end)

    it("broadcasts to the party once the player opts in", function()
      addon.settings.profile.announceSelfToParty = true
      comms:AnnounceSelf("ANNOUNCE")
      assert.are.equal(1, #sent)
      assert.are.equal("PARTY", sent[1].channel)
      assert.are.equal("Thrall", sent[1].data.player.name)
    end)
  end)
end)
