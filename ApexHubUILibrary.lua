--[[
    Apex Hub UI Library  (v3.0.0)

    Same public API as the old Codex library:
        Library:CreateWindow(options) -> Window
        Window:AddTab(name, icon) -> Tab
        Tab:AddSubTab(name) -> SubTab
        Tab / SubTab : AddToggle, AddButton, AddSelect, AddSlider,
                       AddTextbox, AddText, AddBox, AddColorBar

    Extra options:
        Title, Subtitle, Side ("Left"/"Right"), Size (Vector2),
        MinSize, MaxSize, ToggleKey (Enum.KeyCode), AutoSave, ConfigName,
        ConfigFolder, ConfigAdapter, GuiName, DisplayOrder, Theme

    Window state model (this is what fixes the minimize / resize / toggle bugs):
        _pos        top-left of the window in pixels      (never read back from AbsolutePosition)
        _size       size of the EXPANDED window in pixels (never read back from AbsoluteSize)
        Collapsed   header-only mode  (the "—" button)
        Floating    hidden into the round bubble (the "×" button / ToggleKey)
    Floating never touches _pos, _size or Collapsed, so pressing the bubble
    always brings the window back exactly as it was.
]]

local Players = game:GetService("Players")
local UserInputService = game:GetService("UserInputService")
local TweenService = game:GetService("TweenService")
local HttpService = game:GetService("HttpService")

local Library = {}
Library.__index = Library

local Window = {}
Window.__index = Window

local Tab = {}
Tab.__index = Tab

local SubTab = {}
SubTab.__index = SubTab

local LOG_PREFIX = "[ApexHub] "
local HEADER_HEIGHT = 52
local BUBBLE_SIZE = 56
local CORNER_RADIUS = 14

local Theme = {
    Background = Color3.fromRGB(10, 11, 16),
    Surface = Color3.fromRGB(17, 19, 27),
    Surface2 = Color3.fromRGB(24, 27, 37),
    Surface3 = Color3.fromRGB(35, 39, 52),
    Border = Color3.fromRGB(46, 51, 68),
    Text = Color3.fromRGB(244, 246, 252),
    Muted = Color3.fromRGB(130, 139, 160),
    Accent = Color3.fromRGB(232, 236, 246),
    Accent2 = Color3.fromRGB(150, 158, 176),
    Good = Color3.fromRGB(210, 220, 230),
    Bad = Color3.fromRGB(235, 140, 150)
}

--------------------------------------------------------------------------
-- helpers
--------------------------------------------------------------------------

local function create(className, properties, parent)
    local object = Instance.new(className)
    for key, value in pairs(properties or {}) do
        object[key] = value
    end
    object.Parent = parent
    return object
end

local function corner(parent, radius)
    return create("UICorner", { CornerRadius = UDim.new(0, radius or 8) }, parent)
end

local function stroke(parent, color, transparency, thickness)
    return create("UIStroke", {
        Color = color or Theme.Border,
        Transparency = transparency or 0,
        Thickness = thickness or 1,
        ApplyStrokeMode = Enum.ApplyStrokeMode.Border
    }, parent)
end

local function tween(object, duration, properties, style, direction)
    local info = TweenInfo.new(duration or 0.18, style or Enum.EasingStyle.Quart, direction or Enum.EasingDirection.Out)
    local animation = TweenService:Create(object, info, properties)
    animation:Play()
    return animation
end

local function safeCallback(callback, ...)
    if type(callback) ~= "function" then
        return
    end
    task.spawn(function(...)
        local ok, err = pcall(callback, ...)
        if not ok then
            warn(LOG_PREFIX .. "Callback error: " .. tostring(err))
        end
    end, ...)
end

local function cleanName(value)
    local result = tostring(value or "Config"):gsub("[^%w_%-]", "_")
    if result == "" then
        result = "Config"
    end
    return result
end

local function getViewport()
    local camera = workspace.CurrentCamera
    return camera and camera.ViewportSize or Vector2.new(1280, 720)
end

local function getGuiParent()
    if type(gethui) == "function" then
        local ok, result = pcall(gethui)
        if ok and result then
            return result
        end
    end
    local player = Players.LocalPlayer
    if player then
        return player:WaitForChild("PlayerGui")
    end
    return game:GetService("CoreGui")
end

local function textLength(text)
    return utf8.len(text) or #text
end

local function makeText(parent, text, size, color, font)
    return create("TextLabel", {
        BackgroundTransparency = 1,
        Text = tostring(text or ""),
        TextColor3 = color or Theme.Text,
        TextSize = size or 13,
        Font = font or Enum.Font.GothamMedium,
        TextXAlignment = Enum.TextXAlignment.Left,
        TextYAlignment = Enum.TextYAlignment.Center,
        Size = UDim2.new(1, 0, 1, 0)
    }, parent)
end

local function applyHover(button, normal, hovered)
    button.AutoButtonColor = false
    button.MouseEnter:Connect(function()
        tween(button, 0.14, { BackgroundColor3 = hovered })
    end)
    button.MouseLeave:Connect(function()
        tween(button, 0.14, { BackgroundColor3 = normal })
    end)
end

local function isPointerBegin(input)
    return input.UserInputType == Enum.UserInputType.MouseButton1
        or input.UserInputType == Enum.UserInputType.Touch
end

-- Generic pointer drag: gives callbacks a delta from the press point.
-- Mouse and touch share one code path and the drag always ends on release,
-- even when the pointer is outside the handle.
local function bindDrag(window, handle, canStart, onBegin, onMove, onEnd)
    local activeInput = nil
    local origin = nil

    handle.InputBegan:Connect(function(input)
        if activeInput or not isPointerBegin(input) then
            return
        end
        if canStart and not canStart() then
            return
        end
        activeInput = input
        origin = Vector2.new(input.Position.X, input.Position.Y)
        if onBegin then
            onBegin()
        end
    end)

    table.insert(window.Connections, UserInputService.InputChanged:Connect(function(input)
        if not activeInput then
            return
        end
        local isMove = (activeInput.UserInputType == Enum.UserInputType.Touch and input.UserInputType == Enum.UserInputType.Touch)
            or (activeInput.UserInputType == Enum.UserInputType.MouseButton1 and input.UserInputType == Enum.UserInputType.MouseMovement)
        if not isMove then
            return
        end
        onMove(Vector2.new(input.Position.X, input.Position.Y) - origin)
    end))

    table.insert(window.Connections, UserInputService.InputEnded:Connect(function(input)
        if not activeInput then
            return
        end
        if input == activeInput or input.UserInputType == activeInput.UserInputType then
            activeInput = nil
            if onEnd then
                onEnd()
            end
        end
    end))
end

--------------------------------------------------------------------------
-- window
--------------------------------------------------------------------------

