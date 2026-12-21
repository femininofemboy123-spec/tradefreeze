--=====================================================================
--  MM2 Trade Freeze v6 — ALLOWLIST
--  Congelado: engole TODA chamada de trade, menos as permitidas
--  (add e accept). O que nao foi aprendido, fica bloqueado.
--  MODE "block": engole tudo. MODE "replay": nao bloqueia, reenvia.
--=====================================================================

if getgenv and getgenv().MM2TradeFreezeV6 and getgenv().MM2TradeFreezeV6.Unload then
    pcall(getgenv().MM2TradeFreezeV6.Unload)
end

local Players           = game:GetService("Players")
local RunService        = game:GetService("RunService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService  = game:GetService("UserInputService")

local LocalPlayer = Players.LocalPlayer
local PlayerGui   = LocalPlayer:WaitForChild("PlayerGui")

local updateStatus

local CFG = {
    MODE         = "selective",
    KEYWORDS     = { "trade", "offer", "troca" },
    POLL         = 0.10,
    REPLAY_DELAY = 0.20,
    COOLDOWN     = 0.45,
    SIG_WINDOW   = 1.5,
    MIN_CARD     = Vector2.new(20, 20),
    MAX_CARD     = Vector2.new(400, 400),
    VERBOSE      = true,
}

local State = {
    frozen     = false,
    overlay    = nil,
    layer      = nil,
    container  = nil,
    hidden     = {},
    remotes    = {},
    allow      = { add = {}, accept = {} },
    seenRemove = {},
    addQueue   = {},
    pending    = nil,
    lastCall   = nil,
    learnNext  = nil,
    suppressed = false,
    lastFire   = 0,
    lastCount  = 0,
    readds     = 0,
    blocked    = 0,
    conns      = {},
    ui         = nil,
}

local function log(...)
    if CFG.VERBOSE then print("[MM2TF]", ...) end
end

local function reportError(stage, err)
    warn("[MM2TF] falha em " .. stage .. ": " .. tostring(err))
    pcall(function()
        local sg = Instance.new("ScreenGui")
        sg.Name = "MM2TFError"
        sg.DisplayOrder = 20000
        sg.Parent = PlayerGui
        local f = Instance.new("Frame")
        f.Size = UDim2.fromOffset(440, 130)
        f.Position = UDim2.new(0, 20, 0, 20)
        f.BackgroundColor3 = Color3.fromRGB(70, 24, 24)
        f.Parent = sg
        local t = Instance.new("TextLabel")
        t.Size = UDim2.new(1, -16, 1, -16)
        t.Position = UDim2.fromOffset(8, 8)
        t.BackgroundTransparency = 1
        t.TextWrapped = true
        t.Font = Enum.Font.Code
        t.TextSize = 12
        t.TextColor3 = Color3.new(1, 1, 1)
        t.TextXAlignment = Enum.TextXAlignment.Left
        t.TextYAlignment = Enum.TextYAlignment.Top
        t.Text = "MM2TF erro em " .. stage .. ":\n" .. tostring(err)
        t.Parent = f
    end)
end

--=====================================================================
-- DETECCAO
--=====================================================================
local function matches(name)
    if type(name) ~= "string" then return false end
    local l = string.lower(name)
    for _, k in ipairs(CFG.KEYWORDS) do
        if string.find(l, k, 1, true) then return true end
    end
    return false
end

local function isCard(obj, c)
    if not obj or not obj:IsA("GuiObject") or obj == c then return false end
    local s = obj.AbsoluteSize
    if s.X < CFG.MIN_CARD.X or s.Y < CFG.MIN_CARD.Y then return false end
    if s.X > CFG.MAX_CARD.X or s.Y > CFG.MAX_CARD.Y then return false end
    if obj:IsA("ImageLabel") or obj:IsA("ImageButton") then return true end
    for _, d in ipairs(obj:GetDescendants()) do
        if d:IsA("ImageLabel") or d:IsA("ImageButton")
            or d:IsA("ViewportFrame") or d:IsA("TextLabel") then
            return true
        end
    end
    return false
end

local function hasCardAncestor(obj, c)
    local p = obj.Parent
    while p and p ~= c do
        if isCard(p, c) then return true end
        p = p.Parent
    end
    return false
end

local function findGui()
    local best, bestScore
    for _, d in ipairs(PlayerGui:GetDescendants()) do
        if d:IsA("ScreenGui") and d.Enabled ~= false then
            local score = 0
            for _, c in ipairs(d:GetDescendants()) do
                if isCard(c, d) then score = score + 1 end
            end
            if score > 0 and matches(d.Name) then score = score + 100 end
            if score > 0 and (not bestScore or score > bestScore) then
                best, bestScore = d, score
            end
        end
    end
    return best
end

local function findContainer(gui)
    local list = {}
    for _, d in ipairs(gui:GetDescendants()) do
        if d:IsA("GuiObject") and d.AbsoluteSize.X > 60 and d.AbsoluteSize.Y > 60 then
            for _, c in ipairs(d:GetChildren()) do
                if isCard(c, d) then table.insert(list, d) break end
            end
        end
    end
    table.sort(list, function(a, b) return a.AbsolutePosition.X < b.AbsolutePosition.X end)
    return list[1]
end

local function cardsOf(c)
    local out = {}
    for _, o in ipairs(c:GetDescendants()) do
        if isCard(o, c) and not hasCardAncestor(o, c) then table.insert(out, o) end
    end
    return out
end

local function refreshRemotes()
    for _, d in ipairs(ReplicatedStorage:GetDescendants()) do
        if (d:IsA("RemoteEvent") or d:IsA("RemoteFunction")) and matches(d.Name) then
            State.remotes[d] = true
        end
    end
end

--=====================================================================
-- ASSINATURAS
--=====================================================================
local function sigOf(args)
    local parts = { tostring(args.n) }
    for i = 1, args.n do
        local v = args[i]
        if typeof(v) == "string" then
            parts[#parts + 1] = "s:" .. v
        else
            parts[#parts + 1] = typeof(v)
        end
    end
    return table.concat(parts, "|")
end

local function markAllow(kind, remote, sig)
    local set = State.allow[kind]
    set[remote] = set[remote] or {}
    set[remote][sig] = true
    State.remotes[remote] = true
end

local function hasAllow(kind, remote, sig)
    local set = State.allow[kind][remote]
    return set ~= nil and set[sig] == true
end

local function countSigs(tbl)
    local n = 0
    for _, set in pairs(tbl) do
        for _ in pairs(set) do n = n + 1 end
    end
    return n
end

--=====================================================================
-- HOOK
--=====================================================================
local function installHook()
    local mt = getrawmetatable(game)
    local old = mt.__namecall
    setreadonly(mt, false)
    mt.__namecall = newcclosure(function(self, ...)
        local method = getnamecallmethod()
        local isFire = method == "FireServer" or method == "InvokeServer"

        if isFire and not State.suppressed and typeof(self) == "Instance" then
            if State.remotes[self] or matches(self.Name) then
                State.remotes[self] = true
                local args = table.pack(...)
                local sig = sigOf(args)

                if State.learnNext then
                    markAllow(State.learnNext, self, sig)
                    log("aprendido", State.learnNext, "->", self.Name, sig)
                    State.learnNext = nil
                    if updateStatus then updateStatus() end
                end

                if State.frozen then
                    if CFG.MODE == "block" then
                        State.blocked = State.blocked + 1
                        return
                    end
                    if CFG.MODE == "selective"
                        and not hasAllow("add", self, sig)
                        and not hasAllow("accept", self, sig) then
                        State.blocked = State.blocked + 1
                        log("engolido", method, self.Name, sig)
                        return
                    end
                end

                State.lastCall = { remote = self, sig = sig, t = os.clock() }
                State.pending  = { remote = self, args = args, sig = sig }
            end
        end
        return old(self, ...)
    end)
    setreadonly(mt, true)
    log("hook instalado")
end

--=====================================================================
-- REDE DE SEGURANCA
--=====================================================================
local function replayLastAdd()
    if not State.frozen or CFG.MODE == "block" then return end
    if os.clock() - State.lastFire < CFG.COOLDOWN then return end
    local entry = State.addQueue[#State.addQueue]
    if not entry then return end
    State.lastFire = os.clock()
    State.suppressed = true
    local ok = pcall(function()
        entry.remote:FireServer(table.unpack(entry.args, 1, entry.args.n))
    end)
    State.suppressed = false
    if ok then
        State.readds = State.readds + 1
        log("re-add #" .. State.readds)
    end
end

--=====================================================================
-- CAMADA VISUAL
--=====================================================================
local function ensureOverlay()
    if State.overlay and State.overlay.Parent then return State.overlay end
    local sg = Instance.new("ScreenGui")
    sg.Name = "MM2TFV6Overlay"
    sg.ResetOnSpawn = false
    sg.IgnoreGuiInset = true
    sg.DisplayOrder = 10_000
    sg.Parent = PlayerGui
    State.overlay = sg
    return sg
end

local function makePassive(obj)
    pcall(function() obj.Interactable = false end)
    obj.Active = false
    obj.Selectable = false
    for _, d in ipairs(obj:GetDescendants()) do
        if d:IsA("GuiObject") then
            pcall(function() d.Interactable = false end)
            d.Active = false
            d.Selectable = false
        end
    end
end

local function syncLayer()
    local c, l = State.container, State.layer
    if not (c and c.Parent and l) then return end
    l.Position = UDim2.fromOffset(c.AbsolutePosition.X, c.AbsolutePosition.Y)
    l.Size = UDim2.fromOffset(c.AbsoluteSize.X, c.AbsoluteSize.Y)
end

local function paint(cards, c, layer)
    for _, ch in ipairs(layer:GetChildren()) do ch:Destroy() end
    for _, card in ipairs(cards) do
        local cl = card:Clone()
        cl.AnchorPoint = card.AnchorPoint
        cl.Position = UDim2.fromOffset(
            card.AbsolutePosition.X - c.AbsolutePosition.X,
            card.AbsolutePosition.Y - c.AbsolutePosition.Y)
        cl.Size = UDim2.fromOffset(card.AbsoluteSize.X, card.AbsoluteSize.Y)
        cl.Visible = true
        makePassive(cl)
        cl.Parent = layer
    end
end

local function hideOriginals()
    local c = State.container
    if not c then return end
    for _, o in ipairs(c:GetDescendants()) do
        if isCard(o, c) and o.Visible then
            o.Visible = false
            State.hidden[o] = true
        end
    end
end

local function restoreOriginals()
    for o in pairs(State.hidden) do
        if o.Parent then o.Visible = true end
    end
    table.clear(State.hidden)
end

--=====================================================================
-- NUCLEO
--=====================================================================
local function freeze()
    if State.frozen then return false, "ja congelado" end

    local gui = findGui()
    local c = gui and findContainer(gui)
    local cards = c and cardsOf(c) or {}

    State.container = c
    State.lastCount = #cards
    State.readds, State.blocked = 0, 0

    if c and #cards > 0 then
        local layer = Instance.new("Frame")
        layer.BackgroundTransparency = 1
        layer.ZIndex = 5
        layer.Parent = ensureOverlay()
        makePassive(layer)
        State.layer = layer
        syncLayer()
        paint(cards, c, layer)
        hideOriginals()
    end

    State.frozen = true
    updateStatus()
    log("congelado modo", CFG.MODE, "| overlay:", tostring(c ~= nil))
    return true
end

local function unfreeze()
    State.frozen = false
    restoreOriginals()
    if State.layer then State.layer:Destroy() State.layer = nil end
    State.container, State.pending = nil, nil
    updateStatus()
end

local acc = 0
State.conns[#State.conns + 1] = RunService.Heartbeat:Connect(function(dt)
    acc = acc + dt
    if acc < CFG.POLL then return end
    acc = 0

    if not State.frozen then return end
    if State.container and not State.container.Parent then
        unfreeze()
        updateStatus("Inactive (trade fechada)")
        return
    end
    if not State.container then return end

    syncLayer()
    hideOriginals()

    local n = #cardsOf(State.container)
    if n > State.lastCount then
        if State.pending then
            State.remotes[State.pending.remote] = true
            markAllow("add", State.pending.remote, State.pending.sig)
            table.insert(State.addQueue, State.pending)
            if #State.addQueue > 16 then table.remove(State.addQueue, 1) end
            State.pending = nil
        end
        State.lastCount = n
    elseif n < State.lastCount then
        State.lastCount = n
        local lc = State.lastCall
        if lc and os.clock() - lc.t < CFG.SIG_WINDOW then
            State.remotes[lc.remote] = true
            State.seenRemove[lc.remote] = State.seenRemove[lc.remote] or {}
            State.seenRemove[lc.remote][lc.sig] = true
        end
        task.delay(CFG.REPLAY_DELAY, replayLastAdd)
    end
end)

--=====================================================================
-- DIAGNOSTICO
--=====================================================================
local function dump()
    print("===== DETECCAO =====")
    local g = findGui()
    print("gui:", g and g:GetFullName() or "NAO ACHADA")
    if g then
        local c = findContainer(g)
        print("container:", c and c:GetFullName() or "NAO ACHADO")
        print("cards:", c and #cardsOf(c) or 0)
    end
    print("===== PERMITIDOS =====")
    print("add:", countSigs(State.allow.add), "accept:", countSigs(State.allow.accept))
    print("===== VIREMOS PASSAR =====")
    print("vistos:", countSigs(State.seenRemove), "| engolidos agora:", State.blocked)
    for r, set in pairs(State.seenRemove) do
        for s in pairs(set) do print("REM", r.Name, s) end
    end
    print("===== REMOTES =====")
    for _, d in ipairs(ReplicatedStorage:GetDescendants()) do
        if d:IsA("RemoteEvent") or d:IsA("RemoteFunction") then
            print(d.ClassName, d:GetFullName())
        end
    end
end

--=====================================================================
-- UI
--=====================================================================
local function makeButton(parent, text, color, order, cb)
    local b = Instance.new("TextButton")
    b.Size = UDim2.new(1, -24, 0, 30)
    b.Position = UDim2.new(0, 12, 0, 70 + (order - 1) * 34)
    b.BackgroundColor3 = color
    b.BorderSizePixel = 0
    b.Font = Enum.Font.GothamMedium
    b.TextSize = 13
    b.TextColor3 = Color3.fromRGB(235, 238, 245)
    b.Text = text
    b.Parent = parent
    Instance.new("UICorner", b).CornerRadius = UDim.new(0, 6)
    b.MouseButton1Click:Connect(cb)
    return b
end

local function buildUI()
    local sg = Instance.new("ScreenGui")
    sg.Name = "MM2TFV6UI"
    sg.ResetOnSpawn = false
    sg.DisplayOrder = 10_001
    sg.Parent = PlayerGui
    State.ui = sg

    local win = Instance.new("Frame")
    win.Size = UDim2.fromOffset(240, 314)
    win.Position = UDim2.new(0, 20, 0, 240)
    win.BackgroundColor3 = Color3.fromRGB(22, 24, 29)
    win.BorderSizePixel = 0
    win.Active = true
    win.Parent = sg
    Instance.new("UICorner", win).CornerRadius = UDim.new(0, 10)
    local st = Instance.new("UIStroke", win)
    st.Color = Color3.fromRGB(60, 66, 78)

    local title = Instance.new("Frame")
    title.Size = UDim2.new(1, 0, 0, 34)
    title.BackgroundColor3 = Color3.fromRGB(30, 33, 40)
    title.BorderSizePixel = 0
    title.Parent = win
    Instance.new("UICorner", title).CornerRadius = UDim.new(0, 10)

    local tl = Instance.new("TextLabel")
    tl.Size = UDim2.new(1, -16, 1, 0)
    tl.Position = UDim2.new(0, 12, 0, 0)
    tl.BackgroundTransparency = 1
    tl.Font = Enum.Font.GothamBold
    tl.TextSize = 13
    tl.TextColor3 = Color3.fromRGB(235, 238, 245)
    tl.TextXAlignment = Enum.TextXAlignment.Left
    tl.Text = "MM2 Trade Freeze v6"
    tl.Parent = title

    local pill = Instance.new("Frame")
    pill.Size = UDim2.new(1, -24, 0, 26)
    pill.Position = UDim2.new(0, 12, 0, 40)
    pill.BackgroundColor3 = Color3.fromRGB(70, 74, 84)
    pill.BorderSizePixel = 0
    pill.Parent = win
    Instance.new("UICorner", pill).CornerRadius = UDim.new(0, 13)

    local pl = Instance.new("TextLabel")
    pl.Size = UDim2.new(1, 0, 1, 0)
    pl.BackgroundTransparency = 1
    pl.Font = Enum.Font.GothamMedium
    pl.TextSize = 12
    pl.TextColor3 = Color3.fromRGB(235, 238, 245)
    pl.Text = "Inactive"
    pl.Parent = pill

    local footer = Instance.new("TextLabel")
    footer.Size = UDim2.new(1, -24, 0, 18)
    footer.Position = UDim2.new(0, 12, 0, 282)
    footer.BackgroundTransparency = 1
    footer.Font = Enum.Font.Code
    footer.TextSize = 11
    footer.TextColor3 = Color3.fromRGB(140, 146, 160)
    footer.TextXAlignment = Enum.TextXAlignment.Left
    footer.Text = "add: 0 | acc: 0 | engolido: 0"
    footer.Parent = win

    updateStatus = function(extra)
        if not (pill and pill.Parent) then return end
        if State.learnNext then
            pill.BackgroundColor3 = Color3.fromRGB(200, 150, 40)
            pl.Text = "Aprendendo: " .. State.learnNext .. " — clique agora"
        elseif State.frozen then
            pill.BackgroundColor3 = Color3.fromRGB(46, 160, 92)
            pl.Text = extra or ("Active (" .. CFG.MODE .. ")")
        else
            pill.BackgroundColor3 = Color3.fromRGB(70, 74, 84)
            pl.Text = extra or "Inactive"
        end
        footer.Text = ("add: %d | acc: %d | engolido: %d")
            :format(countSigs(State.allow.add), countSigs(State.allow.accept), State.blocked)
    end

    makeButton(win, "Aprender Add", Color3.fromRGB(200, 150, 40), 1, function()
        if State.frozen then unfreeze() end
        State.learnNext = "add"
        updateStatus()
    end)
    makeButton(win, "Aprender Accept", Color3.fromRGB(200, 150, 40), 2, function()
        if State.frozen then unfreeze() end
        State.learnNext = "accept"
        updateStatus()
    end)
    makeButton(win, "Freeze Trade", Color3.fromRGB(88, 166, 255), 3, function()
        local ok, msg = freeze()
        if not ok then updateStatus("Inactive — " .. msg) end
    end)
    makeButton(win, "Unfreeze Trade", Color3.fromRGB(70, 74, 84), 4, function()
        if State.frozen then unfreeze() updateStatus("Inactive (liberado)") end
    end)
    makeButton(win, "Refresh Trade", Color3.fromRGB(46, 50, 60), 5, function()
        local was = State.frozen
        if was then unfreeze() end
        if was then freeze() end
        updateStatus()
    end)
    makeButton(win, "Dump / Diagnostico", Color3.fromRGB(46, 50, 60), 6, dump)

    local drag, dStart, sPos
    title.InputBegan:Connect(function(i)
        if i.UserInputType == Enum.UserInputType.MouseButton1
            or i.UserInputType == Enum.UserInputType.Touch then
            drag, dStart, sPos = true, i.Position, win.Position
        end
    end)
    State.conns[#State.conns + 1] = UserInputService.InputChanged:Connect(function(i)
        if drag then
            local d = i.Position - dStart
            win.Position = UDim2.new(sPos.X.Scale, sPos.X.Offset + d.X,
                                     sPos.Y.Scale, sPos.Y.Offset + d.Y)
        end
    end)
    State.conns[#State.conns + 1] = UserInputService.InputEnded:Connect(function()
        drag = false
    end)

    updateStatus()
end

--=====================================================================
local function unload()
    if State.frozen then unfreeze() end
    for _, c in ipairs(State.conns) do c:Disconnect() end
    table.clear(State.conns)
    if State.overlay then State.overlay:Destroy() end
    if State.ui then State.ui:Destroy() end
    if getgenv then getgenv().MM2TradeFreezeV6 = nil end
end

if getgenv then getgenv().MM2TradeFreezeV6 = { Unload = unload } end

local okUI, errUI = xpcall(buildUI, debug.traceback)
if not okUI then reportError("buildUI", errUI) end

local okHook, errHook = xpcall(function()
    refreshRemotes()
    task.spawn(function()
        while task.wait(3) do refreshRemotes() end
    end)
    installHook()
end, debug.traceback)
if not okHook then reportError("installHook", errHook) end