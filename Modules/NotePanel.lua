-- Modules/NotePanel.lua
-- Purpose: Quick notes, the in-game way to log something by hand (owner's
-- request, 2026-12-07). A small movable button opens a compact panel with
-- preset tags and a one-line text box; one click on a tag, or Enter in the
-- box, writes the note and closes the panel.
--   /wf notes          open or close the panel
--   /wf notes <text>   write a note without the panel
--   /wf notes reset    put the button back at its default place
--   /wf note           (Field log command) with no text opens the panel
-- A note goes to the field log as a note event (when the Field log is on)
-- and, while the Recorder is recording, to the recording as a mark. Both
-- get what their writer stamps (t, lv, m, x, y; the recording also world
-- position and xt) plus:
--   tx   the text (may be empty when a tag was clicked)
--   tg   the preset tag: spot, unclear, hard, missing, faster, bug
--   st, sid  the guide step the engine shows as active (EventWriter.ActiveStep)
--   c / o    the creature or object ID of the player's target, through
--            EventWriter.ParseGuid: nothing for a player, pet or secret
--            GUID; never a name, health or any other unit state.
-- Rules this file keeps (CLAUDE.md):
--   * Off: no frames, no events. On: two plain frames (the button and the
--     panel, with their children), no events registered, no secure
--     templates, nothing protected, so it is safe to open in combat.
--   * The text box gives the keyboard back: when it loses the focus without
--     a save (a click in the world) the panel closes, unless the click was
--     on the panel itself (its tag buttons still save).
--   * The button's place is saved in WayfinderData.notePanel; a saved anchor
--     that is not one of the nine anchor names falls back to the default.
--   * No key binding: one would need an entry in upstream's Bindings.xml.
-- Licence: CC BY-NC-SA 4.0, Wayfinder contributors
-- Date: 2026-12-07

local _, addon = ...

local WF = addon.WF
if not WF then return end
local EventWriter = WF.EventWriter
if not EventWriter then return end

local MODULE_ID = "notepanel"
local MAX_NOTE = 500
local BUTTON_SIZE = 32
local PANEL_WIDTH, PANEL_HEIGHT = 276, 112
local TAG_WIDTH, TAG_HEIGHT = 84, 22
local DEFAULT_POINT = { p = "TOPRIGHT", rp = "TOPRIGHT", x = -260, y = -220 }
-- The nine anchor names SetPoint accepts; a saved anchor must be one of them.
local ANCHORS = { TOPLEFT = true, TOP = true, TOPRIGHT = true, LEFT = true, CENTER = true, RIGHT = true,
    BOTTOMLEFT = true, BOTTOM = true, BOTTOMRIGHT = true }
-- When the text box loses the keyboard focus without a save (the player
-- clicked in the world), the panel closes this many seconds later unless the
-- pointer is over the panel (a click on one of its tag buttons, which saves
-- and closes by itself) or the box has the focus again.
local FOCUS_LOST_CLOSE_SECONDS = 0.1

-- Preset tags: code written to the log (tg) and the button label.
local TAGS = {
    { tag = "spot", label = "Wrong spot" },
    { tag = "unclear", label = "Step unclear" },
    { tag = "hard", label = "Too hard" },
    { tag = "missing", label = "Quest missing" },
    { tag = "faster", label = "Faster way" },
    { tag = "bug", label = "Bug" },
}

local NotePanel = {}
WF.NotePanel = NotePanel

local button, panel, editBox -- created on the first enable, reused after
local enabled = false

local function db()
    local data = WF.db
    if type(data) ~= "table" then return nil end
    if type(data.notePanel) ~= "table" then data.notePanel = {} end
    return data.notePanel
end

-- ---------------------------------------------------------------------------
-- Writing a note

--- The fields of a note: tx, tg, st, sid and c or o (see the file header).
function NotePanel.Fields(text, tag)
    local fields = {}
    if type(text) == "string" then
        text = text:match("^%s*(.-)%s*$")
        if text ~= "" then fields.tx = EventWriter.TrimUtf8(text, MAX_NOTE) end
    end
    fields.tg = tag
    fields.st, fields.sid = EventWriter.ActiveStep(addon.currentGuide)
    local ok, guid = EventWriter.Call("UnitGUID", "target")
    if ok then
        local kind, id = EventWriter.ParseGuid(guid)
        if kind then fields[kind] = id end
    end
    return fields
end

local function copy(fields)
    local out = {}
    for key, value in pairs(fields) do out[key] = value end
    return out
end