function Library:CreateWindow(options)
    options = options or {}

    local parent = getGuiParent()
    local guiName = cleanName(options.GuiName or "ApexHubLibrary")
    local oldGui = parent:FindFirstChild(guiName)
    if oldGui then
        oldGui:Destroy()
    end

    local self = setmetatable({}, Window)

    local userTheme = options.Theme
    self.Theme = setmetatable({}, {
        __index = function(_, key)
            if userTheme and userTheme[key] ~= nil then
                return userTheme[key]
            end
            return Theme[key]
        end
    })
    local T = self.Theme

    self.Options = options
    self.Side = string.lower(options.Side or "Left") == "right" and "Right" or "Left"
    self.AutoSave = options.AutoSave ~= false
    self.ConfigPath = cleanName(options.ConfigFolder or "ApexHubConfigs") .. "/" .. cleanName(options.ConfigName or options.Title or "ApexHub") .. ".json"
    self.ConfigAdapter = options.ConfigAdapter
    self.Config = {}
    self.Controls = {}
    self.Tabs = {}
    self.Connections = {}
    self.Destroyed = false
    self.Collapsed = false
    self.Floating = false
    self.IsMobile = UserInputService.TouchEnabled
    self._loops = {}
    self._token = 0
    self._fadeToken = 0
    self._saveToken = 0
    self._controlCount = 0
    self._minOpt = options.MinSize or Vector2.new(360, 260)
    self._maxOpt = options.MaxSize or Vector2.new(820, 640)

    local minSize, maxSize = self:_limits()
    self.MinSize, self.MaxSize = minSize, maxSize
    local requested = options.Size or Vector2.new(640, 440)
    self._size = Vector2.new(
        math.clamp(requested.X, minSize.X, maxSize.X),
        math.clamp(requested.Y, minSize.Y, maxSize.Y)
    )
    local viewport = getViewport()
    local startX = self.Side == "Right" and (viewport.X - self._size.X - 18) or 18
    self._pos = Vector2.new(startX, (viewport.Y - self._size.Y) / 2)
    self:_clampPosition()

    self:_readConfig()

    self.Gui = create("ScreenGui", {
        Name = guiName,
        ResetOnSpawn = false,
        IgnoreGuiInset = true,
        ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
        DisplayOrder = options.DisplayOrder or 900
    }, parent)

    ---------------------------------------------------------------- main
    self.Main = create("Frame", {
        Name = "Window",
        Position = UDim2.fromOffset(self._pos.X, self._pos.Y),
        Size = UDim2.fromOffset(self._size.X, self._size.Y),
        BackgroundColor3 = Color3.new(1, 1, 1),
        BorderSizePixel = 0,
        ClipsDescendants = true
    }, self.Gui)
    corner(self.Main, CORNER_RADIUS)
    create("UIGradient", {
        Color = ColorSequence.new({
            ColorSequenceKeypoint.new(0, Color3.fromRGB(19, 21, 30)),
            ColorSequenceKeypoint.new(1, Color3.fromRGB(9, 10, 14))
        }),
        Rotation = 90
    }, self.Main)

    local mainStroke = create("UIStroke", {
        Color = Color3.new(1, 1, 1),
        Thickness = 1.5,
        Transparency = 0.1,
        ApplyStrokeMode = Enum.ApplyStrokeMode.Border
    }, self.Main)
    local strokeGradient = create("UIGradient", {
        Color = ColorSequence.new({
            ColorSequenceKeypoint.new(0, Color3.fromRGB(235, 239, 248)),
            ColorSequenceKeypoint.new(0.25, Color3.fromRGB(58, 63, 79)),
            ColorSequenceKeypoint.new(0.5, Color3.fromRGB(28, 31, 40)),
            ColorSequenceKeypoint.new(0.75, Color3.fromRGB(58, 63, 79)),
            ColorSequenceKeypoint.new(1, Color3.fromRGB(235, 239, 248))
        }),
        Rotation = 0
    }, mainStroke)
    self:_loop(strokeGradient, 9, { Rotation = 360 })

    ---------------------------------------------------------------- header
    self.Header = create("Frame", {
        Name = "Header",
        Size = UDim2.new(1, 0, 0, HEADER_HEIGHT),
        BackgroundColor3 = Color3.fromRGB(14, 16, 22),
        BorderSizePixel = 0
    }, self.Main)

    create("Frame", {
        Name = "Divider",
        Position = UDim2.new(0, 0, 1, -1),
        Size = UDim2.new(1, 0, 0, 1),
        BackgroundColor3 = T.Border,
        BorderSizePixel = 0
    }, self.Header)

    local glow = create("Frame", {
        Name = "GlowLine",
        Position = UDim2.new(0, 0, 1, -2),
        Size = UDim2.new(1, 0, 0, 2),
        BackgroundColor3 = T.Accent,
        BorderSizePixel = 0
    }, self.Header)
    local glowGradient = create("UIGradient", {
        Transparency = NumberSequence.new({
            NumberSequenceKeypoint.new(0, 1),
            NumberSequenceKeypoint.new(0.5, 0),
            NumberSequenceKeypoint.new(1, 1)
        }),
        Offset = Vector2.new(-1, 0)
    }, glow)
    self:_loop(glowGradient, 3.2, { Offset = Vector2.new(1, 0) })

    local logo = create("Frame", {
        Name = "Logo",
        Position = UDim2.fromOffset(14, 11),
        Size = UDim2.fromOffset(30, 30),
        BackgroundColor3 = Color3.new(1, 1, 1),
        BorderSizePixel = 0
    }, self.Header)
    corner(logo, 9)
    create("UIGradient", {
        Color = ColorSequence.new({
            ColorSequenceKeypoint.new(0, Color3.fromRGB(246, 248, 252)),
            ColorSequenceKeypoint.new(1, Color3.fromRGB(128, 136, 154))
        }),
        Rotation = 45
    }, logo)
    local logoText = makeText(logo, "A", 17, Color3.fromRGB(12, 13, 18), Enum.Font.GothamBlack)
    logoText.TextXAlignment = Enum.TextXAlignment.Center

    local title = makeText(self.Header, options.Title or "APEX HUB", 15, T.Text, Enum.Font.GothamBlack)
    title.Position = UDim2.fromOffset(53, 8)
    title.Size = UDim2.new(1, -160, 0, 20)

    local subtitle = makeText(self.Header, options.Subtitle or "PREMIUM INTERFACE", 9, T.Muted, Enum.Font.GothamBold)
    subtitle.Position = UDim2.fromOffset(54, 28)
    subtitle.Size = UDim2.new(1, -160, 0, 13)

    self.DragArea = create("TextButton", {
        Name = "DragArea",
        Size = UDim2.new(1, -92, 1, 0),
        BackgroundTransparency = 1,
        Text = "",
        AutoButtonColor = false,
        ZIndex = 5
    }, self.Header)

    self.CollapseButton = create("TextButton", {
        Name = "Collapse",
        Position = UDim2.new(1, -84, 0, 11),
        Size = UDim2.fromOffset(34, 30),
        BackgroundColor3 = T.Surface2,
        Text = "—",
        TextColor3 = T.Text,
        TextSize = 15,
        Font = Enum.Font.GothamBold,
        BorderSizePixel = 0,
        ZIndex = 10
    }, self.Header)
    corner(self.CollapseButton, 9)
    stroke(self.CollapseButton, T.Border, 0.5)
    applyHover(self.CollapseButton, T.Surface2, T.Surface3)

    local closeNormal = Color3.fromRGB(48, 26, 33)
    local closeHover = Color3.fromRGB(86, 36, 48)
    self.CloseButton = create("TextButton", {
        Name = "Close",
        Position = UDim2.new(1, -44, 0, 11),
        Size = UDim2.fromOffset(34, 30),
        BackgroundColor3 = closeNormal,
        Text = "×",
        TextColor3 = T.Bad,
        TextSize = 19,
        Font = Enum.Font.GothamBold,
        BorderSizePixel = 0,
        ZIndex = 10
    }, self.Header)
    corner(self.CloseButton, 9)
    applyHover(self.CloseButton, closeNormal, closeHover)

    ---------------------------------------------------------------- body
    self.Body = create("Frame", {
        Name = "Body",
        Position = UDim2.fromOffset(0, HEADER_HEIGHT),
        Size = UDim2.new(1, 0, 1, -HEADER_HEIGHT),
        BackgroundTransparency = 1
    }, self.Main)

    self.Sidebar = create("ScrollingFrame", {
        Name = "MainTabs",
        BackgroundColor3 = Color3.fromRGB(12, 14, 19),
        BackgroundTransparency = 0.15,
        BorderSizePixel = 0,
        ScrollBarThickness = 2,
        ScrollBarImageColor3 = T.Accent,
        ScrollBarImageTransparency = 0.5,
        CanvasSize = UDim2.new(0, 0, 0, 0),
        AutomaticCanvasSize = Enum.AutomaticSize.Y,
        ScrollingDirection = Enum.ScrollingDirection.Y
    }, self.Body)
    create("UIPadding", {
        PaddingTop = UDim.new(0, 12),
        PaddingBottom = UDim.new(0, 74),
        PaddingLeft = UDim.new(0, 8),
        PaddingRight = UDim.new(0, 8)
    }, self.Sidebar)
    self.SidebarList = create("UIListLayout", {
        Padding = UDim.new(0, 5),
        SortOrder = Enum.SortOrder.LayoutOrder
    }, self.Sidebar)

    self.SidebarDivider = create("Frame", {
        Name = "SidebarDivider",
        Size = UDim2.new(0, 1, 1, 0),
        BackgroundColor3 = T.Border,
        BackgroundTransparency = 0.3,
        BorderSizePixel = 0,
        ZIndex = 2
    }, self.Body)

    -- profile card (bottom of sidebar)
    self.ProfilePanel = create("Frame", {
        Name = "FloatingUserIdentity",
        AnchorPoint = Vector2.new(0, 1),
        Position = UDim2.new(0, 8, 1, -10),
        Size = UDim2.fromOffset(140, 52),
        BackgroundColor3 = T.Surface2,
        BackgroundTransparency = 0.05,
        BorderSizePixel = 0,
        ZIndex = 30
    }, self.Body)
    corner(self.ProfilePanel, 11)
    stroke(self.ProfilePanel, T.Border, 0.35)

    local localPlayer = Players.LocalPlayer
    self.Avatar = create("ImageLabel", {
        Name = "Avatar",
        AnchorPoint = Vector2.new(0.5, 0.5),
        Position = UDim2.new(0, 25, 0.5, 0),
        Size = UDim2.fromOffset(34, 34),
        BackgroundColor3 = T.Surface3,
        Image = "",
        BorderSizePixel = 0,
        ZIndex = 31
    }, self.ProfilePanel)
    corner(self.Avatar, 17)
    stroke(self.Avatar, T.Accent, 0.55)

    self.IdentityName = makeText(self.ProfilePanel, localPlayer and localPlayer.DisplayName or "Player", 11, T.Text, Enum.Font.GothamBold)
    self.IdentityName.Position = UDim2.fromOffset(49, 9)
    self.IdentityName.Size = UDim2.new(1, -55, 0, 16)
    self.IdentityName.TextTruncate = Enum.TextTruncate.AtEnd
    self.IdentityName.ZIndex = 31

    self.IdentityTag = makeText(self.ProfilePanel, localPlayer and ("@" .. localPlayer.Name) or "APEX USER", 9, T.Muted, Enum.Font.Gotham)
    self.IdentityTag.Position = UDim2.fromOffset(49, 26)
    self.IdentityTag.Size = UDim2.new(1, -55, 0, 14)
    self.IdentityTag.TextTruncate = Enum.TextTruncate.AtEnd
    self.IdentityTag.ZIndex = 31

    if localPlayer then
        task.spawn(function()
            local ok, image = pcall(function()
                return Players:GetUserThumbnailAsync(localPlayer.UserId, Enum.ThumbnailType.HeadShot, Enum.ThumbnailSize.Size100x100)
            end)
            if ok and self.Avatar and self.Avatar.Parent then
                self.Avatar.Image = image
            end
        end)
    end

    self.Content = create("Frame", {
        Name = "Content",
        BackgroundTransparency = 1
    }, self.Body)

    self.SubTabBar = create("ScrollingFrame", {
        Name = "SubTabs",
        Position = UDim2.fromOffset(14, 10),
        Size = UDim2.new(1, -28, 0, 34),
        BackgroundTransparency = 1,
        BorderSizePixel = 0,
        ScrollBarThickness = 2,
        ScrollBarImageColor3 = T.Accent,
        CanvasSize = UDim2.new(0, 0, 0, 0),
        AutomaticCanvasSize = Enum.AutomaticSize.X,
        ScrollingDirection = Enum.ScrollingDirection.X
    }, self.Content)
    self.SubTabList = create("UIListLayout", {
        FillDirection = Enum.FillDirection.Horizontal,
        Padding = UDim.new(0, 6),
        SortOrder = Enum.SortOrder.LayoutOrder
    }, self.SubTabBar)

    self.Pages = create("Frame", {
        Name = "Pages",
        Position = UDim2.new(0, 0, 0, 52),
        Size = UDim2.new(1, 0, 1, -52),
        BackgroundTransparency = 1
    }, self.Content)

    ---------------------------------------------------------------- resize handles
    local function makeHandle(name, position, size, anchor)
        return create("TextButton", {
            Name = name,
            AnchorPoint = anchor or Vector2.new(0, 0),
            Position = position,
            Size = size,
            BackgroundTransparency = 1,
            Text = "",
            AutoButtonColor = false,
            ZIndex = 50
        }, self.Main)
    end
    self.ResizeHandle = makeHandle("ResizeHandle", UDim2.new(1, -2, 1, -2), UDim2.fromOffset(26, 26), Vector2.new(1, 1))
    local grip = makeText(self.ResizeHandle, "◢", 13, T.Muted, Enum.Font.GothamBold)
    grip.TextXAlignment = Enum.TextXAlignment.Right
    grip.TextYAlignment = Enum.TextYAlignment.Bottom
    grip.TextTransparency = 0.35
    grip.Size = UDim2.new(1, -2, 1, -2)
    self.ResizeRight = makeHandle("ResizeRight", UDim2.new(1, -5, 0, HEADER_HEIGHT), UDim2.new(0, 5, 1, -HEADER_HEIGHT - 26))
    self.ResizeBottom = makeHandle("ResizeBottom", UDim2.new(0, 0, 1, -5), UDim2.new(1, -26, 0, 5))
    self._handles = { self.ResizeHandle, self.ResizeRight, self.ResizeBottom }

    ---------------------------------------------------------------- curtain (fade overlay) + bubble
    self.Curtain = create("Frame", {
        Name = "Curtain",
        Size = UDim2.fromScale(1, 1),
        BackgroundColor3 = T.Background,
        BackgroundTransparency = 0,
        BorderSizePixel = 0,
        Active = false,
        ZIndex = 200
    }, self.Main)
    corner(self.Curtain, CORNER_RADIUS)

    self.FloatingToggle = create("TextButton", {
        Name = "ApexFloatingToggle",
        AnchorPoint = Vector2.new(0.5, 0.5),
        Size = UDim2.fromOffset(BUBBLE_SIZE, BUBBLE_SIZE),
        BackgroundColor3 = Color3.fromRGB(16, 18, 25),
        Text = "A",
        TextColor3 = T.Accent,
        TextSize = 24,
        Font = Enum.Font.GothamBlack,
        BorderSizePixel = 0,
        AutoButtonColor = false,
        Visible = false,
        ZIndex = 100
    }, self.Gui)
    corner(self.FloatingToggle, BUBBLE_SIZE)
    local bubbleStroke = create("UIStroke", {
        Color = Color3.new(1, 1, 1),
        Thickness = 2,
        Transparency = 0.05,
        ApplyStrokeMode = Enum.ApplyStrokeMode.Border
    }, self.FloatingToggle)
    local bubbleGradient = create("UIGradient", {
        Color = ColorSequence.new({
            ColorSequenceKeypoint.new(0, Color3.fromRGB(240, 243, 250)),
            ColorSequenceKeypoint.new(0.5, Color3.fromRGB(40, 44, 56)),
            ColorSequenceKeypoint.new(1, Color3.fromRGB(240, 243, 250))
        })
    }, bubbleStroke)
    self:_loop(bubbleGradient, 6, { Rotation = 360 })

    ---------------------------------------------------------------- wiring
    self:_applyFrame()
    self:_bindWindowInput()

    self.CollapseButton.MouseButton1Click:Connect(function()
        self:ToggleCollapse()
    end)
    self.CloseButton.MouseButton1Click:Connect(function()
        self:CollapseToFloating()
    end)

    if options.ToggleKey then
        table.insert(self.Connections, UserInputService.InputBegan:Connect(function(input, processed)
            if processed or input.KeyCode ~= options.ToggleKey then
                return
            end
            if self.Floating then
                self:RestoreFromFloating()
            else
                self:CollapseToFloating()
            end
        end))
    end

    local camera = workspace.CurrentCamera
    if camera then
        table.insert(self.Connections, camera:GetPropertyChangedSignal("ViewportSize"):Connect(function()
            if self.Destroyed then
                return
            end
            self:SetSize(self._size.X, self._size.Y)
            if self._bubblePos then
                self:_clampBubble()
                self.FloatingToggle.Position = UDim2.fromOffset(self._bubblePos.X, self._bubblePos.Y)
            end
        end))
    end

    -- open animation: the curtain simply fades away
    tween(self.Curtain, 0.4, { BackgroundTransparency = 1 })

    return self
