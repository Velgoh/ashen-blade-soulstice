-- Soulstice Force Auto-Dash Mod (RE-UE4SS)
-- Triggers Briar's native Dash/Dodge at the exact moment an active enemy attack is about to connect,
-- force-canceling her current action/combo without granting artificial invincibility or triggering on player/Lute attacks.

local function GetModDir()
    local info = debug.getinfo(1, "S")
    if info and info.source then
        local src = info.source:gsub("^@", "")
        local dir = src:match("^(.*[/\\])Scripts[/\\][^/\\]+$")
        if dir then return dir end
    end
    return "Mods/AutoDash/"
end

local MOD_DIR = GetModDir()
local LOG_PATH = MOD_DIR .. "autodash.log"

local function Log(msg)
    local line = string.format("[%.3f] %s", os.clock(), tostring(msg))
    print("[AutoDash] " .. line .. "\n")
    local f = io.open(LOG_PATH, "a+")
    if f then
        f:write(line .. "\n")
        f:close()
    end
end

-- Clear previous session log on mod startup
do
    local f = io.open(LOG_PATH, "w+")
    if f then
        f:write(string.format("=== Soulstice Force Auto-Dash Session Started (%.3f) ===\n", os.clock()))
        f:close()
    end
end

-- Cached UE classes (resolved lazily if not yet loaded)
local ClassCache = {}
local function GetCachedClass(fullName)
    local cls = ClassCache[fullName]
    if cls and SafeGetAddr(cls) ~= 0 then return cls end
    local ok, found = pcall(StaticFindObject, fullName)
    if ok and found and SafeGetAddr(found) ~= 0 then
        ClassCache[fullName] = found
        return found
    end
    return nil
end

local function SafeGetAddr(obj)
    if not obj then return 0 end
    local ok, valid = pcall(function() return obj:IsValid() end)
    if not ok or not valid then return 0 end
    local okA, addr = pcall(function() return obj:GetAddress() end)
    return (okA and addr) or 0
end

local function SafeFullName(obj)
    if not obj then return "nil" end
    local ok, valid = pcall(function() return obj:IsValid() end)
    if not ok or not valid then return "invalid" end
    local okN, name = pcall(function() return obj:GetFullName() end)
    return (okN and name) or "unknown"
end

local function SafeShortName(obj)
    if SafeGetAddr(obj) == 0 then return "nil" end
    local okN, name = pcall(function() return obj:GetFName():ToString() end)
    if okN and name then return name end
    return SafeFullName(obj)
end

local function SafeParamGet(param)
    if param == nil then return nil end
    local ok, val = pcall(function() return param:get() end)
    if ok then return val end
    return nil
end

local function SafeCall(label, fn)
    local ok, res = pcall(fn)
    if not ok then
        Log("ERROR in " .. label .. ": " .. tostring(res))
    end
    return ok, res
end

local function SafeBoolMethod(obj, methodName, defaultVal)
    local ok, res = pcall(function()
        return obj[methodName](obj)
    end)
    if ok and res ~= nil then
        return res and true or false
    end
    return defaultVal
end

local function SafeField(obj, fieldName)
    if SafeGetAddr(obj) == 0 then return nil end
    local ok, val = pcall(function() return obj[fieldName] end)
    if ok then return val end
    return nil
end

-- Permanent engine-rooted objects (never garbage collected between levels/menus)
local cachedGameInstance = nil
local lastGameInstanceScanTime = -10.0
local cachedGameplayStatics = nil

local function GetGameInstanceObj()
    if cachedGameInstance and SafeGetAddr(cachedGameInstance) ~= 0 then
        return cachedGameInstance
    end
    local now = os.clock()
    if (now - lastGameInstanceScanTime) < 2.0 then
        return nil
    end
    lastGameInstanceScanTime = now
    local ok, gi = pcall(FindFirstOf, "DeGameInstance")
    if ok and gi and SafeGetAddr(gi) ~= 0 and not SafeFullName(gi):find("Default__", 1, true) then
        cachedGameInstance = gi
        return gi
    end
    return nil
end

local function GetGameplayStaticsObj()
    if cachedGameplayStatics and SafeGetAddr(cachedGameplayStatics) ~= 0 then
        return cachedGameplayStatics
    end
    local ok, gs = pcall(StaticFindObject, "/Script/Engine.Default__GameplayStatics")
    if ok and gs and SafeGetAddr(gs) ~= 0 then
        cachedGameplayStatics = gs
        return gs
    end
    return nil
end

local function IsObjectA(obj, cls)
    if not cls or SafeGetAddr(obj) == 0 then return false end
    local ok, res = pcall(function() return obj:IsA(cls) end)
    return ok and res and true or false
end

-- State (store ONLY plain Lua values/addresses, never cache transient world UObjects)
local lastActivePlayerAddr = 0
local lastDashTime = -10.0
local inForceDash = false
local dashSeq = 0
local handledThreats = {}
local pendingDeferredAreas = {}
local enemyInHit = {}
local areaFirstSeen = {}
local loggedSkips = {}
local projMonitorUntil = 0.0
local beamMonitorUntil = 0.0
local projLastDodge = {}
local beamLastDodge = {}
local beamFirstSeen = {}
local overlapLastDodge = {}

-- Event-tracked live Projectile, Energy Beam, and Overlap/Radial Area sets (0 FindAllOf calls during combat)
-- GC-safe: tracks only live :PersistentLevel. actors, immediately removes on ReceiveEndPlay /
-- ReceiveDestroyed / K2_DestroyActor / bActorIsBeingDestroyed / CombatEnded / ClientRestart,
-- plus short hard TTL (22s projectiles, 10s beams, <=2.5s overlap/radial areas).
local activeProjectiles = {}
local activeProjCount = 0
local activeBeams = {}
local activeBeamCount = 0
local activeOverlapAreas = {}
local activeOverlapCount = 0
local PROJ_TRACK_TTL_SEC = 22.0
local BEAM_TRACK_TTL_SEC = 10.0
local OVERLAP_MAX_TTL_SEC = 2.5

local function ClearTrackedThreats()
    activeProjectiles = {}
    activeProjCount = 0
    activeBeams = {}
    activeBeamCount = 0
    activeOverlapAreas = {}
    activeOverlapCount = 0
end

local function ClearCombatOnlyThreats()
    activeBeams = {}
    activeBeamCount = 0
    beamMonitorUntil = 0.0
    activeOverlapAreas = {}
    activeOverlapCount = 0
end

local function IsTrackableWorldActor(obj)
    if SafeGetAddr(obj) == 0 then return false end
    local fn = SafeFullName(obj)
    if fn:find("Default__", 1, true)
       or fn:find("GEN_VARIABLE", 1, true)
       or fn:find("SKEL_", 1, true)
       or fn:find("REINST_", 1, true) then
        return false
    end
    if not fn:find(":PersistentLevel.", 1, true) then
        return false
    end
    if SafeField(obj, "bActorIsBeingDestroyed") == true then
        return false
    end
    return true
end

local function TrackProjectile(obj)
    if not IsTrackableWorldActor(obj) then return end
    local witchProjCls = GetCachedClass("/Script/Soulstice.DeWitchProjectile")
    if witchProjCls and IsObjectA(obj, witchProjCls) then return end
    local addr = SafeGetAddr(obj)
    if addr == 0 then return end
    local now = os.clock()
    if not activeProjectiles[addr] then
        if activeProjCount >= 200 then
            activeProjectiles = {}
            activeProjCount = 0
        end
        activeProjCount = activeProjCount + 1
    end
    activeProjectiles[addr] = {
        obj = obj,
        spawnTime = now,
        lastX = nil,
        lastY = nil,
        lastZ = nil,
        lastTime = nil,
    }
    if now + PROJ_TRACK_TTL_SEC > projMonitorUntil then
        projMonitorUntil = now + PROJ_TRACK_TTL_SEC
    end
end

local function TrackEnergyBeam(obj)
    if not IsTrackableWorldActor(obj) then return end
    local addr = SafeGetAddr(obj)
    if addr == 0 then return end
    local now = os.clock()
    if not activeBeams[addr] then
        if activeBeamCount >= 100 then
            activeBeams = {}
            activeBeamCount = 0
        end
        activeBeamCount = activeBeamCount + 1
    end
    activeBeams[addr] = { obj = obj, spawnTime = now }
    if now + BEAM_TRACK_TTL_SEC > beamMonitorUntil then
        beamMonitorUntil = now + BEAM_TRACK_TTL_SEC
    end
end

local function UntrackProjectileAddr(addr)
    if activeProjectiles[addr] then
        activeProjectiles[addr] = nil
        activeProjCount = math.max(0, activeProjCount - 1)
    end
end

local function UntrackBeamAddr(addr)
    if activeBeams[addr] then
        activeBeams[addr] = nil
        activeBeamCount = math.max(0, activeBeamCount - 1)
    end
end

local function UntrackOverlapAddr(addr)
    if activeOverlapAreas[addr] then
        activeOverlapAreas[addr] = nil
        activeOverlapCount = math.max(0, activeOverlapCount - 1)
    end
end

local function UntrackActorIfTracked(selfParam)
    if activeProjCount == 0 and activeBeamCount == 0 and activeOverlapCount == 0 then return end
    local actor = SafeParamGet(selfParam)
    local addr = SafeGetAddr(actor)
    if addr == 0 then return end
    UntrackProjectileAddr(addr)
    UntrackBeamAddr(addr)
    UntrackOverlapAddr(addr)
end

