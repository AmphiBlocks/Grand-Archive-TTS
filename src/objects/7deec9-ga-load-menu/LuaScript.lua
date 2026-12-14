
prop_id = "ga-load-menu"
version = "1.0.0"
card_scale = 1.42055011

playerfieldzones = {
    Red    = "e5fb87",
    Blue   = "1236a0",
    Green  = "5fd0e9",
    Purple = "936992"
}

local encoder
do
	local mt = {
		__index = function(self, index)
			return function(args) return rawget(self, "object").call("API" .. index, args) end
		end
	}

	encoder = function()
		local object = Global.getVar("Encoder")
		return object ~= nil and setmetatable({ object = object }, mt) or nil
	end
end

local function register_module()
	local enc = encoder()
	if enc == nil then return end

	if tonumber(enc.object.getVar("version"):match("%d+%.%d+")) < 4.4 then
		broadcastToAll("encoder version must be >=4.4", { 1, 0, 0, 1 })
		error("bad encoder version")
	end

	enc.registerProperty {
		propID = prop_id,
		name = "Card Menu",
		values = { "ga_cards_loaded"},
		tags = "basic,counter",
		visible = false,
		visible_in_hand = 0,

		funcOwner = self,
		activateFunc = "",
	}

	enc.registerValue {
		valueID = "ga_cards_loaded",
		validType = "nil",
		desc = "",
		default = {},
	}

end

buffZoneGuid = "2fad01"

function isObjectInBuffZone(obj)
		local isInBuffZone = false
		local isInChampionZone = false
    if not obj then return false end
    for _, z in ipairs(obj.getZones()) do
			for _, fieldZone in pairs(playerfieldzones) do
        if z.guid == fieldZone then
            isInBuffZone = true
        end
				if z.getName() == "MaterialDeckZone" then
					isInMaterialDeckZone = true
				end
			end
    end
    return isInBuffZone and not isInChampionZone
end

local function init_card(card)
	if card.tag ~= "Card" then return end
	if card.getVar('noencode') ~= nil and card.getVar('noencode') == true then return end

	local enc = encoder()
	if enc == nil then return end

	if not enc.objectExists { obj = card } then enc.encodeObject { obj = card } end

	if not enc.propertyExists { propID = prop_id } then return end

	if not enc.objIsPropEnabled { obj = card, propID = prop_id } then
		enc.objEnableProp { obj = card, propID = prop_id }
		enc.rebuildButtons { obj = card }
	end
end

local function equipped_offset(i)
	local col = math.floor(i / 2)
	local row = i % 2
	return Vector(-1.85 - 1.35 * col, 0.07 + row * (-0.05 / 2), -0.55 + row * (2.1 / 2))
end

local function parse_gm_notes(card)
	if not card then return {} end
	local ok, data = pcall(function()
		return Global.call("util__parse_gm_notes", { card = card })
	end)
	if not ok or type(data) ~= "table" then return {} end
	return data
end

local function getVisibleDeckEntry(deck)
	if not deck then return nil end
	local ok, entry = pcall(function()
		return Global.call("util__get_visible_deck_entry", { deck = deck })
	end)
	if not ok then return nil end
	return entry
end

local function getLookupName(card)
	if not card then return "" end
	local ok, name = pcall(function()
		return Global.call("util__subject_card_name", { obj = card })
	end)
	if ok and type(name) == "string" and name ~= "" then
		return name
	end
	return (card.getName and card.getName()) or ""
end

local function getCardEntry(card)
	if not card then return nil end

	local notes = parse_gm_notes(card)
	local hasTypes = type(notes.types) == "table" and #notes.types > 0
	local hasSubtypes = type(notes.subtypes) == "table" and #notes.subtypes > 0

	if hasTypes or hasSubtypes then
		return notes
	end

	local lib = Global.getVar("GA_EffectLibrary")
	if not lib then return notes end

	local name = getLookupName(card)
	if name == "" then return notes end
	local frontName = name:match("^(.-)%s*/") or name
	local slug = nil
	local okSlug, utilSlug = pcall(function()
		return Global.call("util__slugify_name", { name = frontName })
	end)
	if okSlug and type(utilSlug) == "string" and utilSlug ~= "" then
		slug = utilSlug
	else
		slug = frontName:lower():gsub("[^%w%s-]", ""):gsub("%s+", "-"):gsub("%-+", "-")
	end
	local ok, entry = pcall(lib.call, "getEntry", { slug = slug, orientation = "front" })
	if ok and type(entry) == "table" then
		for k, v in pairs(entry) do
			if notes[k] == nil then notes[k] = v end
		end
	end
	return notes
