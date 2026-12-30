-- F1: records every way a client might see other players' ability use, to find one the bot can rely on.
-- Read-only. Only writes a line when something changes. Press again to stop.
-- Also writes down every loaded ability's hit, shape and range, the same way for all characters.
local Module = {}

local WATCH_MS = 50
local INFO_SECONDS = 3 -- how often to retry a player whose abilities aren't known yet
local STATICS = "/Script/Prometheus.Default__PMGameplayStatics"

local Log, IsLive, GetController

local Watching = false
local CurrentRun = 0
local StartedAt = 0
local Lines = {} -- waiting to be written
local LastStates = {} -- last state per player and source
local Infos = {} -- per player: ability classes, cooldown tags and times. Plain values only
local SeenErrors = {}
local RangeQueue = {} -- abilities whose range is still to be read, as { name, path }
local LoadedTags = nil -- cooldown tags of every loaded ability. Other players' abilities are hidden, so look for all of them
local HooksReady = false

local function Write(fmt, ...)
  table.insert(Lines, string.format("%7.2f ", os.clock() - StartedAt) .. string.format(fmt, ...))
end

-- Runs a read and records each distinct failure once.
local function Read(label, fn)
  local ok, result = pcall(fn)
  if ok then return result end
  local key = label .. ": " .. tostring(result):sub(1, 200)
  if not SeenErrors[key] then
    SeenErrors[key] = true
    Write("FAILED %s", key)
  end
  return nil
end

local function WriteChange(player, source, state, detail)
  local key = player .. "|" .. source
  if LastStates[key] == state then return end
  LastStates[key] = state
  Write("%s | %s | %s %s", player, source, state, detail or "")
end

local function NameOf(object)
  return IsLive(object) and object:GetFName():ToString() or "none"
end

local function PlayerName(ps)
  return IsLive(ps) and ps.PMDisplayName:ToString():gsub("[%c|]", "") or "nobody"
end

local function AddTags(container, tags)
  container.GameplayTags:ForEach(function(_, elem)
    tags[elem:get().TagName:ToString()] = true
  end)
end

-- Reads the cooldown of an ability and adds its tags to `tags`.
local function DescribeCooldown(ability, tags)
  local effectClass = ability.CooldownGameplayEffectClass
  if not IsLive(effectClass) then return "no effect" end
  local effect = effectClass:GetCDO()
  local own = {}
  AddTags(effect.InheritableOwnedTagsContainer.CombinedTags, own)
  local names = {}
  for tag in pairs(own) do
    tags[tag] = true
    table.insert(names, tag)
  end
  local magnitude = effect.DurationMagnitude
  return string.format("%s type=%s seconds=%.2f tags=%s", NameOf(effectClass), tostring(magnitude.MagnitudeCalculationType),
    magnitude.ScalableFloatMagnitude.Value, table.concat(names, ","))
end

local function DescribeHit(ability)
  local hit = ability.HitData
  local raw = hit.RawHitTuning
  local function Amount(a) return string.format("%.2f+%.2f*power", a.BaseAmount, a.PowerRatio) end
  return string.format("type=%s damage=%s player=%s core=%s stun=%.2f minStun=%.2f duration=%.2f speed=%.0f",
    tostring(hit.HitType), Amount(raw.Damage), Amount(raw.PlayerKnockback), Amount(raw.RockKnockback),
    hit.StunPercent, hit.MinimumKnockbackStunTime, hit.DurationOverride, hit.KnockbackSpeedOverride)
end

-- `shape` is ETargetingShape: 0 rectangle, 1 circle, 2 arc.
local function DescribeTargeting(ability)
  local t = ability.TargetingInfo
  return string.format("mode=%s shape=%s rectangle=%.0fx%.0f diameter=%.0f arc=%.0fx%.0f forward=%.0f creation=%s",
    tostring(t.TargetingMode), tostring(t.TargetingShape), t.RectangleSize.X, t.RectangleSize.Y, t.Diameter,
    t.ArcSize.X, t.ArcSize.Y, t.ForwardPositionOffset, tostring(t.bUseCreationLogic))