local DASH_DEBOUNCE_SEC = 0.12
local HITSTATE_FALLBACK_COOLDOWN_SEC = 0.14
local ENEMY_HIT_TIMEOUT_SEC = 1.2

local FRIENDLY_PLAYER_FIELDS = {
    "mWitch",
    "mBerserk",
    "mTranscended",
    "DodgeDetector",
    "mPrimaryContextualCharacter",
    "mSecondaryContextualCharacter",
    "EquippedPrimaryWeapon",
    "EquippedSecondaryWeapon",
}

local FRIENDLY_CLASS_NAMES = {
    "/Script/Soulstice.DePlayerCharacter",
    "/Script/Soulstice.DeWitchCharacter",
    "/Script/Soulstice.DeBerserkCharacter",
    "/Script/Soulstice.DeWitchSpell",
    "/Script/Soulstice.DeWitchProjectile",
    "/Script/Soulstice.DeWitchDeflectCounter",
    "/Script/Soulstice.DeWitchTwinsSpellCounter",
    "/Script/Soulstice.DeWitchOverchargeAttack",
    "/Script/Soulstice.DeWitchSynergyBlast",
    "/Script/Soulstice.DeRaptureFinishingBase",
}

local function GetBriar()
    local gs = GetGameplayStaticsObj()
    local gi = GetGameInstanceObj()
    if not gs or not gi then return nil end

    local playerCls = GetCachedClass("/Script/Soulstice.DePlayerCharacter")

    local okChar, ch = pcall(function() return gs:GetPlayerCharacter(gi, 0) end)
    if okChar and ch and SafeGetAddr(ch) ~= 0
       and SafeField(ch, "bActorIsBeingDestroyed") ~= true
       and IsObjectA(ch, playerCls) then
        local fn = SafeFullName(ch)
        if not fn:find("Default__", 1, true) and not fn:find("Cinematic", 1, true) then
            return ch
        end
    end

    local okPC, pc = pcall(function() return gs:GetPlayerController(gi, 0) end)
    if okPC and pc and SafeGetAddr(pc) ~= 0 then
        local okPawn, pawn = pcall(function() return pc.Pawn end)
        if okPawn and pawn and SafeGetAddr(pawn) ~= 0
           and SafeField(pawn, "bActorIsBeingDestroyed") ~= true
           and IsObjectA(pawn, playerCls) then
            local fn = SafeFullName(pawn)
            if not fn:find("Default__", 1, true) and not fn:find("Cinematic", 1, true) then
                return pawn
            end
        end
        local gpcCls = GetCachedClass("/Script/Soulstice.DeGameplayPlayerController")
        if gpcCls and IsObjectA(pc, gpcCls) then
            local okCached, p = pcall(function() return pc.CachedPlayerCharacter end)
            if okCached and p and SafeGetAddr(p) ~= 0
               and SafeField(p, "bActorIsBeingDestroyed") ~= true
               and IsObjectA(p, playerCls) then
                local fn = SafeFullName(p)
                if not fn:find("Default__", 1, true) and not fn:find("Cinematic", 1, true) then
                    return p
                end
            end
        end
    end

    return nil
end

local function IsCombatActiveFast()
    local gs = GetGameplayStaticsObj()
    local gi = GetGameInstanceObj()
    if not gs or not gi then return true end

    local stateCls = GetCachedClass("/Script/Soulstice.DeGameplayState")
    local okSt, st = pcall(function() return gs:GetGameState(gi) end)
    if not okSt or not st or SafeGetAddr(st) == 0 then return false end

    if stateCls and IsObjectA(st, stateCls) then
        local cm = SafeField(st, "mCombatManager")
        if cm and SafeGetAddr(cm) ~= 0 then
            return SafeBoolMethod(cm, "IsCombatActive", true)
        end
    end
    return true
end

local function IsGamePausedFast()
    local gs = GetGameplayStaticsObj()
    local gi = GetGameInstanceObj()
    if not gs or not gi then return false end

    local ok, paused = pcall(function() return gs:IsGamePaused(gi) end)
    if ok and paused ~= nil then
        return paused and true or false
    end
    return false
end

local function GetParentActors(actor)
    local parents = {}
    local seen = {}

    local function AddParent(ref)
        local addr = SafeGetAddr(ref)
        if addr ~= 0 and not seen[addr] then
            seen[addr] = true
            table.insert(parents, ref)
        end
    end

    local actorCls = GetCachedClass("/Script/Engine.Actor")
    if actorCls and IsObjectA(actor, actorCls) then
        for _, methodName in ipairs({ "GetOwner", "GetInstigator", "GetInstigatorController" }) do
            local ok, ref = pcall(function() return actor[methodName](actor) end)
            if ok then AddParent(ref) end
        end
        for _, fieldName in ipairs({ "Owner", "Instigator" }) do
            local ok, ref = pcall(function() return actor[fieldName] end)
            if ok then AddParent(ref) end
        end
    end

    local ctrlCls = GetCachedClass("/Script/Engine.Controller")
    if ctrlCls and IsObjectA(actor, ctrlCls) then
        local ok, ref = pcall(function() return actor:K2_GetPawn() end)
        if ok then AddParent(ref) end
        local okP, pawn = pcall(function() return actor.Pawn end)
        if okP then AddParent(pawn) end
    end

    local dmgAreaCls = GetCachedClass("/Script/Soulstice.DeDamageAreaBase")
    if dmgAreaCls and IsObjectA(actor, dmgAreaCls) then
        for _, fieldName in ipairs({ "CachedDamageCauser", "mRoot" }) do
            local ok, ref = pcall(function() return actor[fieldName] end)
            if ok then AddParent(ref) end
        end
    end

    local spellCls = GetCachedClass("/Script/Soulstice.DeWitchSpell")
    if spellCls and IsObjectA(actor, spellCls) then
        for _, fieldName in ipairs({ "mSpellInstigator", "mSpellCauser" }) do
            local ok, ref = pcall(function() return actor[fieldName] end)
            if ok then AddParent(ref) end
        end
    end

    local raptureCls = GetCachedClass("/Script/Soulstice.DeRaptureFinishingBase")
    if raptureCls and IsObjectA(actor, raptureCls) then
        local ok, ref = pcall(function() return actor.DamageCauserPtr end)
        if ok then AddParent(ref) end
    end

    return parents
end

local function CollectActorChain(rootActor, maxHops)
    local rootAddr = SafeGetAddr(rootActor)
    if rootAddr == 0 then return {}, false end

    local queue = { { obj = rootActor, depth = 0 } }
    local visited = { [rootAddr] = true }
    local nodes = {}
    local hasDirectParentRef = false
    local idx = 1

    while idx <= #queue do
        local item = queue[idx]
        idx = idx + 1
        table.insert(nodes, item.obj)

        if item.depth < (maxHops or 4) then
            local parents = GetParentActors(item.obj)
            if item.depth == 0 and #parents > 0 then
                hasDirectParentRef = true
            end
            for _, parentObj in ipairs(parents) do
                local pAddr = SafeGetAddr(parentObj)
                if pAddr ~= 0 and not visited[pAddr] then
                    visited[pAddr] = true
                    table.insert(queue, { obj = parentObj, depth = item.depth + 1 })
                end
            end
        end
    end

    return nodes, hasDirectParentRef
end

local function IsDirectFriendly(player, actor)
    local addr = SafeGetAddr(actor)
    if addr == 0 or not player then return false end

    if addr == SafeGetAddr(player) then return true end

    for _, field in ipairs(FRIENDLY_PLAYER_FIELDS) do
        local ok, ref = pcall(function() return player[field] end)
        if ok and ref and SafeGetAddr(ref) == addr then
            return true
        end
    end

    for _, className in ipairs(FRIENDLY_CLASS_NAMES) do
        local cls = GetCachedClass(className)
        if cls then
            local ok, matched = pcall(function() return actor:IsA(cls) end)
            if ok and matched then
                return true
            end
        end
    end

    -- Only treat DeWeaponActor as friendly when its DamageSourceType belongs to Briar/Lute/Berserk (2..14)
    local weaponCls = GetCachedClass("/Script/Soulstice.DeWeaponActor")
    if weaponCls then
        local okW, isW = pcall(function() return actor:IsA(weaponCls) end)
        if okW and isW then
            local okST, srcType = pcall(function() return actor.DamageSourceType end)
            if okST and type(srcType) == "number" and srcType >= 2 and srcType <= 14 then
                return true
            end
        end
    end

    return false
end

local function IsFriendlyActor(player, actor)
    local nodes = CollectActorChain(actor, 4)
    for _, node in ipairs(nodes) do
        if IsDirectFriendly(player, node) then
            return true
        end
    end
    return false
end

local function IsPlayerTargetActor(player, actor)
    local addr = SafeGetAddr(actor)
    if addr == 0 or not player then return false end
    return addr == SafeGetAddr(player)
end

