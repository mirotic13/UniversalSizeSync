-- ============================================================================
-- UniversalSizeSync - Size Sync Addon for World of Warcraft
-- Based on FrameAnchor UI Builder structure (Ace3 + Picker + Creation Frame)
-- ============================================================================

local AddonName = "UniversalSizeSync"

local _G = _G
local pairs = pairs
local ipairs = ipairs
local type = type
local wipe = wipe
local tinsert = table.insert
local abs = math.abs
local format = string.format
local pcall = pcall

-- WoW API locals
local CreateFrame = CreateFrame
local InCombatLockdown = InCombatLockdown
local IsControlKeyDown = IsControlKeyDown
local GetMouseFoci = GetMouseFoci
local GetMouseFocus = GetMouseFocus
local UnitName = UnitName
local GetRealmName = GetRealmName
local ReloadUI = ReloadUI
local StaticPopup_Show = StaticPopup_Show
local hooksecurefunc = hooksecurefunc
local SetOverrideBindingClick = SetOverrideBindingClick
local GetCursorPosition = GetCursorPosition
local ClearOverrideBindings = ClearOverrideBindings
local C_Timer = C_Timer
local GetTime = GetTime
local EnumerateFrames = EnumerateFrames

local UIParent = UIParent
local WorldFrame = WorldFrame

-- ============================================================================
-- LIBRARY INITIALIZATION
-- ============================================================================
local LibStub = _G.LibStub
if not LibStub then
    error("UniversalSizeSync requires LibStub. Please ensure it is installed.")
end

local function SafeGetLib(name, silent)
    local lib = LibStub(name, silent)
    if not lib and not silent then
        error(format("UniversalSizeSync requires %s. Please ensure it is installed.", name))
    end
    return lib
end

local AceAddon = SafeGetLib("AceAddon-3.0")
local USS = AceAddon:NewAddon(AddonName, "AceConsole-3.0", "AceSerializer-3.0")
local AC  = SafeGetLib("AceConfig-3.0")
local ACD = SafeGetLib("AceConfigDialog-3.0")
local ACR = SafeGetLib("AceConfigRegistry-3.0")
local LD  = SafeGetLib("LibDeflate", true) -- opcional (si quieres export/import)
local AceDBOptions = SafeGetLib("AceDBOptions-3.0", true) -- opcional

-- ============================================================================
-- CONSTANTS
-- ============================================================================
local ICON_EXPAND   = "|TInterface\\Buttons\\UI-PlusButton-Up:16|t "
local ICON_COLLAPSE = "|TInterface\\Buttons\\UI-MinusButton-Up:16|t "

local PICKER_UPDATE_INTERVAL = 0.05 -- 20fps
local SIZE_TOLERANCE = 0.5          -- para no spamear SetWidth/SetHeight
local APPLY_DEBOUNCE_TIME = 0.1

-- ============================================================================
-- INITIALIZATION
-- ============================================================================
function USS:OnInitialize()
    self.state = {
        creationFrame = nil,
        creationFrameSubmitted = false,

        pickerActive = false,
        pickerSource = nil,
        currentCallback = nil,
        visualLayerIndex = 1,
        selectedFrame = nil,
        manualSelection = nil,
        exportString = "",

        expandedStates = {},
        validFrames = {},
        ctrlLock = false,
    }

    self.cachedOptions = nil
    self.optionsDirty = true

    self.navButtons = nil
    self.highlighter = nil
    self.hud = nil
    self.eventFrame = nil
    self.applyTimer = nil

    -- Mapa parentName -> { childName=true, ... }
    self.parentToChildren = {}
    self.parentHooked = {}

    local defaults = {
        global = {},
        profile = {
            links = {}
        }
    }

    -- Igual que FrameAnchor: perfil por personaje (práctico para “por PJ”)
    local charProfile = UnitName("player") .. " - " .. GetRealmName()
    self.db = LibStub("AceDB-3.0"):New("UniversalSizeSyncDB", defaults, charProfile)

    if not StaticPopupDialogs["UNIVERSALSIZESYNC_RELOAD_CONFIRM"] then
        StaticPopupDialogs["UNIVERSALSIZESYNC_RELOAD_CONFIRM"] = {
            text = "|cff00ff00[UniversalSizeSync]|r\n\nLink deleted.\n\nA UI Reload may be required if the target frame was protected or heavily managed.\n\nReload now?",
            button1 = "Reload UI",
            button2 = "Later",
            OnAccept = function() ReloadUI() end,
            timeout = 0,
            whileDead = true,
            hideOnEscape = true,
            preferredIndex = 3,
        }
    end

    AC:RegisterOptionsTable(AddonName, function() return self:GetOptions() end)

    -- 1) Parent primero
    self.optionsFrame = ACD:AddToBlizOptions(AddonName, AddonName)

    -- 2) Profiles después, con parent como STRING (no frame)
    if AceDBOptions then
        local profiles = AceDBOptions:GetOptionsTable(self.db)
        AC:RegisterOptionsTable(AddonName .. "_Profiles", profiles)
        self.profilesFrame = ACD:AddToBlizOptions(AddonName .. "_Profiles", "Profiles", AddonName)
    end

    self:RegisterChatCommand("uss", "OnSlashCommand")
    self:RegisterChatCommand("universalsizesync", "OnSlashCommand")

    self.db.RegisterCallback(self, "OnProfileChanged", "RefreshConfig")
    self.db.RegisterCallback(self, "OnProfileCopied", "RefreshConfig")
    self.db.RegisterCallback(self, "OnProfileReset", "RefreshConfig")