end

local function tableHasCI(list, needle)
	if type(list) ~= "table" or not needle then return false end
	local up = tostring(needle):upper()
	for _, v in ipairs(list) do
		if tostring(v):upper() == up then
			return true
		end
	end
	return false
end

local function hasSubtype(card, subtype)
	local entry = getCardEntry(card)
	return entry and tableHasCI(entry.subtypes, subtype) or false
end

local function hasType(card, cardType)
	local entry = getCardEntry(card)
	return entry and tableHasCI(entry.types, cardType) or false
end

local function isCurseCard(card)
	return hasSubtype(card, "CURSE")
end

local function isChampionTypedTarget(card)
	return hasType(card, "CHAMPION")
end

local function isNonTokenWithReserveCost(card)
	local entry = getCardEntry(card)
	if not entry then return false end

	if tableHasCI(entry.types, "TOKEN") then
		return false
	end

	local reserve = entry["reserve-cost"] or entry.reserve_cost or entry.reserveCost
	if type(reserve) == "number" then
		return reserve > 0
	end
	if type(reserve) == "string" then
		local n = tonumber(reserve)
		return n ~= nil and n > 0
	end

	-- Main-deck non-token cards are reserve-cost cards in this mod's metadata model.
	return (entry["home-deck"] or ""):lower() == "main"
end

local function isServilePossessions(card)
	local n = ((card and card.getName and card.getName()) or ""):lower()
	return n == "servile possessions"
end

local function getLoadModeForTarget(targetCard)
	if isServilePossessions(targetCard) then
		return "ala_carte"
	end
	if isChampionTypedTarget(targetCard) then
		return "ala_carte"
	end
	return "ammo"
end

local function canLoadCardOnto(sourceCard, targetCard)
	if not sourceCard or not targetCard then return false end

	if hasSubtype(sourceCard, "BULLET") and hasSubtype(targetCard, "GUN") then
		return true
	end
	if hasSubtype(sourceCard, "ARROW") and hasSubtype(targetCard, "BOW") then
		return true
	end
	if hasSubtype(sourceCard, "AETHERCHARGE") and hasSubtype(targetCard, "AETHERWING") then
		return true
	end
	if isServilePossessions(targetCard) and isNonTokenWithReserveCost(sourceCard) then
		return true
	end
	if isCurseCard(sourceCard) and isChampionTypedTarget(targetCard) then
		return true
	end

	return false
end

local MAX_ALA_CARTE_SLOTS = 12

local function normalizeLoadSlots(data)
	data.ga_cards_loaded = data.ga_cards_loaded or {}
	local raw = data.ga_cards_loaded

	-- New format: { slot_count = n, slots = { [1] = guid_or_false, ... } }
	if type(raw.slot_count) == "number" and type(raw.slots) == "table" then
		return raw
	end

	-- Legacy format migration: plain guid array.
	local migrated = { slot_count = 0, slots = {} }
	if type(raw) == "table" then
		for i, guid in ipairs(raw) do
			migrated.slot_count = i
			migrated.slots[i] = guid
		end
	end
	data.ga_cards_loaded = migrated
	return migrated
end

local function getSlotGuid(slotData, slot)
	if not slotData or type(slotData.slots) ~= "table" then return nil end
	local v = slotData.slots[slot]
	return (type(v) == "string" and v ~= "") and v or nil
end

local function findFirstEmptySlot(slotData)
	local limit = math.max(slotData.slot_count or 0, 0)
	for i = 1, limit do
		if not getSlotGuid(slotData, i) then
			return i
		end
	end
	return limit + 1
end

local function guidToAttachmentIndex(host)
	local map = {}
	for i, attached in ipairs(host.getAttachments() or {}) do
		local guid = nil
		if attached and type(attached.getGUID) == "function" then
			guid = attached.getGUID()
		elseif type(attached) == "table" then
			guid = attached.guid
		end
		if type(guid) == "string" and guid ~= "" then
			map[guid] = i
		end
	end
	return map
