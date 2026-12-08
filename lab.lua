script_author("Sereja Mavrodi & Melvin Costra")
script_name("Labyrinth")
script_description("Скрипт на автоматическое прохождение лабиринтов для взлома базы даных полиции, автоугона и авиа-доставки грузов на сервере Samp-Rp.")
script_version("v1.0.0")
script_url("https://github.com/melvin-costra/labyrinth.git")

local sampev = require 'samp.events'
local bit = require 'bit'

-- ==================== НАСТРОЙКИ ЛАБИРИНТОВ ====================

local PROFILES = {
    { name = 'Air Delivery', x = 264, y = 121, width = 112, height = 178, cols = 5, rows = 8 },
    { name = 'Hackbase',     x = 231, y = 121, width = 178, height = 178, cols = 8, rows = 8 },
    { name = 'Cartheft',     x = 231, y = 165, width = 178, height = 90,  cols = 8, rows = 4, clickable = true },
}

local GRID_OFFSET = 2
local CELL_SIZE = 22
local WALL_SIZE = 20
local MARKER_OFFSET = 5
local MARKER_SIZE = 10

local BACKGROUND = { text = 'LD_SPAC:white',    color = 'ff271d1d' }
local CELL       = { text = 'LD_SPAC:white',    color = 'ff352929' }
local PLAYER     = { text = 'HUD:radar_centre', color = 'ffffffff' }
local FINISH     = { text = 'HUD:radar_light',  color = 'ffffffff' }

local CLICK_BUTTONS = {
    ['ld_beat:up']    = 1,
    ['ld_beat:down']  = 2,
    ['ld_beat:left']  = 3,
    ['ld_beat:right'] = 4,
}
local BUTTON_SIZE = 16

local DIRECTIONS = {
    { dx =  0, dy = -1, lr = 0,     ud = 65408 }, -- W
    { dx =  0, dy =  1, lr = 0,     ud = 128   }, -- S
    { dx = -1, dy =  0, lr = 65408, ud = 0     }, -- A
    { dx =  1, dy =  0, lr = 128,   ud = 0     }, -- D
}
local OPPOSITE = { 2, 1, 4, 3 }

local scriptActive = true

local maze = nil
local needUpdate = false

local PENDING_LIMIT = 10
local pendingShows = {}

local syncKeys = nil
local passengerVehId, passengerSeatId = nil, nil

function resetState()
    maze = nil
    needUpdate = false
end

-- ==================== ОТПРАВКА СИНХРОНИЗАЦИИ ====================

function getPassengerSeat(car, vehId)
    if passengerVehId == vehId and passengerSeatId then
        return passengerSeatId
    end
    for seat = 0, getMaximumNumberOfPassengers(car) - 1 do
        if not isCarPassengerSeatFree(car, seat) and getCharInCarPassengerSeat(car, seat) == PLAYER_PED then
            return seat + 1
        end
    end
    return 1
end

function sendSyncPacket(lr, ud)
    syncKeys = { lr = lr, ud = ud }

    if isCharInAnyCar(PLAYER_PED) then
        local car = storeCarCharIsInNoSave(PLAYER_PED)
        local found, vehId = sampGetVehicleIdByCarHandle(car)
        if found then
            if getDriverOfCar(car) == PLAYER_PED then
                sampForceVehicleSync(vehId)
            else
                sampForcePassengerSyncSeatId(vehId, getPassengerSeat(car, vehId))
            end
        end
    else
        sampForceOnfootSync()
    end

    syncKeys = nil
end

function sendStep(dir)
    sendSyncPacket(dir.lr, dir.ud)
    sendSyncPacket(0, 0)
end

function applySyncKeys(data)
    if syncKeys then
        data.leftRightKeys = syncKeys.lr
        data.upDownKeys = syncKeys.ud
    end
end

function sampev.onSendPlayerSync(data)
    applySyncKeys(data)
end

function sampev.onSendVehicleSync(data)
    applySyncKeys(data)
end

function sampev.onSendPassengerSync(data)
    passengerVehId, passengerSeatId = data.vehicleId, data.seatId
    applySyncKeys(data)
end

-- ==================== РАСПОЗНАВАНИЕ ====================

function isNear(a, b)
    return math.abs(a - b) < 0.5
end

function isSprite(data, kind, x, y)
    return data.style == 4
        and type(data.text) == 'string'
        and data.text:lower() == kind.text:lower()
        and bit.tohex(data.letterColor) == kind.color
        and isNear(data.position.x, x)
        and isNear(data.position.y, y)
end

function isSize(data, width, height)
    return isNear(data.lineWidth, width) and isNear(data.lineHeight, height)
end