end

function Window:_loop(object, duration, goal)
    local animation = TweenService:Create(
        object,
        TweenInfo.new(duration, Enum.EasingStyle.Linear, Enum.EasingDirection.InOut, -1, false),
        goal
    )
    table.insert(self._loops, animation)
    animation:Play()
    return animation
end

--------------------------------------------------------------------------
-- geometry (single source of truth: _pos / _size)
--------------------------------------------------------------------------

function Window:_limits()
    local viewport = getViewport()
    local maxX = math.max(240, math.min(self._maxOpt.X, viewport.X - 16))
    local maxY = math.max(200, math.min(self._maxOpt.Y, viewport.Y - 16))
    local minX = math.min(self._minOpt.X, maxX)
    local minY = math.min(self._minOpt.Y, maxY)
    return Vector2.new(minX, minY), Vector2.new(maxX, maxY)
end

function Window:_displayHeight()
    return self.Collapsed and HEADER_HEIGHT or self._size.Y
end

function Window:_clampPosition()
    local viewport = getViewport()
    local x = math.clamp(self._pos.X, 0, math.max(0, viewport.X - self._size.X))
    local y = math.clamp(self._pos.Y, 0, math.max(0, viewport.Y - self:_displayHeight()))
    self._pos = Vector2.new(x, y)
end

function Window:_clampBubble()
    if not self._bubblePos then
        return
    end
    local viewport = getViewport()
    local half = BUBBLE_SIZE / 2
    self._bubblePos = Vector2.new(
        math.clamp(self._bubblePos.X, half, math.max(half, viewport.X - half)),
        math.clamp(self._bubblePos.Y, half, math.max(half, viewport.Y - half))
    )
end

function Window:_setHandlesVisible(visible)
    for _, handle in ipairs(self._handles) do
        handle.Visible = visible
    end
end

