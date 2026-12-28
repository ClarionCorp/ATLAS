-- --customLobby: players wait in a fake custom lobby before each match. The host listens on the main menu map, so clients
-- see the game's own lobby screen, and everyone travels to the chosen map on Start. See Claude/LocalServerNotes.md.
local Lobby = {}

local GameData = require("gamedata")

local MAIN_MENU = "/Game/Prometheus/Maps/MainMenuMap/MainMenuMap"
local CHANNEL = "ATLASLobby" -- the ClientMessage type ATLASClientMod listens for
local ID_PREFIX = "atlas-" -- how the client's DLL tells a fake lobby from a real one. Keep in sync with lobby.hpp

local OPEN_RETRY_SECONDS = 30
local TRAVEL_GRACE_SECONDS = 60 -- how long players may take to load a map before they count as gone
local LOST_SECONDS = 5 -- the same outside of travel
local MATCH_SETTLE_SECONDS = 3 -- after the last player arrives, so their team's part of the map can load
local TRAVEL_NOTICE_MS = 250 -- lets the travel notice reach clients before the connection goes down

local TEAM_ONE, TEAM_TWO, SPECTATORS = 1, 2, 0 -- EAssignedTeam
local MAX_PLAYERS = 32
local FORMATS = { GFD_Ranked = true, GFD_QuickPlay = true, GFD_RGM = true } -- the ones the lobby screen knows
local DEFAULT_FORMAT = "GFD_Ranked"

local Deps = nil
local Enabled = false

-- Survives matches, so everyone comes back to the same lobby. Players are plain values, never game objects.
local State = nil
local ByController = {} -- controller address -> player ID. Only valid in the current map
local LastOpenAt = nil
local Travelling = false
local Match = nil -- { arrived = { id -> true }, lastArrival, deadline, started } while a match loads
local TimestampSecond, TimestampCount = nil, 0

local function Log(fmt, ...)
  Deps.Log("Lobby: " .. fmt, ...)
end

local function BaseName(path)
  return path:match("([^/]+)$")
end

-- The client ignores responses that aren't newer than its last one.
local function Timestamp()
  local second = os.date("!%Y-%m-%dT%H:%M:%S")
  TimestampCount = second == TimestampSecond and math.min(TimestampCount + 1, 999) or 0
  TimestampSecond = second
  return string.format("%s.%03dZ", second, TimestampCount)
end