function findProfile(data)
    for _, profile in ipairs(PROFILES) do
        if isSprite(data, BACKGROUND, profile.x, profile.y) and isSize(data, profile.width, profile.height) then
            return profile
        end
    end
end

function getCellPosition(profile, col, row)
    return profile.x + GRID_OFFSET + col * CELL_SIZE, profile.y + GRID_OFFSET + row * CELL_SIZE
end

function createMaze(profile, bgId)
    local new = {
        profile = profile,
        bgId = bgId,
        cellCount = profile.cols * profile.rows,
        loaded = {},
        loadedCount = 0,
        grid = {},
        player = nil,
        finish = nil,
        playerId = nil,
        finishId = nil,
        buttons = {},
    }

    for row = 0, profile.rows - 1 do
        new.grid[row] = {}
        for col = 0, profile.cols - 1 do
            local x, y = getCellPosition(profile, col, row)
            new.grid[row][col] = {
                x = x, y = y,
                open = { true, true, true, true },
            }
        end
    end
    return new
end

function closeWall(col, row, side)
    maze.grid[row][col].open[side] = false
    local dir = DIRECTIONS[side]
    local neighbour = maze.grid[row + dir.dy] and maze.grid[row + dir.dy][col + dir.dx]
    if neighbour then
        neighbour.open[OPPOSITE[side]] = false
    end
end

function resetGrid()
    for row = 0, maze.profile.rows - 1 do
        for col = 0, maze.profile.cols - 1 do
            maze.grid[row][col].open = { true, true, true, true }
        end
    end
    maze.loaded = {}
    maze.loadedCount = 0
    maze.player = nil
    maze.finish = nil
end

function isCellData(data, cell)
    local validWidth = isNear(data.lineWidth, CELL_SIZE) or isNear(data.lineWidth, WALL_SIZE)
    local validHeight = isNear(data.lineHeight, CELL_SIZE) or isNear(data.lineHeight, WALL_SIZE)
    return isSprite(data, CELL, cell.x, cell.y) and validWidth and validHeight
end

function closeCellWalls(col, row, data)
    if isNear(data.lineHeight, WALL_SIZE) then closeWall(col, row, 2) end
    if isNear(data.lineWidth, WALL_SIZE) then closeWall(col, row, 4) end
end

function markCellLoaded(col, row)
    local index = row * maze.profile.cols + col
    if not maze.loaded[index] then
        maze.loaded[index] = true
        maze.loadedCount = maze.loadedCount + 1
    end
end

function parseCell(index, data)
    local col, row = index % maze.profile.cols, math.floor(index / maze.profile.cols)
    local cell = maze.grid[row][col]

    if not isCellData(data, cell) then return false end

    closeCellWalls(col, row, data)
    markCellLoaded(col, row)
    return true
end

function findCellByPosition(x, y)
    for row = 0, maze.profile.rows - 1 do
        for col = 0, maze.profile.cols - 1 do
            local cell = maze.grid[row][col]
            if isNear(x, cell.x) and isNear(y, cell.y) then
                return col, row
            end
        end
    end
end

function parseClickableCell(data)
    local col, row = findCellByPosition(data.position.x, data.position.y)
    if not col then return false end

    local cell = maze.grid[row][col]
    if not isCellData(data, cell) then return false end

    if maze.loadedCount >= maze.cellCount then resetGrid() end

    closeCellWalls(col, row, data)
    markCellLoaded(col, row)
    return true
end

function parseMarker(kind, data)
    if not isSize(data, MARKER_SIZE, MARKER_SIZE) then return nil end

    for row = 0, maze.profile.rows - 1 do
        for col = 0, maze.profile.cols - 1 do
            local cell = maze.grid[row][col]
            if isSprite(data, kind, cell.x + MARKER_OFFSET, cell.y + MARKER_OFFSET) then
                return { col = col, row = row }
            end
        end
    end
end

function parseClickableTextDraw(id, data)
    local side = data.style == 4
        and type(data.text) == 'string'
        and isSize(data, BUTTON_SIZE, BUTTON_SIZE)
        and CLICK_BUTTONS[data.text:lower()]
    if side then
        maze.buttons[side] = id
        return
    end

    if parseClickableCell(data) then return end

    local marker = parseMarker(PLAYER, data)
    if marker then
        maze.player, maze.playerId = marker, id
        needUpdate = true
        return
    end

    marker = parseMarker(FINISH, data)
    if marker then
        maze.finish, maze.finishId = marker, id
    end
end

