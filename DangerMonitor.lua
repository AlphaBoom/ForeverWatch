local _, FW = ...
local L = FW.L

-- Runtime tracking tables
local liveEnemies = {}         -- [key] = { key, name, realm, guid, class, level, unit, lastSeen, inCombat, targetKey, targetSince, zone }
local friendlyState = {}       -- [key] = { alive, hp, lastSeen, name, lastDeathCredit }
local enemyCombatState = {}    -- [key] = { alive, hp, lastSeen, lastEngagedByMe, lastKillCredit, snapshot }
local recentAttackers = {}     -- [victimKey] = { [enemyKey] = { time, reason, enemySnapshot } }
local lastProximityAlert = {}  -- [enemyKey] = GetTime()
local lastAttackRecord = {}    -- [enemyKey .. ":" .. victimKey] = GetTime()
local lastMyDeathHandled = 0

local alertBanners = {}
local alertOverflowBar
local overflowEnemies = {}     -- [enemyKey] = { isNemesis = bool }
local MAX_ALERT_SLOTS = 3
local lastSoundTime = 0
local lastSoundPriority = 0

local radarFrame
local radarRows = {}
local radarSecureBtns = {}
local MAX_RADAR_ROWS = 8
local MAX_LIVE_ENEMIES = 160
local radarRefreshPending = false
local pendingRadarCombatRefresh = false
local pendingBannerClickSync = false
local lastRadarRefresh = 0

local function GetZoneTextSafe()
    local z = GetRealZoneText and GetRealZoneText() or ""
    if not z or z == "" then
        z = GetZoneText and GetZoneText() or L.UNKNOWN_ZONE
    end
    return z
end

local function IsFriendlyPlayerUnit(unit)
    if not unit then return false end
    if not FW.SafeBool(FW.SafeUnitCall(UnitExists, unit)) then return false end
    if not FW.SafeBool(FW.SafeUnitCall(UnitIsPlayer, unit)) then return false end
    if FW.SafeBool(FW.SafeUnitCall(UnitIsUnit, unit, "player")) then return true end
    return FW.SafeBool(FW.SafeUnitCall(UnitIsFriend, "player", unit))
end

local function IsInFFAArenaZone()
    if GetZonePVPInfo then
        local ok, pvpType = pcall(GetZonePVPInfo)
        if ok and pvpType == "arena" then
            return true
        end
    end
    return false
end

local function IsEnemyPlayerUnit(unit)
    if not unit then return false end
    if not FW.SafeBool(FW.SafeUnitCall(UnitExists, unit)) then return false end
    if not FW.SafeBool(FW.SafeUnitCall(UnitIsPlayer, unit)) then return false end
    if not FW.SafeBool(FW.SafeUnitCall(UnitIsEnemy, "player", unit)) then return false end
    -- Never treat own party/raid teammates as hostile players (prevents Mind Control false positives)
    if UnitInParty and FW.SafeBool(FW.SafeUnitCall(UnitInParty, unit)) then return false end
    if UnitInRaid and FW.SafeBool(FW.SafeUnitCall(UnitInRaid, unit)) then return false end
    -- In pure World-PvP mode, ignore same-faction enemies outside FFA Arena zones & PvP instances (duels, open-world MC)
    if FW.settings and not FW.settings.monitorNonWorldPvP and not IsInFFAArenaZone() and not FW.IsInPvPInstance() then
        local myFaction = FW.SafeUnitCall(UnitFactionGroup, "player")
        local uFaction = FW.SafeUnitCall(UnitFactionGroup, unit)
        if myFaction and uFaction and myFaction == uFaction then
            return false
        end
    end
    return true
end

local function IsUnitDeadSafe(unit)
    return FW.SafeBool(FW.SafeUnitCall(UnitIsDeadOrGhost, unit))
end

local function IsUnitReallyDeadSafe(unit)
    if not IsUnitDeadSafe(unit) then return false end
    if UnitIsFeignDeath and FW.SafeBool(FW.SafeUnitCall(UnitIsFeignDeath, unit)) then
        return false
    end
    return true
end

-- Find a visible unit token for a GUID (target/focus/mouseover/nameplates)
local function FindUnitTokenByGUID(guid)
    if not guid or guid == "" then return nil end
    if UnitTokenFromGUID then
        local ok, token = pcall(UnitTokenFromGUID, guid)
        if ok and FW.CanAccess(token) and type(token) == "string" and token ~= "" then
            return token
        end
    end
    local candidates = { "target", "focus", "mouseover", "pettarget" }
    for _, u in ipairs(candidates) do
        if FW.SafeUnitCall(UnitGUID, u) == guid then return u end
    end
    if C_NamePlate and C_NamePlate.GetNamePlates then
        local plates = C_NamePlate.GetNamePlates()
        if plates then
            for i = 1, #plates do
                local plate = plates[i]
                local u = plate and (plate.namePlateUnitToken or (plate.UnitFrame and plate.UnitFrame.unit))
                if u and FW.SafeUnitCall(UnitGUID, u) == guid then return u end
            end
        end
    end
    return nil
end

-- ============================================================
-- Hunter Feign Death filter (isolated)
-- Contract: returns true ONLY when Feign Death is positively detected.
-- Any error, missing API, hidden value or unseen unit => false,
-- i.e. the worst case is "Feign Death not detected" = original behavior.
-- Signal used: the Feign Death buff (spell 5384) on a visible unit.
-- (UnitIsFeignDeath only works on group members; a feigning hunter shows 0 HP.)
-- ============================================================
local FEIGN_DEATH_SPELL_ID = 5384
local feignDeathName = nil

local function GetFeignDeathName()
    if feignDeathName then return feignDeathName end
    local name
    if C_Spell and C_Spell.GetSpellName then
        local ok, n = pcall(C_Spell.GetSpellName, FEIGN_DEATH_SPELL_ID)
        if ok then name = n end
    end
    if not name and GetSpellInfo then
        local ok, n = pcall(GetSpellInfo, FEIGN_DEATH_SPELL_ID)
        if ok then name = n end
    end
    if FW.CanAccess(name) and type(name) == "string" and name ~= "" then
        feignDeathName = name
    end
    return feignDeathName
end

local function HasFeignDeathAuraRaw(unit)
    if not unit then return false end
    local fdName = GetFeignDeathName()
    if C_UnitAuras and C_UnitAuras.GetAuraDataByIndex then
        for i = 1, 40 do
            local ok, aura = pcall(C_UnitAuras.GetAuraDataByIndex, unit, i, "HELPFUL")
            if not ok or not aura then break end
            local sid, name = aura.spellId, aura.name
            if FW.CanAccess(sid) and sid == FEIGN_DEATH_SPELL_ID then return true end
            if fdName and FW.CanAccess(name) and name == fdName then return true end
        end
        return false
    end
    if UnitBuff then
        for i = 1, 40 do
            local ok, name, _, _, _, _, _, _, _, _, sid = pcall(UnitBuff, unit, i)
            if not ok or not name then break end
            if FW.CanAccess(sid) and sid == FEIGN_DEATH_SPELL_ID then return true end
            if fdName and FW.CanAccess(name) and name == fdName then return true end
        end
    end
    return false
end

local function IsFeignDeathConfirmed(snap)
    if type(snap) ~= "table" then return false end
    if snap.class and snap.class ~= "HUNTER" then return false end
    local ok, result = pcall(function()
        local unit = snap.guid and FindUnitTokenByGUID(snap.guid) or nil
        if not unit then return false end
        return HasFeignDeathAuraRaw(unit) == true
    end)
    return ok and result == true
end

local IsEnemyDeadSafe = IsUnitReallyDeadSafe

local function GetUnitHealthSafe(unit)
    local hp = FW.SafeUnitCall(UnitHealth, unit)
    if type(hp) == "number" then
        return hp
    end
    return nil
end

-- ============================================================
-- Enemy Record Management
-- ============================================================

local function EnsureEnemyRecord(snapshot)
    if not snapshot or not snapshot.key then return nil end
    local rec = FW.db.enemies[snapshot.key]
    if not rec and snapshot.guid and FW.CanAccess(snapshot.guid) then
        local existing = FW.FindEnemyRecord(nil, snapshot.guid)
        if existing then
            rec = existing
        end
    end
    local isNew = false
    if not rec then
        rec = {
            key = snapshot.key,
            name = snapshot.name or FW.GetShortName(snapshot.key),
            realm = snapshot.realm or FW.GetMyRealm(),
            guid = snapshot.guid,
            class = snapshot.class,
            level = snapshot.level or 0,
            attacks = 0,
            kills = 0,
            killedMe = 0,
            myKills = 0,
            isNemesis = false,
            manualTier = 0,
            note = "",
            firstSeen = time(),
            lastSeen = time(),
            lastZone = GetZoneTextSafe(),
            lastEvent = "",
        }
        FW.db.enemies[snapshot.key] = rec
        isNew = true
    else
        if snapshot.guid and snapshot.guid ~= "" then rec.guid = snapshot.guid end
        if snapshot.class and snapshot.class ~= "" then rec.class = snapshot.class end
        if snapshot.level and snapshot.level > 0 then rec.level = snapshot.level end
        rec.lastSeen = time()
        rec.lastZone = GetZoneTextSafe()
    end

    if rec.guid and rec.guid ~= "" then
        FW.db.guidToKey[rec.guid] = rec.key
    end
    local short = FW.GetShortName(rec.key)
    if short ~= "" then
        FW.shortNameToEnemyKey[short] = rec.key
    end
    return rec, isNew
end

function FW.DeleteEnemyRecord(key)
    if not key or not FW.db.enemies[key] then return end
    FW.db.enemies[key] = nil
    FW.RebuildIndexes()
    FW.RefreshAllUI()
end

function FW.SetEnemyNemesis(key, isNemesis)
    local rec = FW.db.enemies[key]
    if not rec then return end
    rec.isNemesis = isNemesis and true or false
    FW.RefreshAllUI()
end

