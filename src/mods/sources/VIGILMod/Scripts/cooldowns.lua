-- Which abilities other players have on cooldown.
-- The game hides their cooldown times, but not the tag each cooldown puts on them.
local Module = {}

local SWEEP = 10 -- tags to check per player per tick, on top of the ones already seen on them
local MIN_SECONDS = 5 -- shorter ones are recasts and follow-ups, not abilities of their own
local ALWAYS = { ["CoolDown.Strike"] = true, ["CoolDown.Dribble"] = true } -- short, but everyone has them. Dribble covers Core Flip and Evade

-- Finds the cooldown tags of every loaded ability. Goes through every object in the game, about 0.3s, so call it once per match.
-- Returns plain values and FNames only, never objects.
function Module.Find(IsLive)
  local tags, known = {}, {}
  ForEachUObject(function(object)
    if not object or not object:GetFName():ToString():find("^Default__GA_") then return end
    pcall(function()
      local class = object.CooldownGameplayEffectClass
      if not IsLive(class) then return end
      local effect = class:GetCDO()
      local seconds = effect.DurationMagnitude.ScalableFloatMagnitude.Value
      effect.InheritableOwnedTagsContainer.CombinedTags.GameplayTags:ForEach(function(_, elem)
        local name = elem:get().TagName:ToString()
        if seconds < MIN_SECONDS and not ALWAYS[name] then return end
        if known[name] then
          -- Some characters share a tag. The shortest time is the safe one to assume.
          known[name].seconds = math.min(known[name].seconds, seconds)
          return
        end
        known[name] = { name = name, seconds = seconds, tag = { TagName = FName(name) } }
        table.insert(tags, known[name])
      end)
    end)
  end)
  return tags
end

-- Returns a function that lists a player's running cooldowns as JSON.
-- Checking every tag each tick would be slow, so it goes through them in turns and remembers which ones a player uses.
function Module.Track(tags)
  local players = {}

  return function(name, asc)
    local player = players[name] or { seen = {}, next = 1 }
    players[name] = player
    for i, tag in ipairs(tags) do
      if ALWAYS[tag.name] then player.seen[i] = true end
    end
    for _ = 1, math.min(SWEEP, #tags) do
      local i = player.next
      if not player.seen[i] and asc:GetGameplayTagCount(tags[i].tag) > 0 then player.seen[i] = true end
      player.next = i % #tags + 1
    end

    local down = {}
    for i in pairs(player.seen) do
      if asc:GetGameplayTagCount(tags[i].tag) > 0 then
        table.insert(down, string.format('{"tag":"%s","seconds":%.2f}', tags[i].name, tags[i].seconds))
      end
    end
    return "[" .. table.concat(down, ",") .. "]"
  end
end

return Module
