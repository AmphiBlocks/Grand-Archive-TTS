function getCorrectRotation()
  local sideOfTable = self.getPosition().z > 0
  return sideOfTable and {0,0,0} or {0,180,0}
end

function onDrop(color)
    self.setRotationSmooth(getCorrectRotation(), false, true)
end

function onLoad()
  self.setVar("noencode", true)
  -- ---------- Side drop-zone button ----------
  self.createButton({
      label          = "♻",
      click_function = "linkToDeckBottom",
      function_owner = Global,
      position       = {3, -0.35, 0},
      rotation       = {0, 0, 0},
      width          = 1400,
      height         = 1200,
      font_size      = 600,
      color          = {0.44, 0.66, 0.77, 1},
      font_color     = {0, 0, 0, 1},
      tooltip        = "Drop cards here to send to bottom",
  })
  Wait.frames(function() buildQuickActionUI() end, 10)
end

local function findById(node, wantId)
  if type(node) ~= "table" then return nil end

  local attrs = node.attributes
  if attrs and attrs.id == wantId then
    return node
  end

  local kids = node.children
  if kids then
    for _, child in ipairs(kids) do
      local found = findById(child, wantId)
      if found then return found end
    end
  end

  return nil
end

function buildQuickActionUI()
  local buttons = Global.getVar("QUICK_ACTION_BUTTONS")
  if type(buttons) ~= "table" then return end

  local alternatingColors = {
    "#88B8E8|#A8D8FF|#5088C8|#E8F8FF",
    "#70A8C4|#90C8E4|#4088A4|#D8F0FF",
  }
  local colorIndex = 1

  local buttonChildren = {}
  for _, entry in ipairs(buttons) do
    local fn = entry.fn or entry.function_name
    local label = entry.label or entry.text
    if fn and label then
      if not tostring(fn):match("^Global/") then
        fn = "Global/" .. tostring(fn)
      end

      table.insert(buttonChildren, {
        tag = "Button",
        attributes = {
          colors = alternatingColors[colorIndex],
          fontStyle = "Bold",
          fontSize = "50",
          onClick = fn,
        },
        value = tostring(label),
      })

      colorIndex = 3 - colorIndex
    end
  end

  local xml = self.UI.getXmlTable()
  local grid = findById(xml[1], "quick_action_grid")
  if not grid then
    print("[QuickActions] Could not find GridLayout id=quick_action_grid")
    return
  end

  grid.children = buttonChildren
  self.UI.setXmlTable(xml)
end