end

local function addAlaCarteUnloadButtons(hostCard, loadedCount)
	local enc = encoder()
	if not enc then return end
	local data = enc.objGetPropData { obj = hostCard, propID = prop_id } or {}
	local slotData = normalizeLoadSlots(data)
	local rowDeltaZ = equipped_offset(1).z - equipped_offset(0).z
	local count = math.min(slotData.slot_count or 0, MAX_ALA_CARTE_SLOTS)
	for i = 1, count do
		local guid = getSlotGuid(slotData, i)
		if guid then
		local cardObj = getObjectFromGUID(guid)
		local cardName = (cardObj and cardObj.getName and cardObj.getName()) or "Card"
		local slotPos = nil
		if (i % 2) == 1 then
			slotPos = equipped_offset(i) -- odd slots use prior even-slot anchor
		else
			slotPos = equipped_offset(i - 1) -- even slots keep column anchor
			slotPos = Vector(slotPos.x, slotPos.y, slotPos.z + rowDeltaZ)
		end
		hostCard.createButton({
			label = "X",
			position = {-(slotPos.x + 0.55), 0.30, slotPos.z - 0.45},
			scale = {0.40, 0.40, 0.40},
			width = 320,
			height = 320,
			color = {0.15, 0.15, 0.15, 1},
			font_color = {1, 1, 1, 1},
			font_size = 240,
			tooltip = "Unload " .. cardName,
			click_function = "unequip_slot_" .. tostring(i),
			function_owner = self,
		})
		end
	end
end

function findEquipTargets(gearObj)
    if not gearObj or gearObj.tag ~= "Card" then return {} end
    local sourceIsCurse = isCurseCard(gearObj)

    local hits = Physics.cast({
        origin       = gearObj.getPosition() + Vector(0, 0.2, 0),
        direction    = {0, -1, 0},
        max_distance = 1.5,
        type         = 3, -- box
        size         = {2.5 * card_scale, 0.2, 3 * card_scale},
        debug        = false,
    })

    local candidates = {}

    for _, hit in ipairs(hits) do
        local hitObj = hit.hit_object
        if hitObj
            and hitObj ~= gearObj
            and (hitObj.tag == "Card" or (hitObj.tag == "Deck" and sourceIsCurse))
            and not (hitObj.tag == "Card" and hitObj.is_face_down)
            and not (hitObj.tag == "Deck" and hitObj.getRotation().z > 90 and hitObj.getRotation().z < 270)
						and hitObj.getPosition().y < gearObj.getPosition().y
						and canLoadCardOnto(gearObj, hitObj)
        then
            table.insert(candidates, hitObj)
        end
    end

    table.sort(candidates, function(a, b)
        local pa, pb = a.getPosition(), b.getPosition()
        if math.abs(pa.x - pb.x) > 0.01 then
            return pa.x < pb.x
        end
        return pa.z > pb.z
    end)

    return candidates
end


function refreshButtons(obj)
	if (obj.tag ~= "Card" and obj.tag ~= "Deck") or obj.getName() == "Reset-Flourish" then return end
	local enc = encoder()
	if enc == nil then return end
	local flip = enc.getFlip { obj = obj } or 1
	if flip == -1 then return end

  if not isObjectInBuffZone(obj) then return end

	local mode = getLoadModeForTarget(obj)
	local attachments = obj.getAttachments() or {}
	local loaded_count = #attachments
	local showUnequipAll = loaded_count > 0 and (mode == "ammo" or isChampionTypedTarget(obj))
	if showUnequipAll then
		obj.createButton {
			label = "X",
			position = {1.35, 0.3, -1.4},
			scale = {0.45, 0.45, 0.45},
			width = 550,
			height = 550,
			color = {0.15, 0.15, 0.15, 1},
			font_color = {1, 1, 1, 1},
			font_size = 420,

			tooltip = "unequip all",

			click_function = 'unequip_all',
			function_owner = self,
		}
	end
	if loaded_count > 0 and mode == "ala_carte" then
		addAlaCarteUnloadButtons(obj, loaded_count)
	end

  if #findEquipTargets(obj) > 0 then
		obj.createButton({
				function_owner = self,
				label = "LOAD",  -- Spawn symbol
				position = {0.8, 0.3, -0.5},
				scale = {0.5, 0.5, 0.5},
				width = 800,
				height = 400,
				color = {0, 0, 0, 1},
				font_color = {0, 215, 250, 1},
				font_size = 300,
				tooltip = "Equip",
				click_function = "equip_to_overlapped_card"
		})
	end