function FW.AdjustEnemyManualTier(key, tierLevel)
    local rec = FW.db.enemies[key]
    if not rec then return end
    rec.manualTier = math.max(0, math.min(#FW.DANGER_TIERS, tierLevel or 0))
    FW.RefreshAllUI()
end

function FW.SetEnemyNote(key, note)
    local rec = FW.db.enemies[key]
    if not rec then return end
    rec.note = FW.Trim(note or "")
    FW.RefreshAllUI()
end

-- ============================================================
-- Multi-Enemy Stacked Screen Alert Banners + Overflow Summary
-- ============================================================

local function GetBannerDuration()
    local d = FW.settings and tonumber(FW.settings.bannerDuration) or 5
    if d < 2 then d = 2 elseif d > 15 then d = 15 end
    return d
end

local function GetRadarTimeout()
    local t = FW.settings and tonumber(FW.settings.radarTimeout) or 18
    if t < 3 then t = 3 elseif t > 60 then t = 60 end
    return t
end

local function BuildTargetMacro(keyOrEntry)
    local key = type(keyOrEntry) == "table" and keyOrEntry.key or keyOrEntry
    if not key or type(key) ~= "string" or key == "" then return "" end
    local short, realm = FW.SplitNameRealm(key)
    if not short or short == "" then return "" end
    short = short:gsub("[\r\n]", "")
    realm = realm and realm:gsub("[\r\n]", "") or ""

    local lines = {}
    local seen = {}
    local function addTarget(name)
        if name and name ~= "" and not seen[name] then
            seen[name] = true
            lines[#lines + 1] = "/targetexact " .. name
        end
    end

    -- Least-specific first, most-specific last so exact full name wins if supported
    addTarget(short)
    if realm ~= "" and realm ~= FW.GetMyRealm() then
        addTarget(short .. " " .. realm)
        addTarget(short .. "-" .. realm)
    else
        addTarget(FW.GetDisplayName(key))
    end
    return table.concat(lines, "\n")
end

local function GetBannerAnchorBase()
    if FW.settings and FW.settings.bannerPoint then
        local p = FW.settings.bannerPoint
        return p[1], p[2], p[3], p[4]
    end
    return "TOP", "TOP", 0, -120
end

local function SyncAlertClickButtons()
    if InCombatLockdown and InCombatLockdown() then
        pendingBannerClickSync = true
        return
    end
    pendingBannerClickSync = false
    for i = 1, #alertBanners do
        local f = alertBanners[i]
        local btn = f and f.clickBtn
        if btn then
            if f:IsShown() and f.enemyKey and f.targetMacro and f.targetMacro ~= "" and f.layoutP1 then
                btn:ClearAllPoints()
                btn:SetPoint(f.layoutP1, UIParent, f.layoutP2, f.layoutX, f.layoutY)
                btn:SetAttribute("macrotext1", f.targetMacro)
                btn:SetAttribute("macrotext2", f.targetMacro)
                btn:Show()
            else
                btn:SetAttribute("macrotext1", "")
                btn:SetAttribute("macrotext2", "")
                btn:Hide()
                if f then
                    f.isHovered = false
                    if f.hoverGlow then f.hoverGlow:Hide() end
                end
            end
        end
    end
end

local function CreateAlertOverflowBar()
    local bar = CreateFrame("Frame", "ForeverWatchAlertOverflowBar", UIParent, "BackdropTemplate")
    bar:SetSize(460, 28)
    bar:SetFrameStrata("HIGH")
    bar:SetClampedToScreen(true)
    bar:EnableMouse(false)
    bar:SetBackdrop({
        bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background-Dark",
        edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
        edgeSize = 12,
        insets = { left = 3, right = 3, top = 3, bottom = 3 },
    })
    bar:SetBackdropColor(0.24, 0.05, 0.08, 0.94)
    bar:SetBackdropBorderColor(1.0, 0.30, 0.25, 0.95)

    local txt = bar:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    txt:SetPoint("CENTER", bar, "CENTER", 0, 0)
    bar.text = txt
    bar:Hide()
    return bar
end

local function LayoutAlertBanners()
    local active = {}
    for i = 1, #alertBanners do
        local b = alertBanners[i]
        if b and b:IsShown() then
            active[#active + 1] = b
        end
    end

    table.sort(active, function(a, b)
        if (a.priority or 0) ~= (b.priority or 0) then
            return (a.priority or 0) > (b.priority or 0)
        end
        return (a.shownAt or 0) > (b.shownAt or 0)
    end)

    local p1, p2, baseX, baseY = GetBannerAnchorBase()
    local stepY = 78
    for idx, b in ipairs(active) do
        local y = baseY - (idx - 1) * stepY
        b:ClearAllPoints()
        b:SetPoint(p1, UIParent, p2, baseX, y)
        b.layoutP1, b.layoutP2, b.layoutX, b.layoutY = p1, p2, baseX, y
    end

    -- Update or hide overflow summary bar when 4+ enemies trigger simultaneously
    local extraCount = 0
    local extraNemesis = 0
    for k, info in pairs(overflowEnemies) do
        -- Exclude anyone currently visible in active slots
        local visible = false
        for _, b in ipairs(active) do
            if b.enemyKey == k then
                visible = true
                break
            end
        end
        if visible then
            overflowEnemies[k] = nil
        else
            extraCount = extraCount + 1
            if info.isNemesis then extraNemesis = extraNemesis + 1 end
        end
    end

    if #active == 0 then
        wipe(overflowEnemies)
        if alertOverflowBar then alertOverflowBar:Hide() end
        SyncAlertClickButtons()
        return
    end

    if extraCount > 0 then
        if not alertOverflowBar then
            alertOverflowBar = CreateAlertOverflowBar()
        end
        local nemStr = extraNemesis > 0 and string.format(L.ALERT_OVERFLOW_NEMESIS, extraNemesis) or ""
        alertOverflowBar.text:SetText(string.format(L.ALERT_OVERFLOW_FMT,
            FW.GetEnemyIconMarkup(extraNemesis > 0, 14), extraCount, nemStr))
        alertOverflowBar:ClearAllPoints()
        alertOverflowBar:SetPoint(p1, UIParent, p2, baseX, baseY - (#active) * stepY + 4)
        alertOverflowBar:Show()
    elseif alertOverflowBar then
        alertOverflowBar:Hide()
    end

    SyncAlertClickButtons()
end

local function ClearAllAlertBanners()
    for i = 1, #alertBanners do
        local b = alertBanners[i]
        if b then
            b.isHovered = false
            if b.hoverGlow then b.hoverGlow:Hide() end
            b:Hide()
            b.priority = 0
            b.enemyKey = nil
            b.targetMacro = ""
        end
    end
    wipe(overflowEnemies)
    if alertOverflowBar then alertOverflowBar:Hide() end
    SyncAlertClickButtons()
end

local function CreateAlertBannerSlot(index)
    local f = CreateFrame("Frame", "ForeverWatchAlertFrame" .. index, UIParent, "BackdropTemplate")
    f:SetSize(460, 74)
    f:SetFrameStrata("HIGH")
    f:SetClampedToScreen(true)
    f:EnableMouse(false)

    f:SetBackdrop({
        bgFile = "Interface\\FrameGeneral\\UI-Background-Rock",
        edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Gold-Border",
        tile = true, tileSize = 256, edgeSize = 22,
        insets = { left = 6, right = 6, top = 6, bottom = 6 },
    })
    f:SetBackdropColor(0.20, 0.08, 0.08, 0.94)
    f:SetBackdropBorderColor(1, 0.30, 0.25, 1)

    local bgOverlay = f:CreateTexture(nil, "BACKGROUND", nil, 1)
    bgOverlay:SetPoint("TOPLEFT", f, "TOPLEFT", 6, -6)
    bgOverlay:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -6, 6)
    bgOverlay:SetTexture("Interface\\DialogFrame\\UI-DialogBox-Background-Dark")
    bgOverlay:SetAlpha(0.75)

    local topGlow = f:CreateTexture(nil, "ARTWORK")
    topGlow:SetHeight(22)
    topGlow:SetPoint("TOPLEFT", f, "TOPLEFT", 8, -7)
    topGlow:SetPoint("TOPRIGHT", f, "TOPRIGHT", -8, -7)
    topGlow:SetTexture("Interface\\QuestFrame\\UI-QuestLogTitleHighlight")
    topGlow:SetBlendMode("ADD")
    topGlow:SetAlpha(0.32)
    f.topGlow = topGlow

    local hoverGlow = f:CreateTexture(nil, "OVERLAY", nil, 3)
    hoverGlow:SetPoint("TOPLEFT", f, "TOPLEFT", 6, -6)
    hoverGlow:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -6, 6)
    hoverGlow:SetTexture("Interface\\QuestFrame\\UI-QuestLogTitleHighlight")
    hoverGlow:SetBlendMode("ADD")
    hoverGlow:SetAlpha(0.24)
    hoverGlow:Hide()
    f.hoverGlow = hoverGlow

    local iconBg = f:CreateTexture(nil, "ARTWORK")
    iconBg:SetSize(38, 38)
    iconBg:SetPoint("LEFT", f, "LEFT", 16, 0)
    iconBg:SetTexture("Interface\\CHARACTERFRAME\\TempPortraitAlphaMaskSmall")
    iconBg:SetVertexColor(0.08, 0.04, 0.06, 0.9)

    local icon = f:CreateTexture(nil, "OVERLAY")
    icon:SetSize(28, 28)
    icon:SetPoint("CENTER", iconBg, "CENTER", 0, 0)
    FW.ApplyIconToTexture(icon, FW.ICONS.DANGER_SWORD)
    f.icon = icon

    local iconRing = f:CreateTexture(nil, "OVERLAY", nil, 2)
    iconRing:SetSize(52, 52)
    iconRing:SetPoint("CENTER", iconBg, "CENTER", 9, -9)
    iconRing:SetTexture("Interface\\Minimap\\MiniMap-TrackingBorder")
    f.iconRing = iconRing

    local title = f:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    title:SetPoint("TOPLEFT", iconBg, "TOPRIGHT", 14, -1)
    title:SetPoint("RIGHT", f, "RIGHT", -16, 0)
    title:SetJustifyH("LEFT")
    title:SetWordWrap(false)
    f.title = title

    local sub = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    sub:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 0, -4)
    sub:SetPoint("RIGHT", f, "RIGHT", -16, 0)
    sub:SetJustifyH("LEFT")
    sub:SetWordWrap(false)
    f.sub = sub

    -- Sibling SecureActionButton click catcher (parented to UIParent so banner animations remain combat-safe)
    local clickBtn = CreateFrame("Button", "ForeverWatchAlertClick" .. index, UIParent, "SecureActionButtonTemplate")
    clickBtn:SetSize(460, 74)
    clickBtn:SetFrameStrata("HIGH")
    clickBtn:SetFrameLevel((f:GetFrameLevel() or 1) + 5)
    clickBtn:SetClampedToScreen(true)
    clickBtn:RegisterForClicks("LeftButtonUp", "RightButtonUp")
    clickBtn:SetAttribute("useOnKeyDown", false)
    clickBtn:SetAttribute("type1", "macro")
    clickBtn:SetAttribute("type2", "macro")
    clickBtn:SetAttribute("macrotext1", "")
    clickBtn:SetAttribute("macrotext2", "")
    clickBtn.banner = f
    clickBtn:SetScript("OnEnter", function(self)
        if self.banner and self.banner:IsShown() then
            self.banner.isHovered = true
            if self.banner.hoverGlow then self.banner.hoverGlow:Show() end
            GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
            GameTooltip:SetText(L.ALERT_CLICK_TARGET_TT, 1, 0.82, 0)
            GameTooltip:Show()
        end
    end)
    clickBtn:SetScript("OnLeave", function(self)
        if self.banner then
            self.banner.isHovered = false
            if self.banner.hoverGlow then self.banner.hoverGlow:Hide() end
        end
        GameTooltip:Hide()
    end)
    clickBtn:Hide()
    f.clickBtn = clickBtn

    f.elapsed = 0
    f.duration = GetBannerDuration()
    f.fadeIn = 0.20
    f.fadeOut = 0.80
    f.priority = 0
    f.enemyKey = nil
    f.targetMacro = ""
    f.isHovered = false
    f.shownAt = 0

    f:SetScript("OnUpdate", function(self, dt)
        if self.isHovered and self.elapsed >= self.fadeIn then
            local holdAt = math.max(self.fadeIn, self.duration - self.fadeOut - 0.05)
            if self.elapsed > holdAt then self.elapsed = holdAt end
            self:SetAlpha(1)
            return
        end
        self.elapsed = self.elapsed + dt
        if self.elapsed < self.fadeIn then
            self:SetAlpha(self.elapsed / self.fadeIn)
        elseif self.elapsed < (self.duration - self.fadeOut) then
            self:SetAlpha(1)
        elseif self.elapsed < self.duration then
            local rem = self.duration - self.elapsed
            self:SetAlpha(math.max(0, rem / self.fadeOut))
        else
            self.isHovered = false
            if self.hoverGlow then self.hoverGlow:Hide() end
            self:Hide()
            self.priority = 0
            self.enemyKey = nil
            self.targetMacro = ""
            LayoutAlertBanners()
        end
    end)

    f:Hide()
    return f
end

local function PopulateAlertSlot(slot, enemyKey, enemyName, classFile, rec, reason, priority)
    local r, g, b = FW.GetDangerColor(rec)
    local label = FW.GetDangerLabel(rec)

    slot:SetBackdropBorderColor(r, g, b, 1)
    slot:SetBackdropColor(r * 0.25, g * 0.12, b * 0.18, 0.94)
    slot.topGlow:SetVertexColor(r, g, b, 0.40)
    if rec and rec.isNemesis then
        FW.ApplyIconToTexture(slot.icon, FW.ICONS.NEMESIS)
        slot.icon:SetVertexColor(1, 0.65, 1, 1)
    else
        FW.ApplyIconToTexture(slot.icon, FW.ICONS.DANGER_SWORD)
        slot.icon:SetVertexColor(1, 0.85, 0.65, 1)
    end

    local displayName = FW.ColorizeName(FW.GetDisplayName(enemyName), classFile)
    slot.title:SetText(string.format("%s  %s", label, displayName))
    slot.sub:SetText(reason or L.ALERT_DEFAULT_REASON)

    local dur = GetBannerDuration()
    slot.duration = dur
    slot.fadeOut = math.min(0.80, dur * 0.25)
    slot.enemyKey = enemyKey
    slot.targetMacro = BuildTargetMacro(enemyKey)
    slot.isHovered = false
    if slot.hoverGlow then slot.hoverGlow:Hide() end
    slot.isNemesis = rec and rec.isNemesis or false
    slot.priority = priority
    slot.elapsed = 0
    slot.shownAt = GetTime()
    slot:SetAlpha(0.05)
    slot:Show()
end

local function PlayThrottledAlertSound(rec, priority)
    local now = GetTime()
    -- Prevent ear-blasting sound overlap when multiple enemies trigger at once
    if (now - lastSoundTime) < 1.5 and priority <= lastSoundPriority then
        return
    end
    lastSoundTime = now
    lastSoundPriority = priority

    if rec and rec.isNemesis then
        FW.PlayAlertSound(FW.NEMESIS_STYLE.sound)
    else
        local tier = FW.GetDangerTier(rec)
        if tier then
            FW.PlayAlertSound(tier.sound)
        end
    end
end

function FW.ShowAlertBanner(enemyName, classFile, rec, reason, priority, forceShow)
    if not FW.settings.enableBanner then return end
    if not forceShow and rec and not FW.ShouldAlertForEnemy(rec) then return end

    for i = 1, MAX_ALERT_SLOTS do
        if not alertBanners[i] then
            alertBanners[i] = CreateAlertBannerSlot(i)
        end
    end

    priority = priority or 1
    local enemyKey = (rec and rec.key) or FW.NormalizePlayerKey(enemyName) or tostring(enemyName or "")

    -- 1. If this same enemy is already displayed in an active slot, update in place (no duplicate)
    local targetSlot = nil
    for i = 1, MAX_ALERT_SLOTS do
        local b = alertBanners[i]
        if b:IsShown() and b.enemyKey == enemyKey then
            targetSlot = b
            break
        end
    end

    -- 2. Otherwise pick the first free slot
    if not targetSlot then
        for i = 1, MAX_ALERT_SLOTS do
            local b = alertBanners[i]
            if not b:IsShown() then
                targetSlot = b
                break
            end
        end
    end

    -- 3. All 3 slots occupied (4+ enemies simultaneously):
    --    Promote if higher priority (moving displaced enemy to overflow summary),
    --    or aggregate into overflow summary bar so no alert is silently lost!
    if not targetSlot then
        local weakest = nil
        for i = 1, MAX_ALERT_SLOTS do
            local b = alertBanners[i]
            if not weakest
                or (b.priority or 0) < (weakest.priority or 0)
                or ((b.priority or 0) == (weakest.priority or 0) and (b.shownAt or 0) < (weakest.shownAt or 0))
            then
                weakest = b
            end
        end

        if weakest and priority > (weakest.priority or 0) then
            if weakest.enemyKey then
                overflowEnemies[weakest.enemyKey] = { isNemesis = weakest.isNemesis }
            end
            targetSlot = weakest
        else
            overflowEnemies[enemyKey] = { isNemesis = rec and rec.isNemesis or false }
            LayoutAlertBanners()
            PlayThrottledAlertSound(rec, priority)
            return
        end
    end

    overflowEnemies[enemyKey] = nil
    PopulateAlertSlot(targetSlot, enemyKey, enemyName, classFile, rec, reason, priority)
    LayoutAlertBanners()
    PlayThrottledAlertSound(rec, priority)
end

function FW.TriggerMultiAlertTest()
    local samples = {
        { name = L.TEST_MULTI_1_NAME, class = "ROGUE",   rec = { key = "TestMulti1-Test", isNemesis = true,  kills = 6, killedMe = 2, attacks = 9 }, reason = L.TEST_MULTI_1_REASON, prio = 5 },
        { name = L.TEST_MULTI_2_NAME, class = "MAGE",    rec = { key = "TestMulti2-Test", isNemesis = false, kills = 4, killedMe = 0, attacks = 5 }, reason = L.TEST_MULTI_2_REASON, prio = 3 },
        { name = L.TEST_MULTI_3_NAME, class = "WARRIOR", rec = { key = "TestMulti3-Test", isNemesis = false, kills = 1, killedMe = 0, attacks = 3 }, reason = L.TEST_MULTI_3_REASON, prio = 2 },
        { name = L.TEST_MULTI_4_NAME, class = "PRIEST",  rec = { key = "TestMulti4-Test", isNemesis = true,  kills = 2, killedMe = 1, attacks = 2 }, reason = L.TEST_MULTI_4_REASON, prio = 4 },
        { name = L.TEST_MULTI_5_NAME, class = "HUNTER",  rec = { key = "TestMulti5-Test", isNemesis = false, kills = 0, killedMe = 0, attacks = 1 }, reason = L.TEST_MULTI_5_REASON, prio = 1 },
    }
    for i, s in ipairs(samples) do
        C_Timer.After((i - 1) * 0.25, function()
            FW.ShowAlertBanner(s.name, s.class, s.rec, s.reason, s.prio, true)
        end)
    end
end

-- ============================================================
-- Recording Enemy Actions (Attack / Kill / Killed Me / Manual)
-- ============================================================

function FW.RecordEnemyAction(snapshot, actionType, victimName)
    if not snapshot or not snapshot.key then return end
    local oldRec = FW.FindEnemyRecord(snapshot.key, snapshot.guid, snapshot.realm)
    local oldTierLevel = oldRec and FW.GetDangerTier(oldRec).level or 0
    local wasNemesis = oldRec and oldRec.isNemesis or false

    local rec, isNew = EnsureEnemyRecord(snapshot)
    if not rec then return end

    local now = GetTime()
    local reason = nil
    local priority = 1
    local shouldAlert = false

    if actionType == "attack" then
        local throttleKey = rec.key
        if not lastAttackRecord[throttleKey] or (now - lastAttackRecord[throttleKey]) >= 30 then
            lastAttackRecord[throttleKey] = now
            rec.attacks = (rec.attacks or 0) + 1
            rec.lastEvent = victimName and string.format(L.ALERT_EVENT_ATTACK_NAMED, victimName) or L.ALERT_EVENT_ATTACK_GENERIC
            if FW.ShouldAlertForEnemy(rec) and (isNew or not lastProximityAlert[rec.key] or (now - lastProximityAlert[rec.key]) >= 20) then
                lastProximityAlert[rec.key] = now
                reason = victimName and string.format(L.ALERT_ATTACK_NAMED, victimName) or L.ALERT_ATTACK_GENERIC
                priority = rec.isNemesis and 4 or 2
                shouldAlert = true
            end
        end

    elseif actionType == "kill_friendly" then
        rec.kills = (rec.kills or 0) + 1
        rec.lastEvent = victimName and string.format(L.ALERT_EVENT_KILL_NAMED, victimName) or L.ALERT_EVENT_KILL_GENERIC
        local newTier = FW.GetDangerTier(rec)
        local tierMsg = (newTier.level > oldTierLevel)
            and string.format(L.ALERT_TIER_UP, newTier.level, newTier.name)
            or string.format(L.ALERT_TOTAL_KILLS, rec.kills)
        reason = (victimName and string.format(L.ALERT_KILL_PREFIX_NAMED, victimName) or L.ALERT_KILL_PREFIX_GENERIC) .. tierMsg
        if FW.ShouldAlertForEnemy(rec) then
            lastProximityAlert[rec.key] = now
            priority = rec.isNemesis and 5 or 3
            shouldAlert = true
        end

        FW.Print(string.format("%s %s %s",
            FW.GetDangerLabel(rec),
            FW.ColorizeName(FW.GetDisplayName(rec.key), rec.class),
            reason))

    elseif actionType == "killed_me" then
        rec.isNemesis = true
        rec.killedMe = (rec.killedMe or 0) + 1
        rec.kills = (rec.kills or 0) + 1
        rec.lastEvent = L.ALERT_KILLED_ME_EVENT
        reason = string.format(L.ALERT_KILLED_ME_REASON, rec.killedMe, rec.kills)
        lastProximityAlert[rec.key] = now
        priority = 5
        shouldAlert = true

        FW.Print(string.format("%s %s %s",
            FW.GetEnemyIconMarkup(true, 14) .. " " .. FW.GetDangerLabel(rec),
            FW.ColorizeName(FW.GetDisplayName(rec.key), rec.class),
            reason))

    elseif actionType == "manual_nemesis" then
        rec.isNemesis = true
        rec.lastEvent = L.ALERT_MANUAL_NEMESIS_EVENT
        reason = L.ALERT_MANUAL_NEMESIS_REASON
        priority = 4
        shouldAlert = not wasNemesis
        FW.Print(string.format(L.ALERT_MARKED_AS, FW.ColorizeName(FW.GetDisplayName(rec.key), rec.class), FW.GetDangerLabel(rec)))

    elseif actionType == "manual_danger" then
        rec.attacks = math.max(rec.attacks or 0, 1)
        rec.lastEvent = L.ALERT_MANUAL_DANGER_EVENT
        FW.Print(string.format(L.ALERT_MARKED_AS, FW.ColorizeName(FW.GetDisplayName(rec.key), rec.class), FW.GetDangerLabel(rec)))
    end

    if shouldAlert and reason then
        FW.ShowAlertBanner(rec.key, rec.class, rec, reason, priority)
    end

    FW.RefreshAllUI()
end

-- ============================================================
-- Proximity & Combat Inference Engine (Forever 16001 Safe)
-- ============================================================

local function NoteRecentAttacker(victimKey, victimName, enemySnap, reason)
    if not victimKey or not enemySnap or not enemySnap.key then return end
    local now = GetTime()
    if not recentAttackers[victimKey] then
        recentAttackers[victimKey] = {}
    end
    recentAttackers[victimKey][enemySnap.key] = {
        time = now,
        reason = reason,
        snapshot = enemySnap,
    }
    FW.RecordEnemyAction(enemySnap, "attack", victimName)
end

local function TriggerProximityCheck(snap)
    if not FW.IsMonitorActive() then return end
    if not snap or not snap.key then return end
    local rec = FW.FindEnemyRecord(snap.key, snap.guid, snap.realm)
    if not rec then return end

    -- Refresh stored metadata
    if snap.guid and snap.guid ~= "" then
        rec.guid = snap.guid
        FW.db.guidToKey[snap.guid] = rec.key
    end
    if snap.class and snap.class ~= "" then rec.class = snap.class end
    if snap.level and snap.level > 0 then rec.level = snap.level end
    rec.lastSeen = time()
    rec.lastZone = GetZoneTextSafe()

    if not FW.ShouldAlertForEnemy(rec) then return end

    local now = GetTime()
    local cd = FW.settings.alertCooldown or 45
    if not lastProximityAlert[rec.key] or (now - lastProximityAlert[rec.key]) >= cd then
        lastProximityAlert[rec.key] = now
        local extra = rec.isNemesis
            and string.format(L.ALERT_PROX_NEMESIS, rec.killedMe or 0, rec.kills or 0)
            or string.format(L.ALERT_PROX_DANGER, rec.kills or 0)
        FW.ShowAlertBanner(rec.key, rec.class, rec, extra, rec.isNemesis and 4 or 2)
    end
end

local function InspectFriendlyUnit(unit)
    if not IsFriendlyPlayerUnit(unit) then return nil end
    local info = FW.GetUnitIdentity(unit)
    if not info then return nil end

    local now = GetTime()
    local dead = IsUnitReallyDeadSafe(unit)
    local hp = GetUnitHealthSafe(unit)
    local prev = friendlyState[info.key]
    local isSelf = FW.IsPlayerSelf(unit, info)

    local hpDropped = false
    if prev and prev.hp and hp and hp < prev.hp then
        hpDropped = true
    end

    if isSelf and not dead and hpDropped and FW.myKey and FW.SafeBool(FW.SafeUnitCall(UnitAffectingCombat, "player")) then
        for _, eSnap in pairs(liveEnemies) do
            if (now - eSnap.lastSeen) <= 4 and eSnap.inCombat and eSnap.targetKey == FW.myKey then
                NoteRecentAttacker(FW.myKey, info.name, eSnap, "hp_drop")
            end
        end
    end

    -- Detect alive -> dead transition (excluding "player" which is handled specifically by PLAYER_DEAD)
    if dead and prev and prev.alive and not isSelf then
        if not prev.lastDeathCredit or (now - prev.lastDeathCredit) >= 15 then
            prev.lastDeathCredit = now
            local credited = {}

            -- 1) Recent confirmed attackers of this victim within 14s
            local attMap = recentAttackers[info.key]
            if attMap then
                for eKey, entry in pairs(attMap) do
                    if (now - entry.time) <= 14 then
                        credited[eKey] = entry.snapshot
                    end
                end
            end

            -- 2) Any currently-tracked in-combat enemy targeting this victim at death
            for eKey, eSnap in pairs(liveEnemies) do
                if (now - eSnap.lastSeen) <= 5 and eSnap.inCombat and eSnap.targetKey == info.key then
                    credited[eKey] = eSnap
                end
            end

            for _, eSnap in pairs(credited) do
                FW.RecordEnemyAction(eSnap, "kill_friendly", info.name)
            end
            recentAttackers[info.key] = nil
        end
    end

    friendlyState[info.key] = {
        alive = not dead,
        hp = hp or (prev and prev.hp),
        lastSeen = now,
        name = info.name,
        guid = info.guid or (prev and prev.guid),
        lastDeathCredit = prev and prev.lastDeathCredit or 0,
    }
    return info, hpDropped
end

local function MarkEnemyEngagedByMe(snap, now)
    if not snap or not snap.key then return end
    now = now or GetTime()
    local st = enemyCombatState[snap.key]
    if not st then
        st = {
            alive = true,
            hp = nil,
            lastSeen = now,
            lastEngagedByMe = now,
            lastKillCredit = 0,
            snapshot = snap,
        }
        enemyCombatState[snap.key] = st
    else
        st.lastEngagedByMe = now
        st.lastSeen = now
        st.snapshot = snap
    end
end

-- ============================================================
-- Hunter kill guard (isolated)
-- Hunters can fake a death with Feign Death. Their kills are held for a short
-- window instead of being recorded immediately:
--   1) Feign Death buff positively seen on the hunter  => drop
--   2) Honorable kill message for the hunter          => record now
--   3) Hunter positively seen alive again in window   => drop
--   otherwise, when the window ends                    => record
-- Contract: any error inside the guard falls back to recording the kill
-- (original behavior). The guard can only delay or drop a hunter kill.
-- ============================================================
local HUNTER_GUARD_WINDOW = 15     -- seconds a hunter kill is held
local hunterPending = {}           -- [key] = { snap, time, commit }

