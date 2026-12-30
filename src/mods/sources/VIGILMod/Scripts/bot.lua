-- Sends live snapshots to the bot and carries out its latest intent.
-- Game objects are only touched on the game thread. Pipes are only touched on the async thread, where a slow bot can't freeze the game.
local Module = {}
local Cooldowns = require("cooldowns")
local Orbs = require("orbs")
local Callouts = require("callouts")
local Projectiles = require("projectiles")
local Creations = require("creations")

local STATE_PIPE = "\\\\.\\pipe\\vigil-state"
local INTENT_PIPE = "\\\\.\\pipe\\vigil-intent"
-- For a bot on Linux, with the game in Wine. Z: is the Linux file system there.
local STATE_FIFO = "Z:\\tmp\\vigil-state"
local INTENT_FIFO = "Z:\\tmp\\vigil-intent"

local LOOP_MS = 8
local RECONNECT_SECONDS = 1
local STALL_SECONDS = 1
local INTENT_TIMEOUT = 0.25
local PRESS_SECONDS = 0 -- release on the next tick, about 11ms after the press
local PRESS_GAP_SECONDS = 0.25 -- lets the cooldown show up before pressing the same ability again
local GOAL_SEARCH_SECONDS = 2
local ARENA_SECONDS = 0.1 -- how often to check the locks and goal doors
local FORTRESS_TAG = "CoolDown.SlamWall" -- Dubu's special, which leaves walls behind
local FORTRESS_LOOKS = { 0.8, 1.5 } -- seconds after it's used to look for those walls. The second only if the first finds none
local RUNE = "CD_ManipulatingMastermind" -- he leaves pillars behind
local REPORT_SECONDS = 5
local PHASE_IN_GAME = 5
local CORE_TICK = "/Game/Prometheus/Blueprints/Core/Rock_Base.Rock_Base_C:ReceiveTick"
local CORE_TICK_FRESH = 0.1 -- the Core is updating if its last update was this recent
local CORE_TICK_GONE = 3 -- after this long without one, press right away instead
local HOOK_SECONDS = 2 -- how often to try listening for it

local Log, Try, IsLive, GetController
local Reload = nil -- host only: loads all this code again, returns false if that failed
local WasConnected = false
local CurrentRun = 0
local Role = nil -- "forward" or "goalie" while the bot is on. Set by key, whatever role the lobby gave us
local Body = nil -- how to find and control the characters we play as. See ClientBody

local function PointJson(p)
  return p and string.format('{"x":%.1f,"y":%.1f}', p.x, p.y) or "null"
end

local function Position(actor)
  local v = actor:K2_GetActorLocation()
  return { x = v.X, y = v.Y }
end

-- Averages the volumes in case a map has several per goal. TeamToScoreFor is the team that scores there.
local function FindGoals()
  local sums = {}
  for _, volume in ipairs(FindAllOf("PMScoreVolume") or {}) do
    if IsLive(volume) then
      local team, pos = volume.TeamToScoreFor, Position(volume)
      local sum = sums[team] or { x = 0, y = 0, count = 0 }
      sum.x, sum.y, sum.count = sum.x + pos.x, sum.y + pos.y, sum.count + 1
      sums[team] = sum
    end
  end
  if not sums[1] or not sums[2] then return nil end
  local goals = {}
  for team, sum in pairs(sums) do
    goals[team] = { x = sum.x / sum.count, y = sum.y / sum.count }
    Log("Goal where team %s scores: (%.0f, %.0f), volumes: %d", tostring(team), goals[team].x, goals[team].y, sum.count)
  end
  return goals
end

local function ReadShape(component, class, path, actor)
  local pos = component:K2_GetComponentLocation()
  local shape = { path = path, actor = actor, solid = component:GetCollisionEnabled() > 0,
    x = pos.X, y = pos.Y, yaw = component:K2_GetComponentRotation().Yaw, hx = 0, hy = 0, r = 0 }
  -- Mirrored parts have negative sizes.
  if class == "BoxComponent" then
    local size = component:GetScaledBoxExtent()
    shape.hx, shape.hy = math.abs(size.X), math.abs(size.Y)
  elseif class == "CapsuleComponent" then
    shape.r = math.abs(component:GetScaledCapsuleRadius())
  elseif class == "SphereComponent" then
    shape.r = math.abs(component:GetScaledSphereRadius())
  end
  return shape
end

-- Everything the Core can bounce off. Names are the same on every map scanned so far:
-- RW_* are walls, Terrain_Breakout_* are goal locks, Terrain_MovingGoalWall_* are the doors behind them.
-- Keeps paths and plain numbers only, never the objects. Also returns every path it saw, to tell later what's new.
local function FindArena()
  local shapes, seen = {}, {}
  for _, class in ipairs({ "SphereComponent", "StaticMeshComponent" }) do -- none of the arena's own, but Dubu's walls might be
    for _, component in ipairs(FindAllOf(class) or {}) do
      if IsLive(component) then seen[component:GetFullName():gsub("^%S+ ", "")] = true end
    end
  end
  for _, class in ipairs({ "BoxComponent", "CapsuleComponent" }) do
    for _, component in ipairs(FindAllOf(class) or {}) do
      local path = IsLive(component) and component:GetFullName():gsub("^%S+ ", "") or ""
      seen[path] = true
      local actor, part = path:match("PersistentLevel%.([^%.]+)%.(.+)$")
      local isLock = actor and actor:find("^Terrain_Breakout") ~= nil
      local isDoor = actor and actor:find("^Terrain_MovingGoalWall") ~= nil
      local isWall = actor and (actor:find("^RW_") or actor:find("^Terrain_")) ~= nil
      if isWall and part ~= "WrappingBox" and (isLock or isDoor or component:GetCollisionEnabled() > 0) then
        local shape = ReadShape(component, class, path, actor)
        shape.lock, shape.moves = isLock, isLock or isDoor
        table.insert(shapes, shape)
      end
    end
  end
  if #shapes == 0 then return nil end
  Log("Arena: %d shapes", #shapes)
  return shapes, seen
end

-- Adds the walls that weren't there when the arena was found, and returns how many. Nobody has seen what they're called yet, so this
-- logs everything new and solid once, and takes whatever has a name like a wall's.
local LoggedNew = {}

local function FindFortress(shapes, seen)
  local started, found = os.clock(), 0
  for _, class in ipairs({ "BoxComponent", "CapsuleComponent", "SphereComponent", "StaticMeshComponent" }) do
    for _, component in ipairs(FindAllOf(class) or {}) do
      local path = IsLive(component) and component:GetFullName():gsub("^%S+ ", "") or ""
      local actor = not seen[path] and path:match("PersistentLevel%.([^%.]+)%.") or nil
      if actor and not actor:find("^C_") and component:GetCollisionEnabled() > 0 then
        local shape = ReadShape(component, class, path, actor)
        local kind = class .. " " .. path:match("([^%.]+%.[^%.]+)$"):gsub("_%d+", "")
        if not LoggedNew[kind] then
          LoggedNew[kind] = true
          Log("New and solid: %s, collision=%d at (%.0f, %.0f) yaw=%.0f size=%.0fx%.0f r=%.0f", kind, component:GetCollisionEnabled(),
            shape.x, shape.y, shape.yaw, shape.hx, shape.hy, shape.r)
        end
        local isWall = actor:find("Wall") or actor:find("Terrain") or actor:find("Barrage")
        if isWall and not actor:find("^Proj_") and class ~= "StaticMeshComponent" then
          shape.lock, shape.moves, shape.fortress = false, true, true
          table.insert(shapes, shape)
          seen[path] = true
          found = found + 1
        end
      end
    end
  end
  Log("Fortress: %d walls, took %.0fms", found, (os.clock() - started) * 1000)
  return found
end

-- They're all used up at about the same time, and looking up one that's gone takes long, so one is enough to drop them all.
local function DropFortress(shapes)
  for i = #shapes, 1, -1 do
    if shapes[i].fortress then table.remove(shapes, i) end
  end
end

-- Updates locks, doors and Dubu's walls. Returns false if a lock or door is gone, which means the arena has to be found again.
local function RefreshArena(shapes)
  for _, shape in ipairs(shapes) do
    if shape.moves then
      local component = StaticFindObject(shape.path)
      if not IsLive(component) then
        if not shape.fortress then return false end
        DropFortress(shapes)
        return true
      end
      local pos = component:K2_GetComponentLocation()
      shape.x, shape.y, shape.solid = pos.X, pos.Y, component:GetCollisionEnabled() > 0
    end
  end
  return true
end

local function ArenaJson(shapes)
  local parts = {}
  for _, s in ipairs(shapes) do
    table.insert(parts, string.format('{"name":"%s","lock":%s,"solid":%s,"x":%.0f,"y":%.0f,"yaw":%.0f,"hx":%.0f,"hy":%.0f,"r":%.0f}',
      s.actor, tostring(s.lock), tostring(s.solid), s.x, s.y, s.yaw, s.hx, s.hy, s.r))
  end
  return "[" .. table.concat(parts, ",") .. "]"
end

local function OrbsJson(orbs)
  local parts = {}
  for _, orb in ipairs(orbs) do table.insert(parts, PointJson(orb)) end
  return "[" .. table.concat(parts, ",") .. "]"
end

local function CreationsJson(creations, now)
  local parts = {}
  for _, c in ipairs(creations) do
    table.insert(parts, string.format('{"name":"%s","team":%d,"x":%.1f,"y":%.1f,"r":%.1f,"age":%.3f,"grown":%s}',
      c.name, c.team, c.x, c.y, c.r, now - c.at, tostring(c.grown)))
  end
  return "[" .. table.concat(parts, ",") .. "]"
end

local function ProjectilesJson(projectiles, now)
  local parts = {}
  for _, p in ipairs(projectiles) do
    table.insert(parts, string.format('{"name":"%s","team":%d,"x":%.1f,"y":%.1f,"vx":%.1f,"vy":%.1f,"age":%.3f%s}',
      p.name, p.team, p.x, p.y, p.vx, p.vy, now - p.at, p.yaw and string.format(',"yaw":%.1f', p.yaw) or ""))
  end
  return "[" .. table.concat(parts, ",") .. "]"
end

-- How health works, straight from the game. Logged once, to compare with what the bot assumes.
local LoggedHealthRules = false

local function LogHealthRules(ps)
  LoggedHealthRules = true
  Try("health rules", function()
    Log("Health: staggered knockback bonus=%.2f, starts to come back after %.1fs (light hits %.1fs)",
      ps.StaggeredBonusKnockbackRatio, ps.NoDamageStartRegenTime, ps.LightHitNoDamageRegenTime)
  end)
end

-- `who` is set for characters we control. `listDown` lists a player's running cooldowns. Nil until the cooldown tags are known.
local function PlayerJson(ps, who, listDown)
  local pawn = ps.PawnPrivate
  local cooldowns = {}
  for _, seconds in ipairs(who and Body.Cooldowns(ps) or {}) do table.insert(cooldowns, string.format("%.2f", seconds)) end
  local dead = Try("bot knockout", function() return ps:IsDead() end) == true
  local goalie = nil
  if who then goalie = who.goalie else goalie = Try("bot goalie", function() return ps:IsGoalie() end) == true end
  local name = who and who.name or ps.PMDisplayName:ToString():gsub('[%c"\\]', "")
  -- Left out if it can't be read, so the bot doesn't mistake it for "nothing on cooldown".
  local down = listDown and Try("bot cooldowns", function() return listDown(name, ps.AbilitySystemComponent) end)
  local energy = Try("bot energy", function()
    return string.format(',"energy":%.1f,"maxEnergy":%.1f', ps.AttributeSet.Energy.CurrentValue, ps.AttributeSet.MaxEnergy.CurrentValue)
  end)
  -- Such as CD_CleverSummoner, the same IDs as in assets/characters.ts.
  local character = Try("bot character", function()
    local data = ps.ChosenCharacterData
    return IsLive(data) and string.format(',"character":"%s"', data:GetFName():ToString()) or ""
  end)
  local haste = Try("bot haste", function() return string.format(',"haste":%.2f', ps.AttributeSet.AbilityHaste.CurrentValue) end)
  -- We assume damage counts up from 0, and that they're staggered at the maximum. Not checked in a match yet.
  local health = Try("bot health", function()
    return string.format(',"damage":%.0f,"maxDamage":%.0f,"staggered":%s',
      ps.AttributeSet.Damage.CurrentValue, ps.AttributeSet.MaxDamage.CurrentValue, tostring(ps.bStaggered == true))
  end)
  if not LoggedHealthRules then LogHealthRules(ps) end
  local callout, emote = Callouts.Json(ps, os.clock()), Callouts.EmoteJson(ps, os.clock())
  local said = (callout and ',"callout":' .. callout or "") .. (emote and ',"emote":' .. emote or "")
  local banished = Try("bot banished", function() return ps:IsBanished() end) == true
  -- Where Rune's Shadow Swap goes.
  local hole = character and character:find(RUNE, 1, true) and IsLive(pawn) and Try("bot hole", function()
    local circle = pawn.CurrentTeleportCircle
    return IsLive(circle) and PointJson(Position(circle)) or nil
  end)
  return string.format('{"name":"%s","team":%d,"me":%s,"dead":%s,"goalie":%s,"pos":%s,"cooldowns":[%s]%s%s%s%s%s%s%s%s}',
    name, ps.AssignedTeam, tostring(who ~= nil), tostring(dead), tostring(goalie),
    PointJson(IsLive(pawn) and Position(pawn) or nil), table.concat(cooldowns, ","),
    down and ',"down":' .. down or "", energy or "", character or "", haste or "", health or "", said,
    banished and ',"banished":true' or "", hole and ',"hole":' .. hole or "")
end

local function CoreJson(rock)
  if not IsLive(rock) then return "null" end
  local pos, velocity = Position(rock), rock:GetVelocity()
  return string.format('{"x":%.1f,"y":%.1f,"vx":%.1f,"vy":%.1f,"mode":%d}',
    pos.x, pos.y, velocity.X, velocity.Y, rock.CurrentRockMode)
end

local function SetAim(pc, pawn, aim)
  local me = Position(pawn)
  local dx, dy = aim.x - me.x, aim.y - me.y
  local distance = math.max(math.sqrt(dx * dx + dy * dy), 1)
  local position, offset, look = pc.CurrentMouseWorldPosition, pc.CurrentMouseWorldOffset, pc.CurrentLookVector
  position.X, position.Y = aim.x, aim.y
  offset.X, offset.Y = dx, dy
  look.X, look.Y = dx / distance, dy / distance
end

-- Pressing an ability while the game is still creating something it got from the server crashes the game: the call that should go
-- to the server runs here instead, over and over. ExecuteInGameThread can run us at such a moment, so presses wait for the Core's
-- next update, which is always a safe one.
local Presses = {} -- functions, one per Core update
local CoreTickAt, LastHookTry = -math.huge, -math.huge
local CoreHooked, WarnedGone = false, false

local function ListenToCore(now)
  if CoreHooked or now - LastHookTry < HOOK_SECONDS then return end
  LastHookTry = now
  if not IsLive(StaticFindObject(CORE_TICK)) then return end -- not loaded yet
  local ok, err = pcall(RegisterHook, CORE_TICK, function()
    CoreTickAt = os.clock()
    local press = table.remove(Presses, 1)
    if press then Try("bot press", press) end
  end)
  CoreHooked = true
  Log(ok and "Pressing abilities on the Core's update" or "Can't listen to the Core: %s", tostring(err))
end

local function PressSafely(press)
  local silence = os.clock() - CoreTickAt
  if silence < CORE_TICK_FRESH then
    table.insert(Presses, press)
    return
  end
  Presses = {}
  if silence < CORE_TICK_GONE then return end -- between rounds
  if not WarnedGone then
    WarnedGone = true
    Log("The Core's updates can't be heard, so abilities are pressed right away. That can crash the game")
  end
  press()
end

-- Our own player, on a client. The host brings its own version for the bots it spawns.
-- `who` is one entry from Find's list.
local ClientBody = {
  -- Returns a list of { key, ctrl, ps, goalie, name }, empty while there's nobody to control. Without a name, the game's own is used.
  Find = function(now)
    local pc = GetController(now)
    if pc then ListenToCore(now) end
    return pc and { { key = "me", ctrl = pc, ps = pc.PlayerState, goalie = Role == "goalie" } } or {}
  end,
  -- Seconds left per ability, Strike first.
  Cooldowns = function(ps)
    local seconds = {}
    ps.AbilityLocalUIInfos:ForEach(function(_, elem) table.insert(seconds, elem:get().RemainingCooldown) end)
    return seconds
  end,
  -- Called every tick. Zeros mean stand still.
  Move = function(_, pawn, x, y)
    if x ~= 0 or y ~= 0 then pawn:AddMovementInput({ X = x, Y = y, Z = 0 }, 1.0, false) end
  end,
  Press = function(who, pawn, slot, aim)
    PressSafely(function()
      if not IsLive(who.ctrl) or not IsLive(pawn) then return end
      SetAim(who.ctrl, pawn, aim)
      who.ctrl:ForceAbilityPressForSlot(slot)
    end)
  end,
  Release = function(who, pawn, slot, aim)
    PressSafely(function()
      if not IsLive(who.ctrl) then return end
      if IsLive(pawn) then Try("bot aim", function() SetAim(who.ctrl, pawn, aim) end) end
      who.ctrl:ForceAbilityReleaseForSlot(slot)
    end)
  end,
}

-- ExecuteInGameThread sometimes runs its work on one of the game's animation threads instead. Using an ability from there froze the
-- server. Only the host has the DLL that can tell. On a client, presses wait for the Core's update anyway.
local function IsWrongThread()
  return VIGIL_IsGameThread ~= nil and not VIGIL_IsGameThread()
end

-- `keys` says who each part of the reply is for.
local function ParseReply(line, keys)
  local v = {}
  for token in line:gmatch("%S+") do table.insert(v, tonumber(token)) end
  local size = #v == 1 + 5 * #keys and 5 or 6 -- an older brain doesn't send emotes
  if #v ~= 1 + size * #keys then return nil end
  local orders = {}
  for i, key in ipairs(keys) do
    local at = size * (i - 1) + 2
    orders[key] = {
      moveX = v[at],
      moveY = v[at + 1],
      slot = math.floor(v[at + 2]),
      aim = { x = v[at + 3], y = v[at + 4] },
      emote = size == 6 and math.floor(v[at + 5]) or 0,
    }
  end
  return { n = v[1], orders = orders }
end

local function Run(run)
  local state, intentPipe = nil, nil
  local lastConnectAt = -RECONNECT_SECONDS
  local queuedAt = nil
  local reloading = false

  -- Shared between the two threads. Plain values only.
  local snapshot = nil -- { n, line, at, keys }, waiting to be sent
  local intent = nil
  local intentAt = 0
  local walls, sentWalls = nil, nil -- JSON. Only sent when it changes

  local n = 0
  local goals, lastGoalSearch = nil, -GOAL_SEARCH_SECONDS
  local arena, lastArenaSearch, lastArenaCheck = nil, -GOAL_SEARCH_SECONDS, 0
  local arenaPaths = {} -- everything that was there when the arena was found
  local fortress = { up = 0, looks = {} } -- how many players have it on cooldown, and when to look for walls
  local listDown = nil
  local live = false
  Orbs.Clear() -- anything from while the bot was off may be gone by now
  Projectiles.Clear()
  Creations.Clear()
  local hands = {} -- per key: the ability being held, and when and where it was pressed
  local stats = { since = os.clock(), count = 0, total = 0, worst = 0 }
  local cost = { count = 0, total = 0, worst = 0 } -- how long each tick holds up the game
  local skipped = 0 -- ticks that came on the wrong thread

  local function Disconnect()
    if state then pcall(function() state:close() end) end
    if intentPipe then pcall(function() intentPipe:close() end) end
    state, intentPipe, snapshot, intent, sentWalls = nil, nil, nil, nil, nil
  end

  local function Connect(now)
    if now - lastConnectAt < RECONNECT_SECONDS then return end
    lastConnectAt = now
    intentPipe = io.open(INTENT_PIPE, "r+b")
    state = intentPipe and io.open(STATE_PIPE, "r+b")
    if not intentPipe then
      -- One way only. With "r+b" we'd be holding both ends, and never notice the bot closing its own.
      intentPipe = io.open(INTENT_FIFO, "rb")
      state = intentPipe and io.open(STATE_FIFO, "wb")
    end
    if state then
      Log("Connected to the bot")
      reloading = Reload ~= nil and WasConnected
      WasConnected = true
    else
      Disconnect()
    end
  end

  -- Async thread. Blocks until the bot answers.
  local function Exchange()
    local sent = snapshot
    snapshot = nil
    local line, latest = sent.line, walls
    if latest and latest ~= sentWalls then
      line = line:sub(1, -3) .. ',"walls":' .. latest .. "}\n"
      sentWalls = latest
    end
    assert(state:write(line))
    assert(state:flush())
    local line = intentPipe:read("l")
    if not line then error("the bot closed the pipe") end
    local reply = ParseReply(line, sent.keys)
    if not reply or reply.n ~= sent.n then
      intent = nil
      return
    end
    reply.readAt = sent.at
    intent, intentAt = reply, os.clock()
  end

  local function Release(who, pawn)
    local hand = hands[who.key]
    local slot = hand.pressed
    hand.pressed = nil
    Body.Release(who, pawn, slot, hand.aim)
  end

  -- Game thread. Stands still without an order.
  local function Act(who, pawn, order, now)
    local hand = hands[who.key]
    if hand.pressed and now - hand.at >= PRESS_SECONDS then Release(who, pawn) end
    if not order then
      Body.Move(who, pawn, 0, 0)
      return
    end

    Body.Move(who, pawn, order.moveX, order.moveY)
    if order.slot > 0 and not hand.pressed and (order.slot ~= hand.last or now - hand.at >= PRESS_GAP_SECONDS) then
      hand.pressed, hand.aim, hand.at, hand.last = order.slot, order.aim, now, order.slot
      Body.Press(who, pawn, order.slot, order.aim)
    end
  end

  -- Game thread.
  local function ActAll(mine, phase, now)
    local latest = intent and now - intentAt <= INTENT_TIMEOUT and intent or nil
    local fresh = phase == PHASE_IN_GAME and latest or nil
    for _, who in ipairs(mine) do
      -- Also between rounds, to celebrate. Only the host's Body can do this so far.
      local order = latest and latest.orders[who.key]
      if order and order.emote > 0 then
        local emote = order.emote
        order.emote = 0 -- the same reply can be used for several ticks
        if Body.Emote then Try("bot emote", function() Body.Emote(who, emote) end) end
      end

      local hand = hands[who.key] or { at = -PRESS_GAP_SECONDS }
      hands[who.key] = hand
      -- Separately, so trouble with one doesn't stop the others.
      Try("bot action", function()
        local pawn = who.ps.PawnPrivate
        if IsLive(pawn) then
          Act(who, pawn, fresh and fresh.orders[who.key], now)
        elseif hand.pressed then
          Release(who, nil)
        end
      end)
    end

    -- Time from reading the game to acting on it, counted once per reply.
    if fresh and fresh.readAt then
      local ms = (now - fresh.readAt) * 1000
      stats.count, stats.total, stats.worst = stats.count + 1, stats.total + ms, math.max(stats.worst, ms)
      fresh.readAt = nil
    end
  end

  -- Game thread.
  local function Tick()
    local now = os.clock()
    local found = Body.Find(now)
    if #found == 0 then
      goals, arena, listDown, hands, intent, snapshot = nil, nil, nil, {}, nil, nil
      Orbs.Clear()
      Projectiles.Clear()
      Creations.Clear()
      return
    end
    local world = found[1].ctrl:GetWorld()
    local gs = IsLive(world) and world.GameState or nil
    local mine, byAddress = {}, {}
    for _, who in ipairs(found) do
      if IsLive(who.ps) then
        table.insert(mine, who)
        byAddress[who.ps:GetAddress()] = who
      end
    end
    if not IsLive(gs) or #mine == 0 then return end

    local phase = gs.CurrentMatchPhase
    ActAll(mine, phase, now)

    -- FindAllOf is slow, so it stops as soon as both goals are known.
    if not goals and now - lastGoalSearch >= GOAL_SEARCH_SECONDS then
      lastGoalSearch = now
      goals = Try("bot goals", FindGoals)
      if goals and not listDown then
        local tags = Try("bot cooldown tags", function() return Cooldowns.Find(IsLive) end) or {}
        Log("Cooldown tags: %d", #tags)
        listDown = #tags > 0 and Cooldowns.Track(tags) or nil
      end
    end

    if not arena and now - lastArenaSearch >= GOAL_SEARCH_SECONDS then
      lastArenaSearch = now
      arena = Try("bot arena", function()
        local shapes, seen = FindArena()
        arenaPaths = seen
        return shapes
      end)
      walls = arena and ArenaJson(arena) or walls
    elseif arena and now - lastArenaCheck >= ARENA_SECONDS then
      lastArenaCheck = now
      if Try("bot locks", function() return RefreshArena(arena) end) then
        walls = ArenaJson(arena)
      else
        arena = nil
      end
    end

    if arena and fortress.looks[1] and now >= fortress.looks[1] then
      table.remove(fortress.looks, 1)
      if (Try("bot fortress", function() return FindFortress(arena, arenaPaths) end) or 0) > 0 then
        fortress.looks = {}
        walls = ArenaJson(arena)
      end
    end

    if live and phase ~= PHASE_IN_GAME then -- they don't last past the round
      Orbs.Clear()
      Projectiles.Clear()
      Creations.Clear()
    end
    live = phase == PHASE_IN_GAME

    local players, keys, spots, runes = {}, {}, {}, {}
    gs.PlayerArray:ForEach(function(_, elem)
      local ps = elem:get()
      if not IsLive(ps) or ps.bIsSpectator or (ps.AssignedTeam ~= 1 and ps.AssignedTeam ~= 2) then return end
      local who = byAddress[ps:GetAddress()]
      local json = Try("bot player", function() return PlayerJson(ps, who, listDown) end)
      if json then
        table.insert(players, json)
        if json:find(RUNE, 1, true) then table.insert(runes, ps) end
        if who then table.insert(keys, who.key) end
      end
      if IsLive(ps.PawnPrivate) then table.insert(spots, Position(ps.PawnPrivate)) end
    end)

    local _, up = table.concat(players):gsub(FORTRESS_TAG, "")
    if up > fortress.up then
      fortress.looks = {}
      for _, seconds in ipairs(FORTRESS_LOOKS) do table.insert(fortress.looks, now + seconds) end
    end
    fortress.up = up

    local orbs = live and Try("bot orbs", function() return Orbs.Update(spots, now, IsLive, Try) end) or {}
    local projectiles = live and Try("bot projectiles", function() return ProjectilesJson(Projectiles.Update(now, IsLive, Try), now) end) or "[]"
    local creations = live and Try("bot creations", function() return CreationsJson(Creations.Update(runes, now, IsLive, Try), now) end) or "[]"
    local goalsJson = goals and string.format('{"1":%s,"2":%s}', PointJson(goals[1]), PointJson(goals[2])) or "null"
    n = n + 1
    snapshot = {
      n = n,
      at = now,
      keys = keys,
      line = string.format('{"n":%d,"phase":%d,"core":%s,"players":[%s],"goals":%s,"orbs":%s,"projectiles":%s,"creations":%s}\n',
        n, phase, CoreJson(gs.CurrentRock), table.concat(players, ","), goalsJson, OrbsJson(orbs), projectiles, creations),
    }
  end

  -- Lets go of held abilities when the bot is switched off mid-press.
  local function ReleaseIfPressed()
    for _, who in ipairs(Body.Find(os.clock())) do
      local hand = hands[who.key]
      if hand and hand.pressed then Release(who, IsLive(who.ps) and who.ps.PawnPrivate or nil) end
    end
  end

  local function Report(now)
    if now - stats.since < REPORT_SECONDS then return end
    if stats.count > 0 then
      Log("Bot: %.0f decisions/s, read-to-action average=%.0fms worst=%.0fms",
        stats.count / (now - stats.since), stats.total / stats.count, stats.worst)
    end
    if cost.count > 0 then Log("Game held up per tick: average=%.1fms worst=%.0fms", cost.total / cost.count, cost.worst) end
    if skipped > 0 then Log("Skipped %d ticks that weren't on the game thread", skipped) end
    skipped = 0
    cost = { count = 0, total = 0, worst = 0 }
    stats = { since = now, count = 0, total = 0, worst = 0 }
  end

  LoopAsync(LOOP_MS, function()
    if run ~= CurrentRun then
      Disconnect()
      ExecuteInGameThread(function() Try("bot release", ReleaseIfPressed) end)
      return true
    end

    -- A new brain may come with new Lua code. Only swap it while no tick is queued.
    if reloading then
      if queuedAt then return false end
      Disconnect()
      reloading, WasConnected = false, false
      return Reload()
    end

    local now = os.clock()
    if not state then
      Connect(now)
    elseif snapshot then
      local ok, err = pcall(Exchange)
      if not ok then
        Log("Lost the bot: %s", tostring(err))
        Disconnect()
      end
    end
    Report(now)

    -- One queued tick at a time, so ticks can't pile up during a load.
    now = os.clock()
    if not queuedAt or now - queuedAt >= STALL_SECONDS then
      queuedAt = now
      ExecuteInGameThread(function()
        if IsWrongThread() then
          skipped = skipped + 1
        elseif run == CurrentRun then
          local started = os.clock()
          Try("bot tick", Tick)
          local ms = (os.clock() - started) * 1000
          cost.count, cost.total, cost.worst = cost.count + 1, cost.total + ms, math.max(cost.worst, ms)
        end
        queuedAt = nil
      end)
    end
    return false
  end)
end

-- The key for the current role switches the bot off. The other key changes role without stopping it.
local function PressRoleKey(role)
  if Role == role then
    Role = nil
    CurrentRun = CurrentRun + 1
    Log("Bot OFF")
    return
  end
  local wasOff = Role == nil
  Role = role
  Log("Bot ON as %s", role)
  if wasOff then
    CurrentRun = CurrentRun + 1
    Run(CurrentRun)
  end
end

function Module.Init(helpers)
  Log, Try, IsLive, GetController = helpers.Log, helpers.Try, helpers.IsLive, helpers.GetController
  Body = ClientBody

  Orbs.Init()
  Projectiles.Init()
  Creations.Init(Log)
  Callouts.Init("/Script/Prometheus.PMPlayerState:ShowEmoticon_Multicast", false, Log, IsLive)
  RegisterKeyBind(Key.F3, function() PressRoleKey("goalie") end)
  RegisterKeyBind(Key.F4, function() PressRoleKey("forward") end)
end

-- For the host: plays every character `body` finds, from the start and with no keys.
function Module.Start(helpers, body)
  Log, Try, IsLive, Reload = helpers.Log, helpers.Try, helpers.IsLive, helpers.Reload
  Body = body

  Orbs.Init()
  Projectiles.Init()
  Creations.Init(Log)
  Callouts.Init("/Script/Prometheus.PMPlayerControllerGame:ShowEmoticon_Server", true, Log, IsLive)
  CurrentRun = CurrentRun + 1
  Run(CurrentRun)
end

return Module