end

local function DescribeCast(ability)
  return string.format("input=%s channel=%.2f maxHold=%.2f travel=%.0f charges=%d recharge=%.1f recast=%.2f combo=%d",
    tostring(ability.InputCastType), ability.ChannelingTime, ability.MaxHoldTimeOnceActivated, ability.AbilityTravelSpeed,
    ability.MaxCharges, ability.RechargeTime, ability.ChargeRecastTime, ability.MaxComboCount)
end

-- Numbers, names and vectors the ability's own Blueprint adds, such as ProjectileSpeed or HitBoxSize.
local function DescribeOwnFields(ability, name)
  local fields = {}
  ability:GetClass():ForEachProperty(function(property)
    local field = property:GetFName():ToString()
    local kind = property:GetClass():GetFName():ToString()
    Read("field " .. name .. "." .. field, function()
      if kind == "DoubleProperty" or kind == "FloatProperty" or kind == "IntProperty" then
        table.insert(fields, string.format("%s=%.2f", field, ability[field]))
      elseif kind == "BoolProperty" then
        table.insert(fields, field .. "=" .. tostring(ability[field]))
      elseif kind == "NameProperty" then
        table.insert(fields, field .. "=" .. ability[field]:ToString())
      elseif kind == "StructProperty" and property:GetStruct():GetFName():ToString() == "Vector" then
        local v = ability[field]
        table.insert(fields, string.format("%s=(%.0f,%.0f,%.0f)", field, v.X, v.Y, v.Z))
      end
    end)
  end)
  return table.concat(fields, " ")
end

local function WriteStats(ability, name)
  for label, describe in pairs({ hit = DescribeHit, targeting = DescribeTargeting, cast = DescribeCast, own = DescribeOwnFields }) do
    Read(label .. " " .. name, function() Write("stats | %s | %s | %s", name, label, describe(ability, name)) end)
  end
  Read("path " .. name, function()
    table.insert(RangeQueue, { name = name, path = (ability:GetFullName():gsub("^%S+ ", "")) })
  end)
end

-- One ability per tick, because this runs the ability's own code. Each is announced a tick early, so that if one
-- crashes the game, the file ends with its name.
local function ReadNextRange(pawn)
  local entry = RangeQueue[1]
  if not entry or not IsLive(pawn) then return end
  if not entry.announced then
    entry.announced = true
    Write("range | %s | reading", entry.name)
    return
  end
  table.remove(RangeQueue, 1)
  Read("range " .. entry.name, function()
    local ability = StaticFindObject(entry.path)
    if IsLive(ability) then Write("range | %s | %.0f", entry.name, ability:GetAbilityRange(pawn)) end
  end)
  if #RangeQueue == 0 then Log("Ability watch: all ranges read") end
end

-- Looks at every object in the game, so only once per recording. FindAllOf doesn't return Blueprint classes.
local function FindLoadedTags()
  -- Everyone has Strike and Evade, so these are worth looking for even if the search finds nothing.
  local tags = { ["CoolDown.Strike"] = true, ["CoolDown.Dribble"] = true }
  local seen, found = 0, 0
  Read("object search", function()
    ForEachUObject(function(object)
      seen = seen + 1
      local name = object and object:GetFName():ToString() or ""
      if name:find("^Default__GA_") then
        found = found + 1
        Read("loaded " .. name, function() Write("loaded | %s | %s", name, DescribeCooldown(object, tags)) end)
        WriteStats(object, name)
      end
    end)
  end)
  Write("loaded | %d abilities in %d objects", found, seen)
  return tags
end

