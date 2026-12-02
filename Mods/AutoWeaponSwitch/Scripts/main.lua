-- Soulstice Auto Weapon Switch Mod (RE-UE4SS)
-- Automatically switches Briar's equipped secondary weapon to match the enemy
-- she is targeting/attacking based on Soulstice's built-in DamageResistanceTypeGroup
-- matrix (Shield -> Armor -> Body), while strictly respecting unlocked weapons
-- and supporting both manual combat/lock-on and the Auto-Attack accessibility setting.
-- GC-safe: never caches DeEnemyCharacter or DeWeaponWidget userdata across ticks.

local function GetModDir()
    local info = debug.getinfo(1, "S")
    if info and info.source then
        local src = info.source:gsub("^@", "")
        local dir = src:match("^(.*[/\\])Scripts[/\\][^/\\]+$")
        if dir then return dir end
    end
    return "Mods/AutoWeaponSwitch/"
end

local MOD_DIR = GetModDir()
local LOG_PATH = MOD_DIR .. "auto_weapon_switch.log"

local function Log(msg)
    local line = string.format("[%.3f] %s", os.clock(), tostring(msg))
    print("[AutoWeaponSwitch] " .. line .. "\n")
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
        f:write(string.format("=== Soulstice Auto Weapon Switch Session Started (%.3f) ===\n", os.clock()))
        f:close()
    end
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

local function SafeStr(val)
    if val == nil then return "None" end
    if type(val) == "string" then return val end
    local ok, s = pcall(function() return val:ToString() end)
    if ok and s then return s end
    return tostring(val)
end

local function SafeBoolMethod(obj, methodName, defaultVal)
    if SafeGetAddr(obj) == 0 then return defaultVal end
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

local function SafeFieldOrMethod(obj, fieldName, methodName)
    local val = SafeField(obj, fieldName)
    if val and SafeGetAddr(val) ~= 0 then return val end
    if methodName and SafeGetAddr(obj) ~= 0 then
        local ok, res = pcall(function() return obj[methodName](obj) end)
        if ok and res and SafeGetAddr(res) ~= 0 then
            return res
        end
    end
    return nil
end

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

-- Register custom property for DeWeaponWidgetElement +0x480 (EDeWeaponWidgetElementState: 0=Selected, 1=Idle, 2=Blocked)
local customPropRegistered = false
local function EnsureCustomProperties()
    if customPropRegistered then return true end
    local ok, err = pcall(RegisterCustomProperty, {
        Name = "WeaponWidgetStateByte",
        Type = PropertyTypes.ByteProperty,
        BelongsToClass = "/Script/Soulstice.DeWeaponWidgetElement",
        OffsetInternal = 0x480,
    })
    if ok then
        customPropRegistered = true
        return true
    end
    Log("ERROR RegisterCustomProperty failed: " .. tostring(err))
    return false
end

-- Official weapon resistance matrix decoded from Blueprints/Data/DamageSourceTypeResistances.uasset
-- Multipliers: Special=3.0, Key=1.5, Strong=1.2, Default=1.0, Weak=0.5
local RESISTANCE_MATRIX = {
    Shield      = { best = "Hammer",      backup = "Gauntlet",    avoid = { Crossbow = true } },
    Armor       = { best = "Gauntlet",    backup = "ArmCannon",   avoid = { Whip = true } },
    Flying      = { best = "Crossbow",    backup = "Punchdagger", avoid = { Hammer = true } },
    Swarm       = { best = "Whip",        backup = "ArmCannon",   avoid = { Punchdagger = true } },
    Caster      = { best = "Punchdagger", backup = "Crossbow",    avoid = { ArmCannon = true } },
    Resilient   = { best = "ArmCannon",   backup = "Hammer",      avoid = { Gauntlet = true } },
    Relentless  = { best = "ArmCannon",   backup = "Whip",        avoid = {} },
    Transcended = { best = nil,           backup = nil,           avoid = { Crossbow = true } },
}

-- Canonical secondary weapon keys (exclude Sword / primary)
local SECONDARY_ORDER = { "Hammer", "Gauntlet", "Crossbow", "Whip", "Punchdagger", "ArmCannon" }

