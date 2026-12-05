-- The reagent bank: one bank of crafting materials for the whole account.
--
-- The server keeps it (.rbank); this is the window, the profession and tooltip counts and the auction house shopping list.
-- Nothing is deposited by itself: depositing needs an innkeeper or a banker in reach, which the server checks. Looking and
-- withdrawing work anywhere. Commands go over the core's hidden "TrinityCore" add-on channel: "i" + a 4 letter token + the
-- command, answered with "m" + token + line for each line and "o" (fine) or "f" (failed) + token at the end. The lines (RB:...)
-- are described in the core's cs_reagent_bank.cpp.
local _, addon = ...
if addon.client ~= "wowf" then return end

local PREFIX = "TrinityCore"
local MAX_COMMAND = 230   -- an add-on message holds 255 bytes
local TEXT_AT = "You can deposit here."
local TEXT_NOT_AT = "Visit an innkeeper or a banker to deposit."

-- trade goods subclasses, in the order shown
local CATEGORIES = {
    { 5, "Cloth" }, { 6, "Leather" }, { 7, "Metal & Stone" }, { 9, "Herb" }, { 8, "Meat" }, { 12, "Enchanting" },
    { 10, "Elemental" }, { 4, "Jewelcrafting" }, { 1, "Parts" }, { 2, "Explosives" }, { 3, "Devices" }, { 13, "Materials" },
    { 14, "Armor Enchantment" }, { 15, "Weapon Enchantment" }, { 16, "Inscription" }, { 11, "Other" },
}
local SORTS = { "name", "amount", "id" }

local bank = {}            -- item id -> { category, amount }
local loaded = false
local atNpc = false
local category = 0         -- 0 = everything
local view = "bank"        -- bank, preview or list
local selected             -- item id
local preview              -- { category, items }
local lastMoves            -- { deposit = bool, items = { [id] = amount } }
local undoing = false
local window, craftPanel, listPanel
local Refresh, RefreshCraft, RefreshList

local function DB()
    EverlakeDB = EverlakeDB or {}
    EverlakeDB.reagentBank = EverlakeDB.reagentBank or {}
    local db = EverlakeDB.reagentBank
    db.list = db.list or {}
    db.bought = db.bought or {}
    if db.preview == nil then db.preview = true end
    db.sort = db.sort or "name"
    return db
end

local function Print(text) print("|cff66ccffReagent bank:|r " .. text) end

local function IsSecret(value)
    return issecretvalue and issecretvalue(value) or false
end

local requested = {}
local function ItemName(id)
    local name, icon, quality
    if C_Item and C_Item.GetItemNameByID then
        name = C_Item.GetItemNameByID(id)
        icon = C_Item.GetItemIconByID and C_Item.GetItemIconByID(id)
        quality = C_Item.GetItemQualityByID and C_Item.GetItemQualityByID(id)
    elseif GetItemInfo then
        local _
        name, _, quality, _, _, _, _, _, _, icon = GetItemInfo(id)
    end
    if not name and not requested[id] and C_Item and C_Item.RequestLoadItemDataByID then
        requested[id] = true
        pcall(C_Item.RequestLoadItemDataByID, id)
    end
    return name, icon, quality
end

local function ItemLabel(id)
    local name, _, quality = ItemName(id)
    local color = quality and ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[quality]
    name = name or ("Item " .. id)
    return color and color.hex and (color.hex .. name .. "|r") or name
end

local function BagCount(id)
    local count = C_Item and C_Item.GetItemCount or GetItemCount
    return count and count(id) or 0
end

local function MaxStack(id)
    local stack = C_Item and C_Item.GetItemMaxStackSizeByID and C_Item.GetItemMaxStackSizeByID(id)
    return stack and stack > 0 and stack or 20
end

local function BankCount(id) return bank[id] and bank[id].amount or 0 end

local function Total(items)
    local total, kinds = 0, 0
    for _, amount in pairs(items) do total, kinds = total + amount, kinds + 1 end
    return total, kinds
end

local function Status(text, bad)
    if window and window:IsShown() then
        window.status:SetText(text)
        window.status:SetTextColor(1, bad and 0.35 or 0.82, bad and 0.35 or 0)
    else
        Print(text)
    end
end

-- Talking to the server -------------------------------------------------------------------------------------------------

local queue, pending, sending = {}, {}, false

local function Token()
    local token = ""
    while #token < 4 do token = token .. string.char(math.random(97, 122)) end
    return token
end

local function ForgetQueue()
    queue, sending = {}, false
end

local function SendNext()
    local entry = queue[1]
    if not entry then sending = false return end
    local token = Token()
    while pending[token] do token = Token() end
    pending[token] = { quiet = entry.quiet, undo = entry.undo }
    local ok, result = pcall(C_ChatInfo.SendAddonMessage, PREFIX, "i" .. token .. entry.command, "WHISPER", UnitName("player"))
    -- true on older clients, an Enum.SendAddonMessageResult (0 = sent, 3 = too fast) on newer ones
    if ok and (result == nil or result == true or result == 0) then
        table.remove(queue, 1)
        C_Timer.After(8, function()
            if pending[token] then
                local quiet = pending[token].quiet
                pending[token] = nil
                if not quiet then Status("The server did not answer.", true) end
            end
        end)
        C_Timer.After(0.15, SendNext)
        return
    end
    pending[token] = nil
    if ok and (result == 3 or result == 8 or result == 9) and entry.tries < 5 then
        entry.tries = entry.tries + 1
        C_Timer.After(1, SendNext)
        return
    end
    ForgetQueue()
    if not entry.quiet then Status("The client won't send this right now. Try again in a moment.", true) end