function Window:_applyLayout()
    local compact = self._size.X < 480
    local sidebarWidth = compact and 108 or 156
    self.Sidebar.Size = UDim2.new(0, sidebarWidth, 1, 0)
    self.SidebarDivider.Position = UDim2.new(0, sidebarWidth - 1, 0, 0)
    self.Content.Position = UDim2.fromOffset(sidebarWidth, 0)
    self.Content.Size = UDim2.new(1, -sidebarWidth, 1, 0)
    self.ProfilePanel.Size = UDim2.fromOffset(sidebarWidth - 16, 52)
    self.IdentityName.Visible = not compact
    self.IdentityTag.Visible = not compact
    self.Avatar.Position = compact and UDim2.new(0.5, 0, 0.5, 0) or UDim2.new(0, 25, 0.5, 0)
end

-- Writes the stored state straight to the frame (no animation).
function Window:_applyFrame()
    self._token = self._token + 1
    if self._sizeTween then
        self._sizeTween:Cancel()
        self._sizeTween = nil
    end
    self.Main.Position = UDim2.fromOffset(self._pos.X, self._pos.Y)
    self.Main.Size = UDim2.fromOffset(self._size.X, self:_displayHeight())
    self.Body.Visible = not self.Collapsed
    self:_setHandlesVisible(not self.Collapsed)
    self:_applyLayout()
end

function Window:_animateSize(target, duration, onDone)
    self._token = self._token + 1
    local token = self._token
    if self._sizeTween then
        self._sizeTween:Cancel()
    end
    local animation = TweenService:Create(
        self.Main,
        TweenInfo.new(duration, Enum.EasingStyle.Quart, Enum.EasingDirection.Out),
        { Size = UDim2.fromOffset(target.X, target.Y) }
    )
    self._sizeTween = animation
    animation.Completed:Connect(function(state)
        if token == self._token and state == Enum.PlaybackState.Completed and onDone then
            onDone()
        end
    end)
    animation:Play()
end

function Window:SetSize(width, height)
    local minSize, maxSize = self:_limits()
    self.MinSize, self.MaxSize = minSize, maxSize
    local x = math.clamp(tonumber(width) or self._size.X, minSize.X, maxSize.X)
    local y = math.clamp(tonumber(height) or self._size.Y, minSize.Y, maxSize.Y)
    self._size = Vector2.new(x, y)
    self:_clampPosition()
    self:_applyFrame()
    return self
end

function Window:SetSide(side)
    self.Side = string.lower(tostring(side)) == "right" and "Right" or "Left"
    local viewport = getViewport()
    local x = self.Side == "Right" and (viewport.X - self._size.X - 18) or 18
    self._pos = Vector2.new(x, self._pos.Y)
    self:_clampPosition()
    if not self.Floating then
        tween(self.Main, 0.28, { Position = UDim2.fromOffset(self._pos.X, self._pos.Y) })
    else
        self.Main.Position = UDim2.fromOffset(self._pos.X, self._pos.Y)
    end
    return self
end

function Window:SetDock(side)
    return self:SetSide(side)
end

function Window:SetProfileVisible(visible)
    if self.ProfilePanel then
        self.ProfilePanel.Visible = visible == true
    end
    return self
end

--------------------------------------------------------------------------
-- input: drag, resize, bubble
--------------------------------------------------------------------------

function Window:_bindWindowInput()
    -- move the window (works while collapsed too)
    local startPos
    bindDrag(self, self.DragArea,
        function()
            return not self.Floating and not self.Destroyed
        end,
        function()
            startPos = self._pos
        end,
        function(delta)
            self._pos = startPos + delta
            self:_clampPosition()
            self.Main.Position = UDim2.fromOffset(self._pos.X, self._pos.Y)
        end
    )

    -- resize: size is computed from the press-point delta, anchored to the top-left
    local startSize
    local function bindResize(handle, mode)
        bindDrag(self, handle,
            function()
                return not self.Floating and not self.Collapsed and not self.Destroyed
            end,
            function()
                startSize = self._size
            end,
            function(delta)
                local viewport = getViewport()
                local minSize, maxSize = self:_limits()
                local width = startSize.X
                local height = startSize.Y
                if mode ~= "y" then
                    width = startSize.X + delta.X
                end
                if mode ~= "x" then
                    height = startSize.Y + delta.Y
                end
                width = math.clamp(width, minSize.X, math.max(minSize.X, math.min(maxSize.X, viewport.X - self._pos.X)))
                height = math.clamp(height, minSize.Y, math.max(minSize.Y, math.min(maxSize.Y, viewport.Y - self._pos.Y)))
                self._size = Vector2.new(width, height)
                self:_applyFrame()
            end
        )
    end
    bindResize(self.ResizeHandle, "xy")
    bindResize(self.ResizeRight, "x")
    bindResize(self.ResizeBottom, "y")

    -- floating bubble: drag to move, tap to restore
    local bubbleStart
    local moved = false
    bindDrag(self, self.FloatingToggle,
        function()
            return self.Floating and not self.Destroyed
        end,
        function()
            bubbleStart = self._bubblePos
            moved = false
        end,
        function(delta)
            if delta.Magnitude > 6 then
                moved = true
            end
            if moved and bubbleStart then
                self._bubblePos = bubbleStart + delta
                self:_clampBubble()
                self.FloatingToggle.Position = UDim2.fromOffset(self._bubblePos.X, self._bubblePos.Y)
            end
        end,
        function()
            if not moved then
                self:RestoreFromFloating()
            end
        end
    )
end

--------------------------------------------------------------------------
-- collapse / floating
--------------------------------------------------------------------------

function Window:SetCollapsed(collapsed)
    if self.Destroyed then
        return self
    end
    collapsed = collapsed == true
    if collapsed == self.Collapsed then
        return self
    end

    self.Collapsed = collapsed
    self.CollapseButton.Text = collapsed and "□" or "—"
    self:_clampPosition()

    if self.Floating then
        -- window is hidden: just record the state, it is applied instantly
        self:_applyFrame()
        return self
    end

    self.Main.Position = UDim2.fromOffset(self._pos.X, self._pos.Y)
    if collapsed then
        self:_setHandlesVisible(false)
        self:_animateSize(Vector2.new(self._size.X, HEADER_HEIGHT), 0.2, function()
            if self.Collapsed and not self.Destroyed then
                self.Body.Visible = false
            end
        end)
    else
        self.Body.Visible = true
        self:_setHandlesVisible(true)
        self:_animateSize(self._size, 0.24, function()
            if not self.Collapsed and not self.Destroyed then
                self:_applyFrame()
            end
        end)
    end
    return self
end

function Window:ToggleCollapse()
    return self:SetCollapsed(not self.Collapsed)
end

function Window:CollapseToFloating()
    if self.Destroyed or self.Floating then
        return self
    end
    self.Floating = true
    self:_applyFrame() -- settle any running size animation first

    if not self._bubblePos then
        self._bubblePos = Vector2.new(self._pos.X + 44, self._pos.Y + 36)
    end
    self:_clampBubble()

    local bubble = self.FloatingToggle
    bubble.Position = UDim2.fromOffset(self._bubblePos.X, self._bubblePos.Y)
    bubble.Size = UDim2.fromOffset(18, 18)
    bubble.BackgroundTransparency = 1
    bubble.TextTransparency = 1
    bubble.Visible = true
    tween(bubble, 0.34, {
        Size = UDim2.fromOffset(BUBBLE_SIZE, BUBBLE_SIZE),
        BackgroundTransparency = 0.03,
        TextTransparency = 0
    }, Enum.EasingStyle.Back)

    self._fadeToken = self._fadeToken + 1
    local token = self._fadeToken
    local fade = tween(self.Curtain, 0.16, { BackgroundTransparency = 0 })
    fade.Completed:Connect(function()
        if token == self._fadeToken and self.Floating and not self.Destroyed then
            self.Main.Visible = false
        end
    end)
    return self
end

function Window:RestoreFromFloating()
    if self.Destroyed or not self.Floating then
        return self
    end
    self.Floating = false
    self._fadeToken = self._fadeToken + 1

    -- position, size and collapsed state were never touched while floating,
    -- so the window comes back exactly as it was.
    self.Main.Visible = true
    tween(self.Curtain, 0.24, { BackgroundTransparency = 1 })

    local bubble = self.FloatingToggle
    local shrink = tween(bubble, 0.18, {
        Size = UDim2.fromOffset(18, 18),
        BackgroundTransparency = 1,
        TextTransparency = 1
    })
    shrink.Completed:Connect(function()
        if not self.Floating and not self.Destroyed then
            bubble.Visible = false
        end
    end)
    return self
end

function Window:SetFloatingVisible(visible)
    if visible then
        return self:CollapseToFloating()
    end
    return self:RestoreFromFloating()
end

function Window:Toggle()
    if self.Floating then
        return self:RestoreFromFloating()
    end
    return self:CollapseToFloating()
end