-- What each ability is, and which tags its cooldown puts on the player.
local function FindInfo(ps, pawn, name)
  local info = { tags = {} }
  for tag in pairs(LoadedTags or {}) do info.tags[tag] = true end
  Read("CooldownTags", function()
    ps.CooldownTags:ForEach(function(_, elem) AddTags(elem:get(), info.tags) end)
  end)
  Write("%s | character | %s", name, tostring(Read("character", function() return NameOf(ps.ChosenCharacterData) end)))

  for slot = 1, 5 do
    local ability = Read("GetAbilityCDOFromSlot", function() return pawn:GetAbilityCDOFromSlot(slot) end)
    if IsLive(ability) then
      local class = Read("ability name", function() return NameOf(ability) end)
      local charges = Read("ability charges", function()
        return string.format("charges=%d recharge=%.1f onEnd=%s", ability.MaxCharges, ability.RechargeTime, tostring(ability.bAppliesCooldownOnAbilityEnd))
      end)
      local cooldown = Read("cooldown effect", function() return DescribeCooldown(ability, info.tags) end)
      Write("%s | slot %d | %s %s cooldown=%s", name, slot, tostring(class), tostring(charges), tostring(cooldown))
    end
  end

  local names = {}
  for tag in pairs(info.tags) do table.insert(names, tag) end
  table.sort(names)
  Write("%s | cooldown tags | %s", name, table.concat(names, ", "))
  return #names > 0 and info or nil
end