-- FPlayerPublicProfile ImportText, as the client sends it, to the backend's JSON shape: Name="x",Tags=("a","b").
local function ParseProfile(text)
  local profile, pos = {}, 2

  local function String()
    local out = {}
    pos = pos + 1
    while pos <= #text do
      local c = text:sub(pos, pos)
      if c == '"' then
        pos = pos + 1
        break
      end
      if c == "\\" then
        pos = pos + 1
        c = text:sub(pos, pos)
      end
      out[#out + 1] = c
      pos = pos + 1
    end
    return table.concat(out)
  end

  while true do
    local key, valueAt = text:match("^,?(%a+)=()", pos)
    if not key then break end
    pos = valueAt
    local value
    if text:sub(pos, pos) == '"' then
      value = String()
    elseif text:sub(pos, pos) == "(" then
      value = {}
      pos = pos + 1
      while text:sub(pos, pos) == '"' do
        value[#value + 1] = String()
        if text:sub(pos, pos) == "," then pos = pos + 1 end
      end
      pos = pos + 1
    else
      break
    end
    profile[key:sub(1, 1):lower() .. key:sub(2)] = value
  end
  return profile
end

local function DefaultOptions()
  local format = GameData.Formats[Deps.config.format]
  local map = GameData.Maps[Deps.config.map] or GameData.Maps.ahtencity
  return {
    serverRegion = "",
    gameFormatId = FORMATS[format] and format or DEFAULT_FORMAT,
    mapAssetName = map.map,
    terrainAssetName = BaseName(map.terrain),
    modifierAssetName = "OMD_Empty",
    bansEnabled = "Disabled",
    NumSetsToWinMatch = tostring(Deps.config.setsToWin),
    NumPointsToWinSet = tostring(Deps.config.goalsToWinSet),
  }
end

local function ClampPlayers(total)
  return math.max(1, math.min(MAX_PLAYERS, math.floor(total)))
end

local function NewState()
  return {
    id = string.format("%s%x-%x", ID_PREFIX, os.time(), math.random(0, 0xffffff)),
    name = "ATLAS Lobby",
    ownerId = nil,
    admins = {}, -- id -> true
    ready = {}, -- id -> true
    order = {}, -- player IDs, in the order they joined
    players = {}, -- id -> { name, profile, team, lostAt }
    maxPlayers = ClampPlayers(Deps.config.maxPlayers), -- both teams together
    allowSpectators = true,
    options = DefaultOptions(),
  }
end

local function TeamIds(team)
  local ids = {}
  for _, id in ipairs(State.order) do
    if State.players[id].team == team then ids[#ids + 1] = id end
  end
  return ids
end

-- Team 1 gets the extra slot when the total is odd.
local function TeamSize(team, maxPlayers)
  local total = maxPlayers or State.maxPlayers
  return team == TEAM_ONE and (total + 1) // 2 or total // 2
end

local function HasRoom(team)
  if team == SPECTATORS then return State.allowSpectators end
  return #TeamIds(team) < TeamSize(team)
end

local function SmallerTeam()
  local one, two = #TeamIds(TEAM_ONE), #TeamIds(TEAM_TWO)
  local team = two < one and TEAM_TWO or TEAM_ONE
  return HasRoom(team) and team or SPECTATORS
end

local function Keys(set)
  local ids = {}
  for _, id in ipairs(State.order) do
    if set[id] then ids[#ids + 1] = id end
  end
  return ids
end

local function RosterJson()
  local guests, profiles, latencies = {}, {}, {}
  for _, id in ipairs(State.order) do
    if id ~= State.ownerId and not State.admins[id] then guests[#guests + 1] = id end
    profiles[#profiles + 1] = State.players[id].profile
    latencies[id] = { latenciesByRegionId = { ["us-east-1"] = 0 } }
  end
  return Deps.Encode({
    lobbyId = State.id,
    timestamp = Timestamp(),
    name = State.name,
    requiresJoinCode = false,
    ownerId = State.ownerId,
    adminIds = Keys(State.admins),
    guestIds = guests,
    team1Ids = TeamIds(TEAM_ONE),
    team1Size = TeamSize(TEAM_ONE),
    team2Ids = TeamIds(TEAM_TWO),
    team2Size = TeamSize(TEAM_TWO),
    spectatorIds = TeamIds(SPECTATORS),
    allowSpectators = State.allowSpectators,
    readyPlayerIds = Keys(State.ready),
    allPlayerProfiles = profiles,
    gameOptions = State.options,
    availableServerRegions = {},
    playerLatenciesByPlayerId = latencies, -- meaningless here, but the game rejects a roster without it
  })
end

local function OptionsJson()
  return Deps.Encode({ lobbyId = State.id, timestamp = Timestamp(), gameOptions = State.options })
end

local function Send(pc, kind, body)
  pc:ClientMessage(kind .. "\n" .. (body or ""), FName(CHANNEL), 0.0)
end

local function Broadcast(kind, body)
  for _, pc in ipairs(Deps.GetRemoteControllers(Deps.GetAuthorityGameMode())) do
    if ByController[pc:GetAddress()] then Send(pc, kind, body) end
  end
end

local function BroadcastRoster()
  if State.ownerId then Broadcast("custom-lobby-roster-v1", RosterJson()) end
end

local function FindController(id)
  for _, pc in ipairs(Deps.GetRemoteControllers(Deps.GetAuthorityGameMode())) do
    if ByController[pc:GetAddress()] == id then return pc end
  end
  return nil
end

local function RemovePlayer(id, why)
  local player = State.players[id]
  if not player then return end
  Log("%s is out (%s)", player.name, why)
  State.players[id], State.admins[id], State.ready[id] = nil, nil, nil
  for i, other in ipairs(State.order) do
    if other == id then
      table.remove(State.order, i)
      break
    end
  end
  for address, other in pairs(ByController) do
    if other == id then ByController[address] = nil end
  end
  if #State.order == 0 then
    Log("empty, starting over")
    State = NewState()
  elseif State.ownerId == id then
    State.ownerId = State.order[1]
    State.admins[State.ownerId] = nil
    Log("%s owns the lobby now", State.players[State.ownerId].name)
  end
end

-- Tells clients to expect the next map (so they identify again), then moves everyone there.
local function Travel(go)
  Travelling = true
  Broadcast("travel")
  local lostAt = os.time() + TRAVEL_GRACE_SECONDS
  for _, player in pairs(State.players) do player.lostAt = lostAt end
  ExecuteWithDelay(TRAVEL_NOTICE_MS, function()
    ExecuteInGameThread(function()
      ByController = {}
      Travelling = false
      LastOpenAt = os.time()
      local ok, err = pcall(go)
      if not ok then Log("travel failed: %s", tostring(err)) end
    end)
  end)
end

-- The chosen map and terrain. The screen leaves both empty for Random.
local function ChosenMap()
  local options = State.options
  local mapName, terrainName = options.mapAssetName or "", options.terrainAssetName or ""
  if mapName == "" then
    local keys = {}
    for key in pairs(GameData.Maps) do
      if key ~= "rgm" then keys[#keys + 1] = key end
    end
    table.sort(keys)
    local key = keys[math.random(#keys)]
    return key, GameData.Maps[key].terrain
  end
  for key, map in pairs(GameData.Maps) do
    if map.map == mapName then
      if terrainName == "" then return key, map.terrain end
      return key, map.terrain:match("^(.*/)") .. terrainName
    end
  end
  return nil
end

local function StartMatch()
  local options = State.options
  if #TeamIds(TEAM_ONE) + #TeamIds(TEAM_TWO) == 0 then
    Log("can't start with nobody on a team")
    return false
  end
  local mapKey, terrain = ChosenMap()
  if not mapKey then
    Log("can't start, unknown map '%s'", tostring(options.mapAssetName))
    return false
  end

  Deps.MatchRules.setsToWin = tonumber(options.NumSetsToWinMatch)
  Deps.MatchRules.goalsToWinSet = tonumber(options.NumPointsToWinSet)
  Match = { arrived = {}, lastArrival = nil, deadline = os.time() + TRAVEL_GRACE_SECONDS, started = false }
  Log("starting %s on %s (%s)", options.gameFormatId, mapKey, BaseName(terrain))
  Travel(function()
    if not Deps.OpenMatch(options.gameFormatId, mapKey, terrain) then
      Match = nil
      BroadcastRoster()
    end
  end)
  return true
end

local function ParseTeam(name)
  local lower = (name or ""):lower()
  if lower:find("one") or lower:find("1") then return TEAM_ONE end
  if lower:find("two") or lower:find("2") then return TEAM_TWO end
  if lower:find("spec") or lower:find("zero") or lower:find("0") then return SPECTATORS end
  return nil
end

local function CanManage(id)
  return id == State.ownerId or State.admins[id] == true
end

-- What a client's lobby screen asked for: action -> function(sender's ID, ...fields). Returns false when refused.
local Actions = {}

function Actions.ready(from, ready)
  State.ready[from] = ready == "1" or nil
end

function Actions.start(from)
  if not CanManage(from) then return false end
  return StartMatch()
end

function Actions.move(from, id, _, destination, swapId)
  local player, team = State.players[id], ParseTeam(destination)
  if not player or not team or (from ~= id and not CanManage(from)) then return false end
  local other = State.players[swapId or ""]
  if other and other ~= player then
    if not CanManage(from) then return false end
    other.team, player.team = player.team, other.team
    return
  end
  if team == player.team then return end
  if not HasRoom(team) then return false end
  player.team = team
end

function Actions.remove(from, id)
  if not CanManage(from) or id == State.ownerId or not State.players[id] then return false end
  local pc = FindController(id)
  RemovePlayer(id, "removed by the owner")
  if pc then pc:ClientReturnToMainMenuWithTextReason(FText("You were removed from the lobby.")) end
end

function Actions.role(from, id, role)
  if from ~= State.ownerId or id == from or not State.players[id] then return false end
  role = (role or ""):lower()
  if role == "owner" then
    State.ownerId = id
    State.admins[id], State.admins[from] = nil, true
  else
    State.admins[id] = role == "admin" or nil
  end
end

function Actions.options(from, ...)
  if not CanManage(from) then return false end
  local fields, sent = { ... }, {}
  for i = 1, #fields - 1, 2 do sent[fields[i]] = fields[i + 1] end
  -- A full set replaces the old one, so options the new format doesn't have go away.
  if sent.gameFormatId then
    State.options = sent
  else
    for key, value in pairs(sent) do State.options[key] = value end
  end
  Broadcast("custom-lobby-game-options-v1", OptionsJson())
end

function Actions.lobby(from, name, maxPlayers, spectators)
  if not CanManage(from) then return false end
  if name and name ~= "" then State.name = name end
  local total = ClampPlayers(tonumber(maxPlayers) or State.maxPlayers)
  if #TeamIds(TEAM_ONE) <= TeamSize(TEAM_ONE, total) and #TeamIds(TEAM_TWO) <= TeamSize(TEAM_TWO, total) then
    State.maxPlayers = total
  end
  State.allowSpectators = spectators == "1" or #TeamIds(SPECTATORS) > 0
end

function Lobby.IsEnabled()
  return Enabled
end

-- deps: Log, Encode, config, MatchRules, GetAuthorityGameMode, GetRemoteControllers, RunConsoleCommand,
-- OpenMatch(formatAsset, mapKey, terrainPath) and StartGame()
function Lobby.Init(deps)
  Deps = deps
  Enabled = true
  math.randomseed(os.time())
  State = NewState()
  Log("on, players wait in a custom lobby before each match")
end

-- A client identified itself, in the lobby or in the match. Game thread.
function Lobby.OnIdentity(pc, id, name, profileText, inMatch)
  if not Enabled then return end
  local player = State.players[id]
  if not player then
    player = { name = name, team = SmallerTeam() }
    State.players[id] = player
    State.order[#State.order + 1] = id
    State.ownerId = State.ownerId or id
    Log("%s joined", name)
  end
  player.name = name
  player.lostAt = nil
  player.profile = ParseProfile(profileText)
  player.profile.playerId = id
  player.profile.username = name
  -- The client can't read these, and the game rejects a roster without them.
  player.profile.masteryLevel = 0
  player.profile.playerStatus = "Online"
  player.profile.currentPlatform = "Steam"
  player.profile.platformIds = { discord = { discordId = "", hasFullAccount = false } }
  ByController[pc:GetAddress()] = id

  if not inMatch then
    Send(pc, "custom-lobby-game-options-v1", OptionsJson())
    BroadcastRoster()
    return
  end
  if Match then
    Match.arrived[id] = true
    Match.lastArrival = os.time()
  end
  Lobby.ApplyTeam(pc.PlayerState, id)
end

-- A tab-separated action from a client's lobby screen. Game thread.
function Lobby.OnAction(pc, text)
  if not Enabled or Travelling or Deps.GetMatchGameMode() then return end
  local id = ByController[pc:GetAddress()]
  if not id or not State.players[id] then return end
  local fields = {}
  for field in (text .. "\t"):gmatch("([^\t]*)\t") do fields[#fields + 1] = field end
  local action = Actions[fields[1]]
  local result = nil
  if action then result = action(id, table.unpack(fields, 2)) end
  Log("%s: %s%s", State.players[id] and State.players[id].name or id, table.concat(fields, " "),
    (not action and " (unknown)") or (result == false and " (refused)") or "")
  -- Also after a refusal, so the screen goes back to what's true.
  if not Travelling then BroadcastRoster() end
end

function Lobby.IsSpectator(id)
  local player = Enabled and State.players[id]
  return player and player.team == SPECTATORS or false
end

-- Puts a player on their lobby team. The login already picked one, so clients are told about the change.
function Lobby.ApplyTeam(ps, id)
  local player = Enabled and State.players[id]
  if not player or not (ps and ps:IsValid()) then return end
  if player.team == SPECTATORS then
    ps.bIsSpectator, ps.bOnlySpectator = true, true
    return
  end
  local old = ps.AssignedTeam
  if old == player.team then return end
  ps.AssignedTeam = player.team
  ps:OnRep_AssignedTeam(old) -- doesn't run by itself on the server
  Log("%s: team %d -> %d", player.name, old, player.team)
end

-- After a match: everyone goes back to the menu map and finds the same lobby.
function Lobby.Return()
  Match = nil
  State.ready = {}
  Log("returning to the lobby")
  Travel(function()
    -- Seamless travel would carry the match's actors into the menu, which crashes the host and the clients.
    local gm = Deps.GetMatchGameMode()
    if gm then gm.bUseSeamlessTravel = false end
    Deps.RunConsoleCommand("servertravel " .. MAIN_MENU .. "?listen")
  end)
end

-- Starts the match once everyone from the lobby has arrived, or after the grace period with whoever did.
local function CheckMatchStart()
  if not Match or Match.started then return end
  local arrived, missing = 0, 0
  for id in pairs(State.players) do
    if Match.arrived[id] then arrived = arrived + 1 else missing = missing + 1 end
  end
  local late = os.time() >= Match.deadline
  if arrived == 0 then
    if late then
      Log("nobody made it to the match")
      Lobby.Return()
    end
    return
  end
  if missing > 0 and not late then return end
  if os.time() - Match.lastArrival < MATCH_SETTLE_SECONDS then return end
  Match.started = true
  Log("starting with %d player(s), %d missing", arrived, missing)
  Deps.StartGame()
end

local function CheckPlayers(gm)
  local connected = {}
  for _, pc in ipairs(Deps.GetRemoteControllers(gm)) do
    local id = ByController[pc:GetAddress()]
    if id then connected[id] = true end
  end
  local changed = false
  for _, id in ipairs({ table.unpack(State.order) }) do
    local player = State.players[id]
    if connected[id] then
      player.lostAt = nil
    elseif not player.lostAt then
      player.lostAt = os.time() + LOST_SECONDS
    elseif os.time() >= player.lostAt then
      RemovePlayer(id, "disconnected")
      changed = true
    end
  end
  if changed then BroadcastRoster() end
end

-- Runs every tick. matchGameMode is nil in the menu.
function Lobby.Check(matchGameMode, phase)
  if not Enabled or Travelling then return end
  if matchGameMode then
    if phase == 0 then CheckMatchStart() end
    return
  end

  local gm = Deps.GetAuthorityGameMode()
  if not gm then return end
  local driver = gm:GetWorld().NetDriver
  if driver and driver:IsValid() then
    CheckPlayers(gm)
    return
  end
  if LastOpenAt and os.time() - LastOpenAt < OPEN_RETRY_SECONDS then return end
  LastOpenAt = os.time()
  if (Deps.config.maxFps or 0) > 0 then Deps.RunConsoleCommand("t.MaxFPS " .. Deps.config.maxFps) end
  Log("opening")
  Deps.RunConsoleCommand("open " .. MAIN_MENU .. "?listen")
end

return Lobby