local function GetDamageAreaSourceType(damageArea)
    for _, item in ipairs({
        { "/Script/Soulstice.DeDamageArea", "DamageAreaInitParams" },
        { "/Script/Soulstice.DeRadialDamageArea", "RadialDamageAreaInitParams" },
    }) do
        local cls = GetCachedClass(item[1])
        if cls and IsObjectA(damageArea, cls) then
            local ok, srcType = pcall(function()
                local initParams = damageArea[item[2]]
                local dmgParams = initParams and initParams.DamageParameters
                return dmgParams and dmgParams.DamageSourceType or nil
            end)
            if ok and type(srcType) == "number" then
                return srcType
            end
        end
    end

    local expCls = GetCachedClass("/Script/Soulstice.DeExplosionDamageArea")
    if expCls and IsObjectA(damageArea, expCls) then
        local okExp, expSrcType = pcall(function()
            local initParams = damageArea.ExplosionDamageAreaInitParams
            if initParams then
                local extDmg = initParams.ExternalDamageParameters
                if extDmg and type(extDmg.DamageSourceType) == "number" and extDmg.DamageSourceType >= 2 and extDmg.DamageSourceType <= 14 then
                    return extDmg.DamageSourceType
                end
                local intDmg = initParams.InternalDamageParameters
                if intDmg and type(intDmg.DamageSourceType) == "number" and intDmg.DamageSourceType >= 2 and intDmg.DamageSourceType <= 14 then
                    return intDmg.DamageSourceType
                end
                if extDmg and type(extDmg.DamageSourceType) == "number" then
                    return extDmg.DamageSourceType
                end
                if intDmg and type(intDmg.DamageSourceType) == "number" then
                    return intDmg.DamageSourceType
                end
            end
            return nil
        end)
        if okExp and type(expSrcType) == "number" then
            return expSrcType
        end
    end

    return nil
end

local function FilterCanHitOppositeTeam(charFilter)
    return charFilter == 3 or charFilter == 4 or charFilter == 5 or charFilter == 7
end

local function DamageParamsHaveEffect(dmgParams)
    if not dmgParams then return true end
    local ok, hasEffect = pcall(function()
        local amt = dmgParams.DesiredAmount
        local eff = dmgParams.DesiredEffect
        if type(amt) == "number" and type(eff) == "number" then
            return (amt > 0) or (eff ~= 0)
        end
        return true
    end)
    if ok then return hasEffect end
    return true
end

local function CanDamageAreaHurtPlayer(damageArea)
    for _, item in ipairs({
        { "/Script/Soulstice.DeDamageArea", "DamageAreaInitParams" },
        { "/Script/Soulstice.DeRadialDamageArea", "RadialDamageAreaInitParams" },
    }) do
        local cls = GetCachedClass(item[1])
        if cls and IsObjectA(damageArea, cls) then
            local ok, checked, canHurt, reason = pcall(function()
                local initParams = damageArea[item[2]]
                if not initParams then return false, true, "none" end
                local filter = initParams.DamageableFilter
                local charFilter = filter and filter.Character or nil
                if type(charFilter) == "number" then
                    if not FilterCanHitOppositeTeam(charFilter) then
                        return true, false, "filter_char=" .. tostring(charFilter)
                    end
                    if not DamageParamsHaveEffect(initParams.DamageParameters) then
                        return true, false, "zero_damage"
                    end
                    return true, true, "ok"
                end
                return false, true, "unreadable"
            end)
            if ok and checked then
                return canHurt, reason
            end
        end
    end

    local expCls = GetCachedClass("/Script/Soulstice.DeExplosionDamageArea")
    if expCls and IsObjectA(damageArea, expCls) then
        local okExp, checkedExp, canHurtExp, reasonExp = pcall(function()
            local initParams = damageArea.ExplosionDamageAreaInitParams
            if not initParams then return false, true, "none" end
            local extF = initParams.ExternalDamageableFilter and initParams.ExternalDamageableFilter.Character or nil
            local intF = initParams.InternalDamageableFilter and initParams.InternalDamageableFilter.Character or nil
            if type(extF) == "number" or type(intF) == "number" then
                local extCan = (type(extF) == "number") and FilterCanHitOppositeTeam(extF) and DamageParamsHaveEffect(initParams.ExternalDamageParameters)
                local intCan = (type(intF) == "number") and FilterCanHitOppositeTeam(intF) and DamageParamsHaveEffect(initParams.InternalDamageParameters)
                if not (extCan or intCan) then
                    return true, false, string.format("explosion_filter=%s/%s", tostring(extF), tostring(intF))
                end
                return true, true, "ok"
            end
            return false, true, "unreadable"
        end)
        if okExp and checkedExp then
            return canHurtExp, reasonExp
        end
    end

    return true, "ok"
end

local function GetRepeatDamageDelay(actor)
    local areaCls = GetCachedClass("/Script/Soulstice.DeDamageArea")
    if areaCls and IsObjectA(actor, areaCls) then
        local ok, delay = pcall(function()
            local initParams = actor.DamageAreaInitParams
            return initParams and initParams.RepeatDamageDelay or nil
        end)
        if ok and type(delay) == "number" and delay > 0 then
            return delay
        end
    end

    local expCls = GetCachedClass("/Script/Soulstice.DeExplosionDamageArea")
    if expCls and IsObjectA(actor, expCls) then
        local ok, delay = pcall(function()
            local initParams = actor.ExplosionDamageAreaInitParams
            return initParams and initParams.RepeatDamageDelay or nil
        end)
        if ok and type(delay) == "number" and delay > 0 then
            return delay
        end
    end

    local beamCls = GetCachedClass("/Script/Soulstice.DeEnergyBeam")
    if beamCls and IsObjectA(actor, beamCls) then
        local okD, immDelay = pcall(function() return actor.DamageImmunityDelay end)
        if okD and type(immDelay) == "number" and immDelay > 0.05 then
            return immDelay
        end
        return 0.35
    end

    return 0
end

local function GetDamageAreaDuration(damageArea)
    local checks = {
        { "/Script/Soulstice.DeRadialDamageArea", "RadialDamageAreaInitParams" },
        { "/Script/Soulstice.DeDamageArea", "DamageAreaInitParams" },
        { "/Script/Soulstice.DeExplosionDamageArea", "ExplosionDamageAreaInitParams" },
    }
    for _, item in ipairs(checks) do
        local cls = GetCachedClass(item[1])
        if cls and IsObjectA(damageArea, cls) then
            local ok, dur = pcall(function()
                local initParams = damageArea[item[2]]
                if initParams and type(initParams.Duration) == "number" then
                    return initParams.Duration
                end
                return nil
            end)
            if ok and type(dur) == "number" and dur > 0 then
                return dur
            end
        end
    end
    return 1.2
end

local function IsActiveAttackingEnemy(player, enemy, allowDying, allowDyingSwing)
    local enemyAddr = SafeGetAddr(enemy)
    if enemyAddr == 0 then return false, "invalid_enemy" end

    local okCT, counterTarget = pcall(function() return player.CounterTarget end)
    if okCT and counterTarget and SafeGetAddr(counterTarget) == enemyAddr then
        return false, "counter_target"
    end

    if allowDying then
        return true, "ok"
    end

    if not allowDyingSwing then
        if not SafeBoolMethod(enemy, "IsAlive", true) then
            return false, "not_alive"
        end
        if SafeBoolMethod(enemy, "IsDying", false) then
            return false, "dying"
        end
    end

    local blockChecks = {
        { method = "IsStunned", reason = "stunned" },
        { method = "IsSpawning", reason = "spawning" },
        { method = "GetIsLaunched", reason = "launched" },
        { method = "GetIsInLaunchedLand", reason = "launched_land" },
    }
    for _, check in ipairs(blockChecks) do
        if SafeBoolMethod(enemy, check.method, false) then
            return false, check.reason
        end
    end

    local hitTime = enemyInHit[enemyAddr]
    if hitTime then
        if (os.clock() - hitTime) < ENEMY_HIT_TIMEOUT_SEC then
            return false, "in_hit"
        end
        enemyInHit[enemyAddr] = nil
    end

    return true, "ok"
end