end

function USS:OnEnable()
    if not self.eventFrame then
        self.eventFrame = CreateFrame("Frame")
        self.eventFrame:SetScript("OnEvent", function(_, event)
            if event == "PLAYER_ENTERING_WORLD" then
                USS:OnWorldLoad()
            elseif event == "PLAYER_REGEN_ENABLED" then
                -- Al salir de combate, reintenta por si había targets protegidos
                USS:ApplyAllSyncs()
            end
        end)
    end
    self.eventFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
    self.eventFrame:RegisterEvent("PLAYER_REGEN_ENABLED")
end

function USS:OnDisable()
    if self.eventFrame then
        self.eventFrame:UnregisterAllEvents()
    end
    if self.applyTimer then
        self.applyTimer:Cancel()
        self.applyTimer = nil
    end
end

function USS:OnWorldLoad()
    -- Igual que FrameAnchor: reintenta varias veces por frames que aparecen tarde
    local attempt = 0
    local function TryApply()
        attempt = attempt + 1
        USS:ApplyAllSyncs()

        if attempt < 4 then
            local delay = (attempt == 1) and 1 or (attempt == 2) and 2 or 4
            C_Timer.After(delay, TryApply)
        end
    end
    TryApply()
end

function USS:RefreshConfig()
    self:InvalidateOptions()
    self:ApplyAllSyncs()
end

function USS:OnSlashCommand()
    if InCombatLockdown() then
        self:Print("|cffff0000Cannot open settings during combat.|r")
        return
    end
    ACD:Open(AddonName)
end

-- ============================================================================
-- OPTIONS CACHE MANAGEMENT
-- ============================================================================
function USS:InvalidateOptions()
    self.optionsDirty = true
    ACR:NotifyChange(AddonName)
end

-- ============================================================================
-- APPLY ENGINE (SIZE SYNC)
-- ============================================================================
function USS:ScheduleApplySyncs()
    if self.applyTimer then
        self.applyTimer:Cancel()
    end
    self.applyTimer = C_Timer.NewTimer(APPLY_DEBOUNCE_TIME, function()
        USS:ApplyAllSyncs()
        USS.applyTimer = nil
    end)
end


local function CaptureOriginalSize(child, which, force)
    if not child then return end
    if (which == "width" or which == "both") and child.GetWidth then
        if force or child.uss_origW == nil then
            child.uss_origW = child:GetWidth()
        end
    end
    if (which == "height" or which == "both") and child.GetHeight then
        if force or child.uss_origH == nil then
            child.uss_origH = child:GetHeight()
        end
    end
end

function USS:RestoreChild(childName, which)
    local child = _G[childName]
    if not child then return end

    if (which == "width" or which == "both") and child.SetWidth and child.uss_origW ~= nil then
        pcall(function() child:SetWidth(child.uss_origW) end)
        child.uss_lastW = nil
    end

    if (which == "height" or which == "both") and child.SetHeight and child.uss_origH ~= nil then
        pcall(function() child:SetHeight(child.uss_origH) end)
        child.uss_lastH = nil
    end
