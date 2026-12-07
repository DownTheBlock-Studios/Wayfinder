-- Minimal WoW API stub for busted specs (Lua 5.1).
--
-- Stub only what specs need; grow it as modules arrive (P2). It must never
-- contain game data (quest, item, NPC, map IDs): those come from the client.
--
-- Usage in a spec:
--   local wow = require("wow-api")
--   before_each(function() wow.install() end)
--   after_each(function() wow.uninstall() end)
--   local f = CreateFrame("Frame")
--   f:RegisterEvent("PLAYER_LOGIN"); f:SetScript("OnEvent", handler)
--   wow.fire_event("PLAYER_LOGIN")
--
-- Every installed global is removed again by uninstall(), so specs do not
-- leak state into each other.

local M = {}

-- The Forever client reports WOW_PROJECT_ID 18 (CLAUDE.md, platform facts).
M.WOW_PROJECT_CAMELOT = 18

local state -- reset by M.reset()

-- ---------------------------------------------------------------------------
-- Frames and events

local Frame = {}
Frame.__index = Frame

function Frame:RegisterEvent(event)
  assert(type(event) == "string", "RegisterEvent: event name must be a string")
  self._events[event] = true
end

function Frame:UnregisterEvent(event)
  self._events[event] = nil
end

function Frame:UnregisterAllEvents()
  self._events = {}
end

function Frame:IsEventRegistered(event)
  return self._events[event] == true
end

function Frame:SetScript(name, fn)
  self._scripts[name] = fn
end

function Frame:GetScript(name)
  return self._scripts[name]
end

function Frame:Show() self._shown = true end
function Frame:Hide() self._shown = false end
function Frame:IsShown() return self._shown end
function Frame:GetName() return self._name end
function Frame:GetParent() return self._parent end
function Frame:GetObjectType() return self._type end