-- Returns: status ("enemy" | "friendly" | "inactive" | "unresolved" | "ignore"), sourceLabel, detail, enemyObj
local function FindEnemySource(player, actor, isDeferred)
    if SafeGetAddr(actor) == 0 then return "ignore", nil, "invalid" end

    local dmgAreaCls = GetCachedClass("/Script/Soulstice.DeDamageAreaBase")
    local enemyCharCls = GetCachedClass("/Script/Soulstice.DeEnemyCharacter")
    local berserkCls = GetCachedClass("/Script/Soulstice.DeBerserkCharacter")
    local enemyProjCls = GetCachedClass("/Script/Soulstice.DeEnemyProjectile")
    local baseProjCls = GetCachedClass("/Script/Soulstice.DeBaseProjectile")
    local beamCls = GetCachedClass("/Script/Soulstice.DeEnergyBeam")

    local isDmgArea = false
    if dmgAreaCls then
        pcall(function() isDmgArea = actor:IsA(dmgAreaCls) end)
    end

    local isProjectile = false
    local isBeam = false
    if not isDmgArea then
        if enemyProjCls then
            pcall(function() isProjectile = actor:IsA(enemyProjCls) end)
        end
        if not isProjectile and baseProjCls then
            pcall(function() isProjectile = actor:IsA(baseProjCls) end)
        end
        if not isProjectile and beamCls then
            pcall(function() isBeam = actor:IsA(beamCls) end)
        end
        if not isProjectile and not isBeam then
            return "ignore", nil, "not_threat_class"
        end
    end

    if isDmgArea then
        local srcType = GetDamageAreaSourceType(actor)
        if srcType ~= nil and srcType >= 2 and srcType <= 14 then
            return "friendly", nil, "DamageSourceType=" .. tostring(srcType)
        end
        local canHurt, hurtReason = CanDamageAreaHurtPlayer(actor)
        if not canHurt then
            return "inactive", SafeShortName(actor), hurtReason, nil
        end
    end

    local nodes, hasDirectParentRef = CollectActorChain(actor, 4)

    -- First check entire reachable chain so friendly weapons, spells, counters, or Berserk are rejected immediately
    for _, node in ipairs(nodes) do
        if IsDirectFriendly(player, node) then
            return "friendly", nil, SafeShortName(node)
        end
    end

    local foundEnemyChar = nil
    local foundEnemyProj = nil

    for _, node in ipairs(nodes) do
        if enemyProjCls and not foundEnemyProj then
            local okEP, isEP = pcall(function() return node:IsA(enemyProjCls) end)
            if okEP and isEP then
                foundEnemyProj = node
            end
        end
        if enemyCharCls and not foundEnemyChar then
            local okEC, isEC = pcall(function() return node:IsA(enemyCharCls) end)
            if okEC and isEC then
                local isBerserk = false
                if berserkCls then
                    pcall(function() isBerserk = node:IsA(berserkCls) end)
                end
                if not isBerserk then
                    foundEnemyChar = node
                end
            end
        end
    end

    if foundEnemyProj then
        return "enemy", SafeShortName(foundEnemyProj), "projectile", foundEnemyChar or foundEnemyProj
    end

    if foundEnemyChar then
        local chaosCls = GetCachedClass("/Script/Soulstice.DeChaosCharacter")
        local blightCls = GetCachedClass("/Script/Soulstice.DeBlightCharacter")
        local expAreaCls = GetCachedClass("/Script/Soulstice.DeExplosionDamageArea")
        local allowDying = (chaosCls ~= nil and IsObjectA(foundEnemyChar, chaosCls))
            or (blightCls ~= nil and IsObjectA(foundEnemyChar, blightCls))
            or (expAreaCls ~= nil and IsObjectA(actor, expAreaCls))
        local active, reason = IsActiveAttackingEnemy(player, foundEnemyChar, allowDying, isDmgArea)
        if active then
            return "enemy", SafeShortName(foundEnemyChar), "active_enemy", foundEnemyChar
        end
        return "inactive", SafeShortName(foundEnemyChar), reason, foundEnemyChar
    end

    if isProjectile then
        return "enemy", SafeShortName(actor), "projectile", actor
    end

    if isBeam then
        return "enemy", SafeShortName(actor), "energy_beam", actor
    end

    if isDmgArea and hasDirectParentRef then
        return "enemy", SafeShortName(nodes[2] or actor), "hazard_damage_area", actor
    end

    if isDmgArea and not isDeferred and not hasDirectParentRef then
        return "unresolved", nil, "nil_parents", nil
    end

    return "ignore", nil, hasDirectParentRef and "no_enemy_source" or "unresolved_after_defer", nil
end

local function PruneHandledThreats(now)
    for addr, entry in pairs(handledThreats) do
        if (now - entry.time) > 8.0 then
            handledThreats[addr] = nil
            areaFirstSeen[addr] = nil
            loggedSkips[addr] = nil
        end
    end
end

local function ShouldSkipHandledThreat(threatActor, now)
    local addr = SafeGetAddr(threatActor)
    if addr == 0 then return false end

    PruneHandledThreats(now)

    local entry = handledThreats[addr]
    if not entry then return false end

    local repeatDelay = entry.repeatDelay or 0
    if repeatDelay > 0.05 then
        return (now - entry.time) < repeatDelay
    end

    return true
end

local function MarkThreatHandled(threatActor, now)
    local addr = SafeGetAddr(threatActor)
    if addr == 0 then return end
    PruneHandledThreats(now)
    handledThreats[addr] = {
        time = now,
        repeatDelay = GetRepeatDamageDelay(threatActor),
    }
end

local function IsAlreadyDodging(player)
    local isDodging = false
    pcall(function() isDodging = player.IsDodging end)
    if isDodging then return true end

    local okAct, curAct = pcall(function() return player.mCurrentAction end)
    if okAct and curAct and SafeGetAddr(curAct) ~= 0 then
        local actName = SafeFullName(curAct)
        if actName:find("Dodge", 1, true) then
            return true
        end
    end
    return false
end

local function CanForceDashNow(player)
    if SafeGetAddr(player) == 0 then return false, "invalid_player" end

    if not SafeBoolMethod(player, "IsAlive", true) then return false, "not_alive" end
    if SafeBoolMethod(player, "IsDying", false) then return false, "dying" end
    if SafeBoolMethod(player, "IsQTEActive", false) then return false, "qte_active" end
    if SafeBoolMethod(player, "IsInvulnerable", false) then return false, "invulnerable" end
    if IsAlreadyDodging(player) then return false, "already_dodging" end

    local isRaptureFinishing = false
    pcall(function()
        local curAct = player.mCurrentAction
        if curAct and SafeGetAddr(curAct) ~= 0 then
            local actName = SafeFullName(curAct)
            if actName:find("RaptureFinishing", 1, true) then
                isRaptureFinishing = true
            end
        end
    end)
    if isRaptureFinishing then return false, "rapture_finishing" end

    local now = os.clock()
    if (now - lastDashTime) < DASH_DEBOUNCE_SEC then
        return false, "debounce"
    end

    return true, "ok"
end

local function GetInputBuffer(player)
    local okB, buf = pcall(function() return player.mKnightInputBuffer end)
    if okB and buf and SafeGetAddr(buf) ~= 0 then return buf end

    local okPC, pc = pcall(function() return player.mPlayerController end)
    if okPC and pc and SafeGetAddr(pc) ~= 0 then
        local gpcCls = GetCachedClass("/Script/Soulstice.DeGameplayPlayerController")
        if gpcCls and IsObjectA(pc, gpcCls) then
            local okKB, kbuf = pcall(function() return pc.KnightInputBuffer end)
            if okKB and kbuf and SafeGetAddr(kbuf) ~= 0 then return kbuf end
        end
    end
    return nil
end

local function ForceDash(player, reason, enemySource, extra)
    if inForceDash then return false end
    inForceDash = true

    local canDash = CanForceDashNow(player)
    if not canDash then
        inForceDash = false
        return false
    end

    lastDashTime = os.clock()
    dashSeq = dashSeq + 1
    local myDashSeq = dashSeq

    local prevAction = "none"
    pcall(function()
        if player.mCurrentAction and player.mCurrentAction:IsValid() then
            prevAction = player.mCurrentAction:GetFName():ToString()
        end
    end)

    Log(string.format("Triggering ForceDash: Reason=%s | EnemySource=%s | PrevAction=%s | %s",
        tostring(reason), tostring(enemySource or "none"), tostring(prevAction), tostring(extra or "none")))

    -- 1. Enable attack/action canceling every time an incoming attack is about to hit,
    -- but explicitly disable combo-canceling so dodge cannot chain into a second mid-dodge dash.
    SafeCall("bDisableDodge", function() player.bDisableDodge = false end)

    local okHit, inHitState = SafeCall("IsInHitState", function() return player:IsInHitState() end)
    if okHit and inHitState then
        SafeCall("StartHitStateCanceling", function() player:StartHitStateCanceling() end)
    end

    SafeCall("SetDodgeCancelEnabled", function() player:SetDodgeCancelEnabled(true) end)
    SafeCall("SetComboCancelEnabled(false)", function() player:SetComboCancelEnabled(false) end)
    SafeCall("ResetInAirDodgeCount", function() player:ResetInAirDodgeCount() end)

    -- Bridge the frame-0 overlap tick before SimulateActionEvent starts dodge i-frames
    SafeCall("SetInvulnerable(true)", function() player:SetInvulnerable(true) end)

    -- 2. Send exactly ONE native Dodge signal (always prefer SimulateActionEvent so it cancels active attacks even under AutoCombat)
    local autoCombatActive = false
    local assistedCombatActive = false
    local acCls = GetCachedClass("/Script/Soulstice.DePlayerAutoCombat")
    local ac = SafeField(player, "mPlayerAutoCombat")
    if ac and SafeGetAddr(ac) ~= 0 and (acCls and IsObjectA(ac, acCls)) then
        autoCombatActive = (SafeField(ac, "AutoCombatActive") == true)
        assistedCombatActive = (SafeField(ac, "AssistedCombatActive") == true)
    end
    local restoreAutoCombat = (autoCombatActive and not assistedCombatActive)

    local buf = GetInputBuffer(player)
    local usedInputBuffer = false
    if buf then
        -- 1 = EDeInputActionEventType::ActionPressed (cancels attacks cleanly even during AutoCombat)
        SafeCall("SimulateActionEvent(Pressed)", function() buf:SimulateActionEvent(FName("Dodge"), 1, {}) end)
        usedInputBuffer = true
    else
        SafeCall("ShouldDodge", function() player.ShouldDodge = true end)
    end

    -- 3. Hold Dodge until IsAlreadyDodging confirms Dodge started (up to 80ms max for <60 FPS / hit-stop),
    -- then immediately release & clear input buffer so it can never queue a second dash.
    -- Store only plain integer address; never capture transient player/buf UObjects across timers.
    local dashPlayerAddr = SafeGetAddr(player)
    local pollStepMs = 16
    local maxWaitMs = 80
    local elapsedWaitMs = 0
    local inputReleased = false
    local invulnCleared = false

    local function ClearInvulnNow()
        if invulnCleared or myDashSeq ~= dashSeq then return end
        invulnCleared = true
        local curPlayer = GetBriar()
        if SafeGetAddr(curPlayer) ~= dashPlayerAddr then return end
        SafeCall("SetInvulnerable(false)", function() curPlayer:SetInvulnerable(false) end)
    end

    local function ReleaseInputNow()
        if inputReleased or myDashSeq ~= dashSeq then return end
        inputReleased = true
        local curPlayer = GetBriar()
        if SafeGetAddr(curPlayer) ~= dashPlayerAddr then return end
        local curBuf = GetInputBuffer(curPlayer)
        if usedInputBuffer and curBuf and SafeGetAddr(curBuf) ~= 0 then
            -- 2 = EDeInputActionEventType::ActionReleased
            SafeCall("SimulateActionEvent(Released)", function() curBuf:SimulateActionEvent(FName("Dodge"), 2, {}) end)
        end
        SafeCall("ShouldDodge(false)", function() curPlayer.ShouldDodge = false end)
        SafeCall("MarkInputBufferAsEvaluated", function() curPlayer:MarkInputBufferAsEvaluated() end)
        if restoreAutoCombat and IsCombatActiveFast() then
            local curAc = SafeField(curPlayer, "mPlayerAutoCombat")
            local curAcCls = GetCachedClass("/Script/Soulstice.DePlayerAutoCombat")
            if curAc and SafeGetAddr(curAc) ~= 0 and curAcCls and IsObjectA(curAc, curAcCls) then
                SafeCall("RestoreAutoCombatActive", function() curAc.AutoCombatActive = true end)
            end
        end
    end

    local function PollDodgeStart()
        ExecuteWithDelay(pollStepMs, function()
            ExecuteInGameThread(function()
                if myDashSeq ~= dashSeq then return end
                elapsedWaitMs = elapsedWaitMs + pollStepMs
                local curPlayer = GetBriar()
                if SafeGetAddr(curPlayer) ~= dashPlayerAddr then
                    inputReleased = true
                    invulnCleared = true
                    return
                end

                if IsAlreadyDodging(curPlayer) then
                    ReleaseInputNow()
                    -- Dodge has started; drop bridge invulnerability shortly after so native dodge i-frames take over
                    ExecuteWithDelay(25, function()
                        ExecuteInGameThread(ClearInvulnNow)
                    end)
                    return
                end

                if elapsedWaitMs >= maxWaitMs then
                    ReleaseInputNow()
                    ClearInvulnNow()
                    return
                end

                -- Re-assert cancel flags in case an anim notify cleared DodgeCancelEnabled during hit-stop
                SafeCall("SetDodgeCancelEnabled(retry)", function() curPlayer:SetDodgeCancelEnabled(true) end)
                SafeCall("SetComboCancelEnabled(false,retry)", function() curPlayer:SetComboCancelEnabled(false) end)
                PollDodgeStart()
            end)
        end)
    end

    PollDodgeStart()

    inForceDash = false
    return true