end

local function IsProtectedAndLocked(frame)
    if not frame then return false end
    if not frame.IsProtected then return false end
    if not frame:IsProtected() then return false end
    -- En combate, protected -> no tocar
    return InCombatLockdown()
end

function USS:RebuildParentMap()
    wipe(self.parentToChildren)
    for childName, data in pairs(self.db.profile.links) do
        if data and data.parent and data.enabled ~= false then
            local p = data.parent
            if not self.parentToChildren[p] then
                self.parentToChildren[p] = {}
            end
            self.parentToChildren[p][childName] = true
        end
    end
end

function USS:EnsureParentHook(parentName)
    if self.parentHooked[parentName] then return end

    local parent = _G[parentName]
    if not parent or not parent.HookScript then return end

    parent:HookScript("OnSizeChanged", function()
        USS:ApplyChildrenOfParent(parentName)
    end)

    self.parentHooked[parentName] = true
end

function USS:ApplyChildrenOfParent(parentName)
    local children = self.parentToChildren[parentName]
    if not children then return end

    for childName, _ in pairs(children) do
        local data = self.db.profile.links[childName]
        if data and data.enabled ~= false then
            self:ApplyOne(childName, data)
        end
    end
end

function USS:ApplyAllSyncs()
    self:RebuildParentMap()

    for parentName, _ in pairs(self.parentToChildren) do
        self:EnsureParentHook(parentName)
    end

    for childName, data in pairs(self.db.profile.links) do
        if data and data.enabled ~= false then
            local ok, err = pcall(function()
                self:ApplyOne(childName, data)
            end)
            if not ok then
                self:HandleApplyError(childName, err)
            end
        end
    end
end

function USS:HandleApplyError(childName, err)
    if not self.errorLog then self.errorLog = {} end
    local now = GetTime()
    if not self.errorLog[childName] or (now - self.errorLog[childName]) > 60 then
        self:Print(format("|cffff0000Sync error for %s: %s|r", childName, tostring(err)))
        self.errorLog[childName] = now
    end
end

function USS:ApplyOne(childName, data)
    local child = _G[childName]
    local parent = data.parent and _G[data.parent] or nil
    if not child or not parent then return end

    if IsProtectedAndLocked(child) then
        -- No aplicable en combate si el child es protegido. Reintenta al salir.
        return
    end

    local widthMul  = (data.widthPct  or 100) / 100
    local heightMul = (data.heightPct or 100) / 100

    if data.syncWidth and child.SetWidth and parent.GetWidth then
        local pw = parent:GetWidth()
        if pw and pw > 0 then
            CaptureOriginalSize(child, "width")
            local newW = pw * widthMul
            if not child.uss_lastW or abs(child.uss_lastW - newW) > SIZE_TOLERANCE then
                child:SetWidth(newW)
                child.uss_lastW = newW
            end
        end
    end

    if data.syncHeight and child.SetHeight and parent.GetHeight then
        local ph = parent:GetHeight()
        if ph and ph > 0 then
            CaptureOriginalSize(child, "height")
            local newH = ph * heightMul
            if not child.uss_lastH or abs(child.uss_lastH - newH) > SIZE_TOLERANCE then
                child:SetHeight(newH)
                child.uss_lastH = newH
            end
        end
    end
end

-- ============================================================================
-- HIGHLIGHTER
-- ============================================================================
function USS:CreateHighlighter()
    if self.highlighter then return self.highlighter end

    local h = CreateFrame("Frame", "USS_Highlighter", UIParent, "BackdropTemplate")
    h:SetFrameStrata("FULLSCREEN_DIALOG")
    h:SetFrameLevel(9999)
    h:EnableMouse(false)
    h:SetClampedToScreen(true)
    h:Hide()

    -- Backdrop DIRECTO en el highlighter (más fiable que un frame hijo)
    h:SetBackdrop({
        edgeFile = "Interface/Tooltips/UI-Tooltip-Border",
        edgeSize = 14,
        insets = { left = 2, right = 2, top = 2, bottom = 2 },
    })
    h:SetBackdropBorderColor(1, 0, 0, 1)  -- rojo
    h:SetBackdropColor(0, 0, 0, 0)        -- sin relleno

    -- (Opcional) textura por si algún día la quieres, pero invisible
    local t = h:CreateTexture(nil, "OVERLAY")
    t:SetAllPoints()
    t:SetColorTexture(1, 0, 0, 0) -- alpha 0 => no tapa nada
    h.tex = t

    local txt = h:CreateFontString(nil, "OVERLAY", "GameFontNormalHuge")
    txt:SetPoint("CENTER")
    h.text = txt

    self.highlighter = h
    return h
