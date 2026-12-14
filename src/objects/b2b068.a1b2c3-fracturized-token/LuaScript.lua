status_token_modes = {
    ["Distant"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820640969320/08BE4A7BC815629A2294C337269304080D94DAAD/",
    ["Imbued"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820640969389/F806E20BA9BEB8E94D869C7B8C0F004C32594084/",
    ["Fostered"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820640969343/A2105FB70AA2AE099789C824E4DC13BEE21EC14C/",
    ["Fracturized"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820640969364/818FB12F374D724422073CBB864BBAAC954B42C7/",
    ["Suppressed"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820640969442/560B4B92B582727E0A0064A84C23A123F4CE137F/",
   ["Stealth"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820640969434/5DD5FDC75748DCF281A0F590D6EC3862D96EBD49/",
    ["Ephemeral"] = "https://steamusercontent-a.akamaihd.net/ugc/15824654990132080817/CF963363B41203D879F35B356F880A08CE75CE76/",
 ["Used Up"] = "https://steamusercontent-a.akamaihd.net/ugc/17975767217581539314/D69225E9179BCC849AD50BE162287EEB0A777DCD/",
 ["Omen"] = "https://steamusercontent-a.akamaihd.net/ugc/14862974098382534191/8DCE9B71D6638B957B6ED95784B970D7FE24DE5B/",
    ["Taunt"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820640969452/5D20E1515D5DAB548A6C6C8F31BE1947419B5984/",
      ["Frenzy"] = "https://steamusercontent-a.akamaihd.net/ugc/9987268309179907279/526D447EC9740A20613A2FD161576EF814D6BE41/",
 ["Distortion"] = "https://steamusercontent-a.akamaihd.net/ugc/10101640314176795470/7C85EA7546724E156A54AD9C4F93ED2E4BD1D0CF/",
 ["Dontwake"] = "https://steamusercontent-a.akamaihd.net/ugc/10182263191515917231/E0265689FBBE761D0EF3C3CB5242452A309310D3/",
 ["Immortality"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820640969400/72C870072D50344D76D326AF2EBCABB59D62DA2A/",
      ["True Sight"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820640969461/EAAC11EC772919F8AC026EA85B26B184A53A2D5C/",
    ["Spellshroud"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820640969411/E877AF2C163AA2E297920E5453189F66C511838F/",
    ["Brewed"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820640969279/9B00C1EE1A8A172D5D86E74CF3F3758B33FB5710/",
}

status_token_modes_by_number = {}
status_token_numbers_by_mode = {}
num_token_types = 0

current_mode = "Fracturized"
current_mode_number = 4

function findKeyByValue(table, value)
    for key, val in pairs(table) do
        if val == value then
            return key
        end
    end
    return nil
end

function onLoad()
  status_token_modes_by_number = {}
  status_token_numbers_by_mode = {}
  num_token_types = 0
  for mode, _ in pairs(status_token_modes) do
    self.addContextMenuItem(
      "Switch to " .. mode,
      function(player_color, position, object)
        setTokenImage(mode, player_color)
      end)
    num_token_types = num_token_types + 1
    status_token_modes_by_number[num_token_types] = mode
    status_token_numbers_by_mode[mode] = num_token_types
  end

  self.addTag("StatusToken")
end

function setTokenImage(mode, player_color)
    local custom = self.getCustomObject()
    custom.face = status_token_modes[mode]
    self.setCustomObject(custom)
    self.setName(mode .. " Token")
    current_mode = mode
    current_mode_number = status_token_numbers_by_mode[mode]
    Global.call("onMarkerSetIdentityRemote", {marker=self, player_color=player_color})
end

function onNumberTyped(player_color, number)
  if number == 0 then
    number = (current_mode_number % num_token_types) + 1
  end
  setTokenImage(status_token_modes_by_number[number], player_color)
  return true
end

function getCorrectRotation()
  local sideOfTable = self.getPosition().z > 0
  return sideOfTable and {0,0,0} or {0,180,0}
end

function onDrop(color)
    self.setRotationSmooth(getCorrectRotation(), false, true)
end

function onRotate(spin, flip, player_color, old_spin, old_flip)
  local tokenPos = self.getPosition()

  local closest, bestDist = nil, 2.0  -- only within 1 unit
  for _, obj in ipairs(getAllObjects()) do
    if obj.tag == "Card" and not obj.hasTag("StatusToken") then
      local d = (obj.getPosition() - tokenPos):magnitude()
      if d < bestDist then
        closest, bestDist = obj, d
      end
    end
  end

  if closest then
    local r = closest.getRotation()
    local sideOfTable = self.getPosition().z > 0
    if sideOfTable then
      r.y = (r.y + spin) % 360
    else
      r.y = (r.y - spin) % 360
    end
    closest.setRotationSmooth(r, false, true)
  end

  Wait.time(function()
    self.setRotationSmooth(getCorrectRotation(), false, true)
  end, 0.1)
end