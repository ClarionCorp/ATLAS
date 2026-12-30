-- Hears the callouts players send from the ping menu: Pass, Help, FallBack, LetMeDefend, GetOrbs, SpreadOut, KO, EnergyBurst, Sorry.
-- Also hears ordinary emotes, such as JulietteHeart.
-- The game only fires an event for them, so this remembers each player's latest for a few seconds.
local Module = {}

local KEEP_SECONDS = 6
local CALLOUT = "^EmoticonData_Tactics_(%w+)" -- ordinary emotes don't start with this
local EMOTE = "^EmoticonData_([%w_]+)"

-- Per player state address: { name, at }. Plain values only.
local LatestCallout, LatestEmote = {}, {}

-- `path` is the function to listen to, and `fromController` says whether it belongs to the controller or the player state.
function Module.Init(path, fromController, Log, IsLive)
  local ok, err = pcall(RegisterHook, path, function(context, emoticon)
    local fine, problem = pcall(function()
      local owner, data = context:get(), emoticon:get()
      local ps = owner
      if fromController then ps = IsLive(owner) and owner.PlayerState or nil end
      if not IsLive(ps) then return end
      local asset = IsLive(data) and data:GetFName():ToString() or "nothing readable"
      local callout, emote = asset:match(CALLOUT), asset:match(EMOTE)
      if callout then
        LatestCallout[ps:GetAddress()] = { name = callout, at = os.clock() }
      elseif emote then
        LatestEmote[ps:GetAddress()] = { name = emote, at = os.clock() }
      end
      Log("%s sent %s", ps.PMDisplayName:ToString(), asset)
    end)
    if not fine then Log("Callout error: %s", tostring(problem)) end
  end)
  if not ok then Log("Can't listen for callouts: %s", tostring(err)) end
end

local function ToJson(latest, now)
  if not latest or now - latest.at > KEEP_SECONDS then return nil end
  return string.format('{"name":"%s","ago":%.2f}', latest.name, now - latest.at)
end

-- Both return the player's latest one as JSON, or nil if there's no recent one.
function Module.Json(ps, now)
  return ToJson(LatestCallout[ps:GetAddress()], now)
end

function Module.EmoteJson(ps, now)
  return ToJson(LatestEmote[ps:GetAddress()], now)
end

return Module