local function WatchPlayer(ps, now)
  local name = PlayerName(ps)
  local pawn, asc = ps.PawnPrivate, ps.AbilitySystemComponent
  if not IsLive(pawn) then return end

  local known = Infos[name]
  if not known or (not known.info and now - known.at >= INFO_SECONDS) then
    known = { at = now, info = FindInfo(ps, pawn, name) }
    Infos[name] = known
  end

  Read("AbilityLocalUIInfos", function()
    ps.AbilityLocalUIInfos:ForEach(function(i, elem)
      local ui = elem:get()
      WriteChange(name, "ui " .. i, ui.RemainingCooldown > 0 and "on" or "off", string.format("%.2f of %.2f", ui.RemainingCooldown, ui.CooldownDuration))
    end)
  end)
  Read("AbilityChargesInfos", function()
    ps.AbilityChargesInfos:ForEach(function(_, elem)
      local c = elem:get()
      WriteChange(name, "charges " .. c.Slot, string.format("%d/%d", c.CurrentCharges, c.MaxCharges), string.format("%.2f of %.2f", c.CurrentRechargeTime, c.ModifiedRechargeTime))
    end)
  end)
  Read("Energy", function()
    local set = ps.AttributeSet
    WriteChange(name, "energy", string.format("%.0f/%.0f", set.Energy.CurrentValue // 10 * 10, set.MaxEnergy.CurrentValue))
    WriteChange(name, "haste", string.format("%.2f", set.AbilityHaste.CurrentValue))
  end)

  Read("GetRemainingCooldownForAbility", function()
    local statics = StaticFindObject(STATICS)
    for slot = 1, 5 do
      local on, duration, remaining = {}, {}, {}
      statics:GetRemainingCooldownForAbility(ps, slot, on, duration, remaining)
      WriteChange(name, "function " .. slot, tostring(on.OutIsOnCooldown), string.format("%s of %s", tostring(remaining.OutRemainingSeconds), tostring(duration.OutDurationSeconds)))
    end
  end)

  if not IsLive(asc) then return end
  if known.info then
    for tag in pairs(known.info.tags) do
      Read("GetGameplayTagCount", function()
        WriteChange(name, "tag " .. tag, tostring(asc:GetGameplayTagCount({ TagName = FName(tag) })))
      end)
    end
  end
  Read("ActiveGameplayEffects", function()
    local effects = {}
    asc.ActiveGameplayEffects.GameplayEffects_Internal:ForEach(function(_, elem)
      local spec = elem:get().Spec
      table.insert(effects, string.format("%s(%.1f)", NameOf(spec.Def), spec.Duration))
    end)
    table.sort(effects)
    WriteChange(name, "effects", table.concat(effects, " "))
  end)
  Read("RepAnimMontageInfo", function()
    local info = asc.RepAnimMontageInfo
    WriteChange(name, "montage", string.format("%s #%s", NameOf(info.AnimMontage), tostring(info.PlayInstanceId)))
  end)
end

-- Hooks can't be removed cleanly, so they're added once and stay quiet while the watcher is off.
local function AddHooks()
  if HooksReady then return end
  HooksReady = true
  local function Hook(path, describe)
    local ok, err = pcall(RegisterHook, path, function(...)
      if not Watching then return end
      local args = table.pack(...)
      Read(path, function() Write("EVENT %s | %s", path:match(":(.+)$"), describe(args)) end)
    end)
    if not ok then Write("FAILED hook %s: %s", path, tostring(err):sub(1, 200)) end
  end

  Hook("/Script/GameplayAbilities.GameplayAbility:K2_CommitAbility", function(a)
    local ability = a[1]:get()
    return string.format("%s slot=%s by %s", NameOf(ability:GetClass()), tostring(ability.AbilitySlot), PlayerName(ability:GetOwningPlayerState()))
  end)
  Hook("/Script/Prometheus.PMCharacter:PlayAnimationWithId_Multicast", function(a)
    return string.format("%s by %s", a[2]:get():ToString(), PlayerName(a[1]:get().PlayerState))
  end)
  Hook("/Script/Prometheus.PMPlayerState:SpawnHitIndicator_Multicast", function(a)
    return "by " .. PlayerName(a[1]:get())
  end)
  Hook("/Script/Prometheus.PMRockCharacter:ApplyKnockBackResults_Multicast", function(a)
    return string.format("by %s with %s", PlayerName(a[3]:get()), NameOf(a[5]:get()))
  end)
end

-- Game thread.
local function Tick()
  local now = os.clock()
  local pc = GetController(now)
  local world = pc and pc:GetWorld()
  local gs = IsLive(world) and world.GameState or nil
  if not IsLive(gs) then return end
  WriteChange("match", "phase", tostring(gs.CurrentMatchPhase))
  LoadedTags = LoadedTags or Read("loaded abilities", FindLoadedTags) or {}
  Read("range", function() ReadNextRange(pc.PlayerState.PawnPrivate) end)
  gs.PlayerArray:ForEach(function(_, elem)
    local ps = elem:get()
    if IsLive(ps) then Read("player", function() WatchPlayer(ps, now) end) end
  end)
end

-- The mod's own folder, so the file ends up in the repo.
local function OpenFile()
  local folder = debug.getinfo(1, "S").source:match("^@?(.*)[/\\]Scripts[/\\]")
  if not folder then return nil end
  local path = string.format("%s/abilities-%s.txt", folder, os.date("%Y-%m-%dT%H-%M-%S"))
  return io.open(path, "w"), path
end

local function Flush(file)
  if #Lines == 0 then return end
  local ready = Lines
  Lines = {}
  file:write(table.concat(ready, "\n"), "\n")
  file:flush()
end

local function Start()
  local file, path = OpenFile()
  if not file then
    Log("Ability watch: couldn't create the file")
    return
  end
  Watching = true
  CurrentRun = CurrentRun + 1
  local run = CurrentRun
  StartedAt, Lines, LastStates, Infos, SeenErrors, RangeQueue, LoadedTags = os.clock(), {}, {}, {}, {}, {}, nil
  Log("Ability watch ON, saving to %s", path)
  ExecuteInGameThread(AddHooks)

  local queued = false
  LoopAsync(WATCH_MS, function()
    if not Watching or run ~= CurrentRun then
      if run == CurrentRun then Flush(file) end
      file:close()
      return true
    end
    Flush(file)
    if not queued then
      queued = true
      ExecuteInGameThread(function()
        if Watching and run == CurrentRun then Read("tick", Tick) end
        queued = false
      end)
    end
    return false
  end)
end

function Module.Init(helpers)
  Log, IsLive, GetController = helpers.Log, helpers.IsLive, helpers.GetController

  RegisterKeyBind(Key.F1, function()
    if Watching then
      Watching = false
      Log("Ability watch OFF")
    else
      Start()
    end
  end)
end

return Module