local function IsSpecialWeaponName(nameStr)
    if not nameStr then return false end
    local s = tostring(nameStr)
    return s:find("Transcended", 1, true) ~= nil
        or s:find("Rapture", 1, true) ~= nil
        or s:find("Berserk", 1, true) ~= nil
        or s:find("Default__", 1, true) ~= nil
end

local function CanonicalizeWeaponKey(rawStr)
    if not rawStr then return nil end
    local s = string.lower(tostring(rawStr))
    if s == "" or s == "none" then return nil end
    if s:find("transcended", 1, true) or s:find("rapture", 1, true) or s:find("berserk", 1, true) then
        return nil
    end
    if s:find("sword", 1, true) or s:find("primary", 1, true) then
        return "Sword"
    end
    if s:find("hammer", 1, true) then
        return "Hammer"
    elseif s:find("gauntlet", 1, true) then
        return "Gauntlet"
    elseif s:find("crossbow", 1, true) then
        return "Crossbow"
    elseif s:find("whip", 1, true) then
        return "Whip"
    elseif s:find("punchdagger", 1, true) or s:find("punch_dagger", 1, true) or s:find("dagger", 1, true) then
        return "Punchdagger"
    elseif s:find("armcannon", 1, true) or s:find("arm_cannon", 1, true) or s:find("cannon", 1, true) then
        return "ArmCannon"
    end
    return nil
end

local function GetWeaponKey(weaponObj)
    if SafeGetAddr(weaponObj) == 0 then return nil end
    local fullName = SafeFullName(weaponObj)
    if IsSpecialWeaponName(fullName) then return nil end

    local itemId = SafeStr(SafeField(weaponObj, "ItemId"))
    if IsSpecialWeaponName(itemId) then return nil end

    local key = CanonicalizeWeaponKey(itemId)
    if key then return key end
    return CanonicalizeWeaponKey(SafeShortName(weaponObj))
end

local function CanonicalizeGroupName(rawStr)
    if not rawStr then return nil end
    local s = tostring(rawStr)
    if s == "" or s == "None" then return nil end
    if RESISTANCE_MATRIX[s] then return s end
    local sl = string.lower(s)
    for k, _ in pairs(RESISTANCE_MATRIX) do
        if string.lower(k) == sl then
            return k
        end
    end
    return s
end

-- Store ONLY plain Lua values/strings across ticks (never cache transient world UObjects)
local lastKnownPlayerAddr = 0
local unlockedWeaponKeys = {}
local unlockedWeaponCount = 0
local cachedWidgetSummary = {}
local unlockedDirty = true
local lastUnlockedRefreshTime = -10.0

local lastEnemyScanTime = -10.0
local loggedStartupSummary = false
local lastLoggedPlayerAddr = 0
local lastLoggedNoUnlocked = false

local pendingDesiredKey = nil
local pendingDesiredCount = 0

local function ResetAllLevelCaches()
    unlockedWeaponKeys = {}
    unlockedWeaponCount = 0
    cachedWidgetSummary = {}
    unlockedDirty = true
    loggedStartupSummary = false
    lastLoggedNoUnlocked = false
    lastUnlockedRefreshTime = -10.0
    lastEnemyScanTime = -10.0
    pendingDesiredKey = nil
    pendingDesiredCount = 0
end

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
            local okCached, cp = pcall(function() return pc.CachedPlayerCharacter end)
            if okCached and cp and SafeGetAddr(cp) ~= 0
               and SafeField(cp, "bActorIsBeingDestroyed") ~= true
               and IsObjectA(cp, playerCls) then
                local fn = SafeFullName(cp)
                if not fn:find("Default__", 1, true) and not fn:find("Cinematic", 1, true) then
                    return cp
                end
            end
        end
    end

    return nil
end

local function GetGameplayState()
    local gs = GetGameplayStaticsObj()
    local gi = GetGameInstanceObj()
    if not gs or not gi then return nil end

    local stateCls = GetCachedClass("/Script/Soulstice.DeGameplayState")
    local okSt, st = pcall(function() return gs:GetGameState(gi) end)
    if okSt and st and SafeGetAddr(st) ~= 0
       and SafeField(st, "bActorIsBeingDestroyed") ~= true
       and IsObjectA(st, stateCls) then
        return st
    end
    return nil
end