end

local function TryForceDash(player, reason, enemySource, threatActor, extra)
    local now = os.clock()
    if threatActor and ShouldSkipHandledThreat(threatActor, now) then
        return false
    end

    if ForceDash(player, reason, enemySource, extra) then
        if threatActor then
            MarkThreatHandled(threatActor, os.clock())
        end
        return true
    end
    return false
end

local function IsDamageAreaHittingPlayer(player, damageArea, other)
    if other and IsPlayerTargetActor(player, other) then
        return true
    end
    if other ~= nil then
        return false
    end

    local hitsPlayer = false
    pcall(function()
        local arr = damageArea.OverlappingActors
        if arr then
            arr:ForEach(function(_, elem)
                local entry = elem:get()
                if entry and IsPlayerTargetActor(player, entry.Actor) then
                    hitsPlayer = true
                    return true
                end
            end)
        end
    end)
    if hitsPlayer then return true end

    pcall(function()
        if damageArea:IsOverlappingActor(player) then
            hitsPlayer = true
        end
    end)
    return hitsPlayer
end

local function CapTable(tbl, limit)
    local count = 0
    for _ in pairs(tbl) do
        count = count + 1
        if count > limit then
            for k in pairs(tbl) do
                tbl[k] = nil
            end
            return
        end
    end
end

local function TrackActiveOverlapArea(damageArea, enemySource, wasDashed)
    local dmgAreaCls = GetCachedClass("/Script/Soulstice.DeDamageAreaBase")
    if not dmgAreaCls or not IsObjectA(damageArea, dmgAreaCls) then return end
    if not IsTrackableWorldActor(damageArea) then return end

    local radialCls = GetCachedClass("/Script/Soulstice.DeRadialDamageArea")
    local isRadial = (radialCls ~= nil and IsObjectA(damageArea, radialCls))
    local repeatDelay = GetRepeatDamageDelay(damageArea)
    local dur = GetDamageAreaDuration(damageArea)
    local isContinuous = (isRadial and dur >= 0.25) or (repeatDelay > 0.05)

    if wasDashed and not isContinuous then
        return
    end

    local ttl = dur
    if ttl < 0.6 then ttl = 0.6 end
    if ttl > OVERLAP_MAX_TTL_SEC then ttl = OVERLAP_MAX_TTL_SEC end

    local addr = SafeGetAddr(damageArea)
    if addr == 0 then return end
    local now = os.clock()
    if not activeOverlapAreas[addr] then
        if activeOverlapCount >= 50 then
            activeOverlapAreas = {}
            activeOverlapCount = 0
        end
        activeOverlapCount = activeOverlapCount + 1
    end
    activeOverlapAreas[addr] = {
        obj = damageArea,
        startTime = now,
        expireTime = now + ttl,
        enemySource = enemySource or SafeShortName(damageArea),
        oneShot = (not isContinuous),
        repeatInterval = isContinuous and math.max(0.30, repeatDelay) or 0.0,
    }
    if wasDashed and isContinuous then
        CapTable(overlapLastDodge, 200)
        overlapLastDodge[addr] = now
    end
end

local function LogInactiveThreatOnce(threatActor, enemySource, detail)
    if detail == "filter_char=0" then return end
    local addr = SafeGetAddr(threatActor)
    if addr == 0 or loggedSkips[addr] then return end
    CapTable(loggedSkips, 200)
    loggedSkips[addr] = true
    Log(string.format("Skip threat %s | Enemy=%s | Reason=%s",
        SafeFullName(threatActor), tostring(enemySource), tostring(detail)))
end

local function BuildThreatExtra(threatActor, enemyObj)
    local addr = SafeGetAddr(threatActor)
    local firstSeen = (addr ~= 0) and areaFirstSeen[addr] or nil
    local age = firstSeen and (os.clock() - firstSeen) or -1
    local eAddr = SafeGetAddr(enemyObj)
    local launched = (eAddr ~= 0) and SafeBoolMethod(enemyObj, "GetIsLaunched", false) or false
    local hitTime = (eAddr ~= 0) and enemyInHit[eAddr] or nil
    local inHit = (hitTime ~= nil) and ((os.clock() - hitTime) < ENEMY_HIT_TIMEOUT_SEC) or false
    return string.format("AreaAge=%.2fs | EnemyState=launched:%s,inHit:%s",
        age, tostring(launched), tostring(inHit))
end

local function ScheduleDeferredDamageAreaCheck(player, damageArea, reasonPrefix)
    local areaAddr = SafeGetAddr(damageArea)
    local playerAddr = SafeGetAddr(player)
    if areaAddr == 0 or playerAddr == 0 or pendingDeferredAreas[areaAddr] then return end
    pendingDeferredAreas[areaAddr] = true

    ExecuteInGameThread(function()
        pendingDeferredAreas[areaAddr] = nil
        local activePlayer = GetBriar()
        if not activePlayer or SafeGetAddr(activePlayer) ~= playerAddr then return end
        if SafeGetAddr(damageArea) == 0 then return end
        if not IsDamageAreaHittingPlayer(activePlayer, damageArea, nil) then return end

        local status, enemySource, detail, enemyObj = FindEnemySource(activePlayer, damageArea, true)
        if status == "enemy" then
            local alreadyHandled = ShouldSkipHandledThreat(damageArea, os.clock())
            local dashed = TryForceDash(activePlayer, reasonPrefix .. ":" .. SafeFullName(damageArea), enemySource, damageArea, BuildThreatExtra(damageArea, enemyObj))
            if dashed or not alreadyHandled then
                TrackActiveOverlapArea(damageArea, enemySource, dashed)
            end
        elseif status == "inactive" then
            LogInactiveThreatOnce(damageArea, enemySource, detail)
        end
    end)
end

local function HandleEnemyThreat(player, threatActor, reasonPrefix, allowDefer)
    local addr = SafeGetAddr(threatActor)
    if addr ~= 0 and not areaFirstSeen[addr] then
        CapTable(areaFirstSeen, 200)
        areaFirstSeen[addr] = os.clock()
    end

    local status, enemySource, detail, enemyObj = FindEnemySource(player, threatActor, false)
    if status == "enemy" then
        local alreadyHandled = ShouldSkipHandledThreat(threatActor, os.clock())
        local dashed = TryForceDash(player, reasonPrefix .. ":" .. SafeFullName(threatActor), enemySource, threatActor, BuildThreatExtra(threatActor, enemyObj))
        if dashed or not alreadyHandled then
            TrackActiveOverlapArea(threatActor, enemySource, dashed)
        end
    elseif status == "inactive" then
        LogInactiveThreatOnce(threatActor, enemySource, detail)
    elseif status == "unresolved" and allowDefer then
        ScheduleDeferredDamageAreaCheck(player, threatActor, "Deferred" .. reasonPrefix)
    end
end

-- Track registered hooks so we only register each UFunction once
local registeredHooks = {}