function Window:Destroy()
    if self.Destroyed then
        return
    end
    self.Destroyed = true
    for _, animation in ipairs(self._loops or {}) do
        pcall(function()
            animation:Cancel()
        end)
    end
    if self._sizeTween then
        pcall(function()
            self._sizeTween:Cancel()
        end)
    end
    for _, connection in ipairs(self.Connections) do
        pcall(function()
            connection:Disconnect()
        end)
    end
    if self.Gui then
        self.Gui:Destroy()
    end
end

--------------------------------------------------------------------------
-- config
--------------------------------------------------------------------------

function Window:_readConfig()
    if type(self.ConfigAdapter) == "table" and type(self.ConfigAdapter.Read) == "function" then
        local ok, data = pcall(self.ConfigAdapter.Read)
        if ok and type(data) == "table" then
            self.Config = data
        end
        return
    end

    if type(readfile) == "function" then
        local ok, raw = pcall(function()
            if type(isfile) == "function" and not isfile(self.ConfigPath) then
                return nil
            end
            return readfile(self.ConfigPath)
        end)
        if ok and type(raw) == "string" and raw ~= "" then
            local decoded, data = pcall(function()
                return HttpService:JSONDecode(raw)
            end)
            if decoded and type(data) == "table" then
                self.Config = data
            end
        end
    end
end

function Window:_writeConfig(data)
    if type(self.ConfigAdapter) == "table" and type(self.ConfigAdapter.Write) == "function" then
        local ok, result = pcall(self.ConfigAdapter.Write, data)
        return ok and result ~= false
    end

    if type(writefile) ~= "function" then
        return false
    end

    local ok = pcall(function()
        local folder = self.ConfigPath:match("^(.+)/")
        if folder and type(makefolder) == "function" then
            if type(isfolder) ~= "function" or not isfolder(folder) then
                pcall(makefolder, folder)
            end
        end
        writefile(self.ConfigPath, HttpService:JSONEncode(data))
    end)
    return ok
end

function Window:SaveConfig()
    local data = {}
    for flag, control in pairs(self.Controls) do
        if control.Value ~= nil then
            local value = control.Value
            if typeof(value) == "Color3" then
                data[flag] = { __type = "Color3", r = value.R, g = value.G, b = value.B }
            else
                data[flag] = value
            end
        end
    end
    self.Config = data
    local ok = self:_writeConfig(data)
    if not ok then
        warn(LOG_PREFIX .. "AutoSave requires readfile/writefile or a ConfigAdapter")
    end
    return ok
end

function Window:LoadConfig()
    self:_readConfig()
    for flag, control in pairs(self.Controls) do
        local value = self.Config[flag]
        if value ~= nil and type(control.Set) == "function" then
            control:Set(value, true)
        end
    end
    return true
end

function Window:_markDirty()
    if not self.AutoSave or self.Destroyed then
        return
    end
    self._saveToken = self._saveToken + 1
    local token = self._saveToken
    task.delay(0.45, function()
        if not self.Destroyed and token == self._saveToken then
            self:SaveConfig()
        end
    end)
end

function Window:_register(flag, defaultValue, setter)
    self._controlCount = self._controlCount + 1
    local finalFlag = cleanName(flag or ("Control_" .. self._controlCount))
    if self.Controls[finalFlag] then
        warn(LOG_PREFIX .. "Duplicate control flag: " .. finalFlag)
    end
    local savedValue = self.Config[finalFlag]
    local initialValue = defaultValue
    if savedValue ~= nil then
        initialValue = savedValue
    end
    local control = {
        Flag = finalFlag,
        Value = initialValue,
        Set = setter
    }
    self.Controls[finalFlag] = control
    return control, initialValue
end

--------------------------------------------------------------------------
-- tabs
--------------------------------------------------------------------------

function Window:_selectMain(tab)
    if self.Destroyed or not tab then
        return
    end

    self.ActiveTab = tab

    -- hide every page first so pages never stack
    for _, item in ipairs(self.Tabs) do
        local active = item == tab
        tween(item.Button, 0.14, {
            BackgroundTransparency = active and 0 or 1,
            TextColor3 = active and self.Theme.Text or self.Theme.Muted
        })
        tween(item.ButtonStroke, 0.14, { Transparency = active and 0.35 or 1 })
        item.ButtonBar.Visible = active

        for _, sub in ipairs(item.SubTabs) do
            sub.Page.Visible = false
            sub.Button.Visible = active
        end
    end

    local activeSub = tab.ActiveSubTab or tab.DefaultSubTab
    if activeSub then
        self:_selectSub(tab, activeSub)
    end

    self.SubTabBar.CanvasPosition = Vector2.new(0, 0)
end

function Window:_selectSub(tab, sub)
    if self.Destroyed or not tab or not sub then
        return
    end

    tab.ActiveSubTab = sub
    for _, item in ipairs(tab.SubTabs) do
        local active = item == sub
        item.Page.Visible = active
        item.Button.Visible = tab == self.ActiveTab
        tween(item.Button, 0.14, {
            BackgroundTransparency = active and 0 or 1,
            TextColor3 = active and self.Theme.Accent or self.Theme.Muted
        })
        tween(item.ButtonStroke, 0.14, { Transparency = active and 0.3 or 1 })
    end
end

function Window:AddTab(name, icon)
    local T = self.Theme
    local tab = setmetatable({
        Window = self,
        Name = tostring(name or "Tab"),
        Icon = icon,
        SubTabs = {}
    }, Tab)

    local button = create("TextButton", {
        Name = cleanName(name),
        Size = UDim2.new(1, 0, 0, 38),
        BackgroundColor3 = T.Surface3,
        BackgroundTransparency = 1,
        Text = (icon and tostring(icon) .. "   " or "") .. tostring(name or "Tab"),
        TextTruncate = Enum.TextTruncate.AtEnd,
        TextWrapped = false,
        TextColor3 = T.Muted,
        TextSize = 12,
        Font = Enum.Font.GothamSemibold,
        TextXAlignment = Enum.TextXAlignment.Left,
        BorderSizePixel = 0,
        AutoButtonColor = false,
        LayoutOrder = #self.Tabs + 1
    }, self.Sidebar)
    corner(button, 9)
    create("UIPadding", {
        PaddingLeft = UDim.new(0, 17),
        PaddingRight = UDim.new(0, 8)
    }, button)
    local buttonStroke = stroke(button, T.Border, 1)
    local buttonBar = create("Frame", {
        Name = "ActiveBar",
        AnchorPoint = Vector2.new(0, 0.5),
        Position = UDim2.new(0, -11, 0.5, 0),
        Size = UDim2.new(0, 3, 0.55, 0),
        BackgroundColor3 = T.Accent,
        BorderSizePixel = 0,
        Visible = false
    }, button)
    corner(buttonBar, 3)

    tab.Button = button
    tab.ButtonBar = buttonBar
    tab.ButtonStroke = buttonStroke

    button.MouseButton1Click:Connect(function()
        self:_selectMain(tab)
    end)
    button.MouseEnter:Connect(function()
        if self.ActiveTab ~= tab then
            tween(button, 0.13, { BackgroundTransparency = 0.6 })
        end
    end)
    button.MouseLeave:Connect(function()
        if self.ActiveTab ~= tab then
            tween(button, 0.13, { BackgroundTransparency = 1 })
        end
    end)

    table.insert(self.Tabs, tab)
    tab.DefaultSubTab = tab:AddSubTab("General")
    tab.ActiveSubTab = tab.DefaultSubTab
    if #self.Tabs == 1 then
        self:_selectMain(tab)
    end
    return tab
end

function Tab:AddSubTab(name)
    local window = self.Window
    local T = window.Theme
    local sub = setmetatable({
        Window = window,
        Tab = self,
        Name = tostring(name or "Section"),
        _cardCount = 0
    }, SubTab)

    local label = tostring(name or "Section")
    local button = create("TextButton", {
        Name = cleanName(name),
        Size = UDim2.fromOffset(math.clamp(textLength(label) * 7 + 30, 84, 148), 30),
        BackgroundColor3 = T.Surface3,
        BackgroundTransparency = 1,
        Text = label,
        TextColor3 = T.Muted,
        TextSize = 11,
        Font = Enum.Font.GothamSemibold,
        BorderSizePixel = 0,
        AutoButtonColor = false,
        LayoutOrder = #self.SubTabs + 1
    }, window.SubTabBar)
    corner(button, 8)
    local buttonStroke = stroke(button, T.Border, 1)

    local page = create("ScrollingFrame", {
        Name = cleanName(name) .. "Page",
        Size = UDim2.new(1, -20, 1, -8),
        Position = UDim2.fromOffset(10, 2),
        BackgroundTransparency = 1,
        BorderSizePixel = 0,
        ScrollBarThickness = 3,
        ScrollBarImageColor3 = T.Accent,
        ScrollBarImageTransparency = 0.4,
        CanvasSize = UDim2.new(0, 0, 0, 0),
        AutomaticCanvasSize = Enum.AutomaticSize.Y,
        ScrollingDirection = Enum.ScrollingDirection.Y,
        Visible = false
    }, window.Pages)
    create("UIPadding", {
        PaddingTop = UDim.new(0, 4),
        PaddingBottom = UDim.new(0, 14),
        PaddingLeft = UDim.new(0, 2),
        PaddingRight = UDim.new(0, 7)
    }, page)
    create("UIListLayout", {
        Padding = UDim.new(0, 8),
        SortOrder = Enum.SortOrder.LayoutOrder
    }, page)

    sub.Button = button
    sub.ButtonStroke = buttonStroke
    sub.Page = page
    button.MouseButton1Click:Connect(function()
        window:_selectMain(self)
        window:_selectSub(self, sub)
    end)

    table.insert(self.SubTabs, sub)
    if not self.DefaultSubTab then
        self.DefaultSubTab = sub
    end

    button.Visible = window.ActiveTab == self
    if window.ActiveTab == self then
        window:_selectSub(self, self.ActiveSubTab or self.DefaultSubTab)
    else
        page.Visible = false
    end
    return sub