-- true only when the unit is readable, exists and is definitely not dead
local function IsUnitPositivelyAlive(unit)
    local ok, exists = pcall(UnitExists, unit)
    if not ok or FW.IsSecret(exists) or not exists then return false end
    local ok2, deadFlag = pcall(UnitIsDeadOrGhost, unit)
    if not ok2 or FW.IsSecret(deadFlag) then return false end
    return not deadFlag
end

local function HunterGuardExpire(key, entry)
    if hunterPending[key] ~= entry then return end
    hunterPending[key] = nil
    -- Already recorded meanwhile (e.g. by the honor message) => don't double count
    local st = enemyCombatState[key]
    if st and st.lastKillCredit and st.lastKillCredit >= entry.time - 8 then return end
    entry.commit(entry.snap)
end

-- Returns true when the guard took over this kill (held or dropped).
local function HunterGuardIntercept(snap, commit)
    if snap.class ~= "HUNTER" then return false end
    local key = snap.key
    if hunterPending[key] then return true end
    -- Strategy 1: Feign Death buff visible right now
    if IsFeignDeathConfirmed(snap) then return true end
    local st = enemyCombatState[key]
    if st and st.lastKillCredit and (GetTime() - st.lastKillCredit) < 8 then return true end
    local entry = { snap = snap, time = GetTime(), commit = commit }
    hunterPending[key] = entry
    C_Timer.After(HUNTER_GUARD_WINDOW, function()
        local ok = pcall(HunterGuardExpire, key, entry)
        if not ok and hunterPending[key] == entry then
            hunterPending[key] = nil
            entry.commit(entry.snap)
        end
    end)
    return true