local function FindLiveWeaponWidgetLocal()
    local okFirst, wwFirst = pcall(FindFirstOf, "DeWeaponWidget")
    if okFirst and wwFirst and SafeGetAddr(wwFirst) ~= 0 and not SafeFullName(wwFirst):find("Default__", 1, true) then
        return wwFirst
    end

    local ok, widgets = pcall(FindAllOf, "DeWeaponWidget")
    if ok and widgets then
        for _, ww in pairs(widgets) do
            if SafeGetAddr(ww) ~= 0 and not SafeFullName(ww):find("Default__", 1, true) then
                return ww
            end
        end
    end
    return nil
end

local GROUP_PAIRS = {
    { "FrontDoubleElements", "GetFrontDoubleElementsWidget" },
    { "LeftDoubleElements",  "GetLeftDoubleElementsWidget" },
    { "RightDoubleElements", "GetRightDoubleElementsWidget" },
}
local ELEM_PAIRS = {
    { "MaxPriorityElement", "GetMaxPriorityElement" },
    { "MinPriorityElement", "GetMinPriorityElement" },
}

-- Reads the live DeWeaponWidget (never caches widget userdata) and validates that
-- UpdateWeaponWidget has initialized it: exactly 1 element has state==0 (Selected)
-- and the active secondary key is unlocked (state 0 or 1; never Blocked/2).
local function ReadInitializedWeaponWidgetState(curKey)
    local ww = FindLiveWeaponWidgetLocal()
    if not ww then
        return false, {}, {}, 0, {}
    end

    local statesByKey = {}
    local keys = {}
    local count = 0
    local summary = {}
    local selectedCount = 0

    for _, gp in ipairs(GROUP_PAIRS) do
        local dbl = SafeFieldOrMethod(ww, gp[1], gp[2])
        if dbl then
            for _, ep in ipairs(ELEM_PAIRS) do
                local elem = SafeFieldOrMethod(dbl, ep[1], ep[2])
                if elem then
                    local stateByte = SafeField(elem, "WeaponWidgetStateByte")
                    local wid = SafeStr(SafeField(elem, "WeaponId"))
                    local key = CanonicalizeWeaponKey(wid)
                    local isValidState = (type(stateByte) == "number") and (stateByte >= 0 and stateByte <= 2)
                    if key and key ~= "Sword" then
                        table.insert(summary, string.format("%s(id=%s,st=%s)", key, wid, tostring(stateByte)))
                        if isValidState then
                            statesByKey[key] = stateByte
                            if stateByte == 0 then
                                selectedCount = selectedCount + 1
                            end
                            if (stateByte == 0 or stateByte == 1) and not keys[key] then
                                keys[key] = true
                                count = count + 1
                            end
                        end
                    end
                end
            end
        end
    end

    local curState = curKey and statesByKey[curKey] or nil
    local initialized = (selectedCount == 1)
        and (curState == 0 or curState == 1)

    return initialized, statesByKey, keys, count, summary
end

-- Refreshes plain-string unlockedWeaponKeys from DeWeaponWidget when dirty and initialized
local function RefreshUnlockedWeaponsIfNeeded(player, curKey)
    if not EnsureCustomProperties() then return false end

    if not unlockedDirty and unlockedWeaponCount > 0 then
        return true
    end

    local now = os.clock()
    if (now - lastUnlockedRefreshTime) < 1.5 then
        return unlockedWeaponCount > 0
    end

    lastUnlockedRefreshTime = now
    local initialized, _, keys, count, summary = ReadInitializedWeaponWidgetState(curKey)
    if not initialized then
        unlockedDirty = true
        return false
    end

    unlockedWeaponKeys = keys
    unlockedWeaponCount = count
    cachedWidgetSummary = summary
    if count > 0 then
        unlockedDirty = false
    end
    return count > 0
end

local function ResolveWeaponObjectForKey(player, key)
    if not key or key == "Sword" or not unlockedWeaponKeys[key] then return nil end

    local primaryAddr = SafeGetAddr(SafeField(player, "EquippedPrimaryWeapon"))
    local curSec = SafeField(player, "EquippedSecondaryWeapon")
    if curSec and SafeGetAddr(curSec) ~= 0 and GetWeaponKey(curSec) == key then
        return curSec
    end

    local allWeapons = nil
    pcall(function() allWeapons = FindAllOf("DePlayerWeapon") end)
    if allWeapons then
        for _, w in pairs(allWeapons) do
            local addr = SafeGetAddr(w)
            if addr ~= 0 and addr ~= primaryAddr and GetWeaponKey(w) == key then
                return w
            end
        end
    end
    return nil
