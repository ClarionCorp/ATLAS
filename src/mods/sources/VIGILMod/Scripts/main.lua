local ModName = "VIGILMod"
local ModVersion = "0.15.0"

print(string.format("\n=== %s v%s Loaded (F1 ability watch, F2 scan, F3 goalie, F4 forward, F6 probe, F7 move test, F9 strike test) ===\n", ModName, ModVersion))

-- Read-only probe: can a client read the Core and players, and how often does the Core's position change?

local SAMPLE_MS = 8
local REPORT_SECONDS = 1
local SEARCH_SECONDS = 2
local STALL_SECONDS = 1

local Running = false
local Generation = 0

-- Only the path string is kept between ticks. A cached UObject crashes once it's garbage collected.
local ControllerPath = nil
local LastSearch = -SEARCH_SECONDS

local SeenErrors = {}
local Stats = nil
local LastPos, LastRep = nil, nil
local LastSampleAt = nil

local function Log(fmt, ...)
  print(string.format("[%s] " .. fmt .. "\n", ModName, ...))
end

-- Runs a read and logs each distinct failure once, so a bad field doesn't spam the log at sample rate.
local function Try(label, fn)
  local ok, result = pcall(fn)
  if ok then return result end
  local key = label .. ": " .. tostring(result)
  if not SeenErrors[key] then
    SeenErrors[key] = true
    Log("FAILED %s", key)
  end
  return nil
end

local function IsLive(obj)
  return obj ~= nil and obj:IsValid()
end

local function ResetStats(now)
  Stats = { since = now, samples = 0, moves = 0, repMoves = 0, maxGap = 0 }
end

-- Copies to plain numbers, so nothing points into game memory after the tick.
local function CopyVector(v)
  return { x = v.X, y = v.Y, z = v.Z }
end

local function Differs(a, b)
  return a.x ~= b.x or a.y ~= b.y or a.z ~= b.z
end

local function FormatVector(v)
  if not v then return "?" end
  return string.format("(%.0f, %.0f, %.0f)", v.x, v.y, v.z)
end

local function GetController(now)
  if ControllerPath then
    local pc = StaticFindObject(ControllerPath)
    if IsLive(pc) then return pc end
    ControllerPath = nil
    Log("Player controller gone, searching again")
  end

  -- FindFirstOf scans every object, so it's throttled.
  if now - LastSearch < SEARCH_SECONDS then return nil end
  LastSearch = now
  local pc = FindFirstOf("PMPlayerControllerGame")
  if not IsLive(pc) or not pc:IsLocalController() then return nil end
  local path = pc:GetFullName():match("^%S+%s+(.+)$")
  if not path or path:find("Default__", 1, true) then return nil end
  ControllerPath = path
  Log("Found player controller: %s", path)
  return pc
end

local function SampleCore(rock)
  local pos = Try("core position", function() return CopyVector(rock:K2_GetActorLocation()) end)
  if pos then
    if LastPos and Differs(pos, LastPos) then Stats.moves = Stats.moves + 1 end
    LastPos = pos
  end

  -- The last location received from the server. The actor's own position may be smoothed between updates.
  local rep = Try("core ReplicatedMovement", function() return CopyVector(rock.ReplicatedMovement.Location) end)
  if rep then
    if LastRep and Differs(rep, LastRep) then Stats.repMoves = Stats.repMoves + 1 end
    LastRep = rep
  end
end

local function ReportPlayer(ps)
  local name = Try("player name", function() return ps.PMDisplayName:ToString() end)
  local team = Try("player team", function() return ps.AssignedTeam end)
  local isLocal = Try("IsLocalPlayer", function() return ps:IsLocalPlayer() end)
  local pos = Try("player position", function()
    local pawn = ps.PawnPrivate
    return IsLive(pawn) and CopyVector(pawn:K2_GetActorLocation()) or nil
  end)
  local cooldowns = {}
  Try("cooldowns", function()
    ps.AbilityLocalUIInfos:ForEach(function(_, elem)
      table.insert(cooldowns, string.format("%.1f", elem:get().RemainingCooldown))
    end)
  end)
  Log("  %s%s team=%s pos=%s cooldowns=[%s]",
    isLocal and "*" or " ", name or "?", tostring(team), FormatVector(pos), table.concat(cooldowns, ", "))
