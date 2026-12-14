-- ============================================
-- Replay Widget Object Script (Global-State)
-- ============================================

TEXTURE_OFF     = "https://steamusercontent-a.akamaihd.net/ugc/10463570369830300439/4CD763A3EA0564678271287A8AD2D55ABA08C0FD/"
TEXTURE_QUIET   = "https://steamusercontent-a.akamaihd.net/ugc/17401227207577344761/454F3CDA6693C3D5934BA481059330F65BC6E1EB/"
TEXTURE_ATTRACT = "https://steamusercontent-a.akamaihd.net/ugc/13394472204119261288/D5EF71ED3AA165AE9A33442884E0334B7C1A6BD9/"

BUTTON_HEIGHT = 0.1
BUTTON_WIDTH  = 1600
BUTTON_FONT   = 180

-- ============================================
-- Remote Callable State Refresh
-- ============================================

function refreshReplayState()
   updateVisual()
   rebuildButtons()
end

-- ============================================
-- Finalize Button
-- ============================================

function onFinalizePressed(_, playerColor)
   local replay_state = Global.call("GetReplayState")
   if replay_state ~= 2 then return end

   Global.call("Replay_FinalizeFromWidget", { player = playerColor })
end

function onObjectRandomize(object, player_color)
  if self == object then
    local replay_state = Global.call("GetReplayState")
    if replay_state == 1 then return end
    Global.call("Replay_FinalizeFromWidget", { player = playerColor })
  end
end

-- ============================================
-- Visual Update
-- ============================================

function updateVisual()
   local replay_state = Global.call("GetReplayState")

   if replay_state == nil then return end

   local texture = TEXTURE_QUIET
   if replay_state == 0 then
       texture = TEXTURE_OFF
   elseif replay_state == 1 then
       texture = TEXTURE_QUIET
   elseif replay_state == 2 then
       texture = TEXTURE_ATTRACT
   end

   local data = self.getCustomObject()
   if not data then return end

   if data.diffuse == texture then return end
   data.diffuse = texture
   self.setCustomObject(data)
   self.reload()
end

-- ============================================
-- Buttons
-- ============================================

function rebuildButtons()
   self.clearButtons()

   local replay_state = Global.call("GetReplayState")

   if replay_state == 2 then
     createDualButton("Finalize Replay", "onFinalizePressed")
   elseif replay_state == 1 then

   elseif replay_state == 0 then

   end
end

function createDualButton(label, func)
   self.createButton({
       label = label,
       click_function = func,
       function_owner = self,
       position = {0, BUTTON_HEIGHT, 0.75},
       rotation = {0, 0, 0},
       width = BUTTON_WIDTH,
       height = 250,
       font_size = BUTTON_FONT,
       color = {.5,.5,.5,1},
       font_color = {0,0,0}
   })

   self.createButton({
       label = label,
       click_function = func,
       function_owner = self,
       position = {0, BUTTON_HEIGHT, -0.75},
       rotation = {0, 180, 0},
       width = BUTTON_WIDTH,
       height = 250,
       font_size = BUTTON_FONT,
       color = {.5,.5,.5,1},
       font_color = {0,0,0}
   })
end

-- ============================================
-- On Load
-- ============================================

function onLoad()
   Global.setVar('GA_DGCrystalRecorder', self)
end