local function SafeRegisterHook(key, ufuncPath, preFn, postFn)
    if registeredHooks[key] then return true end
    local ok, errOrPre
    if postFn then
        ok, errOrPre = pcall(RegisterHook, ufuncPath, preFn, postFn)
    else
        ok, errOrPre = pcall(RegisterHook, ufuncPath, preFn)
    end
    if ok then
        registeredHooks[key] = true
        Log(string.format("Hook registered OK: %s", ufuncPath))
        return true
    else
        Log(string.format("Hook registration FAILED: %s (%s)", ufuncPath, tostring(errOrPre)))
        return false
    end
end

local function IsPlayerAcceptedInOverlappingActors(damageArea, player)
    local pAddr = SafeGetAddr(player)
    if pAddr == 0 then return true, false end
    local foundPlayer = false
    local ok = pcall(function()
        local arr = damageArea.OverlappingActors
        if not arr then error("nil OverlappingActors") end
        arr:ForEach(function(_, elem)
            local entry = elem:get()
            if entry and SafeGetAddr(entry.Actor) == pAddr then
                foundPlayer = true
                return true
            end
        end)
    end)
    return ok, foundPlayer
end

local function HandlePreDamageCall(player, causer, dmgFilter, dmgStaticParams, baseDamage, reasonPrefix)
    if SafeGetAddr(causer) ~= 0 and IsFriendlyActor(player, causer) then
        return
    end

    if dmgFilter then
        local canHit = true
        pcall(function()
            local cf = dmgFilter.Character
            if type(cf) == "number" and not FilterCanHitOppositeTeam(cf) then
                canHit = false
            end
        end)
        if not canHit then return end
    end

    if dmgStaticParams then
        local srcType = nil
        pcall(function() srcType = dmgStaticParams.DamageSourceType end)
        if type(srcType) == "number" and srcType >= 2 and srcType <= 14 then
            return
        end
        if not DamageParamsHaveEffect(dmgStaticParams) then
            return
        end
    elseif type(baseDamage) == "number" and baseDamage <= 0 then
        return
    end

    local enemyObj = nil
    if SafeGetAddr(causer) ~= 0 then
        local enemyCharCls = GetCachedClass("/Script/Soulstice.DeEnemyCharacter")
        local berserkCls = GetCachedClass("/Script/Soulstice.DeBerserkCharacter")
        if enemyCharCls then
            local nodes = CollectActorChain(causer, 4)
            for _, node in ipairs(nodes) do
                local okEC, isEC = pcall(function() return node:IsA(enemyCharCls) end)
                if okEC and isEC then
                    local isBerserk = false
                    if berserkCls then
                        pcall(function() isBerserk = node:IsA(berserkCls) end)
                    end
                    if not isBerserk then
                        enemyObj = node
                        break
                    end
                end
            end
        end
    end

    if enemyObj then
        local active, reason = IsActiveAttackingEnemy(player, enemyObj, false, true)
        if not active then
            LogInactiveThreatOnce(causer or enemyObj, SafeShortName(enemyObj), reason)
            return
        end
    end

    local threatActor = nil
    if SafeGetAddr(causer) ~= 0 then
        for _, clsName in ipairs({
            "/Script/Soulstice.DeDamageAreaBase",
            "/Script/Soulstice.DeBaseProjectile",
            "/Script/Soulstice.DeEnergyBeam",
        }) do
            local cls = GetCachedClass(clsName)
            if cls then
                local okT, isT = pcall(function() return causer:IsA(cls) end)
                if okT and isT then
                    threatActor = causer
                    break
                end
            end
        end
    end

    TryForceDash(player, reasonPrefix .. ":" .. SafeShortName(causer), SafeShortName(enemyObj or causer), threatActor, "PreDamage")
end