end

-- ============================================================================
-- OPTIONS TABLE (ACECONFIG)
-- ============================================================================
function USS:GetOptions()
    if self.cachedOptions and not self.optionsDirty then
        return self.cachedOptions
    end

    local state = self.state

    local options = {
        name = "UniversalSizeSync",
        handler = USS,
        type = "group",
        icon = "Interface\\AddOns\\UniversalSizeSync\\Media\\logo",
        iconCoords = { 0, 1, 0, 1 },
        childGroups = "tab",
        args = {
            sync = {
                order = 1,
                type = "group",
                name = "Sync Links",
                args = {
                    logo = {
                        order = 0,
                        type = "description",
                        name = "",
                        image = "Interface\\AddOns\\UniversalSizeSync\\Media\\logo",
                        imageWidth = 128,
                        imageHeight = 128,
                    },

                    header = { order = 0, type = "header", name = "UniversalSizeSync" },

                    createBtn = {
                        order = 1,
                        type = "execute",
                        name = "Create New Size Sync",
                        width = "full",
                        func = function()
                            ACD:Close(AddonName)
                            USS:ShowCreationFrame()
                        end
                    },

                    space = { order = 2, type = "description", name = "\n" },

                    space2 = { order = 4, type = "description", name = "\n" },

                    listHeader = { order = 5, type = "header", name = "Active Sync Links" },

                    list = {
                        order = 10,
                        type = "group",
                        inline = true,
                        name = "",
                        args = {}
                    }
                }
            }
        }
    }

    local i = 1
    for childName, data in pairs(self.db.profile.links) do
        local dName = data.customName and (data.customName .. " (" .. childName .. ")") or childName
        local isExpanded = state.expandedStates[childName]
        local icon = isExpanded and ICON_COLLAPSE or ICON_EXPAND
        local toggleName = icon .. dName

        options.args.sync.args.list.args[childName] = {
            type = "group",
            name = "",
            order = i,
            inline = true,
            args = {
                toggle = {
                    order = 0,
                    type = "execute",
                    name = toggleName,
                    width = "full",
                    func = function()
                        state.expandedStates[childName] = not state.expandedStates[childName]
                        USS:InvalidateOptions()
                    end
                },

                detailsH = {
                    order = 0.5,
                    type = "header",
                    name = "Link Details",
                    hidden = function() return not state.expandedStates[childName] end
                },

                infoP = {
                    order = 0.6,
                    type = "description",
                    fontSize = "medium",
                    name = "|cffFFFF00Parent:|r  " .. (data.parent or "Unknown"),
                    hidden = function() return not state.expandedStates[childName] end
                },

                infoC = {
                    order = 0.7,
                    type = "description",
                    fontSize = "medium",
                    name = "|cffFFFF00Child:|r   " .. childName .. "\n",
                    hidden = function() return not state.expandedStates[childName] end
                },

                sizingH = {
                    order = 1,
                    type = "header",
                    name = "Sizing",
                    hidden = function() return not state.expandedStates[childName] end
                },

                enabled = {
                    order = 1.1,
                    type = "toggle",
                    name = "Enabled",
                    get = function() return data.enabled ~= false end,
                    set = function(_, v)
                        local child = _G[childName]
                        if not v then
                            data.enabled = false
                            USS:RestoreChild(childName, "both")
                            USS:RebuildParentMap()
                            return
                        end

                        data.enabled = true
                        if child then CaptureOriginalSize(child, "both", true) end
                        USS:ApplyAllSyncs()
                    end,
                    hidden = function() return not state.expandedStates[childName] end
                },

                syncWidth = {
                    order = 2,
                    type = "toggle",
                    name = "Sync Width",
                    get = function() return data.syncWidth and true or false end,
                    set = function(_, v)
                        local child = _G[childName]
                        if not v then
                            data.syncWidth = false
                            USS:RestoreChild(childName, "width")
                            return
                        end

                        data.syncWidth = true
                        if child then CaptureOriginalSize(child, "width", true) end
                        if data.enabled ~= false then
                            USS:ApplyOne(childName, data)
                        end
                    end,
                    hidden = function() return not state.expandedStates[childName] end
                },

                widthPct = {
                    order = 3,
                    type = "range",
                    name = "Width %",
                    min = 10,
                    max = 200,
                    step = 1,
                    get = function() return data.widthPct or 100 end,
                    set = function(_, v)
                        data.widthPct = v
                        if data.enabled ~= false and data.syncWidth then
                            USS:ApplyOne(childName, data)
                        end
                    end,
                    disabled = function() return not (data.syncWidth) end,
                    hidden = function() return not state.expandedStates[childName] end
                },

                syncHeight = {
                    order = 4,
                    type = "toggle",
                    name = "Sync Height",
                    get = function() return data.syncHeight and true or false end,
                    set = function(_, v)
                        local child = _G[childName]
                        if not v then
                            data.syncHeight = false
                            USS:RestoreChild(childName, "height")
                            return
                        end

                        data.syncHeight = true
                        if child then CaptureOriginalSize(child, "height", true) end
                        if data.enabled ~= false then
                            USS:ApplyOne(childName, data)
                        end
                    end,
                    hidden = function() return not state.expandedStates[childName] end
                },

                heightPct = {
                    order = 5,
                    type = "range",
                    name = "Height %",
                    min = 10,
                    max = 200,
                    step = 1,
                    get = function() return data.heightPct or 100 end,
                    set = function(_, v)
                        data.heightPct = v
                        if data.enabled ~= false and data.syncHeight then
                            USS:ApplyOne(childName, data)
                        end
                    end,
                    disabled = function() return not (data.syncHeight) end,
                    hidden = function() return not state.expandedStates[childName] end
                },

                metaH = {
                    order = 10,
                    type = "header",
                    name = "Settings",
                    hidden = function() return not state.expandedStates[childName] end
                },

                cName = {
                    order = 11,
                    type = "input",
                    name = "Display Name",
                    width = "full",
                    get = function() return data.customName end,
                    set = function(_, v)
                        data.customName = v ~= "" and v or nil
                        USS:InvalidateOptions()
                    end,
                    hidden = function() return not state.expandedStates[childName] end
                },

                del = {
                    order = 99,
                    type = "execute",
                    name = "Delete Link",
                    confirm = true,
                    confirmText = "Are you sure?",
                    func = function()
                        local child = _G[childName]
                        if child then
                            child.uss_lastW = nil
                            child.uss_lastH = nil
                        end

                        USS.db.profile.links[childName] = nil
                        state.expandedStates[childName] = nil
                        USS:InvalidateOptions()

                        -- igual que FrameAnchor: pedir reload (no siempre es necesario, pero es seguro)
                        StaticPopup_Show("UNIVERSALSIZESYNC_RELOAD_CONFIRM")
                    end,
                    hidden = function() return not state.expandedStates[childName] end
                }
            }
        }

        i = i + 1
    end

    self.cachedOptions = options
    self.optionsDirty = false
    return options
