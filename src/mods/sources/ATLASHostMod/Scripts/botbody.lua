-- Spawns the bots and controls them. Reading the match and talking to the brain is VIGILMod's bot.lua.
-- bots.lua loads this again whenever the brain reconnects.
local Host = ... -- from bots.lua
local Log = Host.Log

local TEAM_SIZE = 3 -- players and bots together. One bot per team is the goalie, so players are forwards
local JULIETTE, AIMI, DUBU, RUNE = "CD_FlexibleBrawler", "CD_MagicalPlaymaker", "CD_StalwartProtector", "CD_ManipulatingMastermind"
local LINEUPS = { -- per team. The first forward is the one a team with a player on it gets
  { goalie = RUNE, forwards = { DUBU, JULIETTE } },
  { goalie = DUBU, forwards = { RUNE, AIMI } },
}

local PHASE_IN_GAME = 5
local LOOK_SECONDS = 1 -- how often to look for a missing bot. Also the time between spawns
local MAX_FAILURES = 3 -- failed spawns in a row before giving up
local SET_UP_SECONDS = 1 -- the character is replaced during this time, so don't trust it yet
local AI_CHECK_SECONDS = 0.25
local MOVE_AHEAD = 400 -- how far away to put the point we walk to
local MOVE_SECONDS = 0.2 -- how often to move that point along
local SAME_DIRECTION = 0.999 -- about 2.5 degrees
local MAX_REFUSALS = 20 -- lines to log about refused casts
local STATICS = "/Script/Prometheus.Default__PMGameplayStatics"
local CALLOUTS = { "Pass", "SpreadOut", "GetOrbs", "Sorry", "KO" } -- the ones the bots react to
local CALLOUT_PATH = "/Game/Prometheus/DataAssets/EmoticonData/StrategyPings/EmoticonData_Tactics_%s.EmoticonData_Tactics_%s"
local EMOTES = { -- the same order as `Emote` in src/protocol.ts, which decides when to use them
  { name = "SoniiSalute" }, -- yes
  { folder = "S2BP/", name = "FiniiNo" }, -- no
  { name = "JulietteHeart" }, -- heart
  { folder = "Organizations/", name = "Colin" }, -- oops
  { name = "AiMiShocked" }, -- overwhelmed
  { folder = "Community/", name = "NaoSleep" }, -- calm
  -- { folder = "Organizations/", name = "Blau2" }, -- calm (the egg)
  { name = "ProLeague" }, -- after a goal
}
local EMOTE_PATH = "/Game/Prometheus/DataAssets/EmoticonData/%sEmoticonData_%s.EmoticonData_%s"

local ORB_SLOT = 3
local ORB_READY = 0.2 -- seconds after the throw until an orb can burst, as for players
local ORB_LIFE = 0.72 -- after this, it's about to burst by itself. Looking up an object that's gone holds up the game for about 70ms

local PlayerControllerClass = nil

-- Plain values only. Never keep a game object between ticks.
local Bots = {} -- { key, path, team, goalie, setUpAt, ready, aiCheckedAt, walking = { x, y, at } }. `path` is the controller's
local NextNumber = 1
local MatchNumber = nil -- the match Bots belongs to
local FlyingOrbs = {} -- Ai.Mi's, as { path, at }
local LastLook, Failures = -LOOK_SECONDS, 0
local Refusals, WorkingSlots = 0, {}
local Logged = {}
local CalloutFailed = {} -- by name

local function LogOnce(message)
  if Logged[message] then return end
  Logged[message] = true
  Log("%s", message)
end

local function Try(label, fn)
  local ok, result = pcall(fn)
  if ok then return result end
  LogOnce("FAILED " .. label .. ": " .. tostring(result))
  return nil
end

local function IsLive(obj)
  return obj ~= nil and obj:IsValid()
end

local function PathOf(obj)
  return obj:GetFullName():match("^%S+%s+(.+)$")
end

-- Counts the people on each team, and says how high the ground is. Bots don't have a player controller.
local function CountPlayers(gs)
  PlayerControllerClass = PlayerControllerClass or StaticFindObject("/Script/Engine.PlayerController")
  local counts, z = { 0, 0 }, nil
  gs.PlayerArray:ForEach(function(_, elem)
    local ps = elem:get()
    if not IsLive(ps) or ps.bIsSpectator then return end -- a lobby spectator still has a team
    local owner, team = ps.Owner, ps.AssignedTeam
    if (team ~= 1 and team ~= 2) or not IsLive(owner) or not owner:IsA(PlayerControllerClass) or owner:IsLocalController() then return end
    counts[team] = counts[team] + 1
    if IsLive(ps.PawnPrivate) then z = ps.PawnPrivate:K2_GetActorLocation().Z end
  end)
  return counts, z