end

function Tab:_active()
    return self.ActiveSubTab or self.DefaultSubTab
end

function Tab:AddToggle(config)
    return self:_active():AddToggle(config)
end
function Tab:AddButton(config)
    return self:_active():AddButton(config)
end
function Tab:AddSelect(config)
    return self:_active():AddSelect(config)
end
function Tab:AddSlider(config)
    return self:_active():AddSlider(config)
end
function Tab:AddTextbox(config)
    return self:_active():AddTextbox(config)
end
function Tab:AddText(config)
    return self:_active():AddText(config)
end
function Tab:AddBox(config)
    return self:_active():AddBox(config)
end
function Tab:AddColorBar(config)
    return self:_active():AddColorBar(config)
end

--------------------------------------------------------------------------
-- controls
--------------------------------------------------------------------------

function SubTab:_card(height)
    self._cardCount = self._cardCount + 1
    local T = self.Window.Theme
    local frame = create("Frame", {
        Name = "ControlCard_" .. self._cardCount,
        LayoutOrder = self._cardCount,
        Size = UDim2.new(1, -4, 0, height),
        BackgroundColor3 = T.Surface,
        BackgroundTransparency = 0.05,
        BorderSizePixel = 0,
        ClipsDescendants = true
    }, self.Page)
    corner(frame, 10)
    stroke(frame, T.Border, 0.45)
    return frame
end

function SubTab:_label(parent, text, y, size, color)
    local label = makeText(parent, text, size or 12, color or self.Window.Theme.Text, Enum.Font.GothamSemibold)
    label.Position = UDim2.fromOffset(13, y)
    label.Size = UDim2.new(1, -26, 0, 18)
    return label
end

function SubTab:AddToggle(config)
    config = config or {}
    local window = self.Window
    local T = window.Theme
    local hasDescription = config.Description ~= nil
    local card = self:_card(hasDescription and 56 or 46)

    local name = self:_label(card, config.Name or "Toggle", hasDescription and 9 or 14, 12)
    name.Size = UDim2.new(1, -86, 0, 18)
    if hasDescription then
        local description = makeText(card, config.Description, 10, T.Muted, Enum.Font.Gotham)
        description.Position = UDim2.fromOffset(13, 28)
        description.Size = UDim2.new(1, -86, 0, 16)
        description.TextTruncate = Enum.TextTruncate.AtEnd
    end

    local switch = create("Frame", {
        AnchorPoint = Vector2.new(1, 0.5),
        Position = UDim2.new(1, -14, 0.5, 0),
        Size = UDim2.fromOffset(42, 22),
        BackgroundColor3 = T.Surface3,
        BorderSizePixel = 0
    }, card)
    corner(switch, 11)
    stroke(switch, T.Border, 0.3)
    local knob = create("Frame", {
        AnchorPoint = Vector2.new(0, 0.5),
        Position = UDim2.new(0, 3, 0.5, 0),
        Size = UDim2.fromOffset(16, 16),
        BackgroundColor3 = T.Muted,
        BorderSizePixel = 0
    }, switch)
    corner(knob, 8)

    -- transparent hit area on top: the whole card is clickable
    local hit = create("TextButton", {
        Size = UDim2.fromScale(1, 1),
        BackgroundTransparency = 1,
        Text = "",
        AutoButtonColor = false,
        ZIndex = 5
    }, card)

    local control
    local function setValue(value, silent)
        value = value == true
        control.Value = value
        tween(switch, 0.16, { BackgroundColor3 = value and T.Accent or T.Surface3 })
        tween(knob, 0.16, {
            Position = value and UDim2.new(0, 23, 0.5, 0) or UDim2.new(0, 3, 0.5, 0),
            BackgroundColor3 = value and T.Background or T.Muted
        })
        if not silent then
            safeCallback(config.Callback, value)
            window:_markDirty()
        end
    end
    control = window:_register(config.Flag, config.Default or false, setValue)
    control.Set = setValue
    setValue(control.Value, true)
    hit.MouseButton1Click:Connect(function()
        setValue(not control.Value, false)
    end)
    return control
end

function SubTab:AddButton(config)
    config = config or {}
    local window = self.Window
    local T = window.Theme
    local card = self:_card(50)
    local button = create("TextButton", {
        Position = UDim2.fromOffset(8, 7),
        Size = UDim2.new(1, -16, 1, -14),
        BackgroundColor3 = T.Surface2,
        Text = tostring(config.Name or "Button"),
        TextColor3 = T.Text,
        TextSize = 12,
        Font = Enum.Font.GothamSemibold,
        TextXAlignment = Enum.TextXAlignment.Left,
        BorderSizePixel = 0,
        AutoButtonColor = false
    }, card)
    corner(button, 8)
    stroke(button, T.Border, 0.5)
    create("UIPadding", { PaddingLeft = UDim.new(0, 14), PaddingRight = UDim.new(0, 34) }, button)
    local arrow = makeText(button, "›", 20, T.Accent, Enum.Font.GothamBold)
    arrow.AnchorPoint = Vector2.new(1, 0)
    arrow.Position = UDim2.new(1, 24, 0, 0)
    arrow.Size = UDim2.new(0, 20, 1, 0)
    arrow.TextXAlignment = Enum.TextXAlignment.Center

    applyHover(button, T.Surface2, T.Surface3)
    button.MouseButton1Click:Connect(function()
        tween(button, 0.07, { BackgroundColor3 = T.Accent2 })
        task.delay(0.09, function()
            if button.Parent then
                tween(button, 0.16, { BackgroundColor3 = T.Surface2 })
            end
        end)
        safeCallback(config.Callback)
    end)
    return button
end