end

-- Called by the scanner every time an enemy unit is inspected.
local function HunterGuardOnEnemySeen(unit, key)
    local entry = key and hunterPending[key]
    if not entry or GetTime() <= entry.time then return end
    -- Strategy 1: Feign Death buff seen while the kill is held
    -- Strategy 3: hunter is up again shortly after the "death"
    if HasFeignDeathAuraRaw(unit) or IsUnitPositivelyAlive(unit) then
        hunterPending[key] = nil
    end
end

-- Strategy 2: honorable kill message => record a held hunter kill right away.
local function HunterGuardConfirm(key)
    local entry = key and hunterPending[key]
    if not entry then return false end
    hunterPending[key] = nil
    entry.commit(entry.snap)
    return true
end

local function CreditEnemyKill(snap, skipHunterGuard)
    if not FW.IsMonitorActive() then return end
    if not snap or not snap.key then return end
    if FW.IsPlayerSelf(nil, snap.key, snap.guid) then return end
    if not skipHunterGuard then
        -- Isolated Feign Death filter: only skips on a positive detection; any failure => original behavior
        if IsFeignDeathConfirmed(snap) then return end
        local ok, handled = pcall(HunterGuardIntercept, snap, function(s) CreditEnemyKill(s, true) end)
        if ok and handled then return end
    end
    local now = GetTime()
    local st = enemyCombatState[snap.key]
    if not st then
        st = {
            alive = false,
            hp = 0,
            lastSeen = now,
            lastEngagedByMe = 0,
            lastKillCredit = 0,
            snapshot = snap,
        }
        enemyCombatState[snap.key] = st
    end
    if st.lastKillCredit and (now - st.lastKillCredit) < 8 then
        return
    end
    st.lastKillCredit = now
    st.alive = false
    st.snapshot = snap

    if FW.RecordMyPvPKill then
        FW.RecordMyPvPKill(snap)
    end
end

local function BuildGlobalMsgPattern(fmt)
    if type(fmt) ~= "string" or fmt == "" then return nil end
    local escaped = fmt:gsub("([%(%)%.%+%-%*%?%[%]%^%$])", "%%%1")
    escaped = escaped:gsub("%%%d+%%%$s", "(.-)")
    escaped = escaped:gsub("%%s", "(.-)")
    return "^" .. escaped .. "$"
end

local selfKillPattern = BuildGlobalMsgPattern(SELFKILLOTHER)
local unitDiesPattern = BuildGlobalMsgPattern(UNITDIESOTHER)

local function InspectEnemyUnit(unit)
    if not IsEnemyPlayerUnit(unit) then return nil end
    local info = FW.GetUnitIdentity(unit)
    if not info then return nil end

    local now = GetTime()
    local prev = liveEnemies[info.key]
    local isDirectUnit = (unit == "target" or unit == "mouseover" or unit == "focus")
    local discoveredDirect = isDirectUnit or (prev and prev.discoveredDirect) or false

    local resolvedLevel = 0
    if info.level and info.level > 0 then
        resolvedLevel = info.level
    elseif prev and prev.level and prev.level > 0 then
        resolvedLevel = prev.level
    elseif info.level == -1 or (prev and prev.level == -1) then
        resolvedLevel = -1
    end

    -- Battleground/Arena Radar-Only mode: record nearby/targeted/mouseover hostile for radar display ONLY (no auto-marking, alerts, or K/D stats)
    if not FW.IsMonitorActive() then
        local snap = {
            key = info.key,
            name = info.name,
            realm = info.realm,
            guid = info.guid or (prev and prev.guid),
            class = info.class or (prev and prev.class),
            level = resolvedLevel,
            unit = unit,
            lastSeen = now,
            inCombat = false,
            discoveredDirect = discoveredDirect,
            zone = GetZoneTextSafe(),
        }
        liveEnemies[info.key] = snap
        FW.nearbyEnemies = liveEnemies
        return snap
    end

    local inCombat = FW.SafeBool(FW.SafeUnitCall(UnitAffectingCombat, unit))
    local dead = IsEnemyDeadSafe(unit)
    pcall(HunterGuardOnEnemySeen, unit, info.key)
    local hp = GetUnitHealthSafe(unit)
    local prevState = enemyCombatState[info.key]

    local hpDropped = false
    if prevState and prevState.hp and hp and hp < prevState.hp then
        hpDropped = true
    end

    local targetUnit = unit .. "target"
    local targetKey = nil
    local targetInfo = nil
    local targetHpDropped = false
    local targetIsSelf = false

    if IsFriendlyPlayerUnit(targetUnit) then
        targetInfo, targetHpDropped = InspectFriendlyUnit(targetUnit)
        if targetInfo then
            targetKey = targetInfo.key
            targetIsSelf = FW.IsPlayerSelf(targetUnit, targetInfo)
        end
    end

    local targetSince = now
    if prev and prev.targetKey == targetKey and targetKey ~= nil then
        targetSince = prev.targetSince or now
    end

    local lastTargetedMe = prev and prev.lastTargetedMe or 0
    if inCombat and targetIsSelf then
        lastTargetedMe = now
    end

    local snap = {
        key = info.key,
        name = info.name,
        realm = info.realm,
        guid = info.guid or (prev and prev.guid),
        class = info.class or (prev and prev.class),
        level = resolvedLevel,
        unit = unit,
        lastSeen = now,
        inCombat = inCombat,
        targetKey = targetKey,
        targetName = targetInfo and targetInfo.name or nil,
        targetSince = targetSince,
        lastTargetedMe = lastTargetedMe,
        discoveredDirect = discoveredDirect,
        zone = GetZoneTextSafe(),
    }
    liveEnemies[info.key] = snap
    FW.nearbyEnemies = liveEnemies

    -- Track whether I am actively fighting this hostile player (for PvP kill attribution)
    local lastEngagedByMe = prevState and prevState.lastEngagedByMe or 0
    if not dead then
        local playerInCombat = FW.SafeBool(FW.SafeUnitCall(UnitAffectingCombat, "player"))
        local isMyTarget = FW.SafeBool(FW.SafeUnitCall(UnitIsUnit, unit, "target"))
        local isPetTarget = unit == "pettarget" and FW.SafeBool(FW.SafeUnitCall(UnitAffectingCombat, "pet"))
        local attackedMeRecently = FW.myKey and recentAttackers[FW.myKey] and recentAttackers[FW.myKey][info.key]
            and (now - recentAttackers[FW.myKey][info.key].time) <= 14
        local enemyTargetingNPC = FW.SafeBool(FW.SafeUnitCall(UnitExists, targetUnit))
            and not FW.SafeBool(FW.SafeUnitCall(UnitIsPlayer, targetUnit))

        if (inCombat and targetIsSelf)
            or attackedMeRecently
            or isPetTarget
            or (playerInCombat and isMyTarget and hpDropped and not enemyTargetingNPC)
        then
            lastEngagedByMe = now
        end
    end

    -- Detect alive -> dead transition on an enemy player I was fighting
    if dead and prevState and prevState.alive then
        if lastEngagedByMe > 0 and (now - lastEngagedByMe) <= 15 then
            CreditEnemyKill(snap)
        end
    end

    local updatedState = enemyCombatState[info.key]
    enemyCombatState[info.key] = {
        alive = not dead,
        hp = hp or (prevState and prevState.hp),
        lastSeen = now,
        lastEngagedByMe = lastEngagedByMe,
        lastKillCredit = (updatedState and updatedState.lastKillCredit) or (prevState and prevState.lastKillCredit) or 0,
        snapshot = snap,
    }

    -- Proximity alert if already a known dangerous enemy or nemesis
    TriggerProximityCheck(snap)

    -- Infer active attack on friendly player:
    -- Require both enemy and friendly target to be in combat AND the friendly target's HP dropped
    -- (prevents false positives from out-of-combat buffing/shapeshifting or two players fighting separate mobs)
    if inCombat and targetInfo and not IsUnitDeadSafe(targetUnit) then
        local targetInCombat = FW.SafeBool(FW.SafeUnitCall(UnitAffectingCombat, targetUnit))
        if targetInCombat and targetHpDropped then
            NoteRecentAttacker(targetInfo.key, targetInfo.name, snap, "combat_hp_drop")
        end
    end

    return snap
end

local function ScanUnitAndTarget(unit)
    if not unit then return false end
    if IsEnemyPlayerUnit(unit) then
        return InspectEnemyUnit(unit) ~= nil
    elseif IsFriendlyPlayerUnit(unit) then
        if FW.IsMonitorActive() then
            InspectFriendlyUnit(unit)
        end
        local t = unit .. "target"
        if IsEnemyPlayerUnit(t) then
            return InspectEnemyUnit(t) ~= nil
        end
    end
    return false
end

