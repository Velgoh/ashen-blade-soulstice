-- Soulstice No Gameplay Assist Score Penalty & Difficulty Unlock Mod (RE-UE4SS)
-- 1. Disables Gameplay Assist score multipliers, rank caps, and assist-used mission flags
--    so using Gameplay Assists never lowers your combat/mission score or rank.
-- 2. Restores native Gameplay Assists (Auto-Attack/Auto-Combat, Auto-Trance, Auto-Counter,
--    Auto-Rapture Finishing) on Chimera and Transcended difficulties where the game normally
--    hard-disables them (difficulty > Knight).

local function GetModDir()
    local info = debug.getinfo(1, "S")
    if info and info.source then
        local src = info.source:gsub("^@", "")
        local dir = src:match("^(.*[/\\])Scripts[/\\][^/\\]+$")
        if dir then return dir end
    end
    return "Mods/NoAssistScorePenalty/"
end

local MOD_DIR = GetModDir()
local LOG_PATH = MOD_DIR .. "no_assist_penalty.log"

local function Log(msg)
    local line = string.format("[%.3f] %s", os.clock(), tostring(msg))
    print("[NoAssistScorePenalty] " .. line .. "\n")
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
        f:write(string.format("=== Soulstice No Assist Score Penalty Session Started (%.3f) ===\n", os.clock()))
        f:close()
    end
end

-- EDeScoreRank::Diamond = 7 (removes any assist rank cap)
local RANK_DIAMOND = 7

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

local function SafeParamGet(param)
    if param == nil then return nil end
    local ok, val = pcall(function() return param:get() end)
    if ok then return val end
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

local function IsObjectA(obj, cls)
    if not cls or SafeGetAddr(obj) == 0 then return false end
    local ok, res = pcall(function() return obj:IsA(cls) end)
    return ok and res and true or false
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

local function IsValidLivePlayer(obj, playerCls)
    if SafeGetAddr(obj) == 0 then return false end
    if SafeField(obj, "bActorIsBeingDestroyed") == true then return false end
    if playerCls and not IsObjectA(obj, playerCls) then return false end
    local fn = SafeFullName(obj)
    return not fn:find("Default__", 1, true) and not fn:find("Cinematic", 1, true)
end

local function GetBriar()
    local gs = GetGameplayStaticsObj()
    local gi = GetGameInstanceObj()
    if not gs or not gi then return nil end

    local playerCls = GetCachedClass("/Script/Soulstice.DePlayerCharacter")

    local okChar, ch = pcall(function() return gs:GetPlayerCharacter(gi, 0) end)
    if okChar and IsValidLivePlayer(ch, playerCls) then
        return ch
    end

    local okPC, pc = pcall(function() return gs:GetPlayerController(gi, 0) end)
    if okPC and pc and SafeGetAddr(pc) ~= 0 then
        local okPawn, pawn = pcall(function() return pc.Pawn end)
        if okPawn and IsValidLivePlayer(pawn, playerCls) then
            return pawn
        end
    end
    return nil
end

local assistPropsRegistered = false
local function EnsureAssistCustomProps()
    if assistPropsRegistered then return true end
    local specs = {
        { Name = "AssistSetting_AutoCombat", OffsetInternal = 0x2540 },
        { Name = "AssistSetting_AutoTrance", OffsetInternal = 0x2541 },
        { Name = "AssistSetting_AutoCounter", OffsetInternal = 0x2542 },
        { Name = "AssistSetting_AutoRaptureFinishing", OffsetInternal = 0x2543 },
        { Name = "AssistLockByte", OffsetInternal = 0x272e },
    }
    for _, spec in ipairs(specs) do
        local ok, err = pcall(RegisterCustomProperty, {
            Name = spec.Name,
            Type = PropertyTypes.ByteProperty,
            BelongsToClass = "/Script/Soulstice.DePlayerCharacter",
            OffsetInternal = spec.OffsetInternal,
        })
        if not ok then
            Log(string.format("WARN RegisterCustomProperty(%s) failed: %s", spec.Name, tostring(err)))
            return false
        end
    end
    assistPropsRegistered = true
    Log("Registered custom assist setting properties on DePlayerCharacter (0x2540..0x2543, lock=0x272e)")
    return true
end

local lastPeriodicLogAddr = 0
local lastPeriodicLogSig = ""
local lastPeriodicLogTime = -100.0
local suppressedPeriodicLogs = 0