end

function equip_to_overlapped_card(obj, player_color, alt_click)
    if not obj or obj.tag ~= "Card" then return end

    local enc = encoder()
    if not enc then return end

    local candidates = findEquipTargets(obj)
    if #candidates == 0 then
        broadcastToColor("No valid card to equip to.", player_color, {1, 0.4, 0.4})
        return
    end

    local target = candidates[1]

    -- Ensure encoder data exists
    if not enc.objectExists { obj = target } then
        enc.encodeObject { obj = target }
    end
    if not enc.objIsPropEnabled { obj = target, propID = prop_id } then
        enc.objEnableProp { obj = target, propID = prop_id }
    end

    local data = enc.objGetPropData { obj = target, propID = prop_id }
    local mode = getLoadModeForTarget(target)
    local slot = nil
    if mode == "ala_carte" then
      local slotData = normalizeLoadSlots(data)
      slot = findFirstEmptySlot(slotData)
      if slot > MAX_ALA_CARTE_SLOTS then
          broadcastToColor("No load slots available.", player_color, {1, 0.4, 0.4})
          return
      end
      obj.setPosition(target.positionToWorld(equipped_offset(slot - 1)))
      slotData.slot_count = math.max(slotData.slot_count or 0, slot)
      slotData.slots[slot] = obj.getGUID()
    else
      local offsetIndex = #(target.getAttachments() or {})
      obj.setPosition(target.positionToWorld(equipped_offset(offsetIndex)))
      data.ga_cards_loaded = data.ga_cards_loaded or {}
      table.insert(data.ga_cards_loaded, obj.getGUID())
    end

    obj.setRotation(target.getRotation(), false, false)
    obj.setScale({card_scale / 1.618, card_scale / 1.618, card_scale / 1.618})
    obj.locked = true
    target.addAttachment(obj)

    enc.objSetPropData { obj = target, propID = prop_id, data = data }
    enc.rebuildButtons { obj = target }

    Global.call("onLoadCardRemote", {
        unit_object = target,
        gear_object = obj,
        player_color = player_color,
    })

    local targetName = getLookupName(target)
    if targetName == "" then
      targetName = (target.getName and target.getName()) or "card"
    end

    broadcastToColor(
        "Equipped to " .. targetName,
        player_color,
        {0.6, 0.9, 1}
    )
end

function unequip_all(obj, ply)
	if type(obj) == "table" then
		local args = obj
		obj = args.host or args.obj or args.unit_object
		ply = args.player_color or args.ply or ply
	end
	if not obj then return end
	local enc = encoder()
	if enc == nil then return end

	local attachments = obj.getAttachments() or {}
	if #attachments == 0 then return end

	for i = #attachments, 1, -1 do
	    local new = obj.removeAttachment(i - 1)
			local unequip_offset = Vector(-1.6+ i*-0.45, 0.1 + i*0.6, -1 + i* 0.55)
			new.setPositionSmooth(obj.positionToWorld(unequip_offset), false, true)
	    new.setScale({ card_scale, 1, card_scale })
			new.setRotation( obj.getRotation() )
			new.setVelocity({0,0,0})
			new.setAngularVelocity({0,0,0})
			new.locked = false

			if ply then
				Global.call("onUnloadCardRemote", {
					unit_object = obj,
					gear_object = new,
					player_color = ply,
				})
			end

	end

	enc.objSetPropData { obj = obj, propID = prop_id, data = { ga_cards_loaded={} } }
	enc.rebuildButtons { obj = obj }
end