end

local function PickCharacter(gm, wanted)
  local fallback = nil
  for _, data in ipairs(FindAllOf("PMCharacterData") or {}) do
    if IsLive(data) then
      local name = data:GetFName():ToString()
      if name == wanted then return data end
      if not fallback and name:find("^CD_") then fallback = data end
    end
  end
  LogOnce(wanted .. " isn't loaded, so a bot plays someone else")
  local default = gm.DefaultBotCharacterData
  return IsLive(default) and default or fallback
end

-- We stop the tree straight away, but SpawnBot needs one: passing nil would shift every later argument (UE4SS 3.0.1).
local function PickBehaviorTree(gm)
  for _, list in ipairs({ "EnemyBehaviorTrees", "FriendlyBehaviorTrees" }) do
    local tree = nil
    gm[list]:ForEach(function(_, elem)
      if not tree and IsLive(elem:get()) then tree = elem:get() end
    end)
    if tree then return tree end
  end
  for _, tree in ipairs(FindAllOf("BehaviorTree") or {}) do
    if IsLive(tree) then return tree end
  end
  return nil
end

local function AddBot(path, team, goalie, now)
  local bot = { key = "VIGIL " .. NextNumber, path = path, team = team, goalie = goalie, setUpAt = now, ready = false, aiCheckedAt = 0 }
  NextNumber = NextNumber + 1
  table.insert(Bots, bot)
  return bot
end

local function CountBots(team)
  local total, goalies = 0, 0
  for _, bot in ipairs(Bots) do
    if bot.team == team then
      total = total + 1
      if bot.goalie then goalies = goalies + 1 end
    end
  end
  return total, goalies
end

-- Bots from before the mods were restarted are used again. Removing one has crashed the server.
local function AdoptBots(now)
  for _, ctrl in ipairs(FindAllOf("PMAIController") or {}) do
    local path = IsLive(ctrl) and PathOf(ctrl) or "Default__"
    local ps = not path:find("Default__", 1, true) and ctrl.PlayerState or nil
    if IsLive(ps) and (ps.AssignedTeam == 1 or ps.AssignedTeam == 2) then
      local bot = AddBot(path, ps.AssignedTeam, ps:IsGoalie() == true, now)
      Log("%s was already here, on team %d", bot.key, bot.team)
    end
  end
end