local function SyncDifficultyUnlockedAssists(triggerLabel, targetPlayer)
    if not EnsureAssistCustomProps() then return false end
    local playerCls = GetCachedClass("/Script/Soulstice.DePlayerCharacter")
    local player = (targetPlayer and IsValidLivePlayer(targetPlayer, playerCls)) and targetPlayer or GetBriar()
    if not player then return false end

    local lockByte = SafeField(player, "AssistLockByte") or 0
    if type(lockByte) == "number" and lockByte ~= 0 then
        return false
    end

    local acCls = GetCachedClass("/Script/Soulstice.DePlayerAutoCombat")
    local ac = SafeField(player, "mPlayerAutoCombat")
    if not ac or SafeGetAddr(ac) == 0 or (acCls and not IsObjectA(ac, acCls)) then
        return false
    end

    local rawCombat = SafeField(player, "AssistSetting_AutoCombat") or 0
    local rawTrance = SafeField(player, "AssistSetting_AutoTrance") or 0
    local rawCounter = SafeField(player, "AssistSetting_AutoCounter") or 0
    local rawRaptureFin = SafeField(player, "AssistSetting_AutoRaptureFinishing") or 0

    local wantCombat = (type(rawCombat) == "number" and rawCombat ~= 0) or (rawCombat == true)
    local wantTrance = (type(rawTrance) == "number" and rawTrance ~= 0) or (rawTrance == true)
    local wantCounter = (type(rawCounter) == "number" and rawCounter ~= 0) or (rawCounter == true)
    local wantRaptureFin = (type(rawRaptureFin) == "number" and rawRaptureFin ~= 0) or (rawRaptureFin == true)

    local prevCombat = (SafeField(ac, "AssistedCombatActive") == true)
    local prevTrance = (SafeField(ac, "AutoTranceActive") == true)
    local prevCounter = (SafeField(ac, "AutoCounterActive") == true)
    local prevRaptureFin = (SafeField(ac, "AutoRaptureFinishingActive") == true)

    local needFix = (wantCombat and not prevCombat)
        or (wantTrance and not prevTrance)
        or (wantCounter and not prevCounter)
        or (wantRaptureFin and not prevRaptureFin)
    if not needFix then
        return true
    end

    local okWrite = pcall(function()
        if wantCombat and not prevCombat then ac.AssistedCombatActive = true end
        if wantTrance and not prevTrance then ac.AutoTranceActive = true end
        if wantCounter and not prevCounter then ac.AutoCounterActive = true end
        if wantRaptureFin and not prevRaptureFin then ac.AutoRaptureFinishingActive = true end
    end)
    if okWrite then
        local suffix = ""
        local shouldLog = true
        if triggerLabel == "PeriodicSync" then
            local pAddr = SafeGetAddr(player)
            local now = os.clock()
            local sig = string.format("%s,%s,%s,%s",
                tostring(rawCombat), tostring(rawTrance), tostring(rawCounter), tostring(rawRaptureFin))
            if pAddr == lastPeriodicLogAddr and sig == lastPeriodicLogSig and (now - lastPeriodicLogTime) < 60.0 then
                suppressedPeriodicLogs = suppressedPeriodicLogs + 1
                shouldLog = false
            else
                if suppressedPeriodicLogs > 0 then
                    suffix = string.format(" (+%d silent restores)", suppressedPeriodicLogs)
                    suppressedPeriodicLogs = 0
                end
                lastPeriodicLogAddr = pAddr
                lastPeriodicLogSig = sig
                lastPeriodicLogTime = now
            end
        end
        if shouldLog then
            Log(string.format(
                "Restored Gameplay Assists (%s): saved=[Combat=%s Trance=%s Counter=%s RaptureFin=%s] | Combat:%s->%s Trance:%s->%s Counter:%s->%s RaptureFin:%s->%s%s",
                tostring(triggerLabel or "unknown"),
                tostring(rawCombat), tostring(rawTrance), tostring(rawCounter), tostring(rawRaptureFin),
                tostring(prevCombat), tostring(SafeField(ac, "AssistedCombatActive") == true),
                tostring(prevTrance), tostring(SafeField(ac, "AutoTranceActive") == true),
                tostring(prevCounter), tostring(SafeField(ac, "AutoCounterActive") == true),
                tostring(prevRaptureFin), tostring(SafeField(ac, "AutoRaptureFinishingActive") == true),
                suffix
            ))
        end
    end
    return okWrite
end

local patchedConfigs = {}