end

local function Report(gs, rock, now)
  local elapsed = now - Stats.since
  local phase = Try("phase", function() return gs.CurrentMatchPhase end)
  Log("phase=%s samples=%.0f/s maxGap=%.0fms", tostring(phase), Stats.samples / elapsed, Stats.maxGap * 1000)

  if rock then
    local velocity = Try("core velocity", function() return CopyVector(rock:GetVelocity()) end)
    local mode = Try("core mode", function() return rock.CurrentRockMode end)
    Log("  core pos=%s vel=%s mode=%s posChanges=%.0f/s netChanges=%.0f/s",
      FormatVector(LastPos), FormatVector(velocity), tostring(mode),
      Stats.moves / elapsed, Stats.repMoves / elapsed)
  else
    Log("  core: none")
  end

  Try("PlayerArray", function()
    gs.PlayerArray:ForEach(function(_, elem)
      local ps = elem:get()
      if IsLive(ps) then ReportPlayer(ps) end
    end)
  end)
end

-- Game thread only.
local function Tick()
  local now = os.clock()
  local pc = GetController(now)
  if not pc then return end
  local world = pc:GetWorld()
  local gs = IsLive(world) and world.GameState or nil
  if not IsLive(gs) then return end

  if LastSampleAt then Stats.maxGap = math.max(Stats.maxGap, now - LastSampleAt) end
  LastSampleAt = now
  Stats.samples = Stats.samples + 1

  local rock = Try("CurrentRock", function() return gs.CurrentRock end)
  if IsLive(rock) then
    SampleCore(rock)
  else
    rock, LastPos, LastRep = nil, nil, nil
  end

  if now - Stats.since >= REPORT_SECONDS then
    Report(gs, rock, now)
    ResetStats(now)
  end
end

local function Start()
  Running = true
  Generation = Generation + 1
  local generation = Generation
  SeenErrors = {}
  LastPos, LastRep, LastSampleAt = nil, nil, nil
  LastSearch = -SEARCH_SECONDS
  ResetStats(os.clock())
  Log("Probe started")

  -- One queued tick at a time, so ticks can't pile up during a load.
  local queuedAt = nil
  LoopAsync(SAMPLE_MS, function()
    if not Running or generation ~= Generation then return true end
    local now = os.clock()
    if queuedAt and now - queuedAt < STALL_SECONDS then return false end
    queuedAt = now
    ExecuteInGameThread(function()
      if Running and generation == Generation then Try("tick", Tick) end
      queuedAt = nil
    end)
    return false
  end)
end

RegisterKeyBind(Key.F6, function()
  if Running then
    Running = false
    Log("Probe stopped")
  else
    Start()
  end
end)

-- Action tests: do the controller's own functions work when called from a client?
-- Each step is scheduled from the keybind's thread, because queuing one game-thread action from another isn't safe.

local PHASE_IN_GAME = 5
local MODE_SCORED_WITH = 4
local SLOT_STRIKE = 1
local TestBusy = false

local function RunSteps(name, steps)
  if TestBusy then
    Log("%s: another test is still running", name)
    return false
  end
  TestBusy = true
  local lastDelay = 0
  for _, step in ipairs(steps) do
    lastDelay = math.max(lastDelay, step.at)
    ExecuteWithDelay(step.at, function()
      ExecuteInGameThread(function()
        local ok, err = pcall(step.run)
        if not ok then Log("%s FAILED at %dms: %s", name, step.at, tostring(err)) end
      end)
    end)
  end
  ExecuteWithDelay(lastDelay + 200, function()
    TestBusy = false
  end)
  return true
end

