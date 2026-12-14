--GA_ImportReferences
--By Amphi
pID = "GA_ImportReferences"
version = '1'

function onload()
  self.createButton({
  label="+", click_function='registerModule', function_owner=self,
  position={0,0.2,-0.5}, height=100, width=100, font_size=100,
  rotation={0,0,0},tooltip="Version: "..version
  })
  Wait.condition(registerModule,function() return Global.getVar('Encoder') ~= nil and true or false end)
end
function registerModule()
  enc = Global.getVar('Encoder')
  if enc ~= nil then
		properties = {
		propID = "GA_References",
		name = "Spawn Tokens",
		values = {},
		funcOwner = self,
		tags='tool,face_prop',
		activateFunc ='summonReferences'
		}
    enc.call("APIregisterProperty",properties)

    properties2 = {
		propID = "GA_Gather",
		name = "Gather",
		values = {},
		funcOwner = self,
		tags='tool,face_prop',
		activateFunc ='summonRandomReference'
		}
    enc.call("APIregisterProperty",properties2)
  end
end
function createButtons(t)
end

cachedReferences = {}

local function getVisibleDeckEntry(deck)
  if not deck then return nil end
  local ok, entry = pcall(function()
    return Global.call("util__get_visible_deck_entry", { deck = deck })
  end)
  if not ok then return nil end
  return entry
end


local function subjectCardName(obj)
  if not obj then return nil end
  local ok, name = pcall(function()
    return Global.call("util__subject_card_name", { obj = obj })
  end)
  if not ok then return nil end
  return name
end

local temp_gather_hack_json = {
  { name = "Blightroot",  slug = "blightroot"  },
  { name = "Manaroot",    slug = "manaroot"    },
  { name = "Silvershine", slug = "silvershine" },
  { name = "Fraysia",     slug = "fraysia"     },
  { name = "Razorvine",   slug = "razorvine"   },
  { name = "Springleaf",  slug = "springleaf"  },
}

function summonRandomReference(obj, ply)
  summonReferences(obj,ply,true)
end

function summonReferences(obj, ply, is_random)
    local enc = Global.getVar('Encoder')
    local name = subjectCardName(obj)
    if is_random then
      print ("Spawning Random Reference for " .. name)
    else
      print ("Spawning References for " .. name)
    end
    local ok, slug = pcall(function()
      return Global.call("util__slugify_name", { name = name })
    end)
    if not ok or not slug or slug == "" then
      slug = name:lower():gsub(" ", "-"):gsub("'", ""):gsub(",", "")
    end

    if cachedReferences[slug] != nil then
      summonCachedReferences(obj, ply, slug, is_random)
    elseif enc ~= nil then
        if is_random then
          -- temp hack because index doesn't have all the gather references
          cachedReferences[slug] = temp_gather_hack_json
          summonCachedReferences(obj, ply, slug, is_random)
        else
          local url = "https://api.gatcg.com/cards/" .. slug
          WebRequest.get(url, function(response)
              if response.is_error then
                log(response.error)
              else
                  local jsonData = JSON.decode(response.text)
                  cachedReferences[slug] = jsonData.references
                  summonCachedReferences(obj, ply, slug, is_random)
              end
          end)
        end
    else
        print("Encoder not found.")
    end
    if not is_random then
      local ga_menu = Global.getVar('GA_Menu')
      ga_menu.call("shutMenu", {obj=obj})
    end
end

function tablelength(T)
  local count = 0
  for _ in pairs(T) do count = count + 1 end
  return count
end

function summonCachedReferences(obj, ply, slug, is_random)
  if cachedReferences[slug] then
      reference_count = tablelength(cachedReferences[slug])
      random_roll = math.random(reference_count)
      index=1
      for _, reference in ipairs(cachedReferences[slug]) do
        if is_random == false or index == random_roll then
          summonOneCard(reference.slug, Player[ply], obj)
        end
        index = index + 1
      end
  else
      print("No references found.")
  end
end

cachedCards = {}

function summonOneCard(slug, player, obj)
    local url = "https://grand-archive.tools/card/" .. slug .. "/json"

    if cachedCards[slug] ~= nil then
      summonOneCachedCard(slug, player, obj)
      return
    end

    WebRequest.get(url, function(request)
        if request.is_error then
            log(request.error)
        elseif request.response_code == 204 then
            log("No card was found for URL: " .. url)
        elseif request.response_code == 200 then
            local jsonBlob = '{"cards": {"spawn": [' ..  request.text .. ']}}'

            local cardData = JSON.decode(jsonBlob)

            if not cardData or not cardData.cards then
                log("Invalid JSON.")
            end
            cachedCards[slug] = cardData

            summonOneCachedCard(slug, player, obj)

        else
            log("Unknown issue retrieving card data from: " .. jsonUrl)
        end
    end)
end

function summonOneCachedCard(slug, player, obj)
  local spawner_pos = obj.getPosition()
  local zsign = spawner_pos.z / math.abs( spawner_pos.z )
  local deckObjectData = Global.call("spawnDeckRemote", {
      json  = cachedCards[slug],
      player = player,
      locationOverride = {spawner_pos.x+1,spawner_pos.y+1,spawner_pos.z-(zsign*4)},
      rotationOverride = obj.getRotation()
  })
end