end

-- ============================================================================
-- PICKER TOOL & HUD
-- ============================================================================
function USS:GetNavButton(name)
    if not self.navButtons then
        self.navButtons = {}
    end

    if not self.navButtons[name] then
        local btn = CreateFrame("Button", "USS_Nav_" .. name, UIParent)
        btn:SetSize(1, 1)
        btn:Hide()

        if name == "Up" then
            btn:SetScript("OnClick", function()
                local state = USS.state
                if state.selectedFrame and state.selectedFrame:GetParent() then
                    state.selectedFrame = state.selectedFrame:GetParent()
                    state.manualSelection = state.selectedFrame
                    state.visualLayerIndex = 1
                end
            end)
        elseif name == "Down" then
            btn:SetScript("OnClick", function()
                local state = USS.state
                state.visualLayerIndex = state.visualLayerIndex + 1
                state.manualSelection = nil
            end)
        elseif name == "Block" then
            btn:SetScript("OnClick", function() end)
        elseif name == "Cancel" then
            btn:SetScript("OnClick", function()
                USS:StopPicker()
                local state = USS.state
                if state.pickerSource == "CREATION_FRAME" and state.creationFrame then
                    state.creationFrame:Show()
                else
                    ACD:Open(AddonName)
                end
            end)
        end

        self.navButtons[name] = btn
    end

    return self.navButtons[name]