end

local function IsValidAliveEnemy(obj, enemyCls)
    if SafeGetAddr(obj) == 0 then return false end
    if SafeFullName(obj):find("Default__", 1, true) then return false end
    if enemyCls then
        local okIsA, res = pcall(function() return obj:IsA(enemyCls) end)
        if not okIsA or not res then return false end
    end
    return SafeBoolMethod(obj, "IsAlive", false)
end

local function FindLiveEnemyByNameLocal(targetName, enemyCls)
    if not targetName or targetName == "" or targetName == "None" then return nil end
    local now = os.clock()
    if (now - lastEnemyScanTime) < 0.75 then
        return nil
    end
    lastEnemyScanTime = now

    local okAll, enemies = pcall(FindAllOf, "DeEnemyCharacter")
    if not okAll or not enemies then return nil end

    for _, en in pairs(enemies) do
        if IsValidAliveEnemy(en, enemyCls) then
            if SafeShortName(en) == targetName or SafeFullName(en):find(targetName, 1, true) then
                return en
            end
        end
    end
    return nil
end

local function ResolveTargetEnemy(player, gs, isCombatActive)
    local enemyCls = GetCachedClass("/Script/Soulstice.DeEnemyCharacter")

    -- 1. Manual lock-on target via DeGameplayState.mManualLockManager
    if gs then
        local lm = SafeField(gs, "mManualLockManager")
        if lm and SafeGetAddr(lm) ~= 0 then
            if SafeBoolMethod(lm, "IsManualLockActive", false)
               and SafeBoolMethod(lm, "IsManualLockedTargetValid", false) then
                local okName, tNameRaw = pcall(function() return lm:GetManualLockedTargetName_Debug() end)
                if okName and tNameRaw ~= nil then
                    local matched = FindLiveEnemyByNameLocal(SafeStr(tNameRaw), enemyCls)
                    if matched then
                        return matched, "ManualLock"
                    end
                end
            end
        end
    end

    -- 2. Auto-Combat / Auto-Attack accessibility feature target (direct live UPROPERTY, 0 scans)
    local ac = SafeField(player, "mPlayerAutoCombat")
    if ac and SafeGetAddr(ac) ~= 0 then
        local acTarget = SafeField(ac, "mCurrentTarget")
        if IsValidAliveEnemy(acTarget, enemyCls) then
            return acTarget, "AutoCombat"
        end
    end

    -- 3. Closest alive DeEnemyCharacter fallback (in-combat only, throttled, never caches enemy refs)
    if not isCombatActive then return nil, nil end

    local now = os.clock()
    if (now - lastEnemyScanTime) < 1.25 then
        return nil, nil
    end
    lastEnemyScanTime = now

    local okLoc, pLoc = pcall(function() return player:K2_GetActorLocation() end)
    local okFwd, pFwd = pcall(function() return player:GetActorForwardVector() end)
    if not okLoc or not pLoc then return nil, nil end

    local px, py, pz = pLoc.X or 0, pLoc.Y or 0, pLoc.Z or 0
    local fx, fy, fz = 1, 0, 0
    if okFwd and pFwd then
        fx, fy, fz = pFwd.X or 1, pFwd.Y or 0, pFwd.Z or 0
    end

    local okAll, enemies = pcall(FindAllOf, "DeEnemyCharacter")
    if not okAll or not enemies then return nil, nil end

    local bestEnemy = nil
    local bestScore = 1e12
    for _, en in pairs(enemies) do
        if IsValidAliveEnemy(en, enemyCls) then
            local okEL, eLoc = pcall(function() return en:K2_GetActorLocation() end)
            if okEL and eLoc then
                local dx = (eLoc.X or 0) - px
                local dy = (eLoc.Y or 0) - py
                local dz = (eLoc.Z or 0) - pz
                local distSq = dx*dx + dy*dy + dz*dz
                if distSq <= 1800.0 * 1800.0 and math.abs(dz) <= 700.0 then
                    local dist = math.sqrt(distSq)
                    local score = dist
                    if dist > 1.0 then
                        local dot = (dx * fx + dy * fy + dz * fz) / dist
                        if dot > 0 then
                            score = dist * (1.0 - 0.35 * dot)
                        end
                    end
                    if score < bestScore then
                        bestScore = score
                        bestEnemy = en
                    end
                end
            end
        end
    end

    if bestEnemy then
        return bestEnemy, "ClosestEnemy"
    end
    return nil, nil