--- Write a note to the field log and, while recording, to the recording.
--- Returns the field-log event number (or false) and the recording's (or
--- false); says in chat where it went.
function NotePanel.Save(text, tag)
    local fields = NotePanel.Fields(text, tag)
    if not fields.tx and not fields.tg then
        WF.Print("note: type some text or pick a tag.")
        return false, false
    end
    local logged = WF.Log("note", copy(fields)) or false
    local recorder = WF.Recorder
    local marked = recorder and type(recorder.Mark) == "function" and recorder.Mark(copy(fields)) or false
    if logged and marked then
        WF.Print(("note saved: field log #%d, recording #%d. /reload writes them to disk."):format(logged, marked))
    elseif logged then
        WF.Print(("note saved as field log event #%d. /reload writes it to disk."):format(logged))
    elseif marked then
        WF.Print(("note saved as recording mark #%d (the field log is off). /reload writes it to disk.")
            :format(marked))
    else
        WF.Print("note not saved: the Field log is off and nothing is being recorded.")
    end
    return logged, marked
end

-- ---------------------------------------------------------------------------
-- Frames

local function savePosition()
    local saved = db()
    if not (saved and button) then return end
    local point, _, relativePoint, x, y = button:GetPoint(1)
    if type(point) ~= "string" or type(x) ~= "number" or type(y) ~= "number" then return end
    saved.p, saved.rp = point, type(relativePoint) == "string" and relativePoint or point
    saved.x, saved.y = math.floor(x + 0.5), math.floor(y + 0.5)
end

local function placeButton()
    local saved = db()
    local where = DEFAULT_POINT
    if saved and ANCHORS[saved.p] and ANCHORS[saved.rp] and type(saved.x) == "number" and type(saved.y) == "number"
            and saved.x == saved.x and saved.y == saved.y then
        where = saved
    end
    button:ClearAllPoints()
    local ok = pcall(button.SetPoint, button, where.p, _G.UIParent, where.rp, where.x, where.y)
    if not ok and where ~= DEFAULT_POINT then
        button:ClearAllPoints()
        button:SetPoint(DEFAULT_POINT.p, _G.UIParent, DEFAULT_POINT.rp, DEFAULT_POINT.x, DEFAULT_POINT.y)
    end
end

-- A text button: the client's UIPanelButtonTemplate (not secure) when it
-- can be created, else a plain button with its own label.
local function textButton(parent, label, width, height)
    local ok, made = pcall(CreateFrame, "Button", nil, parent, "UIPanelButtonTemplate")
    if not ok or type(made) ~= "table" then
        made = CreateFrame("Button", nil, parent)
        local bg = made:CreateTexture(nil, "BACKGROUND")
        bg:SetAllPoints()
        bg:SetColorTexture(0.2, 0.2, 0.2, 0.9)
        local text = made:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        text:SetAllPoints()
        made:SetFontString(text)
    end
    made:SetSize(width, height)
    made:SetText(label)
    return made
end

local function lineEdit(parent)
    local ok, made = pcall(CreateFrame, "EditBox", nil, parent, "InputBoxTemplate")
    if not ok or type(made) ~= "table" then
        made = CreateFrame("EditBox", nil, parent)
        local bg = made:CreateTexture(nil, "BACKGROUND")
        bg:SetAllPoints()
        bg:SetColorTexture(0.1, 0.1, 0.1, 0.9)
        made:SetFontObject("ChatFontNormal")
    end
    return made
end

local function createFrames()
    local parent = _G.UIParent
    button = CreateFrame("Button", nil, parent)
    button:SetSize(BUTTON_SIZE, BUTTON_SIZE)
    button:SetFrameStrata("MEDIUM")
    button:SetMovable(true)
    button:SetClampedToScreen(true)
    button:EnableMouse(true)
    button:RegisterForDrag("LeftButton")
    button:RegisterForClicks("LeftButtonUp")
    local face = button:CreateTexture(nil, "BACKGROUND")
    face:SetAllPoints()
    face:SetColorTexture(0.1, 0.3, 0.25, 0.9)
    local label = button:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    label:SetAllPoints()
    label:SetText("Note")
    button:SetScript("OnDragStart", WF:Guard(MODULE_ID, function(self) self:StartMoving() end))
    button:SetScript("OnDragStop", WF:Guard(MODULE_ID, function(self)
        self:StopMovingOrSizing()
        savePosition()
    end))
    button:SetScript("OnClick", WF:Guard(MODULE_ID, function() NotePanel.Toggle() end))
    button:SetScript("OnEnter", WF:Guard(MODULE_ID, function(self)
        local tip = _G.GameTooltip
        if type(tip) ~= "table" then return end
        tip:SetOwner(self, "ANCHOR_LEFT")
        tip:SetText("Wayfinder quick note")
        tip:AddLine("Click: write a note about this spot or step. Drag: move.", 1, 1, 1, true)
        tip:Show()
    end))
    button:SetScript("OnLeave", WF:Guard(MODULE_ID, function()
        local tip = _G.GameTooltip
        if type(tip) == "table" then tip:Hide() end
    end))

    panel = CreateFrame("Frame", nil, parent)
    panel:SetSize(PANEL_WIDTH, PANEL_HEIGHT)
    panel:SetFrameStrata("DIALOG")
    panel:SetClampedToScreen(true)
    panel:EnableMouse(true)
    panel:SetPoint("TOPRIGHT", button, "BOTTOMRIGHT", 0, -4)
    local back = panel:CreateTexture(nil, "BACKGROUND")
    back:SetAllPoints()
    back:SetColorTexture(0, 0, 0, 0.85)
    local title = panel:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    title:SetPoint("TOPLEFT", panel, "TOPLEFT", 8, -6)
    title:SetText("Note (a tag saves at once; Enter saves the text)")
    for i, entry in ipairs(TAGS) do
        local tagButton = textButton(panel, entry.label, TAG_WIDTH, TAG_HEIGHT)
        local column, row = (i - 1) % 3, math.floor((i - 1) / 3)
        tagButton:SetPoint("TOPLEFT", panel, "TOPLEFT", 6 + column * (TAG_WIDTH + 4), -22 - row * (TAG_HEIGHT + 4))
        tagButton:SetScript("OnClick", WF:Guard(MODULE_ID, function()
            NotePanel.Save(editBox:GetText(), entry.tag)
            NotePanel.Close()
        end))
    end
    editBox = lineEdit(panel)
    editBox:SetSize(PANEL_WIDTH - 20, 20)
    editBox:SetPoint("BOTTOMLEFT", panel, "BOTTOMLEFT", 12, 8)
    editBox:SetAutoFocus(false)
    editBox:SetMaxLetters(MAX_NOTE)
    editBox:SetScript("OnEnterPressed", WF:Guard(MODULE_ID, function(self)
        local text = self:GetText()
        if type(text) == "string" and text:match("%S") then
            NotePanel.Save(text, nil)
            NotePanel.Close()
        end
    end))
    editBox:SetScript("OnEscapePressed", WF:Guard(MODULE_ID, function() NotePanel.Close() end))
    -- Focus lost without a save (a click in the world): close, so movement
    -- keys go back to the game. Deferred, so that a click on one of the
    -- panel's own tag buttons (focus goes on mouse down, OnClick comes on
    -- mouse up) still saves the note: while the pointer is over the panel
    -- the panel stays, and the tag button saves and closes it.
    editBox:SetScript("OnEditFocusLost", WF:Guard(MODULE_ID, function()
        C_Timer.After(FOCUS_LOST_CLOSE_SECONDS, WF:Guard(MODULE_ID, NotePanel.CloseIfAbandoned))
    end))
    panel:Hide()
end

--- Open the panel with an empty text box that has the keyboard focus.
function NotePanel.Open()
    if not (enabled and panel) then return false end
    editBox:SetText("")
    panel:Show()
    editBox:SetFocus()
    return true
end

function NotePanel.Close()
    if editBox then editBox:ClearFocus() end
    if panel then panel:Hide() end
end

--- Close the open panel when its text box has lost the focus and the
--- pointer is not over the panel (see OnEditFocusLost).
function NotePanel.CloseIfAbandoned()
    if not (panel and panel:IsShown()) or editBox:HasFocus() then return end
    local overOk, over = pcall(panel.IsMouseOver, panel)
    if overOk and over == true then return end
    NotePanel.Close()
end

function NotePanel.Toggle()
    if panel and panel:IsShown() then
        NotePanel.Close()
    else
        NotePanel.Open()
    end
end

function NotePanel.IsOpen()
    return panel ~= nil and panel:IsShown() == true
end

--- The button and panel frames (nil until first enabled). For specs.
function NotePanel.Frames()
    return button, panel, editBox
end

local function slashNotes(rest)
    local text = type(rest) == "string" and rest:match("^%s*(.-)%s*$") or ""
    if text == "" then
        NotePanel.Toggle()
    elseif text:lower() == "reset" then
        local saved = db()
        if saved then saved.p, saved.rp, saved.x, saved.y = nil, nil, nil, nil end
        placeButton()
        WF.Print("note button moved back to its default place.")
    else
        NotePanel.Save(text, nil)
    end
end

NotePanel.TAGS = TAGS

WF:RegisterModule(MODULE_ID, {
    title = "Quick notes",
    desc = "A small movable Note button: click it to tag the current spot or step (wrong spot, step unclear, "
        .. "too hard, quest missing, faster way, bug) or type a line. Notes go to the field log and to a "
        .. "running recording, with your position, the guide step and the ID of the NPC or object you target. "
        .. "/wf notes opens it too.",
    default = false,
    devDefault = true,
    OnEnable = function()
        if not button then createFrames() end
        enabled = true
        placeButton()
        button:Show()
    end,
    OnDisable = function()
        enabled = false
        NotePanel.Close()
        if button then button:Hide() end
    end,
    slash = {
        notes = slashNotes,
    },
})