local function ScanAllNearbyUnits()
    if not FW.IsRadarScanActive() then return end

    local now = GetTime()
    local fullMonitor = FW.IsMonitorActive()

    -- Scan player, target, focus, mouseover, pettarget
    if fullMonitor then
        InspectFriendlyUnit("player")
    end
    ScanUnitAndTarget("target")
    ScanUnitAndTarget("focus")
    ScanUnitAndTarget("mouseover")
    if fullMonitor and IsEnemyPlayerUnit("pettarget") then
        InspectEnemyUnit("pettarget")
    end

    -- Scan visible nameplates
    if C_NamePlate and C_NamePlate.GetNamePlates then
        local plates = C_NamePlate.GetNamePlates()
        if plates then
            for i = 1, #plates do
                local plate = plates[i]
                local unit = plate and plate.namePlateUnitToken
                if not unit and plate and plate.UnitFrame then
                    unit = plate.UnitFrame.unit
                end
                if unit then
                    ScanUnitAndTarget(unit)
                end
            end
        end
    end

    -- Scan party / raid members & their targets
    if IsInRaid() then
        local n = GetNumGroupMembers()
        for i = 1, math.min(n, 40) do
            ScanUnitAndTarget("raid" .. i)
        end
    elseif IsInGroup() then
        for i = 1, 4 do
            ScanUnitAndTarget("party" .. i)
        end
    end

    -- Prune stale live enemy snapshots (unseen > configured radarTimeout) and enforce cap in massive battles
    local liveCount = 0
    local radarTimeout = GetRadarTimeout()
    for k, snap in pairs(liveEnemies) do
        if (now - snap.lastSeen) > radarTimeout then
            liveEnemies[k] = nil
        else
            liveCount = liveCount + 1
        end
    end

    if liveCount > MAX_LIVE_ENEMIES then
        local victims = {}
        for k, snap in pairs(liveEnemies) do
            if not FW.FindEnemyRecord(k, snap.guid, snap.realm) then
                victims[#victims + 1] = { key = k, lastSeen = snap.lastSeen or 0 }
            end
        end
        table.sort(victims, function(a, b) return a.lastSeen < b.lastSeen end)
        local toDrop = math.min(#victims, liveCount - MAX_LIVE_ENEMIES)
        for i = 1, toDrop do
            liveEnemies[victims[i].key] = nil
        end
    end

    -- Prune stale attacker memory (> 20s)
    for vKey, map in pairs(recentAttackers) do
        local any = false
        for eKey, entry in pairs(map) do
            if (now - entry.time) > 20 then
                map[eKey] = nil
            else
                any = true
            end
        end
        if not any then
            recentAttackers[vKey] = nil
        end
    end

    -- Prune stale enemy combat state (> 60s)
    for eKey, st in pairs(enemyCombatState) do
        if (now - (st.lastSeen or 0)) > 60 and (now - (st.lastKillCredit or 0)) > 15 then
            enemyCombatState[eKey] = nil
        end
    end

    FW.ScheduleRadarRefresh()
end

local function IsKnownFriendlyGUID(guid)
    if not guid or not FW.CanAccess(guid) or type(guid) ~= "string" then return false end
    if FW.IsPlayerSelf(nil, nil, guid) then return true end
    for _, st in pairs(friendlyState) do
        if st.guid and st.guid == guid then
            return true
        end
    end
    if IsInRaid and IsInRaid() then
        local n = GetNumGroupMembers and GetNumGroupMembers() or 0
        for i = 1, math.min(n, 40) do
            if FW.SafeUnitCall(UnitGUID, "raid" .. i) == guid then
                return true
            end
        end
    elseif IsInGroup and IsInGroup() then
        for i = 1, 4 do
            if FW.SafeUnitCall(UnitGUID, "party" .. i) == guid then
                return true
            end
        end
    end
    return false
end

local function MatchEnemyInSnapshot(snap, key, hyphenKey, cleanName, short, cleanGuid)
    if not snap then return false end
    if cleanGuid and snap.guid and snap.guid == cleanGuid then
        return true
    end
    -- Different known GUID => different character, even if the name matches
    if cleanGuid and snap.guid and snap.guid ~= "" and snap.guid ~= cleanGuid then
        return false
    end
    if key and snap.key == key then
        return true
    end
    if hyphenKey and snap.key == hyphenKey then
        return true
    end
    if cleanName then
        if snap.name and snap.realm and snap.realm ~= "" then
            if (snap.name .. " " .. snap.realm) == cleanName or (snap.name .. "-" .. snap.realm) == cleanName then
                return true
            end
        end
        -- First-name-only match is allowed only when the source gave no last name/realm,
        -- and only against a snapshot that also has no distinct last name/realm.
        if snap.name and snap.name == cleanName and not cleanName:find("[%-%s]") then
            local snapRealm = snap.realm
            if not snapRealm or snapRealm == "" or snapRealm == FW.GetMyRealm() then
                return true
            end
        end
    end
    return false
end

local function MatchRecapEnemy(srcName, srcGuid)
    local cleanName = nil
    if FW.CanAccess(srcName) and type(srcName) == "string" then
        cleanName = FW.Trim(srcName:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""):gsub("|T.-|t", ""):gsub("|A.-|a", ""))
        if cleanName == "" then cleanName = nil end
    end
    local cleanGuid = nil
    if FW.CanAccess(srcGuid) and type(srcGuid) == "string" and srcGuid ~= "" then
        cleanGuid = srcGuid
    end
    if not cleanName and not cleanGuid then return nil end

    if FW.IsPlayerSelf(nil, cleanName, cleanGuid) then
        return nil
    end

    local key, short = nil, nil
    local hyphenKey = nil
    if cleanName then
        key, short = FW.NormalizePlayerKey(cleanName)
        if cleanName:find("%s") then
            hyphenKey = FW.NormalizePlayerKey(cleanName:gsub("%s+", "-"))
        end
    end

    -- 1) Live nearby enemies (prefer exact key/guid before short-name match)
    if key and liveEnemies[key] then return liveEnemies[key] end
    if hyphenKey and liveEnemies[hyphenKey] then return liveEnemies[hyphenKey] end
    for _, s in pairs(liveEnemies) do
        if MatchEnemyInSnapshot(s, key, hyphenKey, cleanName, short, cleanGuid) then
            return s
        end
    end

    -- 2) Recent confirmed attackers of player
    local attMap = FW.myKey and recentAttackers[FW.myKey]
    if attMap then
        for _, entry in pairs(attMap) do
            if MatchEnemyInSnapshot(entry.snapshot, key, hyphenKey, cleanName, short, cleanGuid) then
                return entry.snapshot
            end
        end
    end

    -- 3) Known historical enemy database
    local existing = FW.FindEnemyRecord(cleanName, cleanGuid)
    if existing then
        return existing
    end

    -- 4) Confirmed hostile player GUID (e.g. stealth/ranged kill before nameplate scan)
    if cleanGuid and cleanGuid:match("^Player%-") and not IsKnownFriendlyGUID(cleanGuid) then
        local engClass, pName, pRealm = nil, nil, nil
        if GetPlayerInfoByGUID then
            local ok, _, cls, _, _, _, nameOut, realmOut = pcall(GetPlayerInfoByGUID, cleanGuid)
            if ok then
                if FW.CanAccess(cls) and type(cls) == "string" and cls ~= "" then engClass = cls end
                if FW.CanAccess(nameOut) and type(nameOut) == "string" and nameOut ~= "" then pName = nameOut end
                if FW.CanAccess(realmOut) and type(realmOut) == "string" and realmOut ~= "" then pRealm = realmOut end
            end
        end
        local snapKey, snapShort, snapRealm = nil, nil, nil
        if pName then
            snapKey, snapShort, snapRealm = FW.NormalizePlayerKey(pName, pRealm)
        elseif cleanName then
            local srcForKey = cleanName:find("%s") and cleanName:gsub("%s+", "-") or cleanName
            snapKey, snapShort, snapRealm = FW.NormalizePlayerKey(srcForKey)
        end
        if snapKey and not FW.IsPlayerSelf(nil, snapKey, cleanGuid) then
            return {
                key = snapKey,
                name = snapShort or cleanName,
                realm = snapRealm or FW.GetMyRealm(),
                guid = cleanGuid,
                class = engClass,
            }
        end
    end

    return nil
end

-- Handle PLAYER_DEAD via C_DeathRecap + recentAttackers fallback
local function HandlePlayerDeath(retryCount)
    if not FW.IsMonitorActive() then return end
    retryCount = tonumber(retryCount) or 0
    FW.EnsureMyIdentity()

    local now = GetTime()
    if retryCount == 0 then
        if (now - lastMyDeathHandled) < 3 then return end
    end

    local killers = {}

    -- Method 1: Blizzard C_DeathRecap.GetRecapEvents() (official Forever 16001 API)
    local recapEvents = nil
    if C_DeathRecap and C_DeathRecap.GetRecapEvents then
        local ok, events = pcall(C_DeathRecap.GetRecapEvents)
        if ok and type(events) == "table" and not FW.IsSecret(events) and #events > 0 then
            recapEvents = events
        end
    end
    if not recapEvents and DeathRecap_GetEvents then
        local ok, events = pcall(DeathRecap_GetEvents)
        if ok and type(events) == "table" and not FW.IsSecret(events) and #events > 0 then
            recapEvents = events
        end
    end

    local sawVerifiedNonPlayerDamage = false
    if recapEvents then
        local fatalSnap = nil
        local bestSnap = nil
        local bestTimestamp = -1

        for i = 1, #recapEvents do
            local ev = recapEvents[i]
            if type(ev) == "table" and not FW.IsSecret(ev) then
                local evType = ev.event
                local isHeal = FW.CanAccess(evType) and type(evType) == "string" and evType:find("HEAL") ~= nil
                if not isHeal then
                    local matchedSnap = MatchRecapEnemy(ev.sourceName, ev.sourceGUID)
                    if matchedSnap then
                        local isFatal = FW.CanAccess(ev.causedDeath) and ev.causedDeath == true
                        if isFatal then
                            fatalSnap = matchedSnap
                            break
                        end
                        local ts = (FW.CanAccess(ev.timestamp) and type(ev.timestamp) == "number") and ev.timestamp or nil
                        if not bestSnap then
                            bestSnap = matchedSnap
                            bestTimestamp = ts or -1
                        elseif ts and ts > bestTimestamp then
                            bestSnap = matchedSnap
                            bestTimestamp = ts
                        end
                    else
                        local srcGuid = FW.CanAccess(ev.sourceGUID) and type(ev.sourceGUID) == "string" and ev.sourceGUID or nil
                        local isEnv = FW.CanAccess(evType) and type(evType) == "string" and evType:find("ENVIRONMENTAL") ~= nil
                        local isMob = srcGuid and (srcGuid:match("^Creature%-") or srcGuid:match("^Vehicle%-"))
                        if isEnv or isMob then
                            sawVerifiedNonPlayerDamage = true
                        end
                    end
                end
            end
        end

        local chosen = fatalSnap or bestSnap
        if chosen then
            killers[chosen.key] = chosen
        end
    end

    -- If DeathRecap confirmed non-player (mob/environmental) damage with ZERO hostile player damage, it is a PvE death
    if not next(killers) and sawVerifiedNonPlayerDamage then
        lastMyDeathHandled = now
        return
    end

    -- Method 2: Fallback to recent confirmed enemy attackers of "player"
    if not next(killers) and FW.myKey then
        local attMap = recentAttackers[FW.myKey]
        if attMap then
            local newestTime = 0
            for _, entry in pairs(attMap) do
                if (now - entry.time) <= 15 and entry.time > newestTime then
                    newestTime = entry.time
                end
            end
            if newestTime > 0 then
                for _, entry in pairs(attMap) do
                    if (now - entry.time) <= 15 and (newestTime - entry.time) <= 3 and entry.snapshot then
                        killers[entry.snapshot.key] = entry.snapshot
                    end
                end
            end
        end
    end

    -- Method 3: Fallback to any in-combat nearby enemy player targeting us right now or moments before death
    if not next(killers) and FW.myKey then
        for _, snap in pairs(liveEnemies) do
            local targetingNow = (now - snap.lastSeen) <= 6 and snap.inCombat and snap.targetKey == FW.myKey
            local targetedRecently = snap.lastTargetedMe and (now - snap.lastTargetedMe) <= 6
            if targetingNow or targetedRecently then
                killers[snap.key] = snap
            end
        end
    end

    if next(killers) then
        lastMyDeathHandled = now
        if FW.myKey then
            recentAttackers[FW.myKey] = nil
        end
        local primaryKiller = nil
        for _, snap in pairs(killers) do
            if not primaryKiller or (snap.lastTargetedMe or 0) > (primaryKiller.lastTargetedMe or 0) or (snap.lastSeen or 0) > (primaryKiller.lastSeen or 0) then
                primaryKiller = snap
            end
            FW.RecordEnemyAction(snap, "killed_me", FW.myShortName)
        end
        if FW.RecordMyPvPDeath then
            FW.RecordMyPvPDeath(primaryKiller)
        end
    elseif retryCount < 2 then
        -- Retry shortly in case DeathRecap finishes populating slightly after PLAYER_DEAD
        local delay = (retryCount == 0) and 0.25 or 0.50
        C_Timer.After(delay, function()
            if (GetTime() - lastMyDeathHandled) >= 3 then
                HandlePlayerDeath(retryCount + 1)
            end
        end)
    end
end

-- ============================================================
-- Floating Nearby Danger Radar Panel
-- ============================================================