-- Returns the controller, its PlayerState and the GameState, or nil outside live play.
local function GetLivePlay(name)
  LastSearch = -SEARCH_SECONDS
  local pc = GetController(os.clock())
  local world = pc and pc:GetWorld()
  local gs = IsLive(world) and world.GameState or nil
  if not IsLive(gs) or gs.CurrentMatchPhase ~= PHASE_IN_GAME then
    Log("%s: only works during live play", name)
    return nil
  end
  local ps = pc.PlayerState
  if not IsLive(ps) or not IsLive(ps.PawnPrivate) then
    Log("%s: no character", name)
    return nil
  end
  return pc, ps, gs
end

local function Vec(x, y, z)
  return { X = x, Y = y, Z = z }
end

local function LogCore(label, gs, ps)
  local rock = gs.CurrentRock
  if not IsLive(rock) then
    Log("  %s: no Core", label)
    return
  end
  local me = CopyVector(ps.PawnPrivate:K2_GetActorLocation())
  local core = CopyVector(rock:K2_GetActorLocation())
  local dx, dy = core.x - me.x, core.y - me.y
  Log("  %s: me=%s core=%s coreVel=%s distance=%.0f", label, FormatVector(me), FormatVector(core),
    FormatVector(CopyVector(rock:GetVelocity())), math.sqrt(dx * dx + dy * dy))
end

local function GetCoreInPlay(name, gs)
  local rock = gs.CurrentRock
  if not IsLive(rock) or rock.CurrentRockMode == MODE_SCORED_WITH then
    Log("%s: no Core in play", name)
    return nil
  end
  return rock
end

-- F7: walk toward the Core for 1.5s. Each press tries the next method.
local MOVE_MS = 1500
local ARRIVE_DISTANCE = 150
local MOVEMENT_NORMAL = 0
local MOVEMENT_AUTOMATIC = 1

local MoveMethods = {
  {
    name = "AddMovementInput",
    drive = function(pc, pawn, dir) pawn:AddMovementInput(dir, 1.0, false) end,
  },
  {
    name = "SetMobileMoveDirection",
    drive = function(pc, pawn, dir) pc:SetMobileMoveDirection(dir) end,
    stop = function(pc) pc:SetMobileMoveDirection(Vec(0, 0, 0)) end,
  },
  {
    name = "SetMovementType(Automatic) + OnMoveToPressed",
    start = function(pc, target)
      pc:SetMovementType(MOVEMENT_AUTOMATIC)
      pc:OnMoveToPressed(target)
    end,
    stop = function(pc)
      pc:ClearMoveToOrder()
      pc:SetMovementType(MOVEMENT_NORMAL)
    end,
  },
}
local NextMoveMethod = 1

RegisterKeyBind(Key.F7, function()
  local method = MoveMethods[NextMoveMethod]
  local active, started = false, false

  local function Check(label)
    return function()
      if not started then return end
      local pc, ps, gs = GetLivePlay("Move test")
      if pc then LogCore(label, gs, ps) end
    end
  end

  local accepted = RunSteps("Move test", {
    { at = 0, run = function()
      local pc, ps, gs = GetLivePlay("Move test")
      local rock = pc and GetCoreInPlay("Move test", gs)
      if not rock then return end
      NextMoveMethod = NextMoveMethod % #MoveMethods + 1
      Log("Move test: %s", method.name)
      LogCore("before", gs, ps)
      started = true
      if method.start then
        local target = CopyVector(rock:K2_GetActorLocation())
        method.start(pc, Vec(target.x, target.y, ps.PawnPrivate:K2_GetActorLocation().Z))
      end
      active = method.drive ~= nil
    end },
    { at = 250, run = Check("250ms") },
    { at = 750, run = Check("750ms") },
    { at = MOVE_MS, run = Check("1500ms") },
    { at = MOVE_MS + 50, run = function()
      active = false
      if not started then return end
      local pc = GetController(os.clock())
      if pc and method.stop then method.stop(pc) end
      Log("Move test: done")
    end },
  })
  if not accepted or not method.drive then return end

  local function Drive()
    local pc, ps, gs = GetLivePlay("Move test")
    local rock = pc and GetCoreInPlay("Move test", gs)
    if not rock then
      active = false
      return
    end
    local me = CopyVector(ps.PawnPrivate:K2_GetActorLocation())
    local core = CopyVector(rock:K2_GetActorLocation())
    local dx, dy = core.x - me.x, core.y - me.y
    local distance = math.sqrt(dx * dx + dy * dy)
    local dir = distance > ARRIVE_DISTANCE and Vec(dx / distance, dy / distance, 0) or Vec(0, 0, 0)
    method.drive(pc, ps.PawnPrivate, dir)
  end

  local deadline = os.clock() + (MOVE_MS + 50) / 1000
  local queued = false
  LoopAsync(SAMPLE_MS, function()
    if os.clock() > deadline then return true end
    if queued or not active then return false end
    queued = true
    ExecuteInGameThread(function()
      if active then
        local ok, err = pcall(Drive)
        if not ok then
          active = false
          Log("Move test FAILED: %s", tostring(err))
        end
      end
      queued = false
    end)
    return false
  end)
end)

