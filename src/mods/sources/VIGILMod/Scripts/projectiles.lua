-- Everything thrown or shot that's in the air right now.
-- Looking up an object that's gone freezes the game for about 70ms, and a projectile can be gone any moment.
-- So each one is only read right after it's created, and the brain works out the rest of its flight.
-- The exception is anything that starts out standing still, such as Dubu's log. Those are few, slow down on the way and can lie around
-- for seconds, so they're followed until they're gone, at the price of one such freeze at most.
local Module = {}

local READ_SECONDS = 0.1 -- it should be moving by then. If not, it's followed
local KEEP_SECONDS = 1
local FOLLOW_SECONDS = 4
local SLOWEST = 100 -- units/s. Slower counts as standing still: a log that's waiting to roll has shown about 1

local New = {} -- { path, at }, not read yet. Path strings and plain numbers only, never the objects
local Flying = {} -- { path, name, team, x, y, vx, vy, at, yaw }. x and y are where it was at `at`. `yaw` is only set if it's followed

-- Call once, when the mod loads. The callback runs on the game thread.
function Module.Init()
  NotifyOnNewObject("/Script/Prometheus.PMProjectile", function(projectile)
    pcall(function()
      local path = projectile:GetFullName():match("^%S+%s+(.+)$")
      if path and path:find("PersistentLevel", 1, true) then table.insert(New, { path = path, at = os.clock() }) end
    end)
  end)
end

function Module.Clear()
  New, Flying = {}, {}
end

-- For when we know that one is gone early.
function Module.Forget(path)
  for i, p in ipairs(Flying) do
    if p.path == path then
      table.remove(Flying, i)
      return
    end
  end
end

-- Returns nil if it isn't moving yet, or if it's gone, and then never looks for it again.
local function Read(entry, now, IsLive)
  local projectile = StaticFindObject(entry.path)
  if not IsLive(projectile) then
    entry.gone = true
    return nil
  end
  local pos, velocity = projectile:K2_GetActorLocation(), projectile:GetVelocity()
  local vx, vy = velocity.X, velocity.Y
  local age = now - entry.at
  local stands = vx * vx + vy * vy < SLOWEST * SLOWEST
  if stands and age < READ_SECONDS then return nil end
  -- A log that's done isn't deleted right away. The game parks it in the middle of the map.
  if entry.follow and stands and math.abs(pos.X) < 1 and math.abs(pos.Y) < 1 then
    entry.gone = true
    return nil
  end
  return {
    path = entry.path,
    name = entry.path:match("%.([%w_]+)_%d+$") or "",
    team = projectile.AssignedTeam,
    x = pos.X - vx * age, y = pos.Y - vy * age, vx = vx, vy = vy, at = entry.at,
    yaw = (stands or entry.follow) and projectile:K2_GetActorRotation().Yaw or nil,
  }
end

-- Game thread. Returns everyone's projectiles as { name, team, x, y, vx, vy, at, yaw }.
function Module.Update(now, IsLive, Try)
  local waiting, kept = {}, {}
  for _, entry in ipairs(New) do
    if now - entry.at < KEEP_SECONDS then
      local read = Try("projectile", function() return Read(entry, now, IsLive) end)
      if read then
        table.insert(Flying, read)
      elseif not entry.gone then
        table.insert(waiting, entry)
      end
    end
  end
  for _, p in ipairs(Flying) do
    if p.yaw then
      if now - p.at < FOLLOW_SECONDS then
        local read = Try("followed projectile", function() return Read({ path = p.path, at = p.at, follow = true }, now, IsLive) end)
        if read then table.insert(kept, read) end
      end
    elseif now - p.at < KEEP_SECONDS then
      table.insert(kept, p)
    end
  end
  New, Flying = waiting, kept
  return Flying
end

return Module