end

local function DetermineEnemyGroup(enemy)
    -- Layer 1: Active Shield
    local shield = SafeField(enemy, "EquippedShieldPtr")
    if shield and SafeGetAddr(shield) ~= 0 then
        local sGrp = CanonicalizeGroupName(SafeStr(SafeField(shield, "DamageResistanceTypeGroup")))
        local keyItem = CanonicalizeWeaponKey(SafeStr(SafeField(shield, "KeyItem")))
        if keyItem and keyItem ~= "Sword" then
            return (sGrp or "Shield"), "ShieldKeyItem", keyItem
        end
        return (sGrp or "Shield"), "Shield", nil
    end

    -- Layer 2: Active Armor (class-guarded DeStunArmor:GetStunArmorHealth())
    local armor = SafeField(enemy, "EquippedArmor")
    if armor and SafeGetAddr(armor) ~= 0 then
        local armorAlive = true
        local stunArmorCls = GetCachedClass("/Script/Soulstice.DeStunArmor")
        if stunArmorCls and IsObjectA(armor, stunArmorCls) then
            local okStunHp, stunHp = pcall(function() return armor:GetStunArmorHealth() end)
            if okStunHp and type(stunHp) == "number" and stunHp <= 0.0 then
                armorAlive = false
            end
        end
        if armorAlive then
            local aGrp = CanonicalizeGroupName(SafeStr(SafeField(armor, "DamageResistanceTypeGroup")))
            return (aGrp or "Armor"), "Armor", nil
        end
    end

    -- Layer 3: Enemy Base Character Data
    local cdata = SafeField(enemy, "CachedBaseCharacterData")
    if cdata and SafeGetAddr(cdata) ~= 0 then
        local bGrp = CanonicalizeGroupName(SafeStr(SafeField(cdata, "DamageResistanceTypeGroup")))
        if bGrp then
            return bGrp, "Body", nil
        end
    end

    return nil, nil, nil
end

local function ChooseBestWeaponKey(currentKey, groupName, forcedKey)
    if forcedKey and unlockedWeaponKeys[forcedKey] then
        return forcedKey
    end
    if not groupName then
        return nil
    end

    local entry = RESISTANCE_MATRIX[groupName]
    if not entry then
        return nil
    end

    if entry.best and unlockedWeaponKeys[entry.best] then
        return entry.best
    end
    if entry.backup and unlockedWeaponKeys[entry.backup] then
        return entry.backup
    end

    -- If current weapon is Weak (0.5x) against this group and neither best nor backup is unlocked,
    -- switch to any unlocked neutral (1.0x) weapon instead of hitting at half damage.
    if currentKey and entry.avoid and entry.avoid[currentKey] then
        for _, candKey in ipairs(SECONDARY_ORDER) do
            if unlockedWeaponKeys[candKey] and not entry.avoid[candKey] then
                return candKey
            end
        end
    end

    return nil
end

local SWITCH_COOLDOWN_SEC = 2.0
local lastSwitchTime = -10.0