-- F9: Strike aimed at the Core from code. Point the mouse away from the Core to see which one wins.
local function LogAim(label, pc)
  Log("  %s: mouseWorld=%s mouseOffset=%s look=(%.2f, %.2f)", label,
    FormatVector(CopyVector(pc.CurrentMouseWorldPosition)), FormatVector(CopyVector(pc.CurrentMouseWorldOffset)),
    pc.CurrentLookVector.X, pc.CurrentLookVector.Y)
end

local function AimAtCore(pc, ps, rock)
  local me = CopyVector(ps.PawnPrivate:K2_GetActorLocation())
  local core = CopyVector(rock:K2_GetActorLocation())
  local dx, dy = core.x - me.x, core.y - me.y
  local distance = math.max(math.sqrt(dx * dx + dy * dy), 1)
  local position, offset, look = pc.CurrentMouseWorldPosition, pc.CurrentMouseWorldOffset, pc.CurrentLookVector
  position.X, position.Y = core.x, core.y
  offset.X, offset.Y = dx, dy
  look.X, look.Y = dx / distance, dy / distance
end

RegisterKeyBind(Key.F9, function()
  local pressed = false

  local function Check(label)
    return function()
      if not pressed then return end
      local pc, ps, gs = GetLivePlay("Strike test")
      if not pc then return end
      LogCore(label, gs, ps)
      LogAim(label, pc)
    end
  end

  RunSteps("Strike test", {
    { at = 0, run = function()
      local pc, ps, gs = GetLivePlay("Strike test")
      local rock = pc and GetCoreInPlay("Strike test", gs)
      if not rock then return end
      Log("Strike test: aiming at the Core")
      LogCore("before", gs, ps)
      LogAim("mouse aim", pc)
      AimAtCore(pc, ps, rock)
      LogAim("our aim", pc)
      pressed = true
      pc:ForceAbilityPressForSlot(SLOT_STRIKE)
    end },
    { at = 60, run = function()
      if not pressed then return end
      local pc = GetController(os.clock())
      if not pc then return end
      local ps, world = pc.PlayerState, pc:GetWorld()
      -- Aim again in case Strike reads it on release. The release must happen even if this fails.
      pcall(function() AimAtCore(pc, ps, world.GameState.CurrentRock) end)
      pc:ForceAbilityReleaseForSlot(SLOT_STRIKE)
    end },
    { at = 150, run = Check("150ms") },
    { at = 350, run = Check("350ms") },
    { at = 700, run = Check("700ms") },
  })
end)

-- F3 and F4: the bot itself.
require("bot").Init({ Log = Log, Try = Try, IsLive = IsLive, GetController = GetController })

-- F2: find the goal locks.
require("scan").Init({ Log = Log, Try = Try, IsLive = IsLive, GetController = GetController })

-- F1: find out what we can see of other players' abilities.
require("abilities").Init({ IsLive = IsLive, GetController = GetController, Log = Log })