end

local function Send(command, quiet, undo)
    queue[#queue + 1] = { command = command, quiet = quiet, undo = undo, tries = 0 }
    if not sending then
        sending = true
        SendNext()
    end
end

-- { [id] = amount } in as many commands as it takes
local function SendItems(prefix, items, undo)
    local ids = {}
    for id, amount in pairs(items) do
        if amount > 0 then ids[#ids + 1] = id end
    end
    table.sort(ids)
    local command
    for _, id in ipairs(ids) do
        local part = string.format(" %d %d", id, items[id])
        if command and #command + #part > MAX_COMMAND then
            Send(command, false, undo)
            command = nil
        end
        command = (command or prefix) .. part
    end
    if command then Send(command, false, undo) end
end

local function RequestBank(quiet) Send("rbank open", quiet) end

-- the block of lines being received, per request
local function HandleLine(request, line)
    local kind, rest = line:match("^RB:(%u+):?(.*)$")
    if not kind then
        if not request.quiet then Status(line, true) end
        return
    end
    if kind == "OK" or kind == "ERR" then
        request.answered = true
        if not request.quiet then Status(rest, kind == "ERR") end
    elseif kind == "AT" then
        request.answered = true
        atNpc = rest == "1"
        addon.ReagentBankShowNpcButton(atNpc)
        Refresh()
    elseif kind == "BANK" or kind == "PRE" or kind == "TX" then
        request.answered = true
        request.block, request.items, request.deposit = kind, {}, rest == "d"
        if kind ~= "TX" then atNpc = rest:sub(1, 1) == "1" end
    elseif kind == "B" and request.block == "BANK" then
        for id, cat, amount in rest:gmatch("(%d+):(%d+):(%d+)") do
            request.items[tonumber(id)] = { category = tonumber(cat), amount = tonumber(amount) }
        end
    elseif (kind == "P" and request.block == "PRE") or (kind == "T" and request.block == "TX") then
        for id, amount in rest:gmatch("(%d+):(%d+)") do
            request.items[tonumber(id)] = tonumber(amount)
        end
    elseif kind == "END" then
        if request.block == "BANK" then
            bank, loaded = request.items, true
            if selected and not bank[selected] then selected = nil end
            if view == "preview" and request.moved then view, preview = "bank", nil end
            Refresh()
            RefreshCraft()
        elseif request.block == "PRE" then
            preview = { items = request.items, category = category }
            view = "preview"
            Refresh()
        elseif request.block == "TX" then
            request.moved = true
            if request.undo then
                lastMoves = nil
            elseif next(request.items) then
                lastMoves = { deposit = request.deposit, items = request.items }
            end
            undoing = false
        end
        request.block, request.items = nil, nil
    end
end

local function HandleMessage(text)
    if IsSecret(text) or type(text) ~= "string" then return end
    local opcode, token, body = text:sub(1, 1), text:sub(2, 5), text:sub(6)
    local request = pending[token]   -- only answers to our own commands: anyone can whisper this prefix
    if not request then return end
    if opcode == "m" then
        HandleLine(request, body)
    elseif opcode == "o" or opcode == "f" then
        pending[token] = nil
        undoing = false
        if opcode == "f" and not request.answered and not request.quiet then
            Status("This realm has no reagent bank.", true)
        end
    end
end

-- Actions ---------------------------------------------------------------------------------------------------------------

local function StartDeposit()
    if DB().preview then
        Send(category == 0 and "rbank preview" or ("rbank preview " .. category))
    elseif category == 0 then
        Send("rbank deposit all")
    else
        Send("rbank deposit category " .. category)
    end
end

local function ConfirmDeposit()
    local cat = preview and preview.category or 0
    Send(cat == 0 and "rbank deposit all" or ("rbank deposit category " .. cat))
end

local function Withdraw(id, amount)
    amount = math.min(math.floor(amount or 0), BankCount(id))
    if amount > 0 then SendItems("rbank withdraw items", { [id] = amount }) end
end

local function Undo()
    if not lastMoves or undoing then return end
    if lastMoves.deposit then
        undoing = true
        SendItems("rbank withdraw items", lastMoves.items, true)
    elseif not atNpc then
        Status("Putting reagents back needs an innkeeper or a banker.", true)
    else
        undoing = true
        SendItems("rbank deposit items", lastMoves.items, true)
    end
end

-- Shopping list ---------------------------------------------------------------------------------------------------------

local function SetListAmount(id, amount)
    amount = math.floor(tonumber(amount) or 0)
    DB().list[id] = amount > 0 and amount or nil
    if amount <= 0 then DB().bought[id] = nil end
    Refresh()
    RefreshList()
end

local function AddToList(id, amount)
    SetListAmount(id, (DB().list[id] or 0) + amount)
end

local function Bought(id, amount)
    local db = DB()
    if not db.list[id] then return end
    db.bought[id] = (db.bought[id] or 0) + amount
    if db.list[id] > amount then
        db.list[id] = db.list[id] - amount
    else
        Print(string.format("%s is off the shopping list (%d bought).", ItemLabel(id), db.bought[id]))
        db.list[id], db.bought[id] = nil, nil
    end
    Refresh()
    RefreshList()
end

local function SearchAuctionHouse(id)
    local name = ItemName(id)
    local frame = _G.AuctionHouseFrame
    local bar = frame and frame:IsShown() and frame.SearchBar
    if not name or not bar or not bar.SearchBox then return end
    bar.SearchBox:SetText(name)
    if bar.StartSearch then pcall(bar.StartSearch, bar) end
end

-- What was bought: a commodity is named when the purchase is confirmed, an item auction when its buyout is placed. Either
-- comes off the list only once the server says it went through.
local buyingCommodity, buyingAuctions = nil, {}
local function HookAuctionHouse()
    if addon.reagentBankAuctionHooked or not C_AuctionHouse then return end
    addon.reagentBankAuctionHooked = true
    if C_AuctionHouse.ConfirmCommoditiesPurchase then
        hooksecurefunc(C_AuctionHouse, "ConfirmCommoditiesPurchase", function(id, amount)
            buyingCommodity = { id = id, amount = amount }
        end)
    end
    if C_AuctionHouse.PlaceBid and C_AuctionHouse.GetAuctionInfoByID then
        hooksecurefunc(C_AuctionHouse, "PlaceBid", function(auctionID)
            local ok, info = pcall(C_AuctionHouse.GetAuctionInfoByID, auctionID)
            if ok and info and info.itemKey then
                buyingAuctions[auctionID] = { id = info.itemKey.itemID, amount = info.quantity or 1 }
            end
        end)
    end
end

-- Widgets ---------------------------------------------------------------------------------------------------------------

local function NewButton(parent, width, text, onClick)
    local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
    b:SetSize(width, 22)
    b:SetText(text)
    b:SetScript("OnClick", onClick)
    return b
end

local function NewEditBox(parent, width)
    local e = CreateFrame("EditBox", nil, parent, "InputBoxTemplate")
    e:SetSize(width, 20)
    e:SetAutoFocus(false)
    e:SetScript("OnEscapePressed", e.ClearFocus)
    return e
end

local function NewNumberBox(parent, width, value)
    local e = NewEditBox(parent, width)
    e:SetNumeric(true)
    e:SetMaxLetters(7)
    e:SetText(tostring(value))
    return e
end

local function NewLabel(parent, template)
    local f = parent:CreateFontString(nil, "OVERLAY", template or "GameFontHighlightSmall")
    f:SetJustifyH("LEFT")
    return f
end

local function MakeMovable(frame, key)
    frame:SetMovable(true)
    frame:EnableMouse(true)
    frame:SetClampedToScreen(true)
    frame:RegisterForDrag("LeftButton")
    frame:SetScript("OnDragStart", frame.StartMoving)
    frame:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        local point, _, relative, x, y = self:GetPoint(1)
        DB()[key] = { point, relative, x, y }
    end)
end

local function Place(frame, key, default)
    local saved = DB()[key]
    frame:ClearAllPoints()
    if saved then frame:SetPoint(saved[1], UIParent, saved[2], saved[3], saved[4]) else default(frame) end
end

local function NewWindow(name, width, height, title, key)
    local f = CreateFrame("Frame", name, UIParent, "BasicFrameTemplateWithInset")
    f:SetSize(width, height)
    f:SetFrameStrata("HIGH")
    f:Hide()
    MakeMovable(f, key)
    local label = f.TitleText or f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    if not f.TitleText then label:SetPoint("TOP", 0, -5) end
    label:SetText(title)
    return f
end

-- A column of item rows with mouse wheel scrolling. fill(row, entry) draws one.
local function NewRows(parent, count, width, height, onClick)
    local rows = { offset = 0, entries = {} }
    for i = 1, count do
        local row = CreateFrame("Button", nil, parent)
        row:SetSize(width, height)
        row:RegisterForClicks("AnyUp")
        row.icon = row:CreateTexture(nil, "ARTWORK")
        row.icon:SetSize(height - 2, height - 2)
        row.icon:SetPoint("LEFT", 2, 0)
        row.amount = NewLabel(row)
        row.amount:SetJustifyH("RIGHT")
        row.amount:SetPoint("RIGHT", -4, 0)
        row.label = NewLabel(row)
        row.label:SetPoint("LEFT", row.icon, "RIGHT", 4, 0)
        row.label:SetPoint("RIGHT", row.amount, "LEFT", -4, 0)
        row.mark = row:CreateTexture(nil, "BACKGROUND")
        row.mark:SetAllPoints()
        row.mark:SetColorTexture(1, 0.82, 0, 0.18)
        row:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
        row:SetScript("OnClick", function(self, button)
            if self.entry then onClick(self.entry, button) end
        end)
        row:SetScript("OnEnter", function(self)
            if not self.entry or not self.entry.id then return end
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            if GameTooltip.SetItemByID then GameTooltip:SetItemByID(self.entry.id) end
            GameTooltip:Show()
        end)
        row:SetScript("OnLeave", function() GameTooltip:Hide() end)
        rows[i] = row
    end
    function rows.Draw()
        local most = math.max(0, #rows.entries - count)
        rows.offset = math.max(0, math.min(rows.offset, most))
        for i = 1, count do
            local row, entry = rows[i], rows.entries[i + rows.offset]
            row.entry = entry
            if entry then
                row.label:SetText(entry.text)
                row.amount:SetText(entry.amount or "")
                row.icon:SetTexture(entry.icon)
                row.icon:SetShown(entry.icon ~= nil)
                row.mark:SetShown(entry.marked or false)
            end
            row:SetShown(entry ~= nil)
        end
    end
    function rows.Set(entries)
        rows.entries = entries
        rows.Draw()
    end
    function rows.Wheel(_, delta)
        rows.offset = rows.offset - delta * 3
        rows.Draw()
    end
    return rows
end

local function ItemEntry(id, amount)
    local name, icon = ItemName(id)
    return { id = id, text = ItemLabel(id), name = name or "", icon = icon or 134400, amount = amount, count = tonumber(amount) or 0 }
end

local function SortEntries(entries)
    local mode = DB().sort
    table.sort(entries, function(a, b)
        if mode == "amount" and a.count ~= b.count then return a.count > b.count end
        if mode == "name" and a.name ~= b.name then return a.name < b.name end
        return a.id < b.id
    end)
end

-- The window ------------------------------------------------------------------------------------------------------------

local function CreateWindow()
    window = NewWindow("EverlakeReagentBank", 580, 468, "Reagent Bank", "window")
    Place(window, "window", function(f) f:SetPoint("CENTER") end)
    if UISpecialFrames then table.insert(UISpecialFrames, "EverlakeReagentBank") end

    window.categories = NewRows(window, 17, 170, 20, function(entry)
        category, view, preview, selected = entry.category, "bank", nil, nil
        window.rows.offset = 0
        Refresh()
    end)
    for i, row in ipairs(window.categories) do row:SetPoint("TOPLEFT", 12, -34 - (i - 1) * 20) end

    window.search = NewEditBox(window, 220)
    window.search:SetPoint("TOPLEFT", 206, -32)
    window.search:SetScript("OnTextChanged", function() window.rows.offset = 0 Refresh() end)

    window.sort = NewButton(window, 110, "", function()
        local db = DB()
        for i, mode in ipairs(SORTS) do
            if mode == db.sort then db.sort = SORTS[i % #SORTS + 1] break end
        end
        Refresh()
    end)
    window.sort:SetPoint("TOPRIGHT", -14, -31)

    window.rows = NewRows(window, 12, 360, 24, function(entry, button)
        if view == "list" then
            if button == "RightButton" then SetListAmount(entry.id, 0) else selected = entry.id SearchAuctionHouse(entry.id) Refresh() end
        elseif view == "bank" then
            selected = entry.id
            if button == "RightButton" then Withdraw(entry.id, MaxStack(entry.id)) end
            Refresh()
        end
    end)
    for i, row in ipairs(window.rows) do row:SetPoint("TOPLEFT", 200, -58 - (i - 1) * 24) end
    window:EnableMouseWheel(true)
    window:SetScript("OnMouseWheel", window.rows.Wheel)

    window.empty = NewLabel(window, "GameFontDisable")
    window.empty:SetPoint("TOPLEFT", 206, -70)

    window.amount = NewNumberBox(window, 60, 1)
    window.amount:SetPoint("TOPLEFT", 208, -352)
    window.withdraw = NewButton(window, 74, "Withdraw", function() if selected then Withdraw(selected, window.amount:GetNumber()) end end)
    window.withdraw:SetPoint("LEFT", window.amount, "RIGHT", 6, 0)
    window.stack = NewButton(window, 56, "Stack", function() if selected then Withdraw(selected, MaxStack(selected)) end end)
    window.stack:SetPoint("LEFT", window.withdraw, "RIGHT", 2, 0)
    window.all = NewButton(window, 44, "All", function() if selected then Withdraw(selected, BankCount(selected)) end end)
    window.all:SetPoint("LEFT", window.stack, "RIGHT", 2, 0)
    window.add = NewButton(window, 100, "To buy list", function()
        if not selected then return end
        if view == "list" then SetListAmount(selected, window.amount:GetNumber()) else AddToList(selected, window.amount:GetNumber()) end
    end)
    window.add:SetPoint("LEFT", window.all, "RIGHT", 2, 0)

    window.deposit = NewButton(window, 130, "", function()
        if view == "preview" then ConfirmDeposit() else StartDeposit() end
    end)
    window.deposit:SetPoint("TOPLEFT", 200, -380)
    window.withdrawAll = NewButton(window, 130, "", function()
        if view == "preview" then
            view, preview = "bank", nil
            Refresh()
        elseif view == "list" then
            local db = DB()
            db.list, db.bought = {}, {}
            Refresh()
            RefreshList()
        else
            Send(category == 0 and "rbank withdraw all" or ("rbank withdraw category " .. category))
        end
    end)
    window.withdrawAll:SetPoint("LEFT", window.deposit, "RIGHT", 4, 0)
    window.undo = NewButton(window, 90, "Undo", Undo)
    window.undo:SetPoint("LEFT", window.withdrawAll, "RIGHT", 4, 0)

    window.listButton = NewButton(window, 160, "", function()
        view, selected = view == "list" and "bank" or "list", nil
        window.rows.offset = 0
        Refresh()
    end)
    window.listButton:SetPoint("TOPLEFT", 14, -380)

    window.previewBox = CreateFrame("CheckButton", nil, window, "UICheckButtonTemplate")
    window.previewBox:SetSize(22, 22)
    window.previewBox:SetPoint("TOPLEFT", 14, -404)
    window.previewBox:SetScript("OnClick", function(self) DB().preview = self:GetChecked() and true or false end)
    window.previewLabel = NewLabel(window)
    window.previewLabel:SetPoint("LEFT", window.previewBox, "RIGHT", 2, 0)
    window.previewLabel:SetText("Show deposits first")

    window.where = NewLabel(window)
    window.where:SetPoint("TOPLEFT", 206, -408)
    window.status = NewLabel(window, "GameFontNormalSmall")
    window.status:SetPoint("BOTTOMLEFT", 16, 14)
    window.status:SetPoint("BOTTOMRIGHT", -16, 14)

    window:SetScript("OnShow", function()
        window.status:SetText("")
        view, preview = "bank", nil
        Refresh()
        RequestBank()
    end)
end

function Refresh()
    if not window or not window:IsShown() then return end
    local db = DB()

    local totals = { [0] = 0 }
    for _, item in pairs(bank) do
        totals[0] = totals[0] + item.amount
        totals[item.category] = (totals[item.category] or 0) + item.amount
    end
    local cats = { { category = 0, text = "Everything", amount = totals[0], marked = category == 0 } }
    for _, c in ipairs(CATEGORIES) do
        local amount = totals[c[1]]
        if amount or category == c[1] then
            cats[#cats + 1] = { category = c[1], text = c[2], amount = amount or 0, marked = category == c[1] }
        end
    end
    window.categories.Set(cats)

    local entries, search = {}, (window.search:GetText() or ""):lower()
    local empty = loaded and "Nothing stored here." or "Asking the server..."
    local function Take(id, amount)
        local entry = ItemEntry(id, amount)
        if search == "" or entry.name:lower():find(search, 1, true) then
            entry.marked = selected == id
            entries[#entries + 1] = entry
        end
    end
    if view == "list" then
        empty = "The shopping list is empty."
        for id, amount in pairs(db.list) do
            Take(id, amount)
            local entry = entries[#entries]
            if entry and entry.id == id then
                entry.amount = string.format("%d  (bags %d, bank %d)", amount, BagCount(id), BankCount(id))
            end
        end
    elseif view == "preview" then
        empty = "Nothing in your bags goes in the reagent bank."
        for id, amount in pairs(preview.items) do Take(id, amount) end
    else
        for id, item in pairs(bank) do
            if category == 0 or item.category == category then Take(id, item.amount) end
        end
    end
    SortEntries(entries)
    window.rows.Set(entries)
    window.empty:SetText(#entries == 0 and empty or "")

    window.sort:SetText("Sort: " .. db.sort)
    window.where:SetText(atNpc and TEXT_AT or TEXT_NOT_AT)
    window.where:SetTextColor(atNpc and 0.3 or 0.7, atNpc and 1 or 0.7, atNpc and 0.3 or 0.7)
    window.previewBox:SetChecked(db.preview)
    window.listButton:SetText(view == "list" and "Back to the bank" or "Shopping list")
    window.add:SetText(view == "list" and "Set amount" or "To buy list")

    local scope = category == 0 and "all" or "category"
    if view == "preview" then
        window.deposit:SetText("Deposit " .. Total(preview.items))
        window.withdrawAll:SetText("Cancel")
        window.deposit:SetEnabled(atNpc and next(preview.items) ~= nil)
    else
        window.deposit:SetText("Deposit " .. scope)
        window.withdrawAll:SetText(view == "list" and "Clear list" or ("Withdraw " .. scope))
        window.deposit:SetEnabled(atNpc and view == "bank")
    end
    local stored = selected ~= nil and BankCount(selected) > 0
    window.withdraw:SetEnabled(stored)
    window.stack:SetEnabled(stored)
    window.all:SetEnabled(stored)
    window.add:SetEnabled(selected ~= nil)
    window.undo:SetEnabled(lastMoves ~= nil and (lastMoves.deposit or atNpc))
end

local function Toggle()
    if not window then CreateWindow() end
    window:SetShown(not window:IsShown())
end

local function OpenForDeposit()
    if not window then CreateWindow() end
    category = 0
    window:Show()
    StartDeposit()
end

local function AskWhere()
    if window and window:IsShown() then Send("rbank at", true) end
end

-- At innkeepers and bankers ---------------------------------------------------------------------------------------------

local npcButtons = {}
function addon.ReagentBankShowNpcButton(shown)
    for _, name in ipairs({ "BankFrame", "GossipFrame", "MerchantFrame" }) do
        local frame = _G[name]
        local button = npcButtons[name]
        if frame and shown and frame:IsShown() and not button then
            button = NewButton(frame, 140, "Deposit reagents", OpenForDeposit)
            button:SetPoint("BOTTOMRIGHT", frame, "TOPRIGHT", -24, 0)
            npcButtons[name] = button
        end
        if button then button:SetShown(shown) end
    end
end

-- The profession window -------------------------------------------------------------------------------------------------

local function ShownRecipe()
    local frame = _G.ProfessionsFrame
    local page = frame and frame:IsShown() and frame.CraftingPage
    if not page or not page:IsVisible() then return end
    local form = page.SchematicForm
    if not form then return end
    local info = form.currentRecipeInfo
    if not info and form.GetRecipeInfo then
        local ok, result = pcall(form.GetRecipeInfo, form)
        info = ok and result or nil
    end
    return info and info.recipeID, info and info.name
end

local function Reagents(recipe)
    local ok, schematic = pcall(C_TradeSkillUI.GetRecipeSchematic, recipe, false)
    local list = {}
    if not ok or not schematic or not schematic.reagentSlotSchematics then return list end
    for _, slot in ipairs(schematic.reagentSlotSchematics) do
        local basic = slot.reagentType == nil or slot.reagentType == 1
        local reagent = basic and slot.reagents and slot.reagents[1]
        if reagent and reagent.itemID and (slot.quantityRequired or 0) > 0 then
            list[#list + 1] = { id = reagent.itemID, amount = slot.quantityRequired }
        end
    end
    return list
end

local shownRecipe
local function CraftNeeds()
    local withdraw, buy = {}, {}
    if not shownRecipe then return withdraw, buy end
    local count = math.max(1, craftPanel.count:GetNumber())
    for _, reagent in ipairs(Reagents(shownRecipe)) do
        local missing = reagent.amount * count - BagCount(reagent.id)
        if missing > 0 then
            local fromBank = math.min(missing, BankCount(reagent.id))
            if fromBank > 0 then withdraw[reagent.id] = (withdraw[reagent.id] or 0) + fromBank end
            if missing > fromBank then buy[reagent.id] = (buy[reagent.id] or 0) + missing - fromBank end
        end
    end
    return withdraw, buy
end

local function CreateCraftPanel()
    craftPanel = NewWindow("EverlakeReagentBankCraft", 340, 240, "Reagent Bank", "craft")
    craftPanel.rows = NewRows(craftPanel, 8, 312, 18, function() end)
    for i, row in ipairs(craftPanel.rows) do row:SetPoint("TOPLEFT", 14, -32 - (i - 1) * 18) end
    local label = NewLabel(craftPanel)
    label:SetPoint("BOTTOMLEFT", 16, 40)
    label:SetText("Crafts")
    craftPanel.count = NewNumberBox(craftPanel, 44, 1)
    craftPanel.count:SetPoint("LEFT", label, "RIGHT", 10, 0)
    craftPanel.count:SetScript("OnTextChanged", function() RefreshCraft() end)
    craftPanel.withdraw = NewButton(craftPanel, 150, "Withdraw missing", function() SendItems("rbank withdraw items", (CraftNeeds())) end)
    craftPanel.withdraw:SetPoint("BOTTOMLEFT", 12, 12)
    craftPanel.buy = NewButton(craftPanel, 150, "Add to buy list", function()
        local _, buy = CraftNeeds()
        for id, amount in pairs(buy) do AddToList(id, amount) end
        local total = Total(buy)
        if total > 0 then Print(string.format("%d reagents added to the shopping list.", total)) end
    end)
    craftPanel.buy:SetPoint("LEFT", craftPanel.withdraw, "RIGHT", 8, 0)
end

function RefreshCraft()
    if not craftPanel or not craftPanel:IsShown() or not shownRecipe then return end
    local count = math.max(1, craftPanel.count:GetNumber())
    local entries = {}
    for _, reagent in ipairs(Reagents(shownRecipe)) do
        local need, bags, stored = reagent.amount * count, BagCount(reagent.id), BankCount(reagent.id)
        local color = bags >= need and "ffffff" or (bags + stored >= need and "40ff40" or "ff8040")
        local entry = ItemEntry(reagent.id)
        entry.amount = string.format("|cff%s%d/%d  +%d bank|r", color, bags, need, stored)
        entries[#entries + 1] = entry
    end
    craftPanel.rows.Set(entries)
    local withdraw, buy = CraftNeeds()
    craftPanel.withdraw:SetEnabled(next(withdraw) ~= nil)
    craftPanel.buy:SetEnabled(next(buy) ~= nil)
end

local function CheckRecipe()
    local recipe, name = ShownRecipe()
    if recipe == shownRecipe then return end
    shownRecipe = recipe
    if not recipe or #Reagents(recipe) == 0 then
        if craftPanel then craftPanel:Hide() end
        return
    end
    if not craftPanel then CreateCraftPanel() end
    if craftPanel.TitleText then craftPanel.TitleText:SetText(name or "Reagent Bank") end
    if not craftPanel:IsShown() then
        Place(craftPanel, "craft", function(f) f:SetPoint("TOPLEFT", _G.ProfessionsFrame, "BOTTOMLEFT", 0, 0) end)
        craftPanel:Show()
    end
    if not loaded then RequestBank(true) end
    RefreshCraft()
end

-- The auction house -----------------------------------------------------------------------------------------------------

function RefreshList()
    if not listPanel or not listPanel:IsShown() then return end
    local entries = {}
    for id, amount in pairs(DB().list) do entries[#entries + 1] = ItemEntry(id, amount) end
    SortEntries(entries)
    listPanel.rows.Set(entries)
    listPanel.empty:SetShown(#entries == 0)
end

local function ShowListPanel()
    if not next(DB().list) then return end
    if not listPanel then
        listPanel = NewWindow("EverlakeReagentBankList", 260, 330, "Shopping List", "listPanel")
        listPanel.rows = NewRows(listPanel, 13, 236, 20, function(entry, button)
            if button == "RightButton" then SetListAmount(entry.id, 0) else SearchAuctionHouse(entry.id) end
        end)
        for i, row in ipairs(listPanel.rows) do row:SetPoint("TOPLEFT", 12, -32 - (i - 1) * 20) end
        listPanel:EnableMouseWheel(true)
        listPanel:SetScript("OnMouseWheel", listPanel.rows.Wheel)
        listPanel.empty = NewLabel(listPanel, "GameFontDisable")
        listPanel.empty:SetPoint("TOPLEFT", 18, -40)
        listPanel.empty:SetText("Everything is bought.")
        local hint = NewLabel(listPanel)
        hint:SetPoint("BOTTOMLEFT", 16, 12)
        hint:SetText("Click to search, right-click to remove")
    end
    Place(listPanel, "listPanel", function(f)
        if _G.AuctionHouseFrame then f:SetPoint("TOPLEFT", _G.AuctionHouseFrame, "TOPRIGHT", 8, 0) else f:SetPoint("CENTER") end
    end)
    listPanel:Show()
    RefreshList()
end

-- Bags and tooltips -----------------------------------------------------------------------------------------------------

-- One button, moved onto whichever window shows the backpack each time a bag window opens: the combined bags window, or the
-- separate window holding bag 0 (those windows are reused, so ContainerFrame1 may hold any bag).
local bagButton
local function BagButton()
    if bagButton then return bagButton end
    local b = CreateFrame("Button", nil, UIParent)
    b:SetSize(18, 18)
    b:SetNormalTexture("Interface\\Icons\\INV_Misc_Bag_10")
    b:SetHighlightTexture("Interface\\Buttons\\ButtonHilight-Square", "ADD")
    b:SetScript("OnClick", Toggle)
    b:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_LEFT")
        GameTooltip:SetText("Reagent Bank")
        GameTooltip:Show()
    end)
    b:SetScript("OnLeave", function() GameTooltip:Hide() end)
    b:Hide()
    bagButton = b
    return b
end

local function BagIdOf(frame)
    if frame.GetBagID then
        local ok, id = pcall(frame.GetBagID, frame)
        if ok and id then return id end
    end
    return frame.GetID and frame:GetID()
end

-- the window that shows the backpack now, if any
local function BackpackWindow()
    local combined = _G.ContainerFrameCombinedBags
    if combined and combined:IsShown() then return combined end
    for i = 1, (_G.NUM_CONTAINER_FRAMES or 13) do
        local frame = _G["ContainerFrame" .. i]
        if frame and frame:IsShown() and BagIdOf(frame) == 0 then return frame end
    end
end

local bagHooked = {}
local PlaceBagButton
local function HookBagWindows()
    local frames = { _G.ContainerFrameCombinedBags }
    for i = 1, (_G.NUM_CONTAINER_FRAMES or 13) do frames[#frames + 1] = _G["ContainerFrame" .. i] end
    for _, frame in ipairs(frames) do
        if frame and not bagHooked[frame] then
            bagHooked[frame] = true
            frame:HookScript("OnShow", function() C_Timer.After(0, PlaceBagButton) end)
            frame:HookScript("OnHide", function() C_Timer.After(0, PlaceBagButton) end)
        end
    end
end

PlaceBagButton = function()
    HookBagWindows()
    local b = BagButton()
    local frame = BackpackWindow()
    if not frame then
        b:Hide()
        return
    end
    b:SetParent(frame)
    b:ClearAllPoints()
    -- left of the window's close button when it has one, else in from its top-right corner
    local close = frame.CloseButton or (frame.GetName and frame:GetName() and _G[frame:GetName() .. "CloseButton"])
    if close and close.IsShown and close:IsShown() then
        b:SetPoint("RIGHT", close, "LEFT", -2, 0)
    else
        b:SetPoint("TOPRIGHT", frame, "TOPRIGHT", -30, -3)
    end
    b:SetFrameStrata(frame:GetFrameStrata())
    b:SetFrameLevel(frame:GetFrameLevel() + 20)
    b:Show()
end

local function AddBagButtons()
    HookBagWindows()
    for _, name in ipairs({ "OpenAllBags", "ToggleAllBags", "OpenBackpack", "ToggleBackpack", "OpenBag", "ToggleBag" }) do
        if type(_G[name]) == "function" then
            hooksecurefunc(name, function() C_Timer.After(0, PlaceBagButton) end)
        end
    end
    PlaceBagButton()
end

-- /rbank where: what the bag button found, to tell why it does not show
local function ReportBagButton()
    local frame = BackpackWindow()
    local b = bagButton
    Print("Backpack window: " .. (frame and (frame:GetName() or "unnamed") or "none open"))
    Print("ContainerFrameCombinedBags: " .. (_G.ContainerFrameCombinedBags and (_G.ContainerFrameCombinedBags:IsShown() and "shown" or "hidden") or "missing"))
    if b then
        local parent = b:GetParent()
        Print(string.format("Button: shown %s, visible %s, parent %s, level %d, strata %s", tostring(b:IsShown()), tostring(b:IsVisible()),
            parent and (parent:GetName() or "unnamed") or "none", b:GetFrameLevel(), b:GetFrameStrata()))
    else
        Print("Button: not made yet")
    end
end

if TooltipDataProcessor and TooltipDataProcessor.AddTooltipPostCall and Enum and Enum.TooltipDataType then
    TooltipDataProcessor.AddTooltipPostCall(Enum.TooltipDataType.Item, function(tooltip, data)
        if tooltip ~= GameTooltip and tooltip ~= ItemRefTooltip then return end
        local id = data and data.id
        if not id or IsSecret(id) then return end
        local count = BankCount(id)
        if count > 0 then tooltip:AddDoubleLine("Reagent bank", count, 0.4, 0.8, 1, 1, 1, 1) end
    end)
end

-- Events ----------------------------------------------------------------------------------------------------------------

local events = CreateFrame("Frame")
for _, e in ipairs({ "PLAYER_LOGIN", "PLAYER_ENTERING_WORLD", "CHAT_MSG_ADDON", "GOSSIP_SHOW", "BANKFRAME_OPENED", "MERCHANT_SHOW",
        "GOSSIP_CLOSED", "BANKFRAME_CLOSED", "MERCHANT_CLOSED", "BAG_UPDATE_DELAYED", "ITEM_DATA_LOAD_RESULT", "AUCTION_HOUSE_SHOW",
        "AUCTION_HOUSE_CLOSED", "COMMODITY_PURCHASE_SUCCEEDED", "COMMODITY_PURCHASE_FAILED", "AUCTION_HOUSE_PURCHASE_COMPLETED" }) do
    pcall(events.RegisterEvent, events, e)
end

local drawDue = false
local function DrawSoon()
    if drawDue then return end
    drawDue = true
    C_Timer.After(0.2, function()
        drawDue = false
        Refresh()
        RefreshCraft()
        RefreshList()
    end)
end

events:SetScript("OnEvent", function(_, event, ...)
    if event == "CHAT_MSG_ADDON" then
        local prefix, text = ...
        if not IsSecret(prefix) and prefix == PREFIX then HandleMessage(text) end
    elseif event == "PLAYER_LOGIN" then
        DB()
        pcall(C_ChatInfo.RegisterAddonMessagePrefix, PREFIX)
        AddBagButtons()
    elseif event == "PLAYER_ENTERING_WORLD" then
        -- once, for the tooltips; later answers keep it fresh
        if not loaded then C_Timer.After(5, function() if not loaded then RequestBank(true) end end) end
    elseif event == "GOSSIP_SHOW" or event == "BANKFRAME_OPENED" or event == "MERCHANT_SHOW" then
        Send("rbank at", true)
    elseif event == "GOSSIP_CLOSED" or event == "BANKFRAME_CLOSED" or event == "MERCHANT_CLOSED" then
        addon.ReagentBankShowNpcButton(false)
    elseif event == "BAG_UPDATE_DELAYED" or event == "ITEM_DATA_LOAD_RESULT" then
        DrawSoon()
    elseif event == "AUCTION_HOUSE_SHOW" then
        HookAuctionHouse()
        ShowListPanel()
    elseif event == "AUCTION_HOUSE_CLOSED" then
        if listPanel then listPanel:Hide() end
        buyingCommodity, buyingAuctions = nil, {}
    elseif event == "COMMODITY_PURCHASE_SUCCEEDED" then
        if buyingCommodity then Bought(buyingCommodity.id, buyingCommodity.amount) end
        buyingCommodity = nil
    elseif event == "COMMODITY_PURCHASE_FAILED" then
        buyingCommodity = nil
    elseif event == "AUCTION_HOUSE_PURCHASE_COMPLETED" then
        local buy = buyingAuctions[...]
        if buy then
            buyingAuctions[...] = nil
            Bought(buy.id, buy.amount)
        end
    end
end)

-- the recipe shown: there is no event for picking one in the list
if C_Timer and C_Timer.NewTicker then
    C_Timer.NewTicker(0.4, function()
        if shownRecipe or (_G.ProfessionsFrame and _G.ProfessionsFrame:IsShown()) then CheckRecipe() end
    end)
end

-- walking up to an innkeeper or a banker, or away, with the window open
if C_Timer and C_Timer.NewTicker then C_Timer.NewTicker(3, AskWhere) end

-- /rbank, /rbank deposit, /rbank list, /rbank craft, /rbank reset, /rbank where
SLASH_EVERLAKERBANK1 = "/rbank"
SlashCmdList.EVERLAKERBANK = function(msg)
    local cmd = (msg or ""):lower():match("^%s*(%S*)")
    if cmd == "deposit" then
        OpenForDeposit()
    elseif cmd == "craft" then
        if shownRecipe then SendItems("rbank withdraw items", (CraftNeeds())) else Print("Open a profession and pick a recipe first.") end
    elseif cmd == "list" then
        if not next(DB().list) then Print("The shopping list is empty.") end
        for id, amount in pairs(DB().list) do Print(string.format("%s x%d", ItemLabel(id), amount)) end
    elseif cmd == "where" then
        ReportBagButton()
    elseif cmd == "reset" then
        local db = DB()
        db.window, db.craft, db.listPanel = nil, nil, nil
        if window then Place(window, "window", function(f) f:SetPoint("CENTER") end) end
    else
        Toggle()
    end
end