local function PerformWeaponSwitch(player, desiredWeapon, oldKey, newKey, enemy, targetReason, layerName, groupName)
    local now = os.clock()
    if (now - lastSwitchTime) < SWITCH_COOLDOWN_SEC then
        return false
    end

    -- Live pre-switch verification guard: never call OnExitUnlockWeaponNpcInteraction
    -- unless DeWeaponWidget is initialized and confirms both oldKey and newKey are unlocked (st 0 or 1, never 2/Blocked).
    local initialized, statesByKey = ReadInitializedWeaponWidgetState(oldKey)
    local oldSt = statesByKey and statesByKey[oldKey] or nil
    local newSt = statesByKey and statesByKey[newKey] or nil
    local oldUnlocked = (oldSt == 0 or oldSt == 1)
    local newUnlocked = (newSt == 0 or newSt == 1)
    if not initialized or not oldUnlocked or not newUnlocked then
        Log(string.format("Aborting switch %s -> %s: weapon not confirmed unlocked on live DeWeaponWidget (init=%s, oldSt=%s, newSt=%s)",
            tostring(oldKey), tostring(newKey), tostring(initialized),
            tostring(oldSt), tostring(newSt)))
        unlockedWeaponKeys = {}
        unlockedWeaponCount = 0
        unlockedDirty = true
        lastUnlockedRefreshTime = os.clock()
        return false
    end

    local okWrite, errW = pcall(function()
        player.LastTempUnlockedWeapon = desiredWeapon
    end)
    if not okWrite then
        Log("ERROR writing LastTempUnlockedWeapon: " .. tostring(errW))
        return false
    end

    local okCall, errC = pcall(function()
        player:OnExitUnlockWeaponNpcInteraction()
    end)
    if not okCall then
        Log("ERROR calling OnExitUnlockWeaponNpcInteraction: " .. tostring(errC))
        pcall(function() player.LastTempUnlockedWeapon = nil end)
        return false
    end

    lastSwitchTime = os.clock()
    pendingDesiredKey = nil
    pendingDesiredCount = 0
    local curAfter = SafeField(player, "EquippedSecondaryWeapon")
    local okMatch = (SafeGetAddr(curAfter) == SafeGetAddr(desiredWeapon))
    Log(string.format("Switched: %s -> %s | Ok=%s | Target=%s (%s) | Layer=%s | Group=%s",
        tostring(oldKey), tostring(newKey), tostring(okMatch),
        SafeShortName(enemy), tostring(targetReason), tostring(layerName), tostring(groupName)))
    return okMatch
end

local function EvaluateAndSwitch()
    local player = GetBriar()
    local pAddr = SafeGetAddr(player)
    if pAddr == 0 then
        if lastKnownPlayerAddr ~= 0 then
            lastKnownPlayerAddr = 0
            ResetAllLevelCaches()
        end
        return
    end
    if pAddr ~= lastKnownPlayerAddr then
        lastKnownPlayerAddr = pAddr
        ResetAllLevelCaches()
    end
    if not SafeBoolMethod(player, "IsAlive", false) then return end

    -- Skip when secondary weapon slot is inactive or during Rapture/Transcended transformations (prevents UMG widget churn)
    local curAct = SafeField(player, "mCurrentAction")
    if curAct and SafeGetAddr(curAct) ~= 0 then
        local curActName = SafeShortName(curAct)
        if curActName:find("Rapture", 1, true) or curActName:find("Transcended", 1, true) then
            pendingDesiredKey = nil
            pendingDesiredCount = 0
            return
        end
    end

    local curSec = SafeField(player, "EquippedSecondaryWeapon")
    if not curSec or SafeGetAddr(curSec) == 0 then return end

    local curKey = GetWeaponKey(curSec)
    if not curKey or curKey == "Sword" then return end

    RefreshUnlockedWeaponsIfNeeded(player, curKey)

    if not loggedStartupSummary and pAddr ~= lastLoggedPlayerAddr and #cachedWidgetSummary > 0 then
        loggedStartupSummary = true
        lastLoggedPlayerAddr = pAddr
        Log(string.format("Gameplay active: EquippedSecondary=%s (%s) | Unlocked=%d | Widget=[%s]",
            SafeShortName(curSec), tostring(curKey), unlockedWeaponCount, table.concat(cachedWidgetSummary, ", ")))
    end

    if unlockedWeaponCount <= 1 then
        if unlockedWeaponCount == 0 and not lastLoggedNoUnlocked then
            lastLoggedNoUnlocked = true
            Log("INFO: No unlocked secondary weapons found on DeWeaponWidget yet; auto-switch idle.")
        end
        return
    end
    lastLoggedNoUnlocked = false

    -- Gate combat work using DeCombatManager:IsCombatActive() (zero work out of combat)
    local gs = GetGameplayState()
    local isCombatActive = false
    if gs then
        local cm = SafeField(gs, "mCombatManager")
        if cm and SafeGetAddr(cm) ~= 0 then
            isCombatActive = SafeBoolMethod(cm, "IsCombatActive", true)
            if not isCombatActive then
                return
            end
        end
    end

    local enemy, targetReason = ResolveTargetEnemy(player, gs, isCombatActive)
    if not enemy then return end

    local groupName, layerName, forcedKey = DetermineEnemyGroup(enemy)
    if not groupName and not forcedKey then return end

    local desiredKey = ChooseBestWeaponKey(curKey, groupName, forcedKey)
    if not desiredKey or desiredKey == curKey then
        pendingDesiredKey = nil
        pendingDesiredCount = 0
        return
    end

    -- Require 2 consecutive ticks for Body switches so brief target flickers don't thrash DeWeaponWidget UMG animations;
    -- urgent Shield/Armor breaks still switch right away (subject to SWITCH_COOLDOWN_SEC).
    if layerName ~= "Shield" and layerName ~= "ShieldKeyItem" and layerName ~= "Armor" then
        if pendingDesiredKey == desiredKey then
            pendingDesiredCount = pendingDesiredCount + 1
        else
            pendingDesiredKey = desiredKey
            pendingDesiredCount = 1
        end
        if pendingDesiredCount < 2 then
            return
        end
    else
        pendingDesiredKey = nil
        pendingDesiredCount = 0
    end

    local desiredWeapon = ResolveWeaponObjectForKey(player, desiredKey)
    if not desiredWeapon or SafeGetAddr(desiredWeapon) == 0 then return end
    if SafeGetAddr(desiredWeapon) == SafeGetAddr(curSec) then return end

    PerformWeaponSwitch(player, desiredWeapon, curKey, desiredKey, enemy, targetReason, layerName, groupName)