end

function USS:CreateHUD()
    if self.hud then return self.hud end

    local f = CreateFrame("Frame", "USS_PickerHUD", UIParent, "BackdropTemplate")
    f:SetSize(320, 110)
    f:SetPoint("BOTTOM", 0, 150)
    f:SetFrameStrata("FULLSCREEN_DIALOG")
    f:EnableMouse(false)
    f:SetBackdrop({
        bgFile = "Interface/Tooltips/UI-Tooltip-Background",
        edgeFile = "Interface/Tooltips/UI-Tooltip-Border",
        tile = true, tileSize = 16, edgeSize = 16,
        insets = { left = 4, right = 4, top = 4, bottom = 4 }
    })
    f:SetBackdropColor(0, 0, 0, 0.8)

    local title = f:CreateFontString(nil, "OVERLAY", "GameFontNormalHuge")
    title:SetPoint("TOP", 0, -10)
    title:SetText("PICKER MODE ACTIVE")
    title:SetTextColor(0, 1, 0)

    local text = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightLarge")
    text:SetPoint("TOP", title, "BOTTOM", 0, -10)
    text:SetText("|cff00ccffCTRL|r Select Frame\n|cff00ccffUP/DOWN|r Navigate Layers\n|cff00ccffESC|r Cancel")

    self.hud = f
    return f
end