-- Layout, mouse and text methods (state only; nothing is drawn).
function Frame:SetSize(width, height) self._width, self._height = width, height end
function Frame:SetPoint(...) self._points[#self._points + 1] = { ... } end
function Frame:ClearAllPoints() self._points = {} end
function Frame:GetPoint(index)
  local point = self._points[index or 1]
  if point then return unpack(point) end
end
function Frame.SetAllPoints() end
function Frame:SetFrameStrata(strata) self._strata = strata end
function Frame:SetMovable(movable) self._movable = movable end
function Frame:SetClampedToScreen(clamped) self._clamped = clamped end
function Frame:EnableMouse(enable) self._mouse = enable end
function Frame:RegisterForDrag(...) self._drag = { ... } end
function Frame:RegisterForClicks(...) self._clicks = { ... } end
function Frame:StartMoving() self._moving = true end
function Frame:StopMovingOrSizing() self._moving = false end
function Frame:SetText(text) self._text = text end
function Frame:GetText() return self._text end
function Frame:SetFontString(fontString) self._fontString = fontString end
function Frame:SetFontObject(font) self._font = font end
function Frame:SetAutoFocus(auto) self._autoFocus = auto end
function Frame:SetMaxLetters(count) self._maxLetters = count end
function Frame:SetFocus() self._focus = true end
function Frame:ClearFocus() self._focus = false end
function Frame:HasFocus() return self._focus == true end
--- Specs set frame._mouseOver to put the pointer over a frame.
function Frame:IsMouseOver() return self._mouseOver == true end

-- Textures and font strings: regions, not frames (not in M.frames()).
local Region = {}
Region.__index = Region
function Region.SetAllPoints() end
function Region.SetPoint() end
function Region:SetColorTexture(...) self._color = { ... } end
function Region:SetTexture(texture) self._texture = texture end
function Region:SetText(text) self._text = text end
function Region:GetText() return self._text end
function Region:Show() self._shown = true end
function Region:Hide() self._shown = false end

function Frame.CreateTexture() return setmetatable({ _shown = true }, Region) end
function Frame.CreateFontString() return setmetatable({ _shown = true }, Region) end

--- Run a frame's script as the client would: script(frame, ...).
function M.run_script(frame, name, ...)
  local script = frame._scripts[name]
  assert(script, "no " .. tostring(name) .. " script")
  return script(frame, ...)
end

local function CreateFrame(frameType, name, parent, template)
  assert(type(frameType) == "string", "CreateFrame: frameType must be a string")
  local frame = setmetatable({
    _type = frameType,
    _name = name,
    _parent = parent,
    _template = template,
    _events = {},
    _scripts = {},
    _points = {},
    _shown = true,
  }, Frame)
  state.frames[#state.frames + 1] = frame
  if name then
    -- Named frames become globals in WoW.
    rawset(_G, name, frame)
    state.globals[name] = true
  end
  return frame
end

--- Deliver an event to every frame registered for it, in creation order,
--- as WoW does: OnEvent(self, event, ...).
function M.fire_event(event, ...)
  local delivered = 0
  for _, frame in ipairs(state.frames) do
    local handler = frame._scripts.OnEvent
    if frame._events[event] and handler then
      handler(frame, event, ...)
      delivered = delivered + 1
    end
  end
  return delivered
end

--- All frames created since the last reset (for "creates no frames" tests).
function M.frames()
  return state.frames
end

--- Number of frames registered for `event`, or for any event if nil.
function M.registered_count(event)
  local n = 0
  for _, frame in ipairs(state.frames) do
    if event == nil then
      if next(frame._events) ~= nil then n = n + 1 end
    elseif frame._events[event] then
      n = n + 1
    end
  end
  return n
end

-- ---------------------------------------------------------------------------
-- Time and timers (manual clock: nothing runs until a spec advances it)

local function GetTime()
  return state.now
end

local Timer = {}
Timer.__index = Timer
function Timer:Cancel() self._cancelled = true end
function Timer:IsCancelled() return self._cancelled end

local function schedule(seconds, callback)
  assert(type(seconds) == "number", "C_Timer: seconds must be a number")
  assert(type(callback) == "function", "C_Timer: callback must be a function")
  state.seq = state.seq + 1
  local timer = setmetatable({
    _due = state.now + seconds,
    _seq = state.seq,
    _callback = callback,
    _cancelled = false,
  }, Timer)
  state.timers[#state.timers + 1] = timer
  return timer
end

local C_Timer = {
  After = function(seconds, callback)
    schedule(seconds, callback)
  end,
  NewTimer = function(seconds, callback)
    local timer
    timer = schedule(seconds, function() callback(timer) end)
    return timer
  end,
  -- A repeating timer: callback(ticker) every `seconds` until Cancel() (or
  -- `iterations` runs). Cancel() also removes the waiting run, so
  -- pending_timers() drops at once.
  NewTicker = function(seconds, callback, iterations)
    local ticker = setmetatable({ _cancelled = false, _left = iterations }, Timer)
    local function run()
      if ticker._cancelled then return end
      callback(ticker)
      if ticker._left then ticker._left = ticker._left - 1 end
      if not ticker._cancelled and (ticker._left == nil or ticker._left > 0) then
        ticker._next = schedule(seconds, run)
      end
    end
    ticker._next = schedule(seconds, run)
    function ticker.Cancel()
      ticker._cancelled = true
      for i, timer in ipairs(state.timers) do
        if timer == ticker._next then
          table.remove(state.timers, i)
          break
        end
      end
    end
    state.tickers[#state.tickers + 1] = ticker
    return ticker
  end,
}

--- Tickers created since the last reset that are not cancelled.
function M.active_tickers()
  local n = 0
  for _, ticker in ipairs(state.tickers) do
    if not ticker._cancelled then n = n + 1 end
  end
  return n
end

--- Move the clock forward and run every timer that falls due, in due order.
function M.advance(seconds)
  local target = state.now + seconds
  while true do
    local nextIndex, nextTimer
    for i, timer in ipairs(state.timers) do
      if timer._due <= target and (nextTimer == nil
          or timer._due < nextTimer._due
          or (timer._due == nextTimer._due and timer._seq < nextTimer._seq)) then
        nextIndex, nextTimer = i, timer
      end
    end
    if not nextTimer then break end
    table.remove(state.timers, nextIndex)
    state.now = nextTimer._due
    if not nextTimer._cancelled then nextTimer._callback() end
  end
  state.now = target
end

function M.set_time(seconds)
  state.now = seconds
end

--- Run one client frame: advance the clock by 1/60 s and run only the timers
--- that were already scheduled and fall due (C_Timer.After(0, fn) from inside
--- a callback runs on the next frame, as in the client).
function M.next_frame()
  local target = state.now + 1 / 60
  local due = {}
  for _, timer in ipairs(state.timers) do
    if timer._due <= target then due[#due + 1] = timer end
  end
  table.sort(due, function(a, b)
    if a._due ~= b._due then return a._due < b._due end
    return a._seq < b._seq
  end)
  for _, timer in ipairs(due) do
    for i, t in ipairs(state.timers) do
      if t == timer then table.remove(state.timers, i) break end
    end
  end
  state.now = target
  for _, timer in ipairs(due) do
    if not timer._cancelled then timer._callback() end
  end
  return #due
end

--- Number of timers waiting to run.
function M.pending_timers()
  return #state.timers
end

-- debugprofilestop(): milliseconds. Each call adds `profile_step` ms, so a
-- spec can make every step of a time-budgeted loop "cost" something.
local function debugprofilestop()
  state.cpu = state.cpu + state.profile_step
  return state.now * 1000 + state.cpu
end

function M.set_profile_step(ms)
  state.profile_step = ms
end

-- ---------------------------------------------------------------------------
-- Errors and chat output

--- geterrorhandler(): the default handler records each message.
local function geterrorhandler()
  return function(message)
    state.errors[#state.errors + 1] = message
  end
end

--- Messages that reached the default error handler.
function M.errors()
  return state.errors
end

local function debugstack(level)
  return debug.traceback("", (level or 1) + 1)
end

local chat_frame = {
  AddMessage = function(_, message)
    state.chat[#state.chat + 1] = message
  end,
}

--- Lines written to DEFAULT_CHAT_FRAME.
function M.chat()
  return state.chat
end

--- True if any chat line contains `text` (plain find).
function M.chat_contains(text)
  for _, line in ipairs(state.chat) do
    if line:find(text, 1, true) then return true end
  end
  return false
end

-- ---------------------------------------------------------------------------
-- Addon metadata (TOC fields), for C_AddOns.GetAddOnMetadata

M.default_metadata = { Version = "0.1.0-dev", Title = "Wayfinder" }

function M.set_metadata(fields)
  state.metadata = fields
end

local C_AddOns = {
  GetAddOnMetadata = function(_, field)
    return state.metadata[field]
  end,
}

-- ---------------------------------------------------------------------------
-- hooksecurefunc: a post-hook, as in the client: the original runs first
-- with the caller's arguments and its results are returned; then the hook
-- runs with the same arguments. hooksecurefunc(name, fn) or
-- hooksecurefunc(table, name, fn).

local function hooksecurefunc(target, name, hook)
  if hook == nil then
    target, name, hook = _G, target, name
  end
  local original = target[name]
  assert(type(original) == "function", "hooksecurefunc: " .. tostring(name) .. " is not a function")
  assert(type(hook) == "function", "hooksecurefunc: hook must be a function")
  state.hooks[#state.hooks + 1] = name
  local function pack(...) return { n = select("#", ...), ... } end
  rawset(target, name, function(...)
    local results = pack(original(...))
    hook(...)
    return unpack(results, 1, results.n)
  end)
end

--- Names hooked with hooksecurefunc since the last reset, in order.
function M.hooks()
  return state.hooks
end

-- ---------------------------------------------------------------------------
-- Combat lockdown (a flag only; we never model combat itself)

local function InCombatLockdown()
  return state.inCombat
end

--- Enter or leave combat lockdown and fire the matching event, as the
--- client does (PLAYER_REGEN_DISABLED on entry, PLAYER_REGEN_ENABLED on exit).
function M.set_combat(inCombat)
  inCombat = inCombat and true or false
  if state.inCombat == inCombat then return end
  state.inCombat = inCombat
  M.fire_event(inCombat and "PLAYER_REGEN_DISABLED" or "PLAYER_REGEN_ENABLED")
end

-- ---------------------------------------------------------------------------
-- SavedVariables
--
-- The client sets each SavedVariables global before firing ADDON_LOADED for
-- the addon, and writes the globals back only at logout or /reload.

local function deep_copy(value, seen)
  if type(value) ~= "table" then return value end
  seen = seen or {}
  if seen[value] then return seen[value] end
  local copy = {}
  seen[value] = copy
  for k, v in pairs(value) do
    copy[deep_copy(k, seen)] = deep_copy(v, seen)
  end
  return copy
end

--- Simulate login: set the given SavedVariables globals (deep-copied, as if
--- read from disk; nil means "no file yet") and fire ADDON_LOADED.
function M.load_saved_variables(addonName, variables)
  for name, value in pairs(variables or {}) do
    rawset(_G, name, deep_copy(value))
    state.globals[name] = true
  end
  return M.fire_event("ADDON_LOADED", addonName)
end

--- Simulate logout: return a deep copy of the named globals as the client
--- would write them to the SavedVariables file.
function M.write_saved_variables(names)
  local out = {}
  for _, name in ipairs(names) do
    out[name] = deep_copy(rawget(_G, name))
  end
  return out
end

-- ---------------------------------------------------------------------------
-- Install / uninstall

local function api()
  return {
    CreateFrame = CreateFrame,
    GetTime = GetTime,
    C_Timer = C_Timer,
    InCombatLockdown = InCombatLockdown,
    WOW_PROJECT_ID = M.WOW_PROJECT_CAMELOT,
    WOW_PROJECT_CAMELOT = M.WOW_PROJECT_CAMELOT,
    debugprofilestop = debugprofilestop,
    geterrorhandler = geterrorhandler,
    debugstack = debugstack,
    DEFAULT_CHAT_FRAME = chat_frame,
    C_AddOns = C_AddOns,
    hooksecurefunc = hooksecurefunc,
    -- WoW's global alias for os.date (os itself is not in the client).
    date = os.date,
  }
end

--- Have uninstall() remove a global the code under test creates itself
--- (e.g. a SavedVariables table assigned on first run).
function M.track(name)
  state.globals[name] = true
end

function M.reset()
  state = {
    frames = {},
    timers = {},
    tickers = {},
    seq = 0,
    now = 0,
    cpu = 0,
    profile_step = 0,
    inCombat = false,
    errors = {},
    chat = {},
    hooks = {},
    metadata = M.default_metadata,
    globals = state and state.globals or {},
  }
end

--- Put the stub API into _G. `overrides` replaces or adds globals for one
--- spec (e.g. { WOW_PROJECT_ID = 1 } to simulate another client).
function M.install(overrides)
  M.uninstall()
  for name, value in pairs(api()) do
    rawset(_G, name, value)
    state.globals[name] = true
  end
  for name, value in pairs(overrides or {}) do
    rawset(_G, name, value)
    state.globals[name] = true
  end
end

--- Remove every global the stub set (API, named frames, SavedVariables).
function M.uninstall()
  if state then
    for name in pairs(state.globals) do
      rawset(_G, name, nil)
    end
  end
  state = nil
  M.reset()
end

M.reset()

return M