-- Layer 3c: Event-tracked pre-impact Projectile & Energy Beam dodger (0 FindAllOf calls during combat; GC-safe)
local function CheckIncomingProjectiles(player, now)
    if activeProjCount == 0 then return false end

    local toRemove = {}
    for addr, entry in pairs(activeProjectiles) do
        local proj = entry.obj
        if (now - entry.spawnTime) > PROJ_TRACK_TTL_SEC
           or SafeGetAddr(proj) == 0
           or SafeField(proj, "bActorIsBeingDestroyed") == true then
            toRemove[#toRemove + 1] = addr
        end
    end
    for _, addr in ipairs(toRemove) do
        UntrackProjectileAddr(addr)
    end

    if activeProjCount == 0 then
        projMonitorUntil = 0.0
        return false
    end
    if now > projMonitorUntil then return false end
    local canDash = CanForceDashNow(player)

    local okPLoc, pLoc = pcall(function() return player:K2_GetActorLocation() end)
    local px = okPLoc and pLoc and pLoc.X or nil
    local py = okPLoc and pLoc and pLoc.Y or nil
    local pz = okPLoc and pLoc and pLoc.Z or nil
    if not px then return false end

    for addr, entry in pairs(activeProjectiles) do
        local proj = entry.obj
        local dodgedRecently = (now - (projLastDodge[addr] or -10.0)) < 8.0
        local isHidden = (SafeField(proj, "bHidden") == true)

        if not isHidden and not dodgedRecently then
            local okSLoc, sLoc = pcall(function() return proj:K2_GetActorLocation() end)
            local okVel, vel = pcall(function() return proj:GetVelocity() end)
            if okSLoc and sLoc then
                local sx, sy, sz = sLoc.X or 0, sLoc.Y or 0, sLoc.Z or 0
                local vx = (okVel and vel and vel.X) or 0
                local vy = (okVel and vel and vel.Y) or 0
                local vz = (okVel and vel and vel.Z) or 0
                local vSq = vx*vx + vy*vy + vz*vz
                if vSq < 100.0 * 100.0 and entry.lastX ~= nil and entry.lastTime ~= nil then
                    local dt = now - entry.lastTime
                    if dt >= 0.015 and dt <= 0.5 then
                        vx = (sx - entry.lastX) / dt
                        vy = (sy - entry.lastY) / dt
                        vz = (sz - entry.lastZ) / dt
                        vSq = vx*vx + vy*vy + vz*vz
                    end
                end
                entry.lastX = sx
                entry.lastY = sy
                entry.lastZ = sz
                entry.lastTime = now

                if canDash and vSq >= 100.0 * 100.0 then
                    local rx = px - sx
                    local ry = py - sy
                    local rz = pz - sz
                    local distSq = rx*rx + ry*ry + rz*rz
                    if distSq <= 2400.0 * 2400.0 then
                        local dist = math.sqrt(distSq)
                        local speed = math.sqrt(vSq)
                        local dot = rx*vx + ry*vy + rz*vz
                        local tti = dot / vSq
                        local cx = rx - vx * tti
                        local cy = ry - vy * tti
                        local cz = rz - vz * tti
                        local perpDist = math.sqrt(cx*cx + cy*cy + cz*cz)

                        local projName = SafeShortName(proj)
                        local isFallingDebris = projName:find("Debris", 1, true) ~= nil
                            or projName:find("Boulder", 1, true) ~= nil
                            or projName:find("Meteor", 1, true) ~= nil
                        local isWideSplashProj = isFallingDebris
                            or projName:find("Explos", 1, true) ~= nil
                            or projName:find("Bomb", 1, true) ~= nil
                            or projName:find("Orb", 1, true) ~= nil
                            or projName:find("Sphere", 1, true) ~= nil
                        local maxPerpDist = isFallingDebris and 210.0 or (isWideSplashProj and 145.0 or 95.0)
                        local maxTti = isFallingDebris and 0.085 or 0.14
                        local maxImminentDist = isFallingDebris
                            and math.max(550.0, math.min(2000.0, speed * 0.14))
                            or math.max(650.0, math.min(1800.0, speed * 0.18))
                        local imminentDirect = (tti >= -0.04 and tti <= maxTti and perpDist <= maxPerpDist and dist <= maxImminentDist)
                        local pointBlank = (dist <= 155.0 and dot > 0.0 and perpDist <= (maxPerpDist + 15.0))

                        if imminentDirect or pointBlank then
                            local status, enemySource, _, _ = FindEnemySource(player, proj, true)
                            if status ~= "friendly" and status ~= "inactive" then
                                CapTable(projLastDodge, 200)
                                projLastDodge[addr] = now
                                local srcLabel = enemySource or SafeShortName(proj)
                                local extra = string.format("Dist=%.0f | Speed=%.0f | TTI=%.3fs | PerpDist=%.0f",
                                    dist, speed, tti, perpDist)
                                if ForceDash(player, "IncomingProjectile:" .. SafeShortName(proj), srcLabel, extra) then
                                    return true
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    return false
end

local function CheckActiveEnergyBeams(player, now)
    if activeBeamCount == 0 then return false end

    local toRemove = {}
    for addr, entry in pairs(activeBeams) do
        local beam = entry.obj
        if (now - entry.spawnTime) > BEAM_TRACK_TTL_SEC
           or SafeGetAddr(beam) == 0
           or SafeField(beam, "bActorIsBeingDestroyed") == true then
            toRemove[#toRemove + 1] = addr
        else
            if not beamFirstSeen[addr] then
                CapTable(beamFirstSeen, 200)
                beamFirstSeen[addr] = entry.spawnTime
            end
        end
    end
    for _, addr in ipairs(toRemove) do
        UntrackBeamAddr(addr)
    end

    if activeBeamCount == 0 then
        beamMonitorUntil = 0.0
        return false
    end
    if now > beamMonitorUntil then return false end
    if not CanForceDashNow(player) then return false end

    local okPLoc, pLoc = pcall(function() return player:K2_GetActorLocation() end)
    local px = okPLoc and pLoc and pLoc.X or nil
    local py = okPLoc and pLoc and pLoc.Y or nil
    local pz = okPLoc and pLoc and pLoc.Z or nil
    if not px then return false end

    for addr, entry in pairs(activeBeams) do
        local beam = entry.obj
        local beamAge = now - (beamFirstSeen[addr] or entry.spawnTime)
        local cooldownOk = (now - (beamLastDodge[addr] or -10.0)) >= 0.24
        local isHidden = (SafeField(beam, "bHidden") == true)

        if not isHidden and beamAge >= 0.08 and cooldownOk then
            local okBLoc, bLoc = pcall(function() return beam:K2_GetActorLocation() end)
            local okFwd, bFwd = pcall(function() return beam:GetActorForwardVector() end)
            if okBLoc and bLoc and okFwd and bFwd then
                local fx, fy, fz = bFwd.X or 0, bFwd.Y or 0, bFwd.Z or 0
                local fLen = math.sqrt(fx*fx + fy*fy + fz*fz)
                if fLen > 0.01 then
                    fx, fy, fz = fx / fLen, fy / fLen, fz / fLen
                    local rx = px - (bLoc.X or 0)
                    local ry = py - (bLoc.Y or 0)
                    local rz = pz - (bLoc.Z or 0)
                    local s = rx*fx + ry*fy + rz*fz
                    if s >= -60.0 and s <= 3200.0 then
                        local ex = rx - fx * s
                        local ey = ry - fy * s
                        local ez = rz - fz * s
                        local perpDist = math.sqrt(ex*ex + ey*ey + ez*ez)
                        if perpDist <= 185.0 then
                            local status, enemySource, _, _ = FindEnemySource(player, beam, true)
                            if status ~= "friendly" and status ~= "inactive" then
                                CapTable(beamLastDodge, 200)
                                beamLastDodge[addr] = now
                                local srcLabel = enemySource or SafeShortName(beam)
                                local extra = string.format("RayS=%.0f | PerpDist=%.0f | BeamAge=%.2fs",
                                    s, perpDist, beamAge)
                                if ForceDash(player, "ActiveEnergyBeam:" .. SafeShortName(beam), srcLabel, extra) then
                                    return true
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    return false
end

local function CheckActiveOverlapAreas(player, now)
    if activeOverlapCount == 0 then return false end

    local toRemove = {}
    for addr, entry in pairs(activeOverlapAreas) do
        local area = entry.obj
        if now > entry.expireTime
           or SafeGetAddr(area) == 0
           or SafeField(area, "bActorIsBeingDestroyed") == true
           or not IsDamageAreaHittingPlayer(player, area, nil) then
            toRemove[#toRemove + 1] = addr
        end
    end
    for _, addr in ipairs(toRemove) do
        UntrackOverlapAddr(addr)
    end

    if activeOverlapCount == 0 or not CanForceDashNow(player) then
        return false
    end

    for addr, entry in pairs(activeOverlapAreas) do
        local area = entry.obj
        local status, src = FindEnemySource(player, area, true)
        if status ~= "enemy" then
            UntrackOverlapAddr(addr)
        elseif entry.oneShot then
            if TryForceDash(player, "LingeringOverlap:" .. SafeShortName(area), src or entry.enemySource, area,
                string.format("WaitAge=%.2fs", now - entry.startTime)) then
                UntrackOverlapAddr(addr)
                return true
            elseif ShouldSkipHandledThreat(area, now) then
                UntrackOverlapAddr(addr)
            end
        else
            if (now - (overlapLastDodge[addr] or -10.0)) >= entry.repeatInterval then
                CapTable(overlapLastDodge, 200)
                overlapLastDodge[addr] = now
                if ForceDash(player, "ActiveRadialSweep:" .. SafeShortName(area), src or entry.enemySource,
                    string.format("SweepAge=%.2fs", now - entry.startTime)) then
                    return true
                end
            end
        end
    end

    return false
end

local function RegisterCombatHooks()
    -- Layer 2: Active enemy damage area overlap (pre-hook catches bImmediate radial & Blight/Chaos/Explosion blasts before C++ instant damage; post-hook handles normal areas after C++ resolves OverlappingActors)
    SafeRegisterHook("DamageAreaBeginOverlap", "/Script/Soulstice.DeDamageAreaBase:OnCollisionBeginOverlap",
        function(self, OverlappedComp, OtherActor, OtherComp, OtherBodyIndex, bFromSweep, SweepResult)
            local damageArea = SafeParamGet(self)
            if SafeGetAddr(damageArea) == 0 then return end

            local radialCls = GetCachedClass("/Script/Soulstice.DeRadialDamageArea")
            local expCls = GetCachedClass("/Script/Soulstice.DeExplosionDamageArea")
            local isImmediateRadial = false
            if radialCls and IsObjectA(damageArea, radialCls) then
                pcall(function()
                    local initParams = damageArea.RadialDamageAreaInitParams
                    isImmediateRadial = (initParams and initParams.bImmediate == true) and true or false
                end)
            end

            local isBlastArea = (expCls ~= nil and IsObjectA(damageArea, expCls))
            local blastReason = isImmediateRadial and "ImmediateRadialOverlap" or "PreOverlapBlast"

            if not isImmediateRadial and not isBlastArea then
                if CanDamageAreaHurtPlayer(damageArea) then
                    local blightCls = GetCachedClass("/Script/Soulstice.DeBlightCharacter")
                    local chaosCls = GetCachedClass("/Script/Soulstice.DeChaosCharacter")
                    local projCls = GetCachedClass("/Script/Soulstice.DeBaseProjectile")
                    for _, parentObj in ipairs(GetParentActors(damageArea)) do
                        if (blightCls and IsObjectA(parentObj, blightCls))
                           or (chaosCls and IsObjectA(parentObj, chaosCls))
                           or (projCls and IsObjectA(parentObj, projCls)) then
                            isBlastArea = true
                            break
                        end
                    end
                end
            end

            if not isImmediateRadial and not isBlastArea then return end

            local player = GetBriar()
            if not player then return end

            local other = SafeParamGet(OtherActor)
            if not IsDamageAreaHittingPlayer(player, damageArea, other) then
                return
            end

            HandleEnemyThreat(player, damageArea, blastReason, false)
        end,
        function(self, OverlappedComp, OtherActor, OtherComp, OtherBodyIndex, bFromSweep, SweepResult)
            local damageArea = SafeParamGet(self)
            if SafeGetAddr(damageArea) == 0 then return end

            local player = GetBriar()
            if not player then return end

            local other = SafeParamGet(OtherActor)
            if not IsDamageAreaHittingPlayer(player, damageArea, other) then
                return
            end

            local checkedOk, foundPlayer = IsPlayerAcceptedInOverlappingActors(damageArea, player)
            if checkedOk and not foundPlayer then
                return
            end

            HandleEnemyThreat(player, damageArea, "DamageAreaOverlap", true)
        end
    )

    SafeRegisterHook("DamageAreaEndOverlap", "/Script/Soulstice.DeDamageAreaBase:OnCollisionEndOverlap",
        function(self, OverlappedComp, OtherActor)
            if activeOverlapCount == 0 then return end
            local damageArea = SafeParamGet(self)
            local other = SafeParamGet(OtherActor)
            if other and IsPlayerTargetActor(GetBriar(), other) then
                local addr = SafeGetAddr(damageArea)
                if addr ~= 0 then
                    UntrackOverlapAddr(addr)
                end
            end
        end
    )

    -- Layer 3: Character overlap / hit callbacks (catches direct projectile/collision overlaps on Briar)
    SafeRegisterHook("HumanoidBeginOverlap", "/Script/Soulstice.DeHumanoidCharacter:OnBeginOverlapCallback",
        function(self, OverlappedComp, OtherActor, OtherComp, OtherBodyIndex, bFromSweep, SweepResult)
            local char = SafeParamGet(self)
            local player = GetBriar()
            if not char or not player or SafeGetAddr(char) ~= SafeGetAddr(player) then return end

            local other = SafeParamGet(OtherActor)
            HandleEnemyThreat(player, other, "HumanoidBeginOverlap", true)
        end
    )

    SafeRegisterHook("HumanoidHitCallback", "/Script/Soulstice.DeHumanoidCharacter:OnHitCallback",
        function(self, HitComp, OtherActor, OtherComp, NormalImpulse, Hit)
            local char = SafeParamGet(self)
            local player = GetBriar()
            if not char or not player or SafeGetAddr(char) ~= SafeGetAddr(player) then return end

            local other = SafeParamGet(OtherActor)
            HandleEnemyThreat(player, other, "HumanoidHitCallback", false)
        end
    )

    -- Layer 3b: Pre-damage utility & engine hooks (catches hazards, chest traps, mines, and scripted/beam damage before hit)
    SafeRegisterHook("TryApplyDamage", "/Script/Soulstice.DeUtilityFunctions:TryApplyDamage",
        function(self, DamageCauser, Target, DamageDescriptor, OutResponse)
            local target = SafeParamGet(Target)
            local player = GetBriar()
            if not player or not IsPlayerTargetActor(player, target) then return end

            local causer = SafeParamGet(DamageCauser)
            local desc = SafeParamGet(DamageDescriptor)
            local staticParams = nil
            pcall(function() staticParams = desc and desc.StaticParameters end)
            HandlePreDamageCall(player, causer, nil, staticParams, nil, "TryApplyDamage")
        end
    )

    SafeRegisterHook("TryApplyDamageWithFilter", "/Script/Soulstice.DeUtilityFunctions:TryApplyDamageWithFilter",
        function(self, DamageCauser, Target, DamageFilter, DamageDescriptor, OutResponse)
            local target = SafeParamGet(Target)
            local player = GetBriar()
            if not player or not IsPlayerTargetActor(player, target) then return end

            local causer = SafeParamGet(DamageCauser)
            local dmgFilter = SafeParamGet(DamageFilter)
            local desc = SafeParamGet(DamageDescriptor)
            local staticParams = nil
            pcall(function() staticParams = desc and desc.StaticParameters end)
            HandlePreDamageCall(player, causer, dmgFilter, staticParams, nil, "TryApplyDamageWithFilter")
        end
    )

    SafeRegisterHook("GameplayStaticsApplyDamage", "/Script/Engine.GameplayStatics:ApplyDamage",
        function(self, DamagedActor, BaseDamage, EventInstigator, DamageCauser, DamageTypeClass)
            local target = SafeParamGet(DamagedActor)
            local player = GetBriar()
            if not player or not IsPlayerTargetActor(player, target) then return end

            local baseDmg = SafeParamGet(BaseDamage)
            local causer = SafeParamGet(DamageCauser)
            HandlePreDamageCall(player, causer, nil, nil, baseDmg, "ApplyDamage")
        end
    )

    -- Layer 4: Frame-0 OnEnteringHitState fallback for attacks that bypass overlap volumes
    SafeRegisterHook("OnEnteringHitState", "/Script/Soulstice.DePlayerCharacter:OnEnteringHitState",
        function(self, ...)
            local player = SafeParamGet(self)
            local active = GetBriar()
            if not player or not active or SafeGetAddr(player) ~= SafeGetAddr(active) then return end

            local elapsed = os.clock() - lastDashTime
            if elapsed < HITSTATE_FALLBACK_COOLDOWN_SEC then
                Log(string.format("Skip OnEnteringHitState fallback (elapsed=%.3fs < %.2fs): fair hit allowed",
                    elapsed, HITSTATE_FALLBACK_COOLDOWN_SEC))
                return
            end

            local damagerName = "OnEnteringHitState"
            local damagerCls = "nil"
            local ownerCls = "nil"
            local instCls = "nil"
            local dmgType = "nil"
            local isBaseProj = false
            pcall(function()
                local hitDamagerObj = nil
                local d = player:GetHitDamager()
                if d and SafeGetAddr(d) ~= 0 then
                    hitDamagerObj = d
                    damagerName = SafeShortName(d)
                elseif player.mHitDamager and SafeGetAddr(player.mHitDamager) ~= 0 then
                    hitDamagerObj = player.mHitDamager
                    damagerName = SafeShortName(player.mHitDamager)
                end
                if hitDamagerObj then
                    local baseProjCls = GetCachedClass("/Script/Soulstice.DeBaseProjectile")
                    if baseProjCls then
                        isBaseProj = IsObjectA(hitDamagerObj, baseProjCls) and true or false
                    end
                end
            end)
            pcall(function() damagerCls = SafeFullName(player.mHitDamagerClass) end)
            pcall(function() ownerCls = SafeFullName(player.mHitDamagerOwnerClass) end)
            pcall(function() instCls = SafeFullName(player.mHitInstigatorClass) end)
            pcall(function()
                local dt = player:GetHitDamageType()
                dmgType = SafeFullName(dt)
            end)
            local hitDiag = string.format("Damager=%s | DamagerClass=%s | OwnerClass=%s | InstigatorClass=%s | DamageType=%s | IsBaseProj=%s",
                tostring(damagerName), tostring(damagerCls), tostring(ownerCls), tostring(instCls), tostring(dmgType), tostring(isBaseProj))

            if not IsAlreadyDodging(player) then
                ForceDash(player, "OnEnteringHitState", damagerName, hitDiag)
            end
        end
    )

    -- Track enemies in hit reaction so interrupted attacks don't trigger dashes
    SafeRegisterHook("EnemyHitOn", "/Script/Soulstice.DeEnemyCharacter:SubtreeEvent_OnHitActivated",
        function(self, ...)
            local e = SafeParamGet(self)
            local a = SafeGetAddr(e)
            if a ~= 0 then
                CapTable(enemyInHit, 200)
                enemyInHit[a] = os.clock()
            end
        end
    )

    SafeRegisterHook("EnemyHitOff", "/Script/Soulstice.DeEnemyCharacter:SubtreeEvent_OnHitDeactivated",
        function(self, ...)
            local e = SafeParamGet(self)
            local a = SafeGetAddr(e)
            if a ~= 0 then enemyInHit[a] = nil end
        end
    )

    -- Pre-GC untrack hooks for tracked projectiles & energy beams (0-cost when active sets are empty)
    SafeRegisterHook("ActorReceiveEndPlay", "/Script/Engine.Actor:ReceiveEndPlay",
        function(self)
            UntrackActorIfTracked(self)
        end
    )

    SafeRegisterHook("ActorReceiveDestroyed", "/Script/Engine.Actor:ReceiveDestroyed",
        function(self)
            UntrackActorIfTracked(self)
        end
    )

    SafeRegisterHook("ActorK2Destroy", "/Script/Engine.Actor:K2_DestroyActor",
        function(self)
            UntrackActorIfTracked(self)
        end
    )

    -- Native combat/cutscene/level-end hooks to flush tracked projectiles, beams, and overlap areas before GC
    local function FlushTrackedThreats()
        ClearTrackedThreats()
        projMonitorUntil = 0.0
        beamMonitorUntil = 0.0
    end

    SafeRegisterHook("OnCombatEnded", "/Script/Soulstice.DePlayerCharacter:OnCombatEnded", ClearCombatOnlyThreats)
    SafeRegisterHook("PlayOutOfLevelSequence", "/Script/Soulstice.DeGameplayPlayerController:PlayOutOfLevelSequence", FlushTrackedThreats)
    SafeRegisterHook("ForceStopCombat", "/Script/Soulstice.DeCombatManager:ForceStopCombat", ClearCombatOnlyThreats)
    SafeRegisterHook("FinalizeCombatEvaluation", "/Script/Soulstice.DeScoreManager:FinalizeCombatEvaluation", ClearCombatOnlyThreats)
end

-- Register hooks at startup and detect player spawns
RegisterCombatHooks()

SafeRegisterHook("ClientRestart", "/Script/Engine.PlayerController:ClientRestart",
    function(self, NewPawn)
        dashSeq = dashSeq + 1
        lastActivePlayerAddr = 0
        ClearTrackedThreats()
        projMonitorUntil = 0.0
        beamMonitorUntil = 0.0
        handledThreats = {}
        pendingDeferredAreas = {}
        enemyInHit = {}
        areaFirstSeen = {}
        loggedSkips = {}
        projLastDodge = {}
        beamLastDodge = {}
        beamFirstSeen = {}
        overlapLastDodge = {}

        RegisterCombatHooks()
        ExecuteWithDelay(500, function()
            ExecuteInGameThread(function()
                local p = GetBriar()
                if p then
                    lastActivePlayerAddr = SafeGetAddr(p)
                    Log("ClientRestart: Player active on " .. SafeFullName(p))
                end
            end)
        end)
    end
)

pcall(function()
    NotifyOnNewObject("/Script/Soulstice.DeBaseProjectile", function(CreatedObject)
        pcall(TrackProjectile, CreatedObject)
    end)
end)

pcall(function()
    NotifyOnNewObject("/Script/Soulstice.DeEnergyBeam", function(CreatedObject)
        pcall(TrackEnergyBeam, CreatedObject)
    end)
end)

local projTickInFlight = false
local projTickInFlightSince = 0.0
local lastMonitorErrorLog = -10.0

LoopAsync(33, function()
    local now = os.clock()
    if activeProjCount == 0 and activeBeamCount == 0 and activeOverlapCount == 0 then
        return false
    end
    if projTickInFlight and (now - projTickInFlightSince) < 1.0 then
        return false
    end
    projTickInFlight = true
    projTickInFlightSince = now
    ExecuteInGameThread(function()
        local ok, err = pcall(function()
            if IsGamePausedFast() then
                return
            end
            local player = GetBriar()
            local pAddr = SafeGetAddr(player)
            if pAddr == 0
               or not SafeBoolMethod(player, "IsAlive", false)
               or (lastActivePlayerAddr ~= 0 and pAddr ~= lastActivePlayerAddr) then
                ClearTrackedThreats()
                projMonitorUntil = 0.0
                beamMonitorUntil = 0.0
                lastActivePlayerAddr = pAddr
                return
            end
            lastActivePlayerAddr = pAddr
            local tickNow = os.clock()
            local dashed = CheckIncomingProjectiles(player, tickNow)
            if not dashed then
                dashed = CheckActiveEnergyBeams(player, tickNow)
            end
            if not dashed then
                CheckActiveOverlapAreas(player, tickNow)
            end
        end)
        projTickInFlight = false
        if not ok then
            local errNow = os.clock()
            if (errNow - lastMonitorErrorLog) >= 5.0 then
                lastMonitorErrorLog = errNow
                Log("ERROR in projectile/beam monitor: " .. tostring(err))
            end
        end
    end)
    return false
end)

pcall(function()
    NotifyOnNewObject("/Script/Soulstice.DePlayerCharacter", function()
        ExecuteWithDelay(500, function()
            ExecuteInGameThread(function()
                local p = GetBriar()
                if p then
                    lastActivePlayerAddr = SafeGetAddr(p)
                    Log("New DePlayerCharacter detected: " .. SafeFullName(p))
                end
            end)
        end)
    end)
end)

Log("AutoDash mod initialized.")