local function PatchScoreConfig(cfg, triggerLabel)
    local addr = SafeGetAddr(cfg)
    if addr == 0 then return false end

    local prevApply, prevMult, prevRank
    pcall(function() prevApply = cfg.bApplyAssistPenalty end)
    pcall(function() prevMult = cfg.AssistPenaltyScoreMultiplier end)
    pcall(function() prevRank = cfg.MaxRankWithAssistPenalty end)

    local okWrite = pcall(function()
        cfg.bApplyAssistPenalty = false
        cfg.AssistPenaltyScoreMultiplier = 1.0
        cfg.MaxRankWithAssistPenalty = RANK_DIAMOND
    end)

    local curApply, curMult, curRank
    pcall(function() curApply = cfg.bApplyAssistPenalty end)
    pcall(function() curMult = cfg.AssistPenaltyScoreMultiplier end)
    pcall(function() curRank = cfg.MaxRankWithAssistPenalty end)

    local changed = (prevApply ~= false)
        or (type(prevMult) == "number" and math.abs(prevMult - 1.0) > 0.001)
        or (prevRank ~= RANK_DIAMOND)

    if okWrite and (not patchedConfigs[addr] or changed) then
        patchedConfigs[addr] = true
        Log(string.format("Patched %s (%s): bApplyAssistPenalty %s->%s | AssistPenaltyScoreMultiplier %s->%s | MaxRankWithAssistPenalty %s->%s",
            SafeFullName(cfg),
            tostring(triggerLabel or "unknown"),
            tostring(prevApply), tostring(curApply),
            tostring(prevMult), tostring(curMult),
            tostring(prevRank), tostring(curRank)))
    end

    return okWrite
end

local function ClearSavedAssistFlags(triggerLabel)
    local okMgrs, managers = pcall(FindAllOf, "DeSaveDataManager")
    if not okMgrs or not managers then return end

    for _, mgr in pairs(managers) do
        if SafeGetAddr(mgr) ~= 0 then
            pcall(function()
                local container = mgr.MissionScoreContainer
                if not container then return end
                container:ForEach(function(k, v)
                    pcall(function()
                        local entry = v
                        if entry and entry.get then
                            entry = entry:get()
                        end
                        if entry and entry.bUsedAssist == true then
                            entry.bUsedAssist = false
                            local keyName = tostring(k)
                            pcall(function()
                                if k and k.ToString then keyName = k:ToString() end
                            end)
                            Log(string.format("Cleared saved FDeMissionScore.bUsedAssist on %s (%s)",
                                keyName, tostring(triggerLabel or "unknown")))
                        end
                    end)
                end)
            end)
        end
    end
end

local function PatchAllScoreConfigs(triggerLabel)
    local okFind, configs = pcall(FindAllOf, "DeScoreConfiguration")
    if okFind and configs then
        for _, cfg in pairs(configs) do
            PatchScoreConfig(cfg, triggerLabel)
        end
    end
    ClearSavedAssistFlags(triggerLabel)
end

local registeredHooks = {}

local function SafeRegisterHook(key, ufuncPath, preFn, postFn)
    if registeredHooks[key] then return true end
    local ok, err
    if postFn then
        ok, err = pcall(RegisterHook, ufuncPath, preFn, postFn)
    else
        ok, err = pcall(RegisterHook, ufuncPath, preFn)
    end
    if ok then
        registeredHooks[key] = true
        Log("Hook registered OK: " .. ufuncPath)
        return true
    else
        Log(string.format("Hook registration FAILED: %s (%s)", ufuncPath, tostring(err)))
        return false
    end
end

