-- Things players put down that stay for a while and knock everything away. For now, only Rune's pillars.
-- The game itself tells us when one appears, breaks or runs out. So nothing has to be looked up, which freezes the game for about 70ms
-- if the object is gone.
local Module = {}

local PILLAR = "/Game/Prometheus/Characters/ManipulatingMastermind/Abilities/Pillar/HV_Pillar.HV_Pillar_C:"
local APPEARS = "ReceiveBeginPlay"
local GOES = { "DisablePillar", "OnDisabledAndMarkedForDestruction", "ReceiveEndPlay" } -- whichever comes first
local TRY_SECONDS = 5 -- between two tries to listen, in case his abilities aren't loaded yet

-- Measured on 2026-12-26 with src/debug/drill.ts.
local START_RADIUS, END_RADIUS = 75, 150
local GROW_SECONDS = 0.33
local LONGEST = 2.2 -- they last 1.95s. Only in case we miss one going
local MAX_LINES = 40 -- in the log

local Standing = {} -- by name: { name, team, x, y, at }. Plain values only, never the objects
local listening, triedAt = false, -math.huge
local lines = 0
local Log = function() end

-- Call once, when the mod loads.
function Module.Init(log)
  Log = function(...)
    lines = lines + 1
    if lines <= MAX_LINES then log(...) end
  end
end

function Module.Clear()
  Standing = {}
end

-- `fn` gets the pillar and its name. It runs in the middle of the game's own work, so it should only read.
local function Hook(event, fn)
  local ok, err = pcall(RegisterHook, PILLAR .. event, function(context)
    local fine, problem = pcall(function()
      local pillar = context:get()
      fn(pillar, pillar:GetFName():ToString())
    end)
    if not fine then Log("Pillar error in %s: %s", event, tostring(problem)) end
  end)
  if not ok then Log("Can't listen for %s of pillars: %s", event, tostring(err)) end
end

local function Listen(IsLive)
  if not IsLive(StaticFindObject(PILLAR .. APPEARS)) then return end
  listening = true
  Hook(APPEARS, function(pillar, name)
    local pos, team = pillar:K2_GetActorLocation(), pillar.AssignedTeam
    Standing[name] = { name = name, team = team, x = pos.X, y = pos.Y, at = os.clock() }
    Log("%s of team %s at (%.0f, %.0f)", name, tostring(team), pos.X, pos.Y)
  end)
  for _, event in ipairs(GOES) do
    Hook(event, function(_, name)
      local pillar = Standing[name]
      Standing[name] = nil
      if pillar then Log("%s gone after %.2fs (%s)", name, os.clock() - pillar.at, event) end
    end)
  end
  Log("Listening for pillars")
end

-- Game thread. `runes` are the players who can make pillars. Without any, there's nothing to listen for.
-- Returns the pillars as { name, team, x, y, r, at, grown }.
function Module.Update(runes, now, IsLive, Try)
  if #runes > 0 and not listening and now - triedAt > TRY_SECONDS then
    triedAt = now
    Try("listening for pillars", function() Listen(IsLive) end)
  end

  local pillars = {}
  for name, pillar in pairs(Standing) do
    local age = now - pillar.at
    if age > LONGEST then
      Standing[name] = nil
    else
      pillar.r = START_RADIUS + (END_RADIUS - START_RADIUS) * math.min(math.max(age / GROW_SECONDS, 0), 1)
      pillar.grown = age >= GROW_SECONDS
      table.insert(pillars, pillar)
    end
  end
  return pillars
end

return Module
