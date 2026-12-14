
local herbs = { 0, 0, 0, 0, 0, 0 }

local herbNames = { "Blightroot", "Manaroot", "Silvershine", "Fraysia", "Razorvine", "Springleaf" }

function uiAddHerb(player, arg, id)
    addHerb(tonumber(arg), player)
end

function uiSubHerb(player, arg, id)
    subHerb(tonumber(arg), player)
end

function uiGather(player, arg, id)
    if arg == "-1" then
        gather(player)
    elseif arg == "-2" then
        reset(player)
    end
end

function onLoad(state)
    if state ~= "" then
        herbs = JSON.decode(state)
    end

    showHerbs()
end

function onSave()
    return JSON.encode(herbs)
end

function addHerb(herbNum, player)
    adjustHerb(herbNum, 1, "gather", player)
end

function subHerb(herbNum, player)
    adjustHerb(herbNum, -1, "spend", player)
end

function adjustHerb(herbNum, amount, desc, player)
    local changed = adjustHerbTotal(herbNum, amount)
    if changed then
        desc = desc .. "s"
    else
        desc = "cannot " .. desc
    end
    adjustHerbMessage(herbNum, desc, player)
    showHerb(herbNum)
end

function adjustHerbTotal(herbNum, amount)
    local changed = true
    local total = herbs[herbNum] + amount
    if total < 0 then 
        total = 0
        changed = false
    end
    herbs[herbNum] = total
    return changed
end

function adjustHerbMessage(herbNum, desc, player)
    local name = herbNames[herbNum]
    local message = player.steam_name .. " " .. desc .. " " .. name .. " [" .. herbNum .. "]"
    printToAll(message, player.color)
end

function showHerbs()
    for herbNum, count in ipairs(herbs) do
        showHerb(herbNum)
    end
end

function showHerb(herbNum)
    local id = "Herb" .. herbNum
    local value = herbs[herbNum]
    self.UI.setValue(id, value)
end

function gather(player)
    local herbNum = math.random(1, #herbs)
    addHerb(herbNum, player)
end

function reset(player)
    for herbNum, count in ipairs(herbs) do
        herbs[herbNum] = 0
    end
    local message = player.steam_name .. " resets the herb board"
    printToAll(message, player.color)
    showHerbs()
end