-- Which energy orbs can be picked up right now.
-- Looking up an orb that's gone freezes the game for about 70ms, and asking the engine for a list of them seems to crash it.
-- So the game tells us when one is created, we watch it until it's ready, and then only follow who walks over it.
local Module = {}

local PICKUP_RANGE = 140 -- measured on 141 pickups: the player was always within this
local CHECK_SECONDS = 0.1

local Orbs = {} -- path strings and plain numbers only, never the objects
local LastCheck = 0

-- Call once, when the mod loads. The callback runs on the game thread.
function Module.Init()
  NotifyOnNewObject("/Script/Prometheus.PMPowerUp", function(orb)
    pcall(function()
      local path = orb:GetFullName():match("^%S+%s+(.+)$")
      if path and path:find("PersistentLevel", 1, true) then table.insert(Orbs, { path = path }) end
    end)
  end)
end

function Module.Clear()
  Orbs = {}
end

-- Returns false once there's nothing left to watch.
local function Watch(orb, IsLive)
  local collision = StaticFindObject(orb.path .. ".Collision")
  if not IsLive(collision) then return false end
  if collision:GetCollisionEnabled() > 0 then
    local pos = collision:K2_GetComponentLocation()
    orb.x, orb.y, orb.ready = pos.X, pos.Y, true
  end
  return true
end

local function IsTaken(orb, players)
  for _, p in ipairs(players) do
    if (p.x - orb.x) ^ 2 + (p.y - orb.y) ^ 2 < PICKUP_RANGE ^ 2 then return true end
  end
  return false
end

-- Game thread. `players` is where every player is. Returns the ready orbs as { x, y }.
function Module.Update(players, now, IsLive, Try)
  local check = now - LastCheck >= CHECK_SECONDS
  if check then LastCheck = now end

  local kept, ready = {}, {}
  for _, orb in ipairs(Orbs) do
    local keep = true
    if orb.ready then
      keep = not IsTaken(orb, players)
    elseif check then
      keep = Try("orb", function() return Watch(orb, IsLive) end)
    end
    if keep then
      table.insert(kept, orb)
      if orb.ready then table.insert(ready, orb) end
    end
  end
  Orbs = kept
  return ready
end

return Module
