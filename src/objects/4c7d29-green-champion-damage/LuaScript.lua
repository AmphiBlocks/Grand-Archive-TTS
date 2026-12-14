MIN_VALUE = 0
MAX_VALUE = 99

local val = 0
local color = ""

local PLAYER_COLORS = {
    Red    = "#D14C4C", -- soft crimson
    Blue   = "#4C7FD1", -- calm sapphire
    Green  = "#4FA36A", -- jade green
    Purple = "#8A5FD1", -- arcane violet
}

local BUTTON_WIDTH = 500
local BUTTON_HEIGHT = 250
local BUTTON_Y = 0.08
local BUTTON_COLOR = {.1, .1, .1, .5}
-- ---------- LOAD / SAVE ----------

function onLoad(saved_data)
    self.interactable = true

    if saved_data ~= "" then
        local ok, data = pcall(JSON.decode, saved_data)
        if ok and data and data[1] then
            val = data[1]
        end
    end

    self.addContextMenuItem("Refresh Life Buttons", refreshButtonsMenu)

    rebuildUI()
    refreshButtonsSafe()
    scheduleButtonRefreshes()
end

function updateSave()
    self.script_state = JSON.encode({ val })
end

-- ---------- UI ----------

function rebuildUI()
    local objectColor = "White"

    do
        local nameColor = self.getName():match("^(%S+)")
        if PLAYER_COLORS[nameColor] then
            objectColor = nameColor
        end
    end


    local fontColor = PLAYER_COLORS[objectColor] or "#FFFFFF"

    local xml = [[
    <Panel width="140" height="140" position="0 0 -10" rotation="0 0 0">
        <Text
            id="score"
            text="]] .. val .. [["
            fontSize="80"
            fontStyle="Bold"
            alignment="MiddleCenter"
            color="]] .. fontColor .. [["
        />
    </Panel>
    ]]

    self.UI.setXml(xml)
end


function createButtons()
    refreshButtonsSafe()
end

function refreshButtonsSafe()
    self.clearButtons()

    -- Rebuilding button hitboxes is a practical recovery path if TTS loads them incorrectly.
    self.createButton({
        click_function = "onClick",
        function_owner = self,
        position = {0, BUTTON_Y, .25},
        width = BUTTON_WIDTH,
        height = BUTTON_HEIGHT,
        color = BUTTON_COLOR,
        tooltip = self.getName()
    })
    self.createButton({
        click_function = "onClickDown",
        function_owner = self,
        position = {0, BUTTON_Y, -.27},
        width = BUTTON_WIDTH,
        height = BUTTON_HEIGHT,
        color = BUTTON_COLOR,
        tooltip = self.getName()
    })
end

function scheduleButtonRefreshes()
    Wait.time(function() refreshButtonsSafe() end, 0.25)
    Wait.time(function() refreshButtonsSafe() end, 1.0)
    Wait.time(function() refreshButtonsSafe() end, 3.0)
end

function refreshButtonsRemote(_)
    refreshButtonsSafe()
end

function refreshButtonsMenu(_)
    refreshButtonsSafe()
end

function onClick(_, player_color, alt_click)
    local delta = alt_click and -1 or 1
    setValue(val + delta, player_color)
end

function onClickDown(_, player_color, alt_click)
    setValue(val -1, player_color)
end

-- ---------- LOGIC ----------
function setValueRemote(params)
   setValue(params.value, params.player_color)
end

function setValue(newVal, player_color)
    newVal = math.max(MIN_VALUE, math.min(MAX_VALUE, newVal))
    if newVal == val then return end

    val = newVal
    rebuildUI()
    updateSave()

    local nameColor = self.getName():match("^(%S+)")

    Global.call("onAdjustChampionDamageRemote", {
        player_color = nameColor,
        new_score = val
    })
end

-- ---------- UTIL ----------

function reset_val()
    val = 0
    rebuildUI()
    updateSave()
end

self.max_typed_number = 99
function onNumberTyped(_, int)
    setValue(int)
end