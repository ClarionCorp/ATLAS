-- Changes the game's stats from micropatch.json, through the same system the official servers use. The game sends the patch
-- to every player who joins, so nothing is needed on their side. The native half is in the DLL (see micropatch.hpp).
--
-- micropatch.json maps an object's path to the properties to change:
--   {
--     "/Game/Prometheus/Blueprints/Abilities/Strike/GA_Strike.GA_Strike_C": { "MaxCharges": 2 }
--   }
-- - Blueprint classes end in _C. Data assets don't, e.g. /Game/.../TrainingData/TD_KOKing.TD_KOKing.
-- - Structs only need the fields that change: { "DurationMagnitude": { "ScalableFloatMagnitude": { "Value": 5 } } }
-- - Arrays are replaced as a whole, so they need every element.
-- - Enums are their name as a string.
-- - Order matters: changing a class also changes its child classes, so put a child's own value after its parent's.
-- To get the official servers' patch, press F9 in ATLASClientMod after joining one of their matches.
local Micropatch = {}

local FILE = debug.getinfo(1, "S").source:match("^@?(.*[/\\])") .. "micropatch.json"

local Deps = nil
local Tried = false -- the first match applies the patch, and the game keeps it for the ones after
local Active = false

local function Log(fmt, ...)
  Deps.Log("Micropatch: " .. fmt, ...)
end

local function Fail(fmt, ...)
  local message = string.format(fmt, ...)
  Log("%s", message)
  return false, message
end

local VALUE_DEPTH = 2 -- file -> object -> property value

-- Returns a list of { object, property, json }, or nil and an error message. No file means no changes.
local function ReadFile()
  local file = io.open(FILE, "r")
  if not file then return {} end
  local text = file:read("a"):gsub("^\239\187\191", "") -- UTF-8 BOM
  file:close()

  local ok, patch = pcall(Deps.Decode, text, VALUE_DEPTH)
  if not ok then return nil, tostring(patch) end
  if type(patch) ~= "table" or not patch.isObject then return nil, "expected an object" end

  local entries = {}
  for _, item in ipairs(patch) do
    local object, properties = item[1], item[2]
    if type(properties) ~= "table" or not properties.isObject then return nil, object .. ": expected an object" end
    for _, change in ipairs(properties) do
      local property, value = change[1], change[2]
      -- The game looks the value up by the property's name, and stops reading at a line break.
      local json = string.format('{"%s":%s}', property, value):gsub("[\r\n]+", " ")
      entries[#entries + 1] = { object = object, property = property, json = json }
    end
  end
  return entries
end

-- FMicropatchSet as ImportText.
local function PatchSetText(entries)
  if #entries == 0 then return "()" end
  local properties = {}
  for i, entry in ipairs(entries) do
    properties[i] = string.format("(Object=%s,PropertyName=%s,PropertyJson=%s)",
      Deps.Quote(entry.object), Deps.Quote(entry.property), Deps.Quote(entry.json))
  end
  return "(ObjectProperties=(" .. table.concat(properties, ",") .. "))"
end

-- Reads micropatch.json again and replaces the active patch. Must run on the game thread, while hosting a match.
function Micropatch.Apply(gm)
  Tried = true
  if not ATLASHost_ApplyMicropatch then return Fail("off, this mod's dlls/main.dll is out of date") end

  local entries, err = ReadFile()
  if not entries then return Fail("micropatch.json can't be used, so nothing changed: %s", err) end
  if #entries == 0 and not Active then
    Log("no changes in micropatch.json")
    return true, "No changes"
  end

  local pc = Deps.GetLocalPlayerController()
  if not pc then return Fail("no local PlayerController found") end
  local ok, message = ATLASHost_ApplyMicropatch(pc:GetAddress(), PatchSetText(entries))
  if not ok then return Fail("%s", message) end
  Active = #entries > 0
  if not Active then
    gm:OnMicropatchApplied({}) -- the game only tells players about a patch that changes something
    Log("removed")
    return true, "Removed"
  end

  -- The game skips these without saying so.
  local skipped = 0
  for _, entry in ipairs(entries) do
    local problem = ATLASHost_CheckMicropatch(entry.object, entry.property)
    if problem then
      skipped = skipped + 1
      Log("skipped %s of %s: %s", entry.property, entry.object, problem)
    end
  end
  message = string.format("applied %d changes, skipped %d", #entries - skipped, skipped)
  Log("%s", message)
  return skipped == 0, message
end

-- Runs every tick.
function Micropatch.Check(gm)
  if gm and not Tried then Micropatch.Apply(gm) end
end

function Micropatch.Init(deps)
  Deps = deps
end

return Micropatch
