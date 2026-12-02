-- Soulstice Auto Perfect Counter Mod (RE-UE4SS)
-- Configures Lute's native auto-counter trigger (DeWitchCharacter +0x2AA8 / +0x2AAC) so Lute
-- executes Perfect Counters on Frame 0 (or inside the FromEnd perfect window) with zero whiffs,
-- zero assist score penalties, and full support for all controller and keyboard keybindings.

local function GetModDir()
    local info = debug.getinfo(1, "S")
    if info and info.source then
        local src = info.source:gsub("^@", "")
        local dir = src:match("^(.*[/\\])Scripts[/\\][^/\\]+$")
        if dir then return dir end
    end
    return "Mods/AutoPerfectCounter/"
end

local MOD_DIR = GetModDir()
local LOG_PATH = MOD_DIR .. "auto_perfect_counter.log"

local function Log(msg)
    local line = string.format("[%.3f] %s", os.clock(), tostring(msg))
    print("[AutoPerfectCounter] " .. line .. "\n")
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
        f:write(string.format("=== Soulstice Auto Perfect Counter Session Started (%.3f) ===\n", os.clock()))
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

local function SafeParamGet(param)
    if param == nil then return nil end
    local ok, val = pcall(function() return param:get() end)
    if ok then return val end
    return nil
end

-- Permanent engine-rooted object (never garbage collected between levels/menus)
local cachedGameInstance = nil
local lastGameInstanceScanTime = -10.0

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

local customPropsRegistered = false
local function EnsureCustomProperties()
    if customPropsRegistered then return true end

    local ok1, err1 = pcall(RegisterCustomProperty, {
        Name = "AutoCounterTriggerTime",
        Type = PropertyTypes.FloatProperty,
        BelongsToClass = "/Script/Soulstice.DeWitchCharacter",
        OffsetInternal = 0x2AA8,
    })
    local ok2, err2 = pcall(RegisterCustomProperty, {
        Name = "AutoTriggerCounterByte",
        Type = PropertyTypes.ByteProperty,
        BelongsToClass = "/Script/Soulstice.DeWitchCharacter",
        OffsetInternal = 0x2AAC,
    })
    if ok1 and ok2 then
        customPropsRegistered = true
        Log("Registered custom properties on DeWitchCharacter (0x2AA8 float, 0x2AAC byte)")
        return true
    end

    Log(string.format("RegisterCustomProperty failed: ok1=%s(%s) ok2=%s(%s)",
        tostring(ok1), tostring(err1), tostring(ok2), tostring(err2)))
    return false
end

local function GetPerfectCounterEvalMode()
    local gi = GetGameInstanceObj()
    if gi and SafeGetAddr(gi) ~= 0 then
        local okM, mode = pcall(function() return gi:GetPerfectCounterEvaluationMode() end)
        if okM and mode == 1 then
            return 1
        end
    end
    return 0
end

local patchedWitches = {}

local function PatchWitch(witch, triggerLabel)
    local addr = SafeGetAddr(witch)
    if addr == 0 then return false end

    local fullName = SafeFullName(witch)
    if fullName:find("Default__", 1, true) then
        return false
    end

    if not EnsureCustomProperties() then
        return false
    end

    local prevTime, prevByte
    local okRead = pcall(function()
        prevTime = witch.AutoCounterTriggerTime
        prevByte = witch.AutoTriggerCounterByte
    end)

    if not okRead
        or type(prevTime) ~= "number" or prevTime < 0.0 or prevTime > 1000.0
        or type(prevByte) ~= "number" or (prevByte ~= 0 and prevByte ~= 1) then
        if not patchedWitches[addr] then
            patchedWitches[addr] = true
            Log(string.format("WARNING: Skipping unsafe memory write on %s (%s): read time=%s byte=%s",
                fullName, tostring(triggerLabel), tostring(prevTime), tostring(prevByte)))
        end
        return false
    end

    local evalMode = GetPerfectCounterEvalMode()
    local targetTime = (evalMode == 1) and 0.15 or 999.0

    local okWrite, writeErr = pcall(function()
        witch.AutoCounterTriggerTime = targetTime
        witch.AutoTriggerCounterByte = 1
    end)

    local curTime, curByte
    pcall(function()
        curTime = witch.AutoCounterTriggerTime
        curByte = witch.AutoTriggerCounterByte
    end)

    local changed = (math.abs(prevTime - targetTime) > 0.01) or (prevByte ~= 1)
    if okWrite and (not patchedWitches[addr] or changed) then
        patchedWitches[addr] = true
        Log(string.format("Patched %s (%s): EvalMode=%d | AutoCounterTriggerTime %.3f->%.3f | AutoTriggerCounterByte %d->%d",
            fullName, tostring(triggerLabel or "unknown"),
            evalMode, prevTime, tonumber(curTime) or -1, prevByte, tonumber(curByte) or -1))
    elseif not okWrite then
        Log(string.format("ERROR writing witch properties on %s: %s", fullName, tostring(writeErr)))
    end

    return okWrite
end

local function PatchAllWitches(triggerLabel)
    local okFind, witches = pcall(FindAllOf, "DeWitchCharacter")
    if not okFind or not witches then return end
    for _, w in pairs(witches) do
        PatchWitch(w, triggerLabel)
    end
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

local function RegisterCounterHooks()
    SafeRegisterHook("HintSuccess", "/Script/Soulstice.DeWitchTargetHintActor:HintSuccess",
        function(self, bPerfectInput)
            local hintActor = SafeParamGet(self)
            local bPerfect = SafeParamGet(bPerfectInput)
            Log(string.format("HintSuccess: %s | bPerfectInput=%s",
                SafeShortName(hintActor), tostring(bPerfect)))
        end
    )

    SafeRegisterHook("OnSettingValueChanged_AutoCounter", "/Script/Soulstice.DePlayerCharacter:OnSettingValueChanged_AutoCounter",
        function()
            PatchAllWitches("OnSettingValueChanged_AutoCounter")
        end
    )
end

EnsureCustomProperties()
RegisterCounterHooks()

SafeRegisterHook("ClientRestart", "/Script/Engine.PlayerController:ClientRestart",
    function()
        patchedWitches = {}
        RegisterCounterHooks()
        PatchAllWitches("ClientRestart")
        ExecuteWithDelay(500, function()
            ExecuteInGameThread(function()
                PatchAllWitches("ClientRestart+500ms")
            end)
        end)
    end
)

pcall(function()
    NotifyOnNewObject("/Script/Soulstice.DeWitchCharacter", function(CreatedObject)
        ExecuteInGameThread(function()
            PatchWitch(CreatedObject, "NotifyOnNewObject")
        end)
        ExecuteWithDelay(500, function()
            ExecuteInGameThread(function()
                PatchAllWitches("NotifyOnNewObject+500ms")
            end)
        end)
    end)
end)

PatchAllWitches("startup")

ExecuteWithDelay(1500, function()
    ExecuteInGameThread(function()
        PatchAllWitches("startup+1500ms")
    end)
end)

ExecuteWithDelay(4000, function()
    ExecuteInGameThread(function()
        PatchAllWitches("startup+4000ms")
    end)
end)

Log("AutoPerfectCounter mod initialized.")
