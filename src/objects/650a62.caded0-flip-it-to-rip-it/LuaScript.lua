PACK_MODES = {
  CBL = {
    menu_name = "CBL",
    collation_name = "CBL_9_CARD",
    -- Placeholder: PTM pack art until CBL booster pack art is added to boosterpacks/ and uploaded to Steam UGC
    art_url = "https://steamusercontent-a.akamaihd.net/ugc/12077178895808964041/AD104E8BD1C5BD81D9159A08D0739842382C3C4B/",
  },
  PRD = {
    menu_name = "PRD",
    collation_name = "PRD_12_CARD",
    -- Placeholder: PTM pack art until PRD booster pack art is added to boosterpacks/ and uploaded to Steam UGC
    art_url = "https://steamusercontent-a.akamaihd.net/ugc/12077178895808964041/AD104E8BD1C5BD81D9159A08D0739842382C3C4B/",
  },
  PTM = {
    menu_name = "PTM",
    collation_name = "PHANTOM_MONARCHS_8_CARD",
    art_url = "https://steamusercontent-a.akamaihd.net/ugc/12077178895808964041/AD104E8BD1C5BD81D9159A08D0739842382C3C4B/",
  },
  HVN = {
    menu_name = "HVN",
    collation_name = "HVN_8_CARD",
    art_url = "https://steamusercontent-a.akamaihd.net/ugc/12109684205242165739/6CFCD4EFA56B6B3A2EA955D7FA92A36F28F02193/",
  },
  MRC1E = {
    menu_name = "MRC 1st",
    collation_name = "MRC_1E_8_CARD",
    art_url = "https://steamusercontent-a.akamaihd.net/ugc/9270492886960664720/AD9AA05AC06F48F1A6021C32BC96F01417620F74/",
  },
  MRCALT = {
    menu_name = "MRC Alter",
    collation_name = "MRC_ALTER_8_CARD",
    art_url = "https://steamusercontent-a.akamaihd.net/ugc/10875168752116541109/4FB2C42B6718E7B1BDB62EF0573CDD67259749A9/",
  },
  DTR = {
    menu_name = "DTR",
    collation_name = "DTR_12_CARD",
    art_url = "https://steamusercontent-a.akamaihd.net/ugc/11287240834881474077/A43D113604FF13B41EF06865AA6F541BB93AE16E/",
  },
  AMB1E = {
    menu_name = "AMB 1st",
    collation_name = "AMB_1E_8_CARD",
    art_url = "https://steamusercontent-a.akamaihd.net/ugc/16978463883688679776/3F2C4497E1867254FEA025061D0571BDE16F2935/",
  },
  AMBALT = {
    menu_name = "AMB Alter",
    collation_name = "AMB_ALTER_8_CARD",
    art_url = "https://steamusercontent-a.akamaihd.net/ugc/17205819556284191577/95438A59A04C853C38D8DDA337C5B5A9BCB9694A/",
  },
  ALC = {
    menu_name = "ALC",
    collation_name = "ALC_12_CARD",
    art_url = "https://steamusercontent-a.akamaihd.net/ugc/13625683264541236574/AB6087B1D9BB3C100419A66BBEC6903002DC8CD2/",
  },
  ALCALT = {
    menu_name = "ALC Alter",
    collation_name = "ALC_ALTER_12_CARD",
    art_url = "https://steamusercontent-a.akamaihd.net/ugc/10920798022204858953/BC3FAF4182E9AC4975EDD446461C73F9C1764210/",
  },
  FTC = {
    menu_name = "FTC",
    collation_name = "FTC_8_CARD",
    art_url = "https://steamusercontent-a.akamaihd.net/ugc/17649194855928785755/2FF55049B02BADE731A6512DA52048EE3925685A/",
  },
  DOA1E = {
    menu_name = "DOA 1st",
    collation_name = "DOA_1E_12_CARD",
    art_url = "https://steamusercontent-a.akamaihd.net/ugc/12457219457659451998/EE4BB932C33E9E2550B20EDFD3D6F516093285C6/",
  },
  DOAALT = {
    menu_name = "DOA Alter",
    collation_name = "DOA_ALTER_12_CARD",
    art_url = "https://steamusercontent-a.akamaihd.net/ugc/14132125337396486456/7F25950D8D77C46E512A9D19AC21642F371E9044/",
  },
  AMBDP = {
    menu_name = "AMBDP",
    collation_name = "AMBDP_DRAFT_15_CARD",
    art_url = "https://steamusercontent-a.akamaihd.net/ugc/15721760753471789779/3A289D5676164D64F8251C5D479974024ACFA3DC/",
  },
}

