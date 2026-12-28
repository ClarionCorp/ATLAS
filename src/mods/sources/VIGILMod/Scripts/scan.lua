-- F2: lists every solid shape in the arena, plus everything belonging to the goal locks ("Breakout") and goal doors ("MovingGoalWall").
-- Read-only. Finding every component is slow, so expect a short freeze.
local Module = {}

local Log, IsLive, GetController

local function Read(fn)
  local ok, result = pcall(fn)
  if ok and result ~= nil then return result end
  return nil
end

local function Vector(v)
  return v and string.format("(%.0f, %.0f, %.0f)", v.X, v.Y, v.Z) or "?"
end

-- "Class /Game/Map.Map:PersistentLevel.Thing_3.Mesh" -> "Class Thing_3.Mesh"
local function ShortName(object)
  return (object:GetFullName():gsub("%S*PersistentLevel%.", ""))
end

local function Shape(component)
  local box = Read(function()
    local v = component:GetScaledBoxExtent()
    return "box half-size=" .. Vector(v)
  end)
  if box then return box end

  local capsule = Read(function()
    return string.format("capsule radius=%.0f half-height=%.0f",
      component:GetScaledCapsuleRadius(), component:GetScaledCapsuleHalfHeight())
  end)
  if capsule then return capsule end

  local sphere = Read(function() return string.format("sphere radius=%.0f", component:GetScaledSphereRadius()) end)
  if sphere then return sphere end

  return Read(function()
    local mesh = component.StaticMesh
    if not IsLive(mesh) then return nil end
    local bounds = mesh:GetBounds()
    return string.format("mesh=%s center=%s half-size=%s, before scale",
      mesh:GetFName():ToString(), Vector(bounds.Origin), Vector(bounds.BoxExtent))
  end) or "no shape"
end

local function Describe(component, position)
  local rotation = Read(function() return component:K2_GetComponentRotation() end)
  local class = Read(function() return component:GetOwner():GetClass():GetFName():ToString() end)
  return string.format("%s | class=%s | at %s yaw=%.0f scale=%s | collision=%s profile=%s visible=%s | %s",
    ShortName(component), tostring(class), Vector(position), rotation and rotation.Yaw or 0,
    (Read(function()
      local v = component:K2_GetComponentScale()
      return string.format("(%.2f, %.2f, %.2f)", v.X, v.Y, v.Z)
    end) or "?"),
    tostring(Read(function() return component:GetCollisionEnabled() end)),
    tostring(Read(function() return component:GetCollisionProfileName():ToString() end)),
    tostring(Read(function() return component:IsVisible() end)),
    Shape(component))
end

-- The mod's own folder, so the file ends up in the repo.
local function OpenFile()
  local folder = debug.getinfo(1, "S").source:match("^@?(.*)[/\\]Scripts[/\\]")
  if not folder then return nil end
  local path = string.format("%s/scan-%s.txt", folder, os.date("%Y-%m-%dT%H-%M-%S"))
  return io.open(path, "w"), path
end

-- Game thread.
local function Scan()
  local pc = GetController(os.clock())
  local world = pc and pc:GetWorld()
  if not IsLive(world) or not IsLive(world.GameState) then
    Log("Scan: not in a match")
    return
  end

  local goals = {}
  for _, volume in ipairs(FindAllOf("PMScoreVolume") or {}) do
    if IsLive(volume) then table.insert(goals, volume:K2_GetActorLocation()) end
  end
  if #goals == 0 then
    Log("Scan: no goals found")
    return
  end

  local lines = {}
  for _, component in ipairs(FindAllOf("PrimitiveComponent") or {}) do
    local position = Read(function() return IsLive(component) and component:K2_GetComponentLocation() or nil end)
    local inMatch = position and component:GetFullName():find("PersistentLevel", 1, true)
    if inMatch then
      local wanted = Read(function()
        local name = component:GetFullName()
        return component:GetCollisionEnabled() > 0 or name:find("Breakout", 1, true) ~= nil or name:find("MovingGoalWall", 1, true) ~= nil
      end)
      if wanted then table.insert(lines, Read(function() return Describe(component, position) end) or "unreadable component") end
    end
  end
  table.sort(lines)

  local file, path = OpenFile()
  if not file then
    Log("Scan: found %d shapes, but couldn't create the file", #lines)
    return
  end
  file:write(string.format("%s\nphase=%s\n", world:GetFullName(), tostring(world.GameState.CurrentMatchPhase)))
  for _, goal in ipairs(goals) do file:write("goal at ", Vector(goal), "\n") end
  file:write(table.concat(lines, "\n"), "\n")
  file:close()
  Log("Scan: %d shapes saved to %s", #lines, path)
end

function Module.Init(helpers)
  Log, IsLive, GetController = helpers.Log, helpers.IsLive, helpers.GetController

  RegisterKeyBind(Key.F2, function()
    ExecuteInGameThread(function() helpers.Try("scan", Scan) end)
  end)
end

return Module