function isClickablePart(data)
    if data.style ~= 4 or type(data.text) ~= 'string' then return false end

    local text = data.text:lower()
    local isMarker = isSize(data, MARKER_SIZE, MARKER_SIZE)
        and (text == PLAYER.text:lower() or text == FINISH.text:lower())
    local isButton = isSize(data, BUTTON_SIZE, BUTTON_SIZE) and CLICK_BUTTONS[text]
    return isMarker or isButton
end

function copyTextDraw(data)
    return {
        style = data.style,
        text = data.text,
        letterColor = data.letterColor,
        lineWidth = data.lineWidth,
        lineHeight = data.lineHeight,
        position = { x = data.position.x, y = data.position.y },
    }
end

function collectPendingShow(id, data)
    if not isClickablePart(data) then return end

    if #pendingShows >= PENDING_LIMIT then table.remove(pendingShows, 1) end
    pendingShows[#pendingShows + 1] = { id = id, data = copyTextDraw(data) }
end

function applyPendingShows()
    local list = pendingShows
    pendingShows = {}
    for _, item in ipairs(list) do
        parseClickableTextDraw(item.id, item.data)
    end
end

function rejectMaze(id)
    print(string.format('[Labyrinth] TextDraw %d does not match profile %s', id, maze.profile.name))
    resetState()
end

-- ==================== ОБРАБОТКА TEXTDRAW ====================

function sampev.onShowTextDraw(id, data)
    local profile = findProfile(data)
    if profile then
        resetState()
        maze = createMaze(profile, id)
        if profile.clickable then
            applyPendingShows()
        else
            pendingShows = {}
        end
        return
    end

    if not maze then
        collectPendingShow(id, data)
        return
    end

    if maze.profile.clickable then
        parseClickableTextDraw(id, data)
        return
    end

    local index = id - maze.bgId - 1

    if index == -1 then
        resetState()
    elseif index >= 0 and index < maze.cellCount then
        if not parseCell(index, data) then rejectMaze(id) end
    elseif index == maze.cellCount then
        maze.player = parseMarker(PLAYER, data)
        if maze.player then needUpdate = true else rejectMaze(id) end
    elseif index == maze.cellCount + 1 then
        maze.finish = parseMarker(FINISH, data)
        if maze.finish then needUpdate = true else rejectMaze(id) end
    end
end

function sampev.onTextDrawHide(id)
    if not maze then return end

    if maze.profile.clickable then
        if id == maze.bgId then
            resetState()
        elseif id == maze.playerId then
            maze.player = nil
        elseif id == maze.finishId then
            maze.finish = nil
        else
            for side, buttonId in pairs(maze.buttons) do
                if buttonId == id then maze.buttons[side] = nil end
            end
        end
        return
    end

    if id == maze.bgId then
        resetState()
    elseif id == maze.bgId + maze.cellCount + 1 then
        maze.player = nil
    elseif id == maze.bgId + maze.cellCount + 2 then
        maze.finish = nil
    end
end

-- ==================== ПОИСК ПУТИ (BFS) ====================

function findPath(from, to)
    local cols = maze.profile.cols
    local queue = { { from } }
    local visited = { [from.col + from.row * cols] = true }
    local head = 1

    while queue[head] do
        local route = queue[head]
        head = head + 1
        local node = route[#route]
        if node.col == to.col and node.row == to.row then return route end

        for side, dir in ipairs(DIRECTIONS) do
            local col, row = node.col + dir.dx, node.row + dir.dy
            if maze.grid[node.row][node.col].open[side] and maze.grid[row] and maze.grid[row][col]
                and not visited[col + row * cols] then
                visited[col + row * cols] = true
                local nextRoute = { unpack(route) }
                nextRoute[#nextRoute + 1] = { col = col, row = row, dir = dir, side = side }
                queue[#queue + 1] = nextRoute
            end
        end
    end
    return {}
end

-- ==================== ОСНОВНАЯ ЛОГИКА ====================

function update()
    if not maze then return end

    if not (maze.player and maze.finish) or maze.loadedCount < maze.cellCount then
        needUpdate = true
        return
    end

    local path = findPath(maze.player, maze.finish)

    local step = path[2]
    if not (scriptActive and step) then return end

    if maze.profile.clickable then
        local button = maze.buttons[step.side]
        if not button then
            needUpdate = true
            return
        end
        sampSendClickTextdraw(button)
    else
        sendStep(step.dir)
    end
end

function main()
    while not isSampAvailable() do wait(100) end

    sampRegisterChatCommand('lab', function()
        scriptActive = not scriptActive
        needUpdate = scriptActive
        print('[Labyrinth] Script ' .. (scriptActive and 'activated' or 'deactivated'))
    end)

    while true do
        wait(0)
        if needUpdate then
            needUpdate = false
            update()
        end
    end
end