local function unequip_single_from_host_slot(host, slot, player_color)
	local enc = encoder()
	if enc == nil or not host or (host.tag ~= "Card" and host.tag ~= "Deck") then return end

	local mode = getLoadModeForTarget(host)
	if mode ~= "ala_carte" then return end

	local data = enc.objGetPropData { obj = host, propID = prop_id } or {}
	local slotData = normalizeLoadSlots(data)
	local guid = getSlotGuid(slotData, slot)
	if not guid then return end

	local attIndex = guidToAttachmentIndex(host)[guid]
	if not attIndex then
		slotData.slots[slot] = false
		enc.objSetPropData { obj = host, propID = prop_id, data = data }
		enc.rebuildButtons { obj = host }
		return
	end

	local released = host.removeAttachment(attIndex - 1)
	if not released then return end

	local pop = Vector(-1.2 + slot * -0.5, 0.2 + slot * 0.35, -0.8 + slot * 0.25)
	released.setPositionSmooth(host.positionToWorld(pop), false, true)
	released.setScale({ card_scale, 1, card_scale })
	released.setRotation(host.getRotation())
	released.setVelocity({0,0,0})
	released.setAngularVelocity({0,0,0})
	released.locked = false

	slotData.slots[slot] = false
	enc.objSetPropData { obj = host, propID = prop_id, data = data }
	enc.rebuildButtons { obj = host }

	Global.call("onUnloadCardRemote", {
		unit_object = host,
		gear_object = released,
		player_color = player_color,
	})
end

for i = 1, MAX_ALA_CARTE_SLOTS do
	_G["unequip_slot_" .. tostring(i)] = function(host, player_color, alt_click)
		unequip_single_from_host_slot(host, i, player_color)
	end
end


local function isHandZone(zone)
		return zone.tag=="Hand"
end


local function cleanupCardLeavingPlay(card)
    if not card or card.tag ~= "Card" or card.getName() == "Reset-Flourish" then return end


    local enc = encoder()
    if not enc then return end
    if not enc.objectExists { obj = card } then return end
    if not enc.objIsPropEnabled { obj = card, propID = prop_id } then return end

    local data = enc.objGetPropData { obj = card, propID = prop_id } or {}

    enc.objSetPropData {
        obj = card,
        propID = prop_id,
        data = data
    }

		unequip_all(card, nil)

    card.UI.setXml("") -- clear UI overlay
    enc.rebuildButtons { obj = card }
end

local destroyedGuids = {}

function onObjectDestroy(obj)
  if obj then
    destroyedGuids[obj.guid] = true
  end
end

function onObjectLeaveZone(zone, obj)
  if not obj or obj.tag ~= "Card" then return end
	for _, fieldZone in pairs(playerfieldzones) do
		if zone.guid == fieldZone then
			Wait.frames(function()
				if not destroyedGuids[obj.guid] then
					cleanupCardLeavingPlay(obj)
				end
				destroyedGuids[obj.guid] = nil
			end, 1)
		end
	end
end

function getCardUnderPointer(player_color)
    local player = Player[player_color]
    if not player then return nil end

    local pointerPos = player.getPointerPosition()
    if not pointerPos then return nil end

    -- Cast downward from slightly above the pointer
    local hits = Physics.cast({
        origin       = pointerPos + Vector(0, 2, 0),
        direction    = {0, -1, 0},
        max_distance = 5,
        type         = 3, -- box cast (more forgiving than ray)
        size         = {1.2, 0.2, 1.7}, -- roughly card-sized
        debug        = false,
    })

    for _, hit in ipairs(hits) do
        local obj = hit.hit_object
        if obj and obj.tag == "Card" then
            return obj
        end
    end

    return nil
end

function onScriptingButtonDown(index, player_color)
    if index ~= 8 then return end
    local card = getCardUnderPointer(player_color)
    if not card then
        broadcastToColor("No card under cursor.", player_color, {1,0.4,0.4})
        return
    end
    equip_to_overlapped_card(card, player_color, false)
end

function onObjectEnterZone(zone, obj)
    if not obj or obj.tag ~= "Card" then return end
    if not isHandZone(zone) then return end

  	cleanupCardLeavingPlay(obj)
end

function onload()
	self.addContextMenuItem("Register Module", register_module)
	Wait.condition(register_module, function() return Global.getVar("Encoder") ~= nil end, 30)

end

function createButtons(params)
	refreshButtons(params.obj)
end

function onObjectPickUp(player_color, picked_up_object)
	cleanupCardLeavingPlay(obj)
end

function onObjectDropped(ply, obj)
	init_card(obj)
end