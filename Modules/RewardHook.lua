-- Modules/RewardHook.lua
-- Purpose: which quest reward the player picked (docs/OPEN_QUESTIONS.md G4,
-- approved by the owner 2026-12-07). One post-hook on the client's
-- GetQuestReward(choiceIndex), shared by the Field log and the Recorder:
--   RewardHook.Subscribe(key, fn)   fn(info) after every GetQuestReward call
--   RewardHook.Unsubscribe(key)
--   RewardHook.Status() -> { installed, subscribers, missing }
-- info = { q (quest ID, GetQuestID), ch (chosen index), ci (chosen item ID),
-- ro (item IDs offered as choices, 0 where a link was unreadable), at
-- (GetTime()) }. ch, ci and ro are set only when the quest offered at least
-- one choice and the index is one of them (the engine calls GetQuestReward(1)
-- for quests without a choice, RXPGuides.lua:952-953). Item IDs are parsed
-- from the item links; no names are kept.
--
-- Rules this file keeps:
--   * hooksecurefunc only: a post-hook, never a replacing hook or a pre-hook.
--     It cannot be removed, so it is installed once, on the first Subscribe
--     (the first time a module that wants it is on), and returns at once
--     while nobody is subscribed. Before that, nothing is hooked.
--   * Reads the quest frame API only (GetQuestID, GetNumQuestChoices,
--     GetQuestItemLink); every value passes the secret check first.
--   * Creates no frames and registers no events.
-- Licence: CC BY-NC-SA 4.0, Wayfinder contributors
-- Date: 2026-12-07

local _, addon = ...

local WF = addon.WF
if not WF then return end
local EventWriter = WF.EventWriter
if not EventWriter then return end

local MODULE_ID = "rewardhook"
local MAX_CHOICES = 10

local isSecret = EventWriter.IsSecret
local call = EventWriter.Call
local number = EventWriter.Number
local first = EventWriter.First
local now = EventWriter.Now

local RewardHook = {}
WF.RewardHook = RewardHook

local subscribers = {} -- key -> fn
local order = {} -- keys in subscription order
local installed = false
local missing -- name of the client function that was missing at install time

local function itemIdOf(link)
    if isSecret(link) or type(link) ~= "string" then return nil end
    return tonumber(link:match("item:(%d+)"))
end

--- The reward choice of a GetQuestReward(index) call, read from the quest
--- frame API now. Always has q (when readable) and at.
function RewardHook.Read(index)
    local info = { q = number(first("GetQuestID")), at = now() }
    local count = number(first("GetNumQuestChoices")) or 0
    index = number(index)
    if count < 1 then return info end
    local offered = {}
    for i = 1, math.min(count, MAX_CHOICES) do
        local ok, link = call("GetQuestItemLink", "choice", i)
        offered[i] = ok and itemIdOf(link) or 0
    end
    info.ro = offered
    if index and index >= 1 and index <= count and index == math.floor(index) then
        info.ch = index
        if offered[index] and offered[index] > 0 then info.ci = offered[index] end
    end
    return info
end

-- The post-hook. Returns at once while nobody is subscribed.
local function onReward(index)
    if #order == 0 then return end
    local ok, info = pcall(RewardHook.Read, index)
    if not ok or not info.q then return end
    local snapshot = {}
    for i, key in ipairs(order) do snapshot[i] = key end
    for _, key in ipairs(snapshot) do
        local fn = subscribers[key]
        if fn then
            local copy = {}
            for field, value in pairs(info) do copy[field] = value end
            WF:Call(key, fn, copy)
        end
    end
end

local function install()
    if installed then return true end
    local hook = rawget(_G, "hooksecurefunc")
    if type(hook) ~= "function" then
        missing = "hooksecurefunc"
        return false
    end
    if type(rawget(_G, "GetQuestReward")) ~= "function" then
        missing = "GetQuestReward"
        return false
    end
    hook("GetQuestReward", WF:Guard(MODULE_ID, onReward))
    installed, missing = true, nil
    return true
end

--- Call fn(info) after every GetQuestReward call until Unsubscribe(key).
--- Installs the hook on the first call. Returns whether the hook is in place.
function RewardHook.Subscribe(key, fn)
    assert(type(key) == "string" and type(fn) == "function", "RewardHook.Subscribe: key and fn are required")
    if not subscribers[key] then order[#order + 1] = key end
    subscribers[key] = fn
    return install()
end

function RewardHook.Unsubscribe(key)
    if not subscribers[key] then return end
    subscribers[key] = nil
    for i = #order, 1, -1 do
        if order[i] == key then table.remove(order, i) end
    end
end

function RewardHook.Status()
    return { installed = installed, subscribers = #order, missing = missing }
end