function USS:StartPicker(callback, source)
    if InCombatLockdown() then
        self:Print("|cffff0000Cannot use picker during combat.|r")
        return
    end

    local st = self.state
    st.currentCallback = callback
    st.pickerActive = true
    st.pickerSource = source
    st.visualLayerIndex = 1
    st.selectedFrame = nil
    st.manualSelection = nil
    st.ctrlLock = false

    local hud = self:CreateHUD()
    local highlighter = self:CreateHighlighter()
    hud:Show()
    highlighter:Show()

    self:GetNavButton("Up")
    self:GetNavButton("Down")
    self:GetNavButton("Block")
    self:GetNavButton("Cancel")

    SetOverrideBindingClick(highlighter, true, "UP", "USS_Nav_Up")
    SetOverrideBindingClick(highlighter, true, "DOWN", "USS_Nav_Down")
    SetOverrideBindingClick(highlighter, true, "LEFT", "USS_Nav_Block")
    SetOverrideBindingClick(highlighter, true, "RIGHT", "USS_Nav_Block")
    SetOverrideBindingClick(highlighter, true, "ESCAPE", "USS_Nav_Cancel")

    if not self.pickerUpdateFrame then
        self.pickerUpdateFrame = CreateFrame("Frame")
    end
    local updateFrame = self.pickerUpdateFrame

    -- Cache de candidatos para el scan geométrico (se construye una vez por sesión de picker)
    -- Si quieres reconstruirlo cada vez, deja el wipe + rebuild aquí como está.
    st.geomCandidates = st.geomCandidates or {}
    wipe(st.geomCandidates)

    -- Construcción de cache: coste único al abrir picker
    -- (Es MUCHO mejor que recorrer _G cada tick)
    for name, obj in pairs(_G) do
        if type(name) == "string" and type(obj) == "table" then
            local ok, isFrame = pcall(function()
                return obj.GetObjectType and obj.IsVisible and obj.GetRect
            end)
            if ok and isFrame then
                tinsert(st.geomCandidates, obj)
            end
        end
    end

    local lastUpdate = 0
    local lastSelectedFrame = nil

    local lastGeomScan = 0
    local GEOM_SCAN_INTERVAL = 0.10 -- 10 veces/seg aprox (ajusta a 0.08 si quieres más responsive)

    updateFrame:SetScript("OnUpdate", function(_, elapsed)
        local state = USS.state
        if not state.pickerActive then
            updateFrame:SetScript("OnUpdate", nil)
            return
        end

        lastUpdate = lastUpdate + elapsed
        if lastUpdate < PICKER_UPDATE_INTERVAL then return end
        lastUpdate = 0

        if not state.manualSelection then
            wipe(state.validFrames)
            if not state.seenFrames then state.seenFrames = {} end
            local seen = state.seenFrames
            wipe(seen)

            -- 1) Rápido: mouse foci
            local frames = GetMouseFoci and GetMouseFoci() or { GetMouseFocus() }
            for _, frm in ipairs(frames or {}) do
                if frm
                    and frm ~= WorldFrame
                    and frm ~= USS.highlighter
                    and frm ~= USS.hud
                    and frm.IsVisible and frm:IsVisible()
                then
                    if not seen[frm] then
                        seen[frm] = true
                        tinsert(state.validFrames, frm)
                    end
                end
            end

            -- 2) Ayuda: geom scan con cache + throttle (sin depender de movimiento)
            if #state.validFrames <= 1 then
                local now = GetTime()
                if (now - lastGeomScan) >= GEOM_SCAN_INTERVAL then
                    lastGeomScan = now

                    local cursorX, cursorY = GetCursorPosition()
                    local scale = UIParent:GetEffectiveScale()
                    cursorX, cursorY = cursorX / scale, cursorY / scale

                    for _, obj in ipairs(state.geomCandidates) do
                        if not seen[obj] then
                            local shouldCheck = false
                            pcall(function()
                                shouldCheck =
                                    obj:IsVisible()
                                    and obj ~= WorldFrame
                                    and obj ~= USS.highlighter
                                    and obj ~= USS.hud
                            end)

                            if shouldCheck then
                                pcall(function()
                                    local l, b, w, h = obj:GetRect()
                                    if l and b and w and h and w > 0 and h > 0 then
                                        if cursorX >= l and cursorX <= (l + w)
                                            and cursorY >= b and cursorY <= (b + h)
                                        then
                                            seen[obj] = true
                                            tinsert(state.validFrames, obj)
                                        end
                                    end
                                end)
                            end
                        end
                    end
                end
            end

            if #state.validFrames > 0 then
                if state.visualLayerIndex > #state.validFrames then
                    state.visualLayerIndex = 1
                elseif state.visualLayerIndex < 1 then
                    state.visualLayerIndex = 1
                end
                state.selectedFrame = state.validFrames[state.visualLayerIndex]
            else
                state.selectedFrame = nil
            end
        else
            state.selectedFrame = state.manualSelection
        end

        local candidate = state.selectedFrame
        local hl = USS.highlighter

        if candidate and candidate ~= lastSelectedFrame and candidate.IsVisible and candidate:IsVisible() then
            local ok = pcall(function()
                hl:ClearAllPoints()
                hl:SetAllPoints(candidate)
                hl.text:SetText(candidate:GetName() or "Unnamed")
                hl:Show()
            end)

            if ok then
                lastSelectedFrame = candidate
            else
                hl:Hide()
                lastSelectedFrame = nil
            end
        elseif not candidate then
            hl:Hide()
            lastSelectedFrame = nil
        end

        if candidate and IsControlKeyDown() then
            if state.ctrlLock then return end
            state.ctrlLock = true

            if candidate:GetName() then
                state.manualSelection = candidate
                state.visualLayerIndex = 1
                USS:StopPicker(true)
            end
        end
    end)
end




function USS:StopPicker(confirmed)
    local state = self.state
    state.pickerActive = false

    if self.hud then self.hud:Hide() end
    if self.highlighter then
        self.highlighter:Hide()
        ClearOverrideBindings(self.highlighter)
    end

    if confirmed then
        local f = state.manualSelection or state.selectedFrame
        if f and f.GetName then
            local name = f:GetName()
            if name and name ~= "" and state.currentCallback then
                local cb = state.currentCallback
                state.currentCallback = nil
                cb(name)
            else
                self:Print("|cffff0000Selected frame has no global name.|r")
            end
        end
    end

    state.manualSelection = nil
    state.selectedFrame = nil
    state.ctrlLock = false
end