PACK_MODE_ORDER = { "CBL", "PRD", "PTM", "HVN", "MRC1E", "MRCALT", "DTR", "AMB1E", "AMBALT", "ALC", "ALCALT", "FTC", "DOA1E", "DOAALT", "AMBDP" }
current_mode = "PTM"

local function parseGMNotesSafe(raw)
  if not raw or raw == "" then return {} end
  local ok, parsed = pcall(JSON.decode, raw)
  if ok and type(parsed) == "table" then
    return parsed
  end
  return {}
end

local function getStoredMode()
  local notes = parseGMNotesSafe(self.getGMNotes())
  local mode = notes.booster_mode
  if mode == "ABH" or mode == "ABYSSAL_HEAVEN" then
    mode = "HVN"
  end
  if PACK_MODES[mode] then
    return mode
  end
  return nil
end

local function setStoredMode(mode_key)
  local notes = parseGMNotesSafe(self.getGMNotes())
  notes.booster_mode = mode_key
  self.setGMNotes(JSON.encode(notes))
end

local function setVisualOnly(mode_key)
  local mode = PACK_MODES[mode_key]
  if not mode then return end

  local custom = self.getCustomObject() or {}
  if custom.diffuse then
    custom.diffuse = mode.art_url
  elseif custom.DiffuseURL then
    custom.DiffuseURL = mode.art_url
  end
  self.setCustomObject(custom)
  self.setName("Flip it to Rip it")
end

local function rebuildSelfForMode(mode_key, player_color)
  local mode = PACK_MODES[mode_key]
  if not mode then return end

  local data = self.getData()
  data.Nickname = "Flip it to Rip it"
  data.GMNotes = JSON.encode({ booster_mode = mode_key })
  if type(data.CustomMesh) == "table" then
    data.CustomMesh.DiffuseURL = mode.art_url
  end

  local pos = self.getPosition()
  local rot = self.getRotation()
  local lock = self.getLock()
  local scale = self.getScale()

  spawnObjectData({
    data = data,
    position = pos,
    rotation = rot,
    callback_function = function(new_obj)
      new_obj.setLock(lock)
      new_obj.setScale(scale)
      if player_color then
        broadcastToColor("Booster set to " .. mode.menu_name, player_color, {0.6, 1, 0.6})
      end
    end
  })

  self.destruct()
end

local function applyPackMode(mode_key, player_color, use_rebuild)
  local mode = PACK_MODES[mode_key]
  if not mode then return end

  current_mode = mode_key
  setStoredMode(mode_key)

  if use_rebuild then
    rebuildSelfForMode(mode_key, player_color)
    return
  end

  setVisualOnly(mode_key)
end

function onLoad(saved_data)
  local requested = getStoredMode() or current_mode
  if not PACK_MODES[requested] then
    requested = "PTM"
  end
  current_mode = requested

  for _, mode_key in ipairs(PACK_MODE_ORDER) do
    local mode = PACK_MODES[mode_key]
    self.addContextMenuItem("Set to " .. mode.menu_name, function(player_color)
      applyPackMode(mode_key, player_color, true)
    end)
  end

  applyPackMode(current_mode, nil, false)
end

function onObjectRotate(rotated_object, spin, flip, player_color, old_spin, old_flip)
  if flip ~= old_flip and rotated_object == self then
    local mode = PACK_MODES[current_mode] or PACK_MODES.PTM
    Global.call("RipBoosterPack", {
      player_color = player_color,
      object = self,
      collation_name = mode.collation_name
    })
  end
end