local function RegisterPenaltyHooks()
    SafeRegisterHook("StartCombatEvaluation", "/Script/Soulstice.DeScoreManager:StartCombatEvaluation",
        function()
            PatchAllScoreConfigs("StartCombatEvaluation")
            SyncDifficultyUnlockedAssists("StartCombatEvaluation", nil)
        end
    )

    SafeRegisterHook("FinalizeCombatEvaluation", "/Script/Soulstice.DeScoreManager:FinalizeCombatEvaluation",
        function()
            PatchAllScoreConfigs("FinalizeCombatEvaluation")
        end
    )

    SafeRegisterHook("OnSettingValueChanged_GameplayAssists", "/Script/Soulstice.DePlayerCharacter:OnSettingValueChanged_GameplayAssists",
        function()
            PatchAllScoreConfigs("OnSettingValueChanged_GameplayAssists")
        end,
        function(self)
            SyncDifficultyUnlockedAssists("OnSettingValueChanged_GameplayAssists", SafeParamGet(self))
        end
    )

    SafeRegisterHook("OnSettingValueChanged_AutoCombat", "/Script/Soulstice.DePlayerCharacter:OnSettingValueChanged_AutoCombat",
        function()
            PatchAllScoreConfigs("OnSettingValueChanged_AutoCombat")
        end,
        function(self)
            SyncDifficultyUnlockedAssists("OnSettingValueChanged_AutoCombat", SafeParamGet(self))
        end
    )

    SafeRegisterHook("OnSettingValueChanged_AutoTrance", "/Script/Soulstice.DePlayerCharacter:OnSettingValueChanged_AutoTrance",
        function() end,
        function(self)
            SyncDifficultyUnlockedAssists("OnSettingValueChanged_AutoTrance", SafeParamGet(self))
        end
    )

    SafeRegisterHook("OnSettingValueChanged_AutoCounter", "/Script/Soulstice.DePlayerCharacter:OnSettingValueChanged_AutoCounter",
        function() end,
        function(self)
            SyncDifficultyUnlockedAssists("OnSettingValueChanged_AutoCounter", SafeParamGet(self))
        end
    )

    SafeRegisterHook("OnSettingValueChanged_AutoRaptureFinishing", "/Script/Soulstice.DePlayerCharacter:OnSettingValueChanged_AutoRaptureFinishing",
        function() end,
        function(self)
            SyncDifficultyUnlockedAssists("OnSettingValueChanged_AutoRaptureFinishing", SafeParamGet(self))
        end
    )
end

EnsureAssistCustomProps()
RegisterPenaltyHooks()

SafeRegisterHook("ClientRestart", "/Script/Engine.PlayerController:ClientRestart",
    function()
        patchedConfigs = {}
        lastPeriodicLogAddr = 0
        lastPeriodicLogSig = ""
        lastPeriodicLogTime = -100.0
        suppressedPeriodicLogs = 0
        RegisterPenaltyHooks()
        PatchAllScoreConfigs("ClientRestart")
        SyncDifficultyUnlockedAssists("ClientRestart", nil)
        ExecuteWithDelay(500, function()
            ExecuteInGameThread(function()
                PatchAllScoreConfigs("ClientRestart+500ms")
                SyncDifficultyUnlockedAssists("ClientRestart+500ms", nil)
            end)
        end)
        ExecuteWithDelay(1500, function()
            ExecuteInGameThread(function()
                SyncDifficultyUnlockedAssists("ClientRestart+1500ms", nil)
            end)
        end)
    end
)

pcall(function()
    NotifyOnNewObject("/Script/Soulstice.DeScoreConfiguration", function(CreatedObject)
        ExecuteInGameThread(function()
            PatchScoreConfig(CreatedObject, "NotifyOnNewObject")
        end)
    end)
end)

pcall(function()
    NotifyOnNewObject("/Script/Soulstice.DePlayerCharacter", function()
        ExecuteWithDelay(500, function()
            ExecuteInGameThread(function()
                SyncDifficultyUnlockedAssists("DePlayerCharacterSpawn+500ms", nil)
            end)
        end)
    end)
end)

PatchAllScoreConfigs("startup")
SyncDifficultyUnlockedAssists("startup", nil)

ExecuteWithDelay(1500, function()
    ExecuteInGameThread(function()
        PatchAllScoreConfigs("startup+1500ms")
        SyncDifficultyUnlockedAssists("startup+1500ms", nil)
    end)
end)

ExecuteWithDelay(4000, function()
    ExecuteInGameThread(function()
        PatchAllScoreConfigs("startup+4000ms")
        SyncDifficultyUnlockedAssists("startup+4000ms", nil)
    end)
end)

local syncTickInFlight = false
local syncTickInFlightSince = 0.0
local lastSyncErrLog = -10.0

LoopAsync(500, function()
    local now = os.clock()
    if syncTickInFlight and (now - syncTickInFlightSince) < 2.0 then
        return false
    end
    syncTickInFlight = true
    syncTickInFlightSince = now
    ExecuteInGameThread(function()
        local ok, err = pcall(function()
            SyncDifficultyUnlockedAssists("PeriodicSync", nil)
        end)
        syncTickInFlight = false
        if not ok then
            local errNow = os.clock()
            if (errNow - lastSyncErrLog) >= 5.0 then
                lastSyncErrLog = errNow
                Log("ERROR in PeriodicSync: " .. tostring(err))
            end
        end
    end)
    return false
end)

Log("NoAssistScorePenalty mod initialized.")