-- ============================================================================
-- CREATION FRAME (POP-OUT)
-- ============================================================================
function USS:ShowCreationFrame()
    if InCombatLockdown() then
        self:Print("|cffff0000Cannot open during combat.|r")
        return
    end

    if self.state.creationFrame then
        self.state.creationFrame:Show()
        self.state.creationFrame:Raise()
        return
    end

    local f = CreateFrame("Frame", "USSCreationFrame", UIParent, "BackdropTemplate")
    f:SetSize(360, 320) -- más bajo: quitamos checks+sliders
    f:SetPoint("CENTER")
    f:SetFrameStrata("FULLSCREEN_DIALOG")
    f:SetFrameLevel(100)
    f:SetToplevel(true)

    f:EnableMouse(true)
    f:SetMovable(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", f.StartMoving)
    f:SetScript("OnDragStop", f.StopMovingOrSizing)

    tinsert(UISpecialFrames, "USSCreationFrame")

    f:SetBackdrop({
        bgFile = "Interface/DialogFrame/UI-DialogBox-Background",
        edgeFile = "Interface/DialogFrame/UI-DialogBox-Border",
        tile = true, tileSize = 32, edgeSize = 32,
        insets = { left = 11, right = 12, top = 12, bottom = 11 }
    })

    local title = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    title:SetPoint("TOP", 0, -15)
    title:SetText("New Size Sync")

    local close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
    close:SetPoint("TOPRIGHT", -5, -5)
    close:SetFrameLevel(f:GetFrameLevel() + 20)
    close:SetScript("OnClick", function() f:Hide() end)

    f:SetScript("OnHide", function()
        C_Timer.After(0.01, function()
            if not USS.state.creationFrameSubmitted then
                ACD:Open(AddonName)
            end
            USS.state.creationFrameSubmitted = false
        end)
    end)

    local function CreateInput(label, subtext, yOffset, showPicker)
        local lbl = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
        lbl:SetPoint("TOPLEFT", 25, yOffset)
        lbl:SetText(label)

        local eb = CreateFrame("EditBox", nil, f, "InputBoxTemplate")
        eb:SetSize(220, 20)
        eb:SetPoint("TOPLEFT", 25, yOffset - 20)
        eb:SetAutoFocus(false)

        if subtext then
            local sub = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            sub:SetPoint("TOPLEFT", 25, yOffset - 42)
            sub:SetText(subtext)
            sub:SetTextColor(0.6, 0.6, 0.6)
        end

        local pickBtn
        if showPicker then
            pickBtn = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
            pickBtn:SetSize(50, 20)
            pickBtn:SetPoint("LEFT", eb, "RIGHT", 5, 0)
            pickBtn:SetText("Pick")
        end

        return eb, pickBtn
    end

    local pEdit, pPick = CreateInput("Parent (Source):", "Frame to read size FROM.", -50, true)
    local cEdit, cPick = CreateInput("Child (Target):", "Frame to APPLY size TO.", -120, true)
    local nEdit, _     = CreateInput("Display Name (Optional):", nil, -190, false)

    pPick:SetScript("OnClick", function()
        f:Hide()
        USS:StartPicker(function(name) pEdit:SetText(name) f:Show() end, "CREATION_FRAME")
    end)

    cPick:SetScript("OnClick", function()
        f:Hide()
        USS:StartPicker(function(name) cEdit:SetText(name) f:Show() end, "CREATION_FRAME")
    end)

    local createBtn = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    createBtn:SetSize(160, 30)
    createBtn:SetPoint("BOTTOM", 0, 30)
    createBtn:SetText("Create Link")
    createBtn:SetScript("OnClick", function()
        local p, c = pEdit:GetText(), cEdit:GetText()
        local n = nEdit:GetText()

        if p == "" or c == "" then
            USS:Print("Please select both parent and child frames.")
            return
        end

        if p == c then
            USS:Print("Parent and child cannot be the same frame.")
            return
        end

        USS.state.creationFrameSubmitted = true

        -- Defaults: sync width+height al 100%
        USS.db.profile.links[c] = {
            parent = p,
            customName = (n ~= "" and n or nil),
            enabled = true,

            syncWidth = false,
            widthPct = 100,

            syncHeight = false,
            heightPct = 100,
        }

        USS.state.expandedStates[c] = true
        USS:InvalidateOptions()
        USS:ApplyAllSyncs()

        cEdit:SetText("")
        nEdit:SetText("")

        f:Hide()
        ACD:Open(AddonName)
        ACD:SelectGroup(AddonName, "sync")
    end)

    self.state.creationFrame = f
end

