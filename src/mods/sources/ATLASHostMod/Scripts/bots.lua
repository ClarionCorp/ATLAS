-- --bots=<n>: fills the teams with bots, played by the VIGIL brain. main.lua only loads this file when that option is given.
-- Needs VIGILMod's files next to this mod, but it doesn't have to be enabled. See Claude/LocalServerNotes.md.
-- botbody.lua and VIGILMod's files are loaded again whenever the brain reconnects. Changes to this file need a server restart.
local Bots = {}

local LOOP_MS = 8
local MODULES = { "bot", "cooldowns", "orbs", "callouts", "projectiles", "creations" } -- in VIGILMod

local Folder = debug.getinfo(1, "S").source:match("^@?(.*)[/\\][^/\\]+$")
local Mods = Folder and Folder:match("^(.*)[/\\][^/\\]+[/\\][Ss]cripts$")
local VigilFolder = Mods and Mods .. "/VIGILMod/Scripts/"

local Log = function() end
local Host = nil -- what botbody.lua gets from main.lua
local Current = nil -- what the running code asked for: { hooks, news, loop }
local Hooked, Watched = {}, {}
local LoopError = nil
local MatchAddress = nil -- the game mode of the match under way, nil outside of one
local MatchNumber = 0

local function IsRestarting()
  return VIGIL_IsRestarting()
end

-- The game only ever knows about one hook per function and one watcher per class, so nothing piles up on a reload.
local function HookOnce(path)
  if Hooked[path] then return end
  RegisterHook(path, function(...)
    local hook = Current and Current.hooks[path]
    if hook then hook(...) end
  end)
  Hooked[path] = true
end

local function WatchOnce(class)
  if Watched[class] then return end
  NotifyOnNewObject(class, function(...)
    for _, watcher in ipairs(Current and Current.news[class] or {}) do watcher(...) end
  end)
  Watched[class] = true
end

-- VIGIL's code sees these instead of the real globals. They can't be replaced for real: main.lua uses them too.
local function NewEnvironment(asked)
  local env, loaded = {}, {}
  function env.RegisterHook(path, fn)
    HookOnce(path)
    asked.hooks[path] = fn
  end
  function env.NotifyOnNewObject(class, fn)
    WatchOnce(class)
    asked.news[class] = asked.news[class] or {}
    table.insert(asked.news[class], fn)
  end
  function env.LoopAsync(_, fn) -- there's only one, in bot.lua
    asked.loop = fn
  end
  function env.ExecuteInGameThread(fn)
    if not IsRestarting() then ExecuteInGameThread(fn) end
  end
  function env.require(name)
    if loaded[name] == nil then loaded[name] = assert(loadfile(VigilFolder .. name .. ".lua", "t", env))() or true end
    return loaded[name]
  end
  return setmetatable(env, { __index = _G })
end

-- Returns an error message, or nil if it worked. The running code is only replaced if the new code works.
local function Load()
  local asked = { hooks = {}, news = {}, loop = nil }
  local env = NewEnvironment(asked)
  local ok, problem = pcall(function()
    for _, name in ipairs(MODULES) do assert(loadfile(VigilFolder .. name .. ".lua", "t", env)) end -- syntax only
    assert(loadfile(Folder .. "/botbody.lua", "t", env))(Host)
  end)
  if not ok then return tostring(problem) end
  if not asked.loop then return "it didn't start the bots" end
  Current = asked
  return nil
end

local function Reload()
  local err = Load()
  if err then Log("the new code doesn't work, so the old code keeps running: %s", err) end
  return not err
end

local function Loop()
  if IsRestarting() then return true end -- stops the loop
  if not MatchAddress then return false end
  local ok, problem = pcall(Current.loop)
  if not ok and problem ~= LoopError then
    LoopError = problem
    Log("loop error: %s", tostring(problem))
  end
  return false
end

local function HasVigil()
  local file = VigilFolder and io.open(VigilFolder .. "bot.lua", "r")
  if file then file:close() end
  return file ~= nil
end

-- deps: Log, count, GetGameInstance and GetGameMode. Returns whether the bots are on. When not, nothing was hooked or started.
function Bots.Init(deps)
  Log = function(fmt, ...) deps.Log("Bots: " .. fmt, ...) end
  if not HasVigil() then
    Log("off, VIGILMod isn't in the Mods folder")
    return false
  end
  if not (VIGIL_Cast and VIGIL_IsGameThread and VIGIL_IsRestarting) then
    Log("off, this mod's dlls/main.dll is out of date")
    return false
  end
  Host = {
    Log = Log,
    Reload = Reload,
    maxBots = deps.count,
    GetGameInstance = deps.GetGameInstance,
    GetGameMode = deps.GetGameMode,
    GetMatchNumber = function() return MatchNumber end,
  }
  local err = Load()
  if err then
    Log("off, couldn't start: %s", err)
    return false
  end
  LoopAsync(LOOP_MS, Loop)
  Log("on, up to %d", deps.count)
  return true
end

-- Runs every tick. The loop only does anything while a match is under way, not in the menu, the lobby or while waiting for players.
function Bots.Check(gm, phase)
  local address = gm and phase ~= 0 and gm:GetAddress() or nil
  if address and address ~= MatchAddress then MatchNumber = MatchNumber + 1 end
  MatchAddress = address
end

return Bots