local function OpenRadarRowMenu(anchor, entry)
    if not MenuUtil or not MenuUtil.CreateContextMenu then return end
    MenuUtil.CreateContextMenu(anchor, function(owner, rootDescription)
        local displayName = FW.GetDisplayName(entry.key)
        rootDescription:CreateTitle(FW.ColorizeName(displayName, entry.class))
        if FW.OpenPvPDetailDialog then
            rootDescription:CreateButton(FW.GetEnemyIconMarkup(false, 14) .. " " .. L.STATS_MENU_DETAIL, function()
                FW.OpenPvPDetailDialog(entry.key)
            end)
        end
        local tagRec = FW.FindTagRecord(entry.key, entry.snap and entry.snap.guid)
        rootDescription:CreateButton(FW.GetEditIconMarkup(14) .. " " .. (tagRec and string.format(L.MENU_EDIT_TAG, FW.GetTagColorInfo(tagRec.color).hex, FW.FormatTagsInline(tagRec) ~= "" and FW.FormatTagsInline(tagRec) or L.TAG_NOTE_FALLBACK) or L.MENU_ADD_TAG), function()
            FW.OpenTagDialog(entry.key, entry.snap and entry.snap.guid, entry.class)
        end)
        local rec = FW.db.enemies[entry.key]
        if rec then
            rootDescription:CreateButton(rec.isNemesis and L.RADAR_MENU_UNMARK_NEMESIS or L.RADAR_MENU_MARK_NEMESIS, function()
                FW.SetEnemyNemesis(entry.key, not rec.isNemesis)
            end)
            rootDescription:CreateButton(L.RADAR_MENU_UPGRADE, function()
                local cur = FW.GetDangerTier(rec).level
                FW.AdjustEnemyManualTier(entry.key, math.min(#FW.DANGER_TIERS, cur + 1))
            end)
            rootDescription:CreateButton(L.RADAR_MENU_DELETE, function()
                FW.DeleteEnemyRecord(entry.key)
            end)
        else
            rootDescription:CreateButton(L.RADAR_MENU_MARK_DANGER, function()
                FW.RecordEnemyAction(entry.snap, "manual_danger")
            end)
            rootDescription:CreateButton(L.RADAR_MENU_MARK_NEMESIS, function()
                FW.RecordEnemyAction(entry.snap, "manual_nemesis")
            end)
        end
        rootDescription:CreateDivider()
        rootDescription:CreateButton(L.RADAR_MENU_OPEN_MGR, function()
            if FW.ShowManagerUI then FW.ShowManagerUI("enemies") end
        end)
    end)
end

local function NormalizeRadarTopAnchor(f)
    if not f then return end
    local left = f:GetLeft()
    local top = f:GetTop()
    local uiTop = UIParent and UIParent:GetTop()
    if left and top and uiTop then
        local x = math.floor(left + 0.5)
        local y = math.floor((top - uiTop) + 0.5)
        f:ClearAllPoints()
        f:SetPoint("TOPLEFT", UIParent, "TOPLEFT", x, y)
        if FW.settings then
            FW.settings.radarPoint = { "TOPLEFT", "TOPLEFT", x, y }
        end
    end
end

local function SyncRadarSecureButtons()
    if not radarFrame then return end
    if InCombatLockdown and InCombatLockdown() then
        pendingRadarCombatRefresh = true
        return
    end
    local uiTop = UIParent and UIParent:GetTop()
    local frameShown = radarFrame:IsShown() and not (FW.settings and FW.settings.radarCollapsed)
    for i = 1, MAX_RADAR_ROWS do
        local row = radarRows[i]
        local sbtn = radarSecureBtns[i]
        if sbtn then
            if frameShown and row and row:IsShown() and row.entry and uiTop then
                local left = row:GetLeft()
                local top = row:GetTop()
                if left and top then
                    sbtn:ClearAllPoints()
                    sbtn:SetPoint("TOPLEFT", UIParent, "TOPLEFT", left, top - uiTop)
                    sbtn:SetSize(row:GetWidth(), row:GetHeight())
                    sbtn:SetAttribute("type2", "macro")
                    sbtn:SetAttribute("macrotext2", BuildTargetMacro(row.entry))
                    sbtn.boundKey = row.entry.key
                    sbtn:Show()
                else
                    sbtn:SetAttribute("macrotext2", "")
                    sbtn.boundKey = nil
                    sbtn:Hide()
                end
            else
                sbtn:SetAttribute("macrotext2", "")
                sbtn.boundKey = nil
                sbtn:Hide()
                if row and row.hl then row.hl:Hide() end
            end
        end
    end
end

local function ShowRadarRowTooltip(owner, e)
    if not e then return end
    GameTooltip:SetOwner(owner, "ANCHOR_LEFT")
    GameTooltip:ClearLines()
    GameTooltip:AddLine(FW.ColorizeName(FW.GetFullName(e.key), e.class))
    if e.rec then
        GameTooltip:AddLine(string.format(L.RADAR_TT_STATUS, FW.GetDangerLabel(e.rec)), 1, 1, 1)
        GameTooltip:AddLine(string.format(L.RADAR_TT_STATS, e.rec.attacks or 0, e.rec.kills or 0), 0.9, 0.9, 0.9)
        if (e.rec.killedMe or 0) > 0 then
            GameTooltip:AddLine(string.format(L.RADAR_TT_KILLED_ME, e.rec.killedMe), 0.95, 0.35, 1)
        end
        local pvpRec = FW.FindPvPEnemyStats(e.key, e.snap and e.snap.guid)
        local myKills = math.max(e.rec.myKills or 0, pvpRec and pvpRec.kills or 0)
        if myKills > 0 then
            GameTooltip:AddLine(string.format(L.RADAR_TT_MY_KILLS, myKills), 0.30, 1.00, 0.42)
        end
        if e.rec.lastEvent and e.rec.lastEvent ~= "" then
            GameTooltip:AddLine(string.format(L.RADAR_TT_RECENT, e.rec.lastEvent), 1, 0.82, 0)
        end
        if e.rec.note and e.rec.note ~= "" then
            GameTooltip:AddLine(string.format(L.RADAR_TT_NOTE, e.rec.note), 0.85, 0.85, 0.85, true)
        end
    else
        GameTooltip:AddLine(L.RADAR_TT_NORMAL, 0.8, 0.8, 0.8)
        local pvpRec = FW.FindPvPEnemyStats(e.key, e.snap and e.snap.guid)
        if pvpRec and ((pvpRec.kills or 0) > 0 or (pvpRec.deaths or 0) > 0) then
            GameTooltip:AddLine(string.format(L.TT_PVP_RECORD, FW.GetEnemyIconMarkup(false, 13), pvpRec.kills or 0, pvpRec.deaths or 0), 1, 1, 1)
        end
    end
    local tagRec = FW.FindTagRecord(e.key, e.snap and e.snap.guid)
    if tagRec then
        local cInfo = FW.GetTagColorInfo(tagRec.color)
        local tagStr = FW.FormatTagsInline(tagRec)
        if tagStr ~= "" then
            GameTooltip:AddLine(string.format(L.TT_TAGS_FMT, FW.GetTagIconMarkup(14), cInfo.hex, "[" .. tagStr .. "]"), 1, 1, 1, true)
        end
        if tagRec.note and tagRec.note ~= "" then
            GameTooltip:AddLine(string.format(L.TT_NOTE_FMT, tagRec.note), 0.9, 0.9, 0.9, true)
        end
    end
    GameTooltip:AddLine(L.RADAR_TT_RCLICK, 0.55, 0.55, 0.55)
    GameTooltip:Show()
end

local function CreateRadarFrame()
    local f = CreateFrame("Frame", "ForeverWatchRadarFrame", UIParent, "BackdropTemplate")
    f:SetSize(256, 38)
    if FW.settings.radarPoint then
        local p = FW.settings.radarPoint
        f:SetPoint(p[1], UIParent, p[2], p[3], p[4])
        if not tostring(p[1] or ""):match("^TOP") then
            C_Timer.After(0, function()
                NormalizeRadarTopAnchor(f)
                SyncRadarSecureButtons()
            end)
        end
    else
        f:SetPoint("TOPRIGHT", UIParent, "TOPRIGHT", -24, -220)
    end
    f:SetFrameStrata("MEDIUM")
    f:SetClampedToScreen(true)
    f:SetMovable(true)
    f:EnableMouse(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", function(self)
        if FW.settings and FW.settings.radarLocked then return end
        if InCombatLockdown and InCombatLockdown() then return end
        for i = 1, MAX_RADAR_ROWS do
            if radarSecureBtns[i] then radarSecureBtns[i]:Hide() end
        end
        self:StartMoving()
    end)
    f:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        NormalizeRadarTopAnchor(self)
        SyncRadarSecureButtons()
    end)

    f:SetBackdrop({
        bgFile = "Interface\\FrameGeneral\\UI-Background-Rock",
        edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
        tile = true, tileSize = 128, edgeSize = 14,
        insets = { left = 3, right = 3, top = 3, bottom = 3 },
    })
    f:SetBackdropColor(0.20, 0.19, 0.22, 0.90)
    f:SetBackdropBorderColor(0.75, 0.62, 0.30, 0.95)

    -- Header bar using Blizzard's modern Forever tracker header texture
    local header = CreateFrame("Frame", nil, f)
    header:SetHeight(28)
    header:SetPoint("TOPLEFT", f, "TOPLEFT", 3, -3)
    header:SetPoint("TOPRIGHT", f, "TOPRIGHT", -3, -3)
    f.header = header

    local headerBg = header:CreateTexture(nil, "BACKGROUND")
    headerBg:SetAllPoints()
    headerBg:SetAtlas("ui-damagemeters-header-bar", false)

    local headerIcon = header:CreateTexture(nil, "OVERLAY")
    headerIcon:SetSize(16, 16)
    headerIcon:SetPoint("LEFT", header, "LEFT", 8, 0)
    FW.ApplyIconToTexture(headerIcon, FW.ICONS.DANGER_SWORD)

    local headerTitle = header:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    headerTitle:SetPoint("LEFT", headerIcon, "RIGHT", 5, 0)
    headerTitle:SetText(string.format(L.RADAR_TITLE_SAFE, 0))
    f.headerTitle = headerTitle

    -- Collapse/Expand icon button (native Blizzard quest tracker button with hover glow)
    local btnMin = CreateFrame("Button", nil, header)
    btnMin:SetSize(18, 18)
    btnMin:SetPoint("RIGHT", header, "RIGHT", -6, 0)
    f.btnMin = btnMin

    local function UpdateCollapseButtonArt(btn)
        if FW.settings.radarCollapsed then
            btn:SetNormalAtlas("ui-questtrackerbutton-expand-all")
            btn:SetPushedAtlas("ui-questtrackerbutton-expand-all-pressed")
        else
            btn:SetNormalAtlas("ui-questtrackerbutton-collapse-all")
            btn:SetPushedAtlas("ui-questtrackerbutton-collapse-all-pressed")
        end
    end
    btnMin:SetHighlightAtlas("ui-questtrackerbutton-red-highlight", "ADD")
    UpdateCollapseButtonArt(btnMin)

    btnMin:SetScript("OnClick", function(self)
        if FW.settings and FW.settings.radarLocked then return end
        FW.settings.radarCollapsed = not FW.settings.radarCollapsed
        UpdateCollapseButtonArt(self)
        FW.RefreshRadar()
    end)
    btnMin:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_TOP")
        GameTooltip:SetText(FW.settings.radarCollapsed and L.RADAR_EXPAND_TT or L.RADAR_COLLAPSE_TT)
        GameTooltip:Show()
    end)
    btnMin:SetScript("OnLeave", function() GameTooltip:Hide() end)

    -- Settings Gear icon button (native Blizzard Forever HD gear with hover & pressed states)
    local btnMgr = CreateFrame("Button", nil, header)
    btnMgr:SetSize(22, 22)
    btnMgr:SetPoint("RIGHT", btnMin, "LEFT", -3, 0)
    f.btnMgr = btnMgr
    btnMgr.icon = btnMgr:CreateTexture(nil, "ARTWORK")
    btnMgr.icon:SetAllPoints()
    btnMgr.icon:SetAtlas("common-dropdown-a-button-settings-shadowless", false)

    btnMgr:SetScript("OnEnter", function(self)
        self.icon:SetAtlas("common-dropdown-a-button-settings-hover-shadowless", false)
        GameTooltip:SetOwner(self, "ANCHOR_TOP")
        GameTooltip:SetText(L.RADAR_SETTINGS_TT_TITLE, 1, 0.82, 0)
        GameTooltip:AddLine(L.RADAR_SETTINGS_TT_DESC, 0.85, 0.85, 0.85, true)
        GameTooltip:Show()
    end)
    btnMgr:SetScript("OnLeave", function(self)
        self.icon:SetAtlas("common-dropdown-a-button-settings-shadowless", false)
        GameTooltip:Hide()
    end)
    btnMgr:SetScript("OnMouseDown", function(self)
        self.icon:SetAtlas("common-dropdown-a-button-settings-pressed-shadowless", false)
    end)
    btnMgr:SetScript("OnMouseUp", function(self)
        if self:IsMouseOver() then
            self.icon:SetAtlas("common-dropdown-a-button-settings-hover-shadowless", false)
        else
            self.icon:SetAtlas("common-dropdown-a-button-settings-shadowless", false)
        end
    end)
    btnMgr:SetScript("OnClick", function()
        if FW.settings and FW.settings.radarLocked then return end
        if FW.ToggleManagerUI then FW.ToggleManagerUI() end
    end)

    -- Lock/Unlock button (distinct framed button: unpinned gray when unlocked, gold padlock when locked)
    -- When locked: panel becomes semi-transparent and ONLY this lock button stays interactive
    local btnLock = CreateFrame("Button", nil, header, "BackdropTemplate")
    btnLock:SetSize(20, 20)
    btnLock:SetPoint("RIGHT", btnMgr, "LEFT", -4, 0)
    btnLock:SetBackdrop({
        bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background-Dark",
        edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
        edgeSize = 8,
        insets = { left = 2, right = 2, top = 2, bottom = 2 },
    })
    btnLock.icon = btnLock:CreateTexture(nil, "ARTWORK")
    btnLock.icon:SetSize(13, 13)
    btnLock.icon:SetPoint("CENTER", btnLock, "CENTER", 0, 0)
    btnLock:SetHighlightAtlas("ui-questtrackerbutton-red-highlight", "ADD")
    f.btnLock = btnLock

    btnLock:SetScript("OnClick", function()
        FW.settings.radarLocked = not FW.settings.radarLocked
        FW.ApplyRadarLockState()
        if FW.RefreshManagerUI then FW.RefreshManagerUI() end
        FW.Print(string.format(L.CMD_LOCK_TOGGLED, FW.settings.radarLocked and ("|cffFFD100" .. L.LOCKED .. "|r") or ("|cff4CFF6B" .. L.UNLOCKED .. "|r")))
    end)
    btnLock:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_TOP")
        if FW.settings.radarLocked then
            GameTooltip:SetText(L.RADAR_UNLOCK_TT_TITLE, 1, 0.82, 0)
            GameTooltip:AddLine(L.RADAR_UNLOCK_TT_DESC, 0.85, 0.85, 0.85, true)
        else
            GameTooltip:SetText(L.RADAR_LOCK_TT_TITLE, 1, 0.82, 0)
            GameTooltip:AddLine(L.RADAR_LOCK_TT_DESC, 0.85, 0.85, 0.85, true)
        end
        GameTooltip:Show()
    end)
    btnLock:SetScript("OnLeave", function() GameTooltip:Hide() end)

    -- Empty state text
    local emptyText = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    emptyText:SetPoint("TOP", header, "BOTTOM", 0, -9)
    emptyText:SetText(L.RADAR_EMPTY)
    f.emptyText = emptyText

    -- Overflow footer text when > MAX_RADAR_ROWS enemies are nearby
    local moreText = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    moreText:SetPoint("BOTTOM", f, "BOTTOM", 0, 5)
    moreText:Hide()
    f.moreText = moreText

    -- Pre-create non-secure visual row buttons (so rows can Show/Hide/resize freely even during combat!)
    -- Plus sibling SecureActionButton overlays parented to UIParent for right-click targeting
    for i = 1, MAX_RADAR_ROWS do
        local row = CreateFrame("Button", "ForeverWatchRadarRow" .. i, f, "BackdropTemplate")
        row:SetHeight(22)
        row:SetPoint("TOPLEFT", header, "BOTTOMLEFT", 2, -4 - (i - 1) * 23)
        row:SetPoint("TOPRIGHT", header, "BOTTOMRIGHT", -2, -4 - (i - 1) * 23)
        row:SetBackdrop({ bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background-Dark" })
        row:SetBackdropColor(0.12, 0.12, 0.15, 0.72)
        row:EnableMouse(true)
        row:RegisterForClicks("LeftButtonUp", "RightButtonUp")

        local hl = row:CreateTexture(nil, "ARTWORK")
        hl:SetAllPoints()
        hl:SetTexture("Interface\\QuestFrame\\UI-QuestLogTitleHighlight")
        hl:SetBlendMode("ADD")
        hl:SetAlpha(0.45)
        hl:Hide()
        row.hl = hl

        local icon = row:CreateTexture(nil, "OVERLAY")
        icon:SetSize(14, 14)
        icon:SetPoint("LEFT", row, "LEFT", 5, 0)
        row.icon = icon

        local statusText = row:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        statusText:SetPoint("RIGHT", row, "RIGHT", -6, 0)
        statusText:SetJustifyH("RIGHT")
        row.statusText = statusText

        local nameText = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        nameText:SetPoint("LEFT", icon, "RIGHT", 5, 0)
        nameText:SetPoint("RIGHT", statusText, "LEFT", -6, 0)
        nameText:SetJustifyH("LEFT")
        nameText:SetWordWrap(false)
        row.nameText = nameText

        row:SetScript("OnEnter", function(self)
            if self.hl then self.hl:Show() end
            ShowRadarRowTooltip(self, self.entry)
        end)
        row:SetScript("OnLeave", function(self)
            if self.hl then self.hl:Hide() end
            GameTooltip:Hide()
        end)
        row:SetScript("OnClick", function(self, button)
            if button == "LeftButton" and self.entry and not (FW.settings and FW.settings.radarLocked) then
                OpenRadarRowMenu(self, self.entry)
            end
        end)

        row:Hide()
        radarRows[i] = row

        -- Sibling SecureActionButtonTemplate overlay parented to UIParent (keeps radarFrame 100% combat-resizable)
        local sbtn = CreateFrame("Button", "ForeverWatchRadarClick" .. i, UIParent, "SecureActionButtonTemplate")
        sbtn:SetSize(246, 22)
        sbtn:SetFrameStrata("MEDIUM")
        sbtn:SetFrameLevel((f:GetFrameLevel() or 1) + 12)
        sbtn:RegisterForClicks("LeftButtonUp", "RightButtonUp")
        sbtn:SetAttribute("useOnKeyDown", false)
        sbtn:SetAttribute("type2", "macro")
        sbtn:SetAttribute("macrotext2", "")
        sbtn.visualRow = row
        sbtn:SetScript("OnEnter", function(self)
            local r = self.visualRow
            if r and r:IsShown() and r.entry then
                if r.hl then r.hl:Show() end
                ShowRadarRowTooltip(self, r.entry)
            end
        end)
        sbtn:SetScript("OnLeave", function(self)
            local r = self.visualRow
            if r and r.hl then r.hl:Hide() end
            GameTooltip:Hide()
        end)
        sbtn:SetScript("PostClick", function(self, button)
            local r = self.visualRow
            if button == "LeftButton" and r and r.entry and not (FW.settings and FW.settings.radarLocked) then
                OpenRadarRowMenu(r, r.entry)
            end
        end)
        sbtn:Hide()
        radarSecureBtns[i] = sbtn
    end

    return f
end

local function UpdateRadarRowVisuals(row, e)
    local lvlStr = (e.level and e.level > 0) and ("|cffAAAAAA" .. e.level .. "|r ") or ""
    row.nameText:SetText(lvlStr .. FW.ColorizeName(FW.GetDisplayName(e.key), e.class))
    if e.rec then
        if e.rec.isNemesis then
            FW.ApplyIconToTexture(row.icon, FW.ICONS.NEMESIS)
            row.icon:SetVertexColor(1, 0.65, 1, 1)
            row:SetBackdropColor(0.28, 0.08, 0.30, 0.85)
            row.statusText:SetText("|cffE040FB" .. L.NEMESIS .. "|r")
        else
            local tier = FW.GetDangerTier(e.rec)
            FW.ApplyIconToTexture(row.icon, FW.ICONS.DANGER_SWORD)
            row.icon:SetVertexColor(1, 0.85, 0.70, 1)
            row:SetBackdropColor(0.28, 0.11, 0.08, 0.85)
            row.statusText:SetText(string.format("|cff%sLv.%d|r", tier.hex, tier.level))
        end
    else
        FW.ApplyIconToTexture(row.icon, FW.ICONS.DANGER_SWORD)
        row.icon:SetVertexColor(0.75, 0.75, 0.75, 0.85)
        row:SetBackdropColor(0.12, 0.12, 0.15, 0.72)
        row.statusText:SetText(L.RADAR_HOSTILE)
    end
end

function FW.ApplyRadarLockState()
    if not radarFrame then return end
    local locked = FW.settings and FW.settings.radarLocked == true

    local lockedAlpha = FW.settings and FW.settings.radarLockedAlpha or 0.55
    if lockedAlpha < 0.2 then lockedAlpha = 0.2 elseif lockedAlpha > 1.0 then lockedAlpha = 1.0 end

    radarFrame:SetAlpha(locked and lockedAlpha or 1.0)
    radarFrame:SetMovable(not locked)
    radarFrame:EnableMouse(not locked)

    for i = 1, MAX_RADAR_ROWS do
        if radarRows[i] then
            radarRows[i]:EnableMouse(true)
        end
    end

    -- When locked, hide/disable Gear & Collapse; keep Lock button and row targeting active
    if radarFrame.btnMgr then
        radarFrame.btnMgr:EnableMouse(not locked)
        radarFrame.btnMgr:SetShown(not locked)
    end
    if radarFrame.btnMin then
        radarFrame.btnMin:EnableMouse(not locked)
        radarFrame.btnMin:SetShown(not locked)
    end

    if radarFrame.btnLock and radarFrame.btnLock.icon then
        local btn = radarFrame.btnLock
        local ico = btn.icon
        btn:ClearAllPoints()
        if locked then
            btn:SetPoint("RIGHT", radarFrame.header, "RIGHT", -6, 0)
            btn:SetBackdropColor(0.42, 0.14, 0.08, 0.95)
            btn:SetBackdropBorderColor(1.0, 0.78, 0.18, 1.0)
            ico:SetAtlas("QuestSharing-Padlock", false)
            ico:SetDesaturated(false)
            ico:SetVertexColor(1.0, 0.88, 0.30, 1.0)
        else
            btn:SetPoint("RIGHT", radarFrame.btnMgr, "LEFT", -4, 0)
            btn:SetBackdropColor(0.14, 0.14, 0.18, 0.90)
            btn:SetBackdropBorderColor(0.58, 0.58, 0.65, 0.90)
            ico:SetAtlas("friends-icon-pinned-dis", false)
            ico:SetDesaturated(false)
            ico:SetVertexColor(0.85, 0.88, 0.92, 0.95)
        end
    end
end

function FW.ScheduleRadarRefresh()
    if not radarFrame or not FW.settings or not FW.settings.enableRadar or FW.IsRadarSuppressed() then return end
    local now = GetTime()
    if (now - lastRadarRefresh) >= 0.25 then
        FW.RefreshRadar()
        return
    end
    if not radarRefreshPending then
        radarRefreshPending = true
        C_Timer.After(0.25, function()
            radarRefreshPending = false
            FW.RefreshRadar()
        end)
    end
end

function FW.RefreshRadar()
    if not radarFrame then return end
    lastRadarRefresh = GetTime()
    FW.ApplyRadarLockState()

    local suppressed = FW.IsRadarSuppressed()
    if suppressed then
        wipe(liveEnemies)
        wipe(friendlyState)
        wipe(enemyCombatState)
        wipe(recentAttackers)
        ClearAllAlertBanners()
    end
    local shouldShowRadar = FW.settings.enableRadar and not suppressed
    local inCombat = InCombatLockdown and InCombatLockdown()
    if not shouldShowRadar then
        radarFrame:Hide()
        SyncRadarSecureButtons()
        return
    end
    radarFrame:Show()

    local list = {}
    local byKey = {}
    local dangerCount = 0
    local nemesisCount = 0
    local isBgRadarOnly = FW.IsPvPInstanceRadarOnly()
    for key, snap in pairs(liveEnemies) do
        local rec = FW.FindEnemyRecord(key, snap.guid, snap.realm)
        if rec or FW.settings.radarShowNormalEnemy or isBgRadarOnly then
            if rec then
                dangerCount = dangerCount + 1
                if rec.isNemesis then nemesisCount = nemesisCount + 1 end
            end
            local score = 0
            if rec then
                score = (rec.isNemesis and 1000 or 0) + (FW.GetDangerTier(rec).level * 100) + (rec.kills or 0)
            elseif snap.discoveredDirect then
                score = 10
            end
            local item = {
                key = key,
                class = snap.class or (rec and rec.class),
                level = snap.level or (rec and rec.level) or 0,
                snap = snap,
                rec = rec,
                score = score,
            }
            list[#list + 1] = item
            byKey[key] = item
        end
    end

    table.sort(list, function(a, b)
        if a.score ~= b.score then return a.score > b.score end
        return (a.snap.lastSeen or 0) > (b.snap.lastSeen or 0)
    end)

    if nemesisCount > 0 then
        radarFrame.headerTitle:SetText(string.format(L.RADAR_TITLE_NEMESIS, dangerCount, nemesisCount))
        radarFrame:SetBackdropBorderColor(0.90, 0.25, 0.95, 1)
    elseif dangerCount > 0 then
        radarFrame.headerTitle:SetText(string.format(L.RADAR_TITLE_DANGER, dangerCount))
        radarFrame:SetBackdropBorderColor(0.95, 0.25, 0.20, 1)
    else
        radarFrame.headerTitle:SetText(string.format(L.RADAR_TITLE_SAFE, #list))
        radarFrame:SetBackdropBorderColor(0.75, 0.62, 0.30, 0.95)
    end

    if FW.settings.radarCollapsed then
        radarFrame.emptyText:Hide()
        radarFrame.moreText:Hide()
        for i = 1, MAX_RADAR_ROWS do
            radarRows[i].entry = nil
            radarRows[i]:Hide()
        end
        radarFrame:SetHeight(35)
        SyncRadarSecureButtons()
        return
    end

    -- During combat lockdown, keep pre-bound secure button enemies pinned to their slots so right-click targeting stays accurate,
    -- while immediately displaying newly discovered enemies in the remaining slots and expanding the radar frame downward in real time!
    local displayList = list
    if inCombat then
        pendingRadarCombatRefresh = true
        local pinned = {}
        local usedKeys = {}
        for i = 1, MAX_RADAR_ROWS do
            local sbtn = radarSecureBtns[i]
            local bKey = sbtn and sbtn:IsShown() and sbtn.boundKey or nil
            if bKey and byKey[bKey] then
                pinned[i] = byKey[bKey]
                usedKeys[bKey] = true
            end
        end
        if next(usedKeys) then
            displayList = {}
            local extras = {}
            for _, item in ipairs(list) do
                if not usedKeys[item.key] then
                    extras[#extras + 1] = item
                end
            end
            local extraIdx = 1
            for i = 1, MAX_RADAR_ROWS do
                if pinned[i] then
                    displayList[i] = pinned[i]
                elseif extras[extraIdx] then
                    displayList[i] = extras[extraIdx]
                    extraIdx = extraIdx + 1
                end
            end
        end
    end

    local shown = 0
    for i = 1, MAX_RADAR_ROWS do
        if displayList[i] then
            shown = i
        end
    end

    if shown == 0 then
        radarFrame.emptyText:Show()
        radarFrame.moreText:Hide()
        for i = 1, MAX_RADAR_ROWS do
            radarRows[i].entry = nil
            radarRows[i]:Hide()
        end
        radarFrame:SetHeight(60)
        SyncRadarSecureButtons()
        return
    end

    radarFrame.emptyText:Hide()
    for i = 1, MAX_RADAR_ROWS do
        local row = radarRows[i]
        local e = displayList[i]
        if e then
            row.entry = e
            UpdateRadarRowVisuals(row, e)
            row:Show()
        else
            row.entry = nil
            row:Hide()
        end
    end

    local extra = math.max(0, #list - shown)
    if extra > 0 then
        radarFrame.moreText:SetText(string.format(L.RADAR_MORE, extra))
        radarFrame.moreText:Show()
        radarFrame:SetHeight(38 + shown * 23 + 22)
    else
        radarFrame.moreText:Hide()
        radarFrame:SetHeight(38 + shown * 23 + 6)
    end

    SyncRadarSecureButtons()
end

local function ResolveEnemySnapshotByGUID(guid)
    if not guid or not FW.CanAccess(guid) or type(guid) ~= "string" then return nil end
    if not guid:match("^Player%-") or IsKnownFriendlyGUID(guid) then return nil end

    for _, snap in pairs(liveEnemies) do
        if snap.guid == guid then return snap end
    end
    for _, st in pairs(enemyCombatState) do
        if st.snapshot and st.snapshot.guid == guid then return st.snapshot end
    end
    local rec = FW.FindEnemyRecord(nil, guid)
    if rec then
        return {
            key = rec.key,
            name = rec.name or FW.GetShortName(rec.key),
            realm = rec.realm or FW.GetMyRealm(),
            guid = guid,
            class = rec.class,
            level = rec.level or 0,
            zone = GetZoneTextSafe(),
        }
    end
    if GetPlayerInfoByGUID then
        local ok, _, cls, _, _, _, nameOut, realmOut = pcall(GetPlayerInfoByGUID, guid)
        if ok and FW.CanAccess(nameOut) and type(nameOut) == "string" and nameOut ~= "" then
            local key, short, realm = FW.NormalizePlayerKey(nameOut, FW.CanAccess(realmOut) and realmOut or nil)
            if key and not FW.IsPlayerSelf(nil, key, guid) then
                return {
                    key = key,
                    name = short,
                    realm = realm,
                    guid = guid,
                    class = FW.CanAccess(cls) and cls or nil,
                    level = 0,
                    zone = GetZoneTextSafe(),
                }
            end
        end
    end
    return nil
end

local function FindTrackedEnemyByName(rawName, requireRecentEngage)
    if not rawName or not FW.CanAccess(rawName) or type(rawName) ~= "string" then return nil end
    local clean = FW.Trim(rawName:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""))
    if clean == "" then return nil end
    local key, short = FW.NormalizePlayerKey(clean)
    local hyphenKey = clean:find("%s") and FW.NormalizePlayerKey(clean:gsub("%s+", "-")) or nil
    local now = GetTime()

    for _, st in pairs(enemyCombatState) do
        local snap = st.snapshot
        if snap and MatchEnemyInSnapshot(snap, key, hyphenKey, clean, short, nil) then
            if not requireRecentEngage or (st.lastEngagedByMe and (now - st.lastEngagedByMe) <= 15) then
                return snap
            end
        end
    end
    if not requireRecentEngage then
        for _, snap in pairs(liveEnemies) do
            if MatchEnemyInSnapshot(snap, key, hyphenKey, clean, short, nil) then
                return snap
            end
        end
        local rec = FW.FindEnemyRecord(clean)
        if rec then
            return {
                key = rec.key,
                name = rec.name or FW.GetShortName(rec.key),
                realm = rec.realm or FW.GetMyRealm(),
                guid = rec.guid,
                class = rec.class,
                level = rec.level or 0,
                zone = GetZoneTextSafe(),
            }
        end
    end
    return nil
end

-- ============================================================
-- Event Registration & Init
-- ============================================================

function FW.InitDangerMonitor()
    for i = 1, MAX_ALERT_SLOTS do
        alertBanners[i] = CreateAlertBannerSlot(i)
    end
    alertOverflowBar = CreateAlertOverflowBar()
    radarFrame = CreateRadarFrame()
    FW.RefreshRadar()

    local evFrame = CreateFrame("Frame")
    evFrame:RegisterEvent("NAME_PLATE_UNIT_ADDED")
    evFrame:RegisterEvent("NAME_PLATE_UNIT_REMOVED")
    evFrame:RegisterEvent("PLAYER_TARGET_CHANGED")
    evFrame:RegisterEvent("PLAYER_FOCUS_CHANGED")
    evFrame:RegisterEvent("UPDATE_MOUSEOVER_UNIT")
    evFrame:RegisterEvent("UNIT_TARGET")
    evFrame:RegisterEvent("UNIT_HEALTH")
    evFrame:RegisterEvent("UNIT_FLAGS")
    evFrame:RegisterEvent("UNIT_COMBAT")
    evFrame:RegisterEvent("UNIT_SPELLCAST_START")
    evFrame:RegisterEvent("UNIT_SPELLCAST_CHANNEL_START")
    evFrame:RegisterEvent("UNIT_SPELLCAST_SUCCEEDED")
    evFrame:RegisterEvent("PLAYER_REGEN_DISABLED")
    evFrame:RegisterEvent("PLAYER_REGEN_ENABLED")
    evFrame:RegisterEvent("PLAYER_DEAD")
    evFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
    evFrame:RegisterEvent("ZONE_CHANGED_NEW_AREA")
    pcall(evFrame.RegisterEvent, evFrame, "DUEL_INBOUNDS")
    pcall(evFrame.RegisterEvent, evFrame, "DUEL_FINISHED")
    pcall(evFrame.RegisterEvent, evFrame, "PARTY_KILL")
    pcall(evFrame.RegisterEvent, evFrame, "UNIT_DIED")
    pcall(evFrame.RegisterEvent, evFrame, "CHAT_MSG_COMBAT_HOSTILE_DEATH")
    pcall(evFrame.RegisterEvent, evFrame, "CHAT_MSG_COMBAT_HONOR_GAIN")

    evFrame:SetScript("OnEvent", function(self, event, arg1, arg2)
        if event == "PLAYER_REGEN_ENABLED" then
            if pendingBannerClickSync then
                SyncAlertClickButtons()
            end
            if pendingRadarCombatRefresh then
                pendingRadarCombatRefresh = false
                FW.RefreshRadar()
            end
            return
        end

        if event == "DUEL_INBOUNDS" then
            FW.inDuel = true
            if FW.myKey then recentAttackers[FW.myKey] = nil end
            return
        elseif event == "DUEL_FINISHED" then
            FW.inDuel = false
            return
        end

        if event == "PLAYER_ENTERING_WORLD" or event == "ZONE_CHANGED_NEW_AREA" then
            FW.inDuel = false
            wipe(liveEnemies)
            wipe(friendlyState)
            wipe(enemyCombatState)
            wipe(recentAttackers)
            if FW.IsRadarSuppressed() or FW.IsPvPInstanceRadarOnly() then
                ClearAllAlertBanners()
            end
            FW.RefreshRadar()
            return
        end

        if not FW.IsRadarScanActive() then return end

        if event == "NAME_PLATE_UNIT_ADDED" then
            if ScanUnitAndTarget(arg1) then
                FW.ScheduleRadarRefresh()
            end
            return

        elseif event == "PLAYER_TARGET_CHANGED" then
            if ScanUnitAndTarget("target") then
                FW.ScheduleRadarRefresh()
            end
            return

        elseif event == "PLAYER_FOCUS_CHANGED" then
            if ScanUnitAndTarget("focus") then
                FW.ScheduleRadarRefresh()
            end
            return

        elseif event == "UPDATE_MOUSEOVER_UNIT" then
            if ScanUnitAndTarget("mouseover") then
                FW.ScheduleRadarRefresh()
            end
            return
        end

        if not FW.IsMonitorActive() then return end

        if event == "UNIT_TARGET" or event == "UNIT_HEALTH" or event == "UNIT_FLAGS" then
            if arg1 then
                ScanUnitAndTarget(arg1)
            end

        elseif event == "UNIT_SPELLCAST_START" or event == "UNIT_SPELLCAST_CHANNEL_START" or event == "UNIT_SPELLCAST_SUCCEEDED" then
            if arg1 == "player" then
                if IsEnemyPlayerUnit("target") and not IsEnemyDeadSafe("target") then
                    local snap = InspectEnemyUnit("target")
                    if snap then
                        MarkEnemyEngagedByMe(snap)
                    end
                end
            elseif (event == "UNIT_SPELLCAST_START" or event == "UNIT_SPELLCAST_CHANNEL_START") and arg1 and IsEnemyPlayerUnit(arg1) then
                local snap = InspectEnemyUnit(arg1)
                if snap and snap.inCombat then
                    local tUnit = arg1 .. "target"
                    if IsFriendlyPlayerUnit(tUnit)
                        and not IsUnitDeadSafe(tUnit)
                        and FW.SafeBool(FW.SafeUnitCall(UnitAffectingCombat, tUnit))
                    then
                        local tInfo = FW.GetUnitIdentity(tUnit)
                        if tInfo then
                            NoteRecentAttacker(tInfo.key, tInfo.name, snap, "spellcast")
                        end
                    end
                end
            end

        elseif event == "UNIT_COMBAT" then
            -- arg1 = unit, arg2 = action ("WOUND", "HEAL", "DODGE", etc.)
            if arg1 and FW.CanAccess(arg2) and arg2 == "WOUND" then
                if IsFriendlyPlayerUnit(arg1) and FW.SafeBool(FW.SafeUnitCall(UnitAffectingCombat, arg1)) then
                    local fInfo = InspectFriendlyUnit(arg1)
                    if fInfo then
                        if FW.IsPlayerSelf(arg1, fInfo) then
                            ScanUnitAndTarget("target")
                        end
                        local now = GetTime()
                        for _, snap in pairs(liveEnemies) do
                            if (now - snap.lastSeen) <= 4 and snap.inCombat and snap.targetKey == fInfo.key then
                                NoteRecentAttacker(fInfo.key, fInfo.name, snap, "wound")
                            end
                        end
                    end
                elseif IsEnemyPlayerUnit(arg1) then
                    local snap = InspectEnemyUnit(arg1)
                    if snap then
                        local playerInCombat = FW.SafeBool(FW.SafeUnitCall(UnitAffectingCombat, "player"))
                        local isMyTarget = FW.SafeBool(FW.SafeUnitCall(UnitIsUnit, arg1, "target"))
                        local isMyFocus = FW.SafeBool(FW.SafeUnitCall(UnitIsUnit, arg1, "focus"))
                        if playerInCombat and (isMyTarget or isMyFocus or (FW.myKey and snap.targetKey == FW.myKey)) then
                            MarkEnemyEngagedByMe(snap)
                        end
                    end
                end
            end

        elseif event == "PARTY_KILL" then
            -- arg1 = attackerGUID, arg2 = targetGUID
            local targetGuid = FW.CanAccess(arg2) and arg2 or nil
            if targetGuid then
                local snap = ResolveEnemySnapshotByGUID(targetGuid)
                if snap then
                    local attackerIsMe = FW.CanAccess(arg1) and FW.IsPlayerSelf(nil, nil, arg1)
                    local st = enemyCombatState[snap.key]
                    local engagedRecently = st and st.lastEngagedByMe and (GetTime() - st.lastEngagedByMe) <= 15
                    if attackerIsMe or engagedRecently then
                        CreditEnemyKill(snap)
                    end
                end
            end

        elseif event == "UNIT_DIED" then
            local destGuid = FW.CanAccess(arg1) and arg1 or nil
            if destGuid and type(destGuid) == "string" and destGuid:match("^Player%-") and not IsKnownFriendlyGUID(destGuid) then
                local now = GetTime()
                for _, st in pairs(enemyCombatState) do
                    if st.snapshot and st.snapshot.guid == destGuid and st.lastEngagedByMe and (now - st.lastEngagedByMe) <= 15 then
                        CreditEnemyKill(st.snapshot)
                        break
                    end
                end
            end

        elseif event == "CHAT_MSG_COMBAT_HOSTILE_DEATH" then
            if FW.CanAccess(arg1) and type(arg1) == "string" then
                local slainName = selfKillPattern and arg1:match(selfKillPattern)
                if slainName and slainName ~= "" then
                    local snap = FindTrackedEnemyByName(slainName, false)
                    if snap then
                        CreditEnemyKill(snap)
                    end
                elseif unitDiesPattern then
                    local diedName = arg1:match(unitDiesPattern)
                    if diedName and diedName ~= "" then
                        local snap = FindTrackedEnemyByName(diedName, true)
                        if snap then
                            CreditEnemyKill(snap)
                        end
                    end
                end
            end

        elseif event == "CHAT_MSG_COMBAT_HONOR_GAIN" then
            if FW.CanAccess(arg1) and type(arg1) == "string" then
                local now = GetTime()
                for _, st in pairs(enemyCombatState) do
                    local snap = st.snapshot
                    if snap and snap.name and snap.name ~= "" and st.lastEngagedByMe and (now - st.lastEngagedByMe) <= 15 then
                        if arg1:find(snap.name, 1, true) then
                            -- Honor is never awarded for Feign Death: record immediately,
                            -- releasing a held hunter kill if there is one.
                            local ok, done = pcall(HunterGuardConfirm, snap.key)
                            if not (ok and done) then
                                CreditEnemyKill(snap, true)
                            end
                            break
                        end
                    end
                end
            end

        elseif event == "PLAYER_REGEN_DISABLED" then
            FW.EnsureMyIdentity()
            ScanAllNearbyUnits()
            if FW.myKey then
                local now = GetTime()
                for _, snap in pairs(liveEnemies) do
                    local targetingNow = (now - snap.lastSeen) <= 1.5 and snap.inCombat and snap.targetKey == FW.myKey
                    local targetedRecently = snap.lastTargetedMe and (now - snap.lastTargetedMe) <= 3
                    if targetingNow then
                        NoteRecentAttacker(FW.myKey, FW.myShortName, snap, "engage_me")
                        MarkEnemyEngagedByMe(snap, now)
                    elseif targetedRecently then
                        MarkEnemyEngagedByMe(snap, now)
                    end
                end
            end

        elseif event == "PLAYER_DEAD" then
            HandlePlayerDeath(0)
        end
    end)

    -- Lightweight continuous scanner (every 0.4s)
    C_Timer.NewTicker(0.4, ScanAllNearbyUnits)
end