local function Spawn(gm, team, goalie, z, now)
  local total, goalies = CountBots(team)
  local lineup = LINEUPS[team]
  local wanted = goalie and lineup.goalie or lineup.forwards[(total - goalies) % #lineup.forwards + 1]
  local character, tree = PickCharacter(gm, wanted), PickBehaviorTree(gm)
  if not character or not tree then error("no character or behavior tree loaded") end
  local skin = Host.GetGameInstance():GetDefaultSkinDataForCharacter(character)
  if not IsLive(skin) then error("no default skin") end

  -- Team 1 defends the negative y side. Side by side, so nobody spawns inside someone else.
  local side = team == 1 and -1 or 1
  local spot = { X = goalie and 0 or total * 300 - 600, Y = side * (goalie and 950 or 600), Z = z + 10 }
  -- BotName is a non-const FString&, which UE4SS 3.0.1 only takes as a table. It then forgets to drop that table, so
  -- bAllowRespawn reads the table (true), bIsGoalie reads the first value after it, and the last value is never read.
  local ctrl = gm:SpawnBot(character, tree, spot, team, {}, goalie, false)
  if not IsLive(ctrl) then error("SpawnBot returned nothing") end
  local bot = AddBot(PathOf(ctrl), team, goalie, now)
  -- SpawnBot only makes a bare placeholder. Confirming the character is what loads its model and abilities.
  ctrl:ConfirmChosenCharacter(character, skin)
  Log("%s spawned on team %d as %s, playing %s", bot.key, team, goalie and "goalie" or "forward", character:GetFName():ToString())
end

-- A callout arrives as a reference to its asset, which can only be read if this copy of the game has it loaded.
-- The game unloads assets nobody uses, so this keeps checking.
local function KeepCalloutsLoaded()
  for _, name in ipairs(CALLOUTS) do
    local path = CALLOUT_PATH:format(name, name)
    if not CalloutFailed[name] and not IsLive(StaticFindObject(path)) then
      CalloutFailed[name] = not IsLive(LoadAsset(path))
      LogOnce(string.format(CalloutFailed[name] and "The %s callout couldn't be loaded" or "Loaded the %s callout", name))
    end
  end
end

-- Spawns at most one bot per call.
local function FillTeams(now)
  if now - LastLook < LOOK_SECONDS then return end
  LastLook = now
  local gm = Host.GetGameMode()
  local gs = gm and gm.GameState or nil
  if not IsLive(gs) or gs.CurrentMatchPhase ~= PHASE_IN_GAME then return end
  local players, z = CountPlayers(gs)
  if not z then return end -- nobody to play with yet
  if #Bots == 0 then AdoptBots(now) end
  Try("callouts", KeepCalloutsLoaded)

  local smallest, size = nil, TEAM_SIZE
  for team = 1, 2 do
    local total = CountBots(team) + players[team]
    if total < size then smallest, size = team, total end
  end
  if smallest and #Bots < Host.maxBots then
    if Failures >= MAX_FAILURES then return end
    Failures = Failures + 1
    local _, goalies = CountBots(smallest)
    Spawn(gm, smallest, goalies == 0, z, now)
    Failures = 0
    return
  end

  -- Only after a restart, if the game doesn't say who the goalie was.
  for team = 1, 2 do
    local bots, goalies = CountBots(team)
    if bots > 0 and goalies == 0 then
      for _, bot in ipairs(Bots) do
        if bot.team == team then
          bot.goalie = true
          Log("%s is now the goalie of team %d", bot.key, team)
          break
        end
      end
    end
  end
end

-- The game may start its AI again on its own, so this keeps checking.
local function KeepAiOff(bot, ctrl, now)
  if now - bot.aiCheckedAt < AI_CHECK_SECONDS then return end
  bot.aiCheckedAt = now
  local brain = ctrl.BrainComponent
  if IsLive(brain) and brain:IsRunning() then
    brain:StopLogic("VIGIL")
    ctrl:StopMovement()
    bot.walking = nil
    Log("%s: switched the game's AI off", bot.key)
  end
end

local function IsReady(bot, ctrl, now)
  if bot.ready then return true end
  local pawn = ctrl:K2_GetPawn()
  if now - bot.setUpAt < SET_UP_SECONDS or not IsLive(pawn) or not pawn:IsFullyInitialized() then return false end
  bot.ready = true
  Log("%s is ready", bot.key)
  return true
end

-- The callback runs on the game thread.
local function WatchOrbs()
  NotifyOnNewObject("/Script/Prometheus.PMProjectile", function(projectile)
    pcall(function()
      local path = PathOf(projectile)
      if path:find("Proj_PowerOrb", 1, true) then table.insert(FlyingOrbs, { path = path, at = os.clock() }) end
    end)
  end)
end

local function IsThrownBy(orb, pawn, ps)
  local thrower = orb.Instigator
  if IsLive(thrower) then return thrower:GetAddress() == pawn:GetAddress() end
  LogOnce("Orbs don't say who threw them, so we go by team")
  return orb.AssignedTeam == ps.AssignedTeam
end

-- The game refuses a bot's second press, so this tells the orb to burst, which is all that press would do.
-- Returns true if this bot has an orb in the air.
local function BurstOrb(who, pawn)
  local now, flying, burst = os.clock(), {}, false
  for _, entry in ipairs(FlyingOrbs) do
    local age = now - entry.at
    local orb = not burst and age < ORB_LIFE and StaticFindObject(entry.path) or nil
    if IsLive(orb) and IsThrownBy(orb, pawn, who.ps) then
      burst = true
      if age >= ORB_READY then
        orb:TryExplode()
        require("projectiles").Forget(entry.path)
        LogOnce("First orb burst early")
      else
        table.insert(flying, entry)
      end
    elseif age < ORB_LIFE and (burst or IsLive(orb)) then
      table.insert(flying, entry)
    end
  end
  FlyingOrbs = flying
  return burst
end

local Body = {
  Find = function(now)
    -- Dropped without looking them up: a lookup of something that's gone takes about 70ms.
    if MatchNumber ~= Host.GetMatchNumber() then
      MatchNumber = Host.GetMatchNumber()
      Bots, FlyingOrbs, Failures = {}, {}, 0
    end
    local alive, found = {}, {}
    for _, bot in ipairs(Bots) do
      local ctrl = StaticFindObject(bot.path)
      if IsLive(ctrl) then
        table.insert(alive, bot)
        if IsReady(bot, ctrl, now) then
          KeepAiOff(bot, ctrl, now)
          table.insert(found, { key = bot.key, name = bot.key, goalie = bot.goalie, ctrl = ctrl, ps = ctrl.PlayerState, bot = bot })
        end
      else
        Log("%s is gone", bot.key)
      end
    end
    Bots = alive
    Try("fill teams", function() FillTeams(now) end)
    return found
  end,

  Cooldowns = function(ps)
    local statics, seconds = StaticFindObject(STATICS), { 0, 0, 0, 0, 0 }
    for slot = 1, #seconds do
      -- UE4SS 3.0.1 writes all three results to the first table, so give it the same one each time.
      local out = {}
      statics:GetRemainingCooldownForAbility(ps, slot, out, out, out)
      local left = out.OutRemainingSeconds
      if out.OutIsOnCooldown and not left then LogOnce("Cooldown times can't be read, only whether one is running") end
      seconds[slot] = out.OutIsOnCooldown and (left or 1) or 0
    end
    return seconds
  end,

  -- AddMovementInput only counts for one frame, and the server runs several per tick, which made the bot 12% slower.
  Move = function(who, pawn, x, y)
    local ctrl, bot = who.ctrl, who.bot
    local walking = bot.walking
    if x == 0 and y == 0 then
      if walking then ctrl:StopMovement() end
      bot.walking = nil
      return
    end
    local now = os.clock()
    if walking and now - walking.at < MOVE_SECONDS and walking.x * x + walking.y * y > SAME_DIRECTION then return end
    local at = pawn:K2_GetActorLocation()
    local target = { X = at.X + x * MOVE_AHEAD, Y = at.Y + y * MOVE_AHEAD, Z = at.Z }
    if ctrl:MoveToLocation(target, 10, false, false, false, true, nil, true) == 0 then LogOnce("MoveToLocation was refused") end
    bot.walking = { x = x, y = y, at = now }
  end,

  Press = function(who, pawn, slot, aim)
    if slot == ORB_SLOT and #FlyingOrbs > 0 and BurstOrb(who, pawn) then return end
    local at = pawn:K2_GetActorLocation()
    local dx, dy = aim.x - at.X, aim.y - at.Y
    local distance = math.max(math.sqrt(dx * dx + dy * dy), 1)
    -- Native, because the game rejects cast data that Lua made. See src/bots.hpp.
    local accepted, problem = VIGIL_Cast(pawn:GetAddress(), slot, dx / distance, dy / distance, aim.x, aim.y, at.X, at.Y, at.Z)
    if problem then error(problem) end
    if accepted and not WorkingSlots[slot] then
      WorkingSlots[slot] = true
      Log("First accepted cast in slot %d", slot)
    elseif not accepted and Refusals < MAX_REFUSALS then
      Refusals = Refusals + 1
      Log("%s: cast refused in slot %d", who.key, slot)
    end
  end,

  Release = function() end, -- a bot's cast has no button to let go of

  -- Loaded when it's used, because keeping all of them loaded would hold up the game more often.
  Emote = function(who, number)
    local emote = EMOTES[number]
    if not emote then error("there's no emote " .. number) end
    local path = EMOTE_PATH:format(emote.folder or "", emote.name, emote.name)
    local asset = StaticFindObject(path)
    if not IsLive(asset) then
      LoadAsset(path)
      asset = StaticFindObject(path)
    end
    if not IsLive(asset) then
      LogOnce(string.format("The %s emote couldn't be loaded", emote.name))
      return
    end
    who.ps:ShowEmoticon_Multicast(asset)
    Log("%s shows %s", who.key, emote.name)
  end,
}

WatchOrbs()
require("bot").Start({ Log = Log, Try = Try, IsLive = IsLive, Reload = Host.Reload }, Body)
Log("waiting for a player in live play")
