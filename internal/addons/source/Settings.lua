-- Options > AddOns > Everlake: what the realm lets an account choose.
--
-- Pet looting (a summoned companion loots your kills) is the realm's: it keeps the choice for the account, so this page
-- asks for it ("GET") and sends changes ("ON", "OFF") as addon messages to yourself, and the realm answers "STATE ON",
-- "STATE OFF" or "STATE DISABLED" (turned off for everyone).
local _, addon = ...
if addon.client ~= "wowf" then return end

local PREFIX = "EL_PETLOOT"
local petLoot -- true / false from the realm, nil until it answers
local disabled, checkbox, status, category
local asked = 0

local function IsSecret(value)
    return issecretvalue and issecretvalue(value)
end

local function Send(text)
    local channel, target
    if IsInRaid() then
        channel = "RAID"
    elseif IsInGroup() then
        channel = "PARTY"
    else
        channel, target = "WHISPER", UnitName("player")
        if IsSecret(target) or not target then return end
    end
    pcall(C_ChatInfo.SendAddonMessage, PREFIX, text, channel, target)
end

local function Refresh()
    if not checkbox then return end
    checkbox:SetChecked(petLoot == true)
    checkbox:SetEnabled(petLoot ~= nil and not disabled)
    if disabled then
        status:SetText("Pet looting is turned off on this realm.")
    elseif petLoot == nil then
        status:SetText("Waiting for the realm's answer.")
    else
        status:SetText("")
    end
end

-- The realm may not know the addon yet right after login, so ask a few times
local function Ask()
    asked = 0
    local function attempt()
        if petLoot ~= nil or disabled or asked >= 4 then return end
        asked = asked + 1
        Send("GET")
        C_Timer.After(asked * 2, attempt)
    end
    attempt()
end

local function BuildPage()
    if not (Settings and Settings.RegisterCanvasLayoutCategory) then return end
    local page = CreateFrame("Frame")
    page:Hide()

    local title = page:CreateFontString(nil, "ARTWORK", "GameFontNormalLarge")
    title:SetPoint("TOPLEFT", 16, -16)
    title:SetText("Everlake")

    checkbox = CreateFrame("CheckButton", nil, page, "UICheckButtonTemplate")
    checkbox:SetPoint("TOPLEFT", title, "BOTTOMLEFT", -2, -16)
    checkbox:SetScript("OnClick", function(self)
        Send(self:GetChecked() and "ON" or "OFF")
        -- shows what the realm says, not what was clicked
        petLoot = nil
        Refresh()
        C_Timer.After(1, function() if petLoot == nil then Ask() end end)
    end)

    local label = page:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    label:SetPoint("LEFT", checkbox, "RIGHT", 4, 0)
    label:SetText("Pet looting")

    local help = page:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    help:SetPoint("TOPLEFT", checkbox, "BOTTOMLEFT", 4, -6)
    help:SetWidth(520)
    help:SetJustifyH("LEFT")
    help:SetText("Your summoned companion runs to the creatures you kill and loots everything around them. "
        .. "In a group it follows the group's loot rules. The choice is for your whole account.")

    status = page:CreateFontString(nil, "ARTWORK", "GameFontDisableSmall")
    status:SetPoint("TOPLEFT", help, "BOTTOMLEFT", 0, -8)

    page:SetScript("OnShow", function()
        if petLoot == nil and not disabled then Ask() end
        Refresh()
    end)

    category = Settings.RegisterCanvasLayoutCategory(page, "Everlake")
    Settings.RegisterAddOnCategory(category)
    Refresh()
end

-- /everlake petloot [on|off]
function addon.PetLootCommand(arg)
    if arg == "on" or arg == "off" then
        petLoot = nil
        Send(arg:upper())
        C_Timer.After(1, function()
            if disabled then
                print("Everlake: pet looting is turned off on this realm.")
            elseif petLoot == nil then
                print("Everlake: the realm did not answer.")
            else
                print("Everlake: pet looting is " .. (petLoot and "on." or "off."))
            end
        end)
    elseif category then
        Settings.OpenToCategory(category:GetID())
    end
end

local events = CreateFrame("Frame")
events:RegisterEvent("PLAYER_LOGIN")
events:RegisterEvent("PLAYER_ENTERING_WORLD")
events:RegisterEvent("CHAT_MSG_ADDON")
events:SetScript("OnEvent", function(_, event, prefix, message, channel, sender)
    if event == "PLAYER_LOGIN" then
        pcall(C_ChatInfo.RegisterAddonMessagePrefix, PREFIX)
        BuildPage()
    elseif event == "PLAYER_ENTERING_WORLD" then
        if petLoot == nil and not disabled then Ask() end
    else
        -- the realm answers as a whisper from yourself; group members' own messages come on other channels
        if IsSecret(prefix) or prefix ~= PREFIX or channel ~= "WHISPER" or IsSecret(message) then return end
        if IsSecret(sender) or not sender or sender:match("^([^%s%-]+)") ~= UnitName("player") then return end
        if message == "STATE DISABLED" then
            disabled, petLoot = true, nil
        elseif message == "STATE ON" or message == "STATE OFF" then
            disabled, petLoot = false, message == "STATE ON"
        else
            return
        end
        Refresh()
    end
end)