end

local registeredHooks = {}
local function SafeRegisterHook(key, ufuncPath, preFn, postFn)
    if registeredHooks[key] then return true end
    local ok
    if postFn then
        ok = pcall(RegisterHook, ufuncPath, preFn, postFn)
    else
        ok = pcall(RegisterHook, ufuncPath, preFn)
    end
    if ok then
        registeredHooks[key] = true
        return true
    end
    return false
end

local function MarkUnlockedDirty()
    unlockedDirty = true
    lastUnlockedRefreshTime = -10.0
end

local function RegisterWeaponSwitchHooks()
    SafeRegisterHook("OnUnlockWeapon", "/Script/Soulstice.DeWeaponWidget:OnUnlockWeapon", MarkUnlockedDirty)
    SafeRegisterHook("OnEquippedNewUnlockedWeapon", "/Script/Soulstice.DeWeaponWidget:OnEquippedNewUnlockedWeapon", MarkUnlockedDirty)
    SafeRegisterHook("TryUnlockPlayerWeapon", "/Script/Soulstice.DePlayerCharacter:TryUnlockPlayerWeapon", MarkUnlockedDirty)

    SafeRegisterHook("ClientRestart", "/Script/Engine.PlayerController:ClientRestart", function()
        lastKnownPlayerAddr = 0
        ResetAllLevelCaches()

        ExecuteWithDelay(1500, function()
            ExecuteInGameThread(function()
                RegisterWeaponSwitchHooks()
                local player = GetBriar()
                if player then
                    local pAddr = SafeGetAddr(player)
                    if pAddr ~= 0 then
                        lastKnownPlayerAddr = pAddr
                    end
                    local curSec = SafeField(player, "EquippedSecondaryWeapon")
                    local curKey = curSec and GetWeaponKey(curSec) or nil
                    if curKey and curKey ~= "Sword" then
                        RefreshUnlockedWeaponsIfNeeded(player, curKey)
                    end
                end
            end)
        end)
    end)
end

EnsureCustomProperties()
RegisterWeaponSwitchHooks()

local tickInFlight = false
local tickInFlightSince = 0.0
local lastErrLogTime = -10.0

LoopAsync(250, function()
    local now = os.clock()
    if tickInFlight and (now - tickInFlightSince) < 2.0 then
        return false
    end
    tickInFlight = true
    tickInFlightSince = now
    ExecuteInGameThread(function()
        local ok, err = pcall(EvaluateAndSwitch)
        tickInFlight = false
        if not ok then
            local errNow = os.clock()
            if (errNow - lastErrLogTime) >= 5.0 then
                lastErrLogTime = errNow
                Log("ERROR in EvaluateAndSwitch: " .. tostring(err))
            end
        end
    end)
    return false
end)

Log("AutoWeaponSwitch mod initialized.")