function SubTab:AddSelect(config)
    config = config or {}
    local window = self.Window
    local T = window.Theme
    local options = config.Options or {}
    local multi = config.Multi == true
    local COLLAPSED = 64
    local card = self:_card(COLLAPSED)
    self:_label(card, config.Name or "Select", 6, 11)

    local field = create("Frame", {
        Position = UDim2.fromOffset(11, 28),
        Size = UDim2.new(1, -22, 0, 29),
        BackgroundColor3 = T.Surface2,
        BorderSizePixel = 0
    }, card)
    corner(field, 8)
    stroke(field, T.Border, 0.5)
    local selectedText = makeText(field, "", 11, T.Text, Enum.Font.GothamMedium)
    selectedText.Position = UDim2.fromOffset(10, 0)
    selectedText.Size = UDim2.new(1, -36, 1, 0)
    selectedText.TextTruncate = Enum.TextTruncate.AtEnd
    local arrow = makeText(field, "⌄", 15, T.Accent, Enum.Font.GothamBold)
    arrow.Size = UDim2.fromOffset(22, 29)
    arrow.Position = UDim2.new(1, -26, 0, 0)
    arrow.TextXAlignment = Enum.TextXAlignment.Center

    local list = create("ScrollingFrame", {
        Position = UDim2.fromOffset(11, COLLAPSED - 2),
        Size = UDim2.new(1, -22, 0, 0),
        BackgroundColor3 = T.Surface2,
        BorderSizePixel = 0,
        ScrollBarThickness = 3,
        ScrollBarImageColor3 = T.Accent,
        CanvasSize = UDim2.new(0, 0, 0, 0),
        AutomaticCanvasSize = Enum.AutomaticSize.Y,
        ScrollingDirection = Enum.ScrollingDirection.Y,
        Visible = false
    }, card)
    corner(list, 8)
    stroke(list, T.Border, 0.35)
    create("UIPadding", {
        PaddingTop = UDim.new(0, 5),
        PaddingBottom = UDim.new(0, 5),
        PaddingLeft = UDim.new(0, 5),
        PaddingRight = UDim.new(0, 5)
    }, list)
    create("UIListLayout", { Padding = UDim.new(0, 4), SortOrder = Enum.SortOrder.LayoutOrder }, list)

    local control
    local expanded = false
    local optionButtons = {}

    local function contains(value, values)
        for _, item in ipairs(values) do
            if item == value then
                return true
            end
        end
        return false
    end

    local function displayValue(value)
        if multi then
            if #value == 0 then
                return config.Placeholder or "Select options..."
            end
            local shown = {}
            for index, item in ipairs(value) do
                if index > 3 then
                    table.insert(shown, "...")
                    break
                end
                table.insert(shown, tostring(item))
            end
            return table.concat(shown, ", ")
        end
        return value == nil and (config.Placeholder or "Choose an option...") or tostring(value)
    end

    local function updateOptionStyles()
        for value, optionButton in pairs(optionButtons) do
            local active
            if multi then
                active = contains(value, control.Value)
            else
                active = control.Value == value
            end
            optionButton.TextColor3 = active and T.Accent or T.Text
            optionButton.BackgroundColor3 = active and T.Surface3 or T.Surface2
        end
    end

    local function setValue(value, silent)
        if multi then
            if type(value) ~= "table" then
                value = {}
            end
            local clean = {}
            for _, item in ipairs(value) do
                if contains(item, options) and not contains(item, clean) then
                    table.insert(clean, item)
                end
            end
            value = clean
        elseif value ~= nil and not contains(value, options) then
            value = nil
        end
        control.Value = value
        selectedText.Text = displayValue(value)
        updateOptionStyles()
        if not silent then
            safeCallback(config.Callback, value)
            window:_markDirty()
        end
    end

    local defaultValue = config.Default
    if defaultValue == nil then
        defaultValue = multi and {} or options[1]
    end
    control = window:_register(config.Flag, defaultValue, setValue)
    control.Set = setValue

    local function closeList()
        expanded = false
        list.Visible = false
        card.Size = UDim2.new(1, -4, 0, COLLAPSED)
        arrow.Text = "⌄"
    end

    for index, value in ipairs(options) do
        local optionButton = create("TextButton", {
            Name = "Option" .. index,
            Size = UDim2.new(1, 0, 0, 30),
            BackgroundColor3 = T.Surface2,
            Text = tostring(value),
            TextColor3 = T.Text,
            TextSize = 11,
            Font = Enum.Font.GothamMedium,
            TextXAlignment = Enum.TextXAlignment.Left,
            BorderSizePixel = 0,
            AutoButtonColor = false,
            LayoutOrder = index
        }, list)
        corner(optionButton, 6)
        create("UIPadding", { PaddingLeft = UDim.new(0, 9) }, optionButton)
        optionButtons[value] = optionButton

        optionButton.MouseButton1Click:Connect(function()
            if multi then
                local nextValue = table.clone(control.Value)
                local found = table.find(nextValue, value)
                if found then
                    table.remove(nextValue, found)
                else
                    table.insert(nextValue, value)
                end
                setValue(nextValue, false)
            else
                setValue(value, false)
                closeList()
            end
        end)
        optionButton.MouseEnter:Connect(function()
            local active
            if multi then
                active = contains(value, control.Value)
            else
                active = control.Value == value
            end
            if not active then
                tween(optionButton, 0.1, { BackgroundColor3 = T.Surface3 })
            end
        end)
        optionButton.MouseLeave:Connect(function()
            updateOptionStyles()
        end)
    end

    local clickCatcher = create("TextButton", {
        BackgroundTransparency = 1,
        Text = "",
        Size = UDim2.fromScale(1, 1),
        AutoButtonColor = false,
        ZIndex = 5
    }, field)
    clickCatcher.MouseButton1Click:Connect(function()
        if expanded then
            closeList()
            return
        end
        expanded = true
        list.Visible = true
        arrow.Text = "⌃"
        local listHeight = math.clamp(#options * 34 + 10, 48, 176)
        list.Size = UDim2.new(1, -22, 0, listHeight)
        card.Size = UDim2.new(1, -4, 0, COLLAPSED + listHeight + 8)
    end)

    setValue(control.Value, true)
    return control
end

function SubTab:AddSlider(config)
    config = config or {}
    local window = self.Window
    local T = window.Theme
    local min = tonumber(config.Min) or 0
    local max = tonumber(config.Max) or 100
    if max <= min then
        max = min + 1
    end
    local decimals = math.clamp(tonumber(config.Decimals) or 0, 0, 4)
    local multiplier = 10 ^ decimals
    local card = self:_card(68)
    self:_label(card, config.Name or "Slider", 8, 12)

    local valuePill = create("Frame", {
        AnchorPoint = Vector2.new(1, 0),
        Position = UDim2.new(1, -12, 0, 8),
        Size = UDim2.fromOffset(70, 20),
        BackgroundColor3 = T.Surface2,
        BorderSizePixel = 0
    }, card)
    corner(valuePill, 6)
    stroke(valuePill, T.Border, 0.5)
    local valueLabel = makeText(valuePill, "", 10, T.Accent, Enum.Font.GothamBold)
    valueLabel.TextXAlignment = Enum.TextXAlignment.Center

    -- tall invisible hit area so the thin track is easy to grab
    local hit = create("TextButton", {
        Position = UDim2.fromOffset(14, 34),
        Size = UDim2.new(1, -28, 0, 26),
        BackgroundTransparency = 1,
        Text = "",
        AutoButtonColor = false
    }, card)
    local track = create("Frame", {
        AnchorPoint = Vector2.new(0, 0.5),
        Position = UDim2.new(0, 0, 0.5, 0),
        Size = UDim2.new(1, 0, 0, 6),
        BackgroundColor3 = T.Surface3,
        BorderSizePixel = 0
    }, hit)
    corner(track, 3)
    local fill = create("Frame", {
        Size = UDim2.new(0, 0, 1, 0),
        BackgroundColor3 = Color3.new(1, 1, 1),
        BorderSizePixel = 0
    }, track)
    corner(fill, 3)
    create("UIGradient", {
        Color = ColorSequence.new({
            ColorSequenceKeypoint.new(0, T.Accent2),
            ColorSequenceKeypoint.new(1, T.Accent)
        })
    }, fill)
    local knob = create("Frame", {
        AnchorPoint = Vector2.new(0.5, 0.5),
        Position = UDim2.new(0, 0, 0.5, 0),
        Size = UDim2.fromOffset(15, 15),
        BackgroundColor3 = T.Text,
        BorderSizePixel = 0,
        ZIndex = 3
    }, track)
    corner(knob, 8)
    stroke(knob, T.Background, 0, 2)

    local control
    local dragging = false
    local function format(value)
        return string.format("%0." .. decimals .. "f", value) .. tostring(config.Suffix or "")
    end
    local function setValue(value, silent)
        value = math.clamp(tonumber(value) or min, min, max)
        value = math.floor(value * multiplier + 0.5) / multiplier
        control.Value = value
        local alpha = (value - min) / (max - min)
        fill.Size = UDim2.new(alpha, 0, 1, 0)
        knob.Position = UDim2.new(alpha, 0, 0.5, 0)
        valueLabel.Text = format(value)
        if not silent then
            safeCallback(config.Callback, value)
            window:_markDirty()
        end
    end
    control = window:_register(config.Flag, config.Default == nil and min or config.Default, setValue)
    control.Set = setValue
    setValue(control.Value, true)

    local function update(input)
        local alpha = math.clamp((input.Position.X - track.AbsolutePosition.X) / math.max(track.AbsoluteSize.X, 1), 0, 1)
        setValue(min + (max - min) * alpha, false)
    end
    hit.InputBegan:Connect(function(input)
        if isPointerBegin(input) then
            dragging = true
            tween(knob, 0.1, { Size = UDim2.fromOffset(18, 18) })
            update(input)
        end
    end)
    table.insert(window.Connections, UserInputService.InputChanged:Connect(function(input)
        if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
            update(input)
        end
    end))
    table.insert(window.Connections, UserInputService.InputEnded:Connect(function(input)
        if dragging and isPointerBegin(input) then
            dragging = false
            tween(knob, 0.12, { Size = UDim2.fromOffset(15, 15) })
        end
    end))
    return control
end

function SubTab:AddTextbox(config)
    config = config or {}
    local window = self.Window
    local T = window.Theme
    local card = self:_card(72)
    self:_label(card, config.Name or "Textbox", 6, 11)
    local input = create("TextBox", {
        Position = UDim2.fromOffset(11, 30),
        Size = UDim2.new(1, -22, 0, 32),
        BackgroundColor3 = T.Surface2,
        Text = "",
        PlaceholderText = config.Placeholder or "Type something...",
        PlaceholderColor3 = T.Muted,
        TextColor3 = T.Text,
        TextSize = 11,
        Font = Enum.Font.Gotham,
        TextXAlignment = Enum.TextXAlignment.Left,
        ClearTextOnFocus = config.ClearOnFocus == true,
        BorderSizePixel = 0
    }, card)
    corner(input, 8)
    local inputStroke = stroke(input, T.Border, 0.4)
    create("UIPadding", { PaddingLeft = UDim.new(0, 10), PaddingRight = UDim.new(0, 10) }, input)

    local control
    local function setValue(value, silent)
        value = tostring(value or "")
        control.Value = value
        input.Text = value
        if not silent then
            safeCallback(config.Callback, value)
            window:_markDirty()
        end
    end
    control = window:_register(config.Flag, config.Default or "", setValue)
    control.Set = setValue
    setValue(control.Value, true)

    input.Focused:Connect(function()
        tween(inputStroke, 0.15, { Color = T.Accent, Transparency = 0.1 })
    end)
    input.FocusLost:Connect(function(enterPressed)
        tween(inputStroke, 0.15, { Color = T.Border, Transparency = 0.4 })
        setValue(input.Text, false)
        if enterPressed then
            safeCallback(config.Entered, input.Text)
        end
    end)
    return control
end

function SubTab:AddText(config)
    config = type(config) == "table" and config or { Text = config }
    local T = self.Window.Theme
    local card = self:_card(config.Height or 38)
    local label = makeText(card, config.Text or "Text", config.TextSize or 11, config.Color or T.Muted, config.Font or Enum.Font.GothamMedium)
    label.Position = UDim2.fromOffset(13, 4)
    label.Size = UDim2.new(1, -26, 1, -8)
    label.TextWrapped = config.Wrapped ~= false
    label.TextYAlignment = Enum.TextYAlignment.Center
    return card
end

function SubTab:AddBox(config)
    config = type(config) == "table" and config or { Text = config }
    local T = self.Window.Theme
    local card = self:_card(config.Height or 78)
    local accent = create("Frame", {
        Position = UDim2.fromOffset(0, 10),
        Size = UDim2.new(0, 3, 1, -20),
        BackgroundColor3 = config.Accent or T.Accent,
        BorderSizePixel = 0
    }, card)
    corner(accent, 3)
    local title = makeText(card, config.Title or "INFO", 11, T.Text, Enum.Font.GothamBold)
    title.Position = UDim2.fromOffset(15, 8)
    title.Size = UDim2.new(1, -28, 0, 18)
    local body = makeText(card, config.Text or config.Description or "", 10, T.Muted, Enum.Font.Gotham)
    body.Position = UDim2.fromOffset(15, 28)
    body.Size = UDim2.new(1, -28, 1, -34)
    body.TextWrapped = true
    body.TextYAlignment = Enum.TextYAlignment.Top
    return card
end

--------------------------------------------------------------------------
-- color bar:  [ white | full hue spectrum | black ]
--------------------------------------------------------------------------

local WHITE_ZONE = 0.07
local BLACK_ZONE = 0.07
local HUE_SPAN = 1 - WHITE_ZONE - BLACK_ZONE

function SubTab:AddColorBar(config)
    config = config or {}
    local window = self.Window
    local T = window.Theme
    local saturation = config.Saturation or 1
    local brightness = config.Value or 1
    local card = self:_card(84)
    self:_label(card, config.Name or "Color", 8, 12)

    local swatch = create("Frame", {
        AnchorPoint = Vector2.new(1, 0),
        Position = UDim2.new(1, -12, 0, 8),
        Size = UDim2.fromOffset(30, 18),
        BackgroundColor3 = Color3.new(1, 1, 1),
        BorderSizePixel = 0
    }, card)
    corner(swatch, 6)
    stroke(swatch, T.Text, 0.55)
    local hexLabel = makeText(card, "#FFFFFF", 10, T.Muted, Enum.Font.GothamBold)
    hexLabel.AnchorPoint = Vector2.new(1, 0)
    hexLabel.Position = UDim2.new(1, -50, 0, 8)
    hexLabel.Size = UDim2.fromOffset(70, 18)
    hexLabel.TextXAlignment = Enum.TextXAlignment.Right

    local hit = create("TextButton", {
        Position = UDim2.fromOffset(14, 38),
        Size = UDim2.new(1, -28, 0, 34),
        BackgroundTransparency = 1,
        Text = "",
        AutoButtonColor = false
    }, card)
    local bar = create("Frame", {
        AnchorPoint = Vector2.new(0, 0.5),
        Position = UDim2.new(0, 0, 0.5, 0),
        Size = UDim2.new(1, 0, 0, 18),
        BackgroundColor3 = Color3.new(1, 1, 1),
        BorderSizePixel = 0
    }, hit)
    corner(bar, 9)
    stroke(bar, T.Border, 0.15)

    local keypoints = {
        ColorSequenceKeypoint.new(0, Color3.new(1, 1, 1)),
        ColorSequenceKeypoint.new(WHITE_ZONE, Color3.new(1, 1, 1))
    }
    local first = WHITE_ZONE + 0.001
    local last = 1 - BLACK_ZONE - 0.001
    for step = 0, 6 do
        local alpha = step / 6
        table.insert(keypoints, ColorSequenceKeypoint.new(first + (last - first) * alpha, Color3.fromHSV(alpha, saturation, brightness)))
    end
    table.insert(keypoints, ColorSequenceKeypoint.new(1 - BLACK_ZONE, Color3.new(0, 0, 0)))
    table.insert(keypoints, ColorSequenceKeypoint.new(1, Color3.new(0, 0, 0)))
    create("UIGradient", { Color = ColorSequence.new(keypoints) }, bar)

    local knob = create("Frame", {
        AnchorPoint = Vector2.new(0.5, 0.5),
        Position = UDim2.new(0, 0, 0.5, 0),
        Size = UDim2.fromOffset(18, 18),
        BackgroundColor3 = Color3.new(1, 1, 1),
        BorderSizePixel = 0,
        ZIndex = 3
    }, bar)
    corner(knob, 9)
    stroke(knob, Color3.new(1, 1, 1), 0, 2.5)

    local function positionToColor(t)
        if t <= WHITE_ZONE then
            return Color3.new(1, 1, 1)
        elseif t >= 1 - BLACK_ZONE then
            return Color3.new(0, 0, 0)
        end
        return Color3.fromHSV((t - WHITE_ZONE) / HUE_SPAN, saturation, brightness)
    end

    local function colorToPosition(color)
        local hue, sat, val = color:ToHSV()
        if val < 0.12 or (sat < 0.1 and val <= 0.5) then
            return 1 - BLACK_ZONE / 2
        elseif sat < 0.1 then
            return WHITE_ZONE / 2
        end
        return WHITE_ZONE + hue * HUE_SPAN
    end

    local function valueToPosition(value)
        if typeof(value) == "Color3" then
            return colorToPosition(value)
        elseif type(value) == "table" and value.__type == "Color3" then
            return colorToPosition(Color3.new(
                math.clamp(tonumber(value.r) or 0, 0, 1),
                math.clamp(tonumber(value.g) or 0, 0, 1),
                math.clamp(tonumber(value.b) or 0, 0, 1)
            ))
        elseif type(value) == "number" then
            return WHITE_ZONE + math.clamp(value, 0, 1) * HUE_SPAN -- old API: number = hue
        end
        return WHITE_ZONE + 0.55 * HUE_SPAN
    end

    local function toHex(color)
        return string.format("#%02X%02X%02X",
            math.floor(color.R * 255 + 0.5),
            math.floor(color.G * 255 + 0.5),
            math.floor(color.B * 255 + 0.5))
    end

    local control
    local function applyPosition(t, silent)
        t = math.clamp(t, 0, 1)
        local color = positionToColor(t)
        control.Value = color
        knob.Position = UDim2.new(t, 0, 0.5, 0)
        knob.BackgroundColor3 = color
        swatch.BackgroundColor3 = color
        hexLabel.Text = toHex(color)
        if not silent then
            safeCallback(config.Callback, color, t)
            window:_markDirty()
        end
    end
    local function setValue(value, silent)
        applyPosition(valueToPosition(value), silent)
    end

    local defaultColor = config.Default or Color3.fromHSV(0.55, saturation, brightness)
    control = window:_register(config.Flag, defaultColor, setValue)
    control.Set = setValue
    setValue(control.Value, true)

    local dragging = false
    local function update(input)
        local t = (input.Position.X - bar.AbsolutePosition.X) / math.max(bar.AbsoluteSize.X, 1)
        applyPosition(t, false)
    end
    hit.InputBegan:Connect(function(input)
        if isPointerBegin(input) then
            dragging = true
            update(input)
        end
    end)
    table.insert(window.Connections, UserInputService.InputChanged:Connect(function(input)
        if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
            update(input)
        end
    end))
    table.insert(window.Connections, UserInputService.InputEnded:Connect(function(input)
        if dragging and isPointerBegin(input) then
            dragging = false
        end
    end))
    return control
end

Library.Theme = Theme
Library.Version = "3.0.0-ApexHub"
return Library
