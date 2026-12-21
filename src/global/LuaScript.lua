-- =====================================================================
-- GA Global Script
-- Organization pass (phase 1): sectioned for navigation, behavior intact.
--
-- Section map:
-- 1) Core constants + utility primitives
-- 2) ReplayNet transport/state
-- 3) Global lifecycle + UI/setup helpers
-- 4) Deck import/spawn and replay bridges
-- 5) Memory/banish mechanics
-- 6) Deck/zone lookup + container transitions + snapshots/reset
-- 7) TTS event handlers and replay event taps
-- 8) Chat/spawn/tutor/booster command flows
-- =====================================================================

-- Constants
card_scale = 1.42055011
card_back = "https://steamusercontent-a.akamaihd.net/ugc/15838862807663100033/8BE25AF374D66D7C0C571E741BBD9122CB93F88D/"

playmat_overlay_basic = "https://steamusercontent-a.akamaihd.net/ugc/12396055035223148202/0EBF3A2A87EFC5A2B0DB6618A2AACE5431495539/"
playmat_overlay_pantheon = "https://steamusercontent-a.akamaihd.net/ugc/18081886206281091168/C704D3CBAB2BDE395506ECC76EF4FF6EF34A34D9/"

ui_decklist_state = {}
ui_sleeve_state = {}
ui_material_deck_sleeve_state = {}
ui_playmat_image_state = {}

local enableAnalytics = true
local analyticsSessionID = 0
local version = "1.182"
local playformat = "CBLW1" -- needs to be updated when proxia cards are changed, or when spoilers turn to index cards

local analyticsURL = "https://script.google.com/macros/s/AKfycbxoAvWye7SAYJUgT-N2Ybklwzalu8KMJJSwlcHXuB3VWyEu0V-xwiUNOLPADdnScCEU5w/exec"

-- FNV-1a 32-bit hash
function fnv1a_32(str)
    local hash = 0x811c9dc5
    for i = 1, #str do
        hash = bit32.bxor(hash, string.byte(str, i))
        hash = bit32.band(hash * 0x01000193, 0xFFFFFFFF)
    end
    return hash
end

-- Make a clean slug: lowercase, dashes for spaces, strip punctuation (incl. '/').
local function slugify(name)
  local s = (name or ""):lower()
  s = s:gsub("%s+", "-")         -- spaces -> dash
  s = s:gsub("[^%w%-]", "")      -- strip everything that's not [a-z0-9-]
  s = s:gsub("%-+", "-")         -- collapse repeats
  return s
end

function sendAnalytics(eventName, player, extra)
  if version=="dev" then return end
  local sid = player and player.steam_id or ""
  -- anonymize the player's steam id
  local anonID = sid ~= "" and fnv1a_32("cruxisfine" .. sid) or 0
  local payload = {
    mod       = "Grand Archive : Fracturized",
    version   = version,
    event     = eventName,
    timestamp = os.time(),
    session   = analyticsSessionID,
    player    = anonID,
    extra     = extra or {},
  }
  local body    = JSON.encode(payload)
  local headers = { ["Content-Type"] = "application/json" }

  WebRequest.custom(
    analyticsURL,      -- url
    "POST",            -- method
    true,              -- download response body
    body,              -- data to send
    headers,           -- headers
    function(req)      -- callback
      if req.is_error or req.response_code >= 400 then
        print(string.format(
          "Analytics ➜ ERROR %s: %s",
          tostring(req.response_code),
          req.error or req.text
        ))
      end
    end
  )
end

-- ============================================================
-- ReplayNet.lua (client-side replay batching + upload for TTS)
-- ============================================================
-- Design goals:
-- - Batch events in memory, POST them to your Next.js endpoints
-- - First POST includes REPLAY_START and returns { matchId, token }
-- - Subsequent POSTs include { matchId, token }
-- - Finalize endpoint returns a human code (shareable)
-- - Verbose debug prints (since no notebook storage anymore)
--
-- NOTE: Your server endpoints may not exactly match this yet.
--       This client is structured so you can tweak payload/URLs in one place.
-- ============================================================

replay_log_enabled = false

REPLAY_STATE = 1
-- 0 Offline (finalized)
-- 1 Recording
-- 2 Attract

function GetReplayState()
  if replay_log_enabled then
    return REPLAY_STATE
  end
  return nil
end
replay_debug_level = replay_debug_level or 0
-- 0 = off
-- 1 = event confirmation (event types/seq only)
-- 2 = transaction confirmation (HTTP/flush flow)
-- 3 = inspect specific event payloads
replay_debug_event_filter = replay_debug_event_filter or {}
replay_debug_inspect_all_events = replay_debug_inspect_all_events or false

REPLAYNET_HOST_MODE = REPLAYNET_HOST_MODE or "prod" -- "prod" | "local"
REPLAYNET_BASE_URL_OVERRIDE = REPLAYNET_BASE_URL_OVERRIDE or nil
DG_URL = "https://dungeongui.de"

local function getReplayNetBaseUrl()
  if REPLAYNET_BASE_URL_OVERRIDE and REPLAYNET_BASE_URL_OVERRIDE ~= "" then
    return REPLAYNET_BASE_URL_OVERRIDE
  end
  if REPLAYNET_HOST_MODE == "local" then
    return "http://localhost:3001"
  end
  return "https://dungeongui.de"
end

ReplayNet = {
  -- ---- config ----
  baseUrl = getReplayNetBaseUrl(),
  startPath = "/api/replay/start",      -- POST -> { matchId, token }
  eventsPath = "/api/replay/events",    -- POST -> { ok=true }
  finalizePath = "/api/replay/finalize",-- POST -> { code="ABCD-1234" }

  -- ---- batching ----
  seq = 0,
  queue = {},
  flushScheduled = false,
  flushInFlight = false,

  maxBatchSize = 180,     -- client-side flush threshold (keep headroom under server limit)
  serverMaxBatchSize = 200, -- hard API limit enforced by replay events route
  flushDelaySec = 2.0,  -- debounce flush a bit to group bursts

  -- ---- replay identity ----
  matchId = nil,
  token = nil,
  finalized = false,

  -- ---- time ----
  startTime = os.clock(),
}

local function replayDebugAtLeast(level)
  return replay_debug_level >= level
end

local function shouldInspectReplayEvent(eventType)
  if replay_debug_inspect_all_events then return true end
  if type(replay_debug_event_filter) == "string" and replay_debug_event_filter ~= "" then
    return replay_debug_event_filter == eventType
  end
  if type(replay_debug_event_filter) == "table" then
    return replay_debug_event_filter[eventType] == true
  end
  return false
end

local function dbgLevel(level, ...)
  if not replayDebugAtLeast(level) then return end

  local tab = getOrCreateErrorTab()
  local timestamp = os.date("%H:%M:%S")

  local parts = {}
  for i = 1, select("#", ...) do
    parts[i] = tostring(select(i, ...))
  end

  local line = "[" .. timestamp .. "] " .. table.concat(parts, " ")

  if tab.body ~= "" then
    tab.body = tab.body .. "\n" .. line
  else
    tab.body = line
  end

  editNotebookTab(tab)
  print("Debug:", ...)
end

local function dbg(...)
  dbgLevel(2, ...)
end

local function dbgEvent(...)
  dbgLevel(1, ...)
end

local function dbgInspect(...)
  dbgLevel(3, ...)
end


function getOrCreateErrorTab()
  local tabs = getNotebookTabs()

  for _, t in ipairs(tabs) do
    if t.title == "Replay Errors" then
      return t
    end
  end

  local tab = {
    title = "Replay Errors",
    body = "",
    color = "Red"
  }

  addNotebookTab(tab)
  return tab
end

function err(msg)
  local tab = getOrCreateErrorTab()

  local timestamp = os.date("%H:%M:%S")
  local line = "[" .. timestamp .. "] " .. tostring(msg)

  if tab.body ~= "" then
    tab.body = tab.body .. "\n" .. line
  else
    tab.body = line
  end

  editNotebookTab(tab)

  print("ERROR:", msg)
end



local function nowMs()
  return math.floor((os.clock() - ReplayNet.startTime) * 1000)
end

local function urlJoin(base, path)
  if string.sub(base, -1) == "/" then base = string.sub(base, 1, -2) end
  if string.sub(path, 1, 1) ~= "/" then path = "/" .. path end
  return base .. path
end

local function trimSpaces(str)
    if str == nil then
      return ""
    end
    return str:gsub("^%s+", ""):gsub("%s+$", "")
end

local function to_slug(s)
  if not s or s == "" then return "" end
  s = trimSpaces(s:lower())
  s = s:gsub("%s+", "-")
  s = s:gsub("[',]", "")
  s = s:gsub("[^%w%-]+", "-")
  s = s:gsub("%-+", "-")
  s = s:gsub("^%-+", ""):gsub("%-+$", "")
  return s
end

local function randomGUID()
    local chars = '0123456789abcdef'
    local res = {}
    for i=1,6 do
        local rand = math.random(#chars)
        res[#res+1] = chars:sub(rand, rand)
    end
    return table.concat(res)
end

local function split_on_slash(name)
  local left, right = name:match("^(.-)%s*/%s*(.+)$")
  return {left and trimSpaces(left) or trimSpaces(name), right and trimSpaces(right) or nil}
end

-- Pretty-print any Lua value (tables included)
function prettyPrintLua(value, indent)
  indent = indent or 0
  local pad = string.rep("  ", indent)

  if type(value) ~= "table" then
    print(pad .. tostring(value))
    return
  end

  print(pad .. "{")
  for k, v in pairs(value) do
    local key = tostring(k)
    if type(v) == "table" then
      print(pad .. "  " .. key .. " =")
      prettyPrintLua(v, indent + 2)
    else
      print(pad .. "  " .. key .. " = " .. tostring(v))
    end
  end
  print(pad .. "}")
end


local function extractReplayDataFromCard(obj)
  if not obj then return nil end

  local isLiveObject = type(obj.getName) == "function"
  local states
  local curState
  if isLiveObject then
    states = obj.getStates()
    curState = obj.getStateId()
  else
    states = obj.states
    curState = obj.state_id or 1
  end
  local guid = obj.guid

  local function getName()
    if isLiveObject then
      return obj.getName()
    end
    return obj.nickname or obj.name or ""
  end

  local function getGMNotes()
    if isLiveObject then
      return obj.getGMNotes()
    end
    return obj.gm_notes or ""
  end

  local frontState = states and states[1] or nil
  if frontState and curState > 1 and frontState.guid then
    guid = frontState.guid
  end

  local displayName = getName()
  local frontSlug, frontUUID

  if frontState and curState > 1 then
    frontSlug = slugify(split_on_slash(displayName)[1])
    frontUUID = (parseGMNotes(frontState.gm_notes or "") or {}).uuid
  else
    frontSlug = slugify(displayName)
    frontUUID = (parseGMNotes(getGMNotes()) or {}).uuid
  end

  local result = {
    guid = guid,
    slug = frontSlug,
    uuid = frontUUID
  }

  if states and curState > 1 then
    local backNotes = parseGMNotes(getGMNotes()) or {}
    result.back = {
      slug = slugify(split_on_slash(displayName)[2]),
      uuid = backNotes.uuid
    }
  end

  return result
end

local function buildEvent(eventType, playerColor, visibility, data, cards)
  ReplayNet.seq = ReplayNet.seq + 1

  local evt = {
    meta = { seq = ReplayNet.seq, ms = nowMs() },
    type = eventType,
    player = playerColor or "",
    visibility = visibility or "public",
    data = data or {}
  }

  if cards then
    local cardSnapshots = {}

    for key, obj in pairs(cards) do
      local snap = extractReplayDataFromCard(obj, true)
      if snap then
        cardSnapshots[key] = snap
      end
    end

    -- Promote primary card if present
    if cardSnapshots.card then
      evt.card = cardSnapshots.card
      cardSnapshots.card = nil
    end

    -- Nest remaining cards into data
    for key, extrasnap in pairs(cardSnapshots) do
      evt.data[key] = extrasnap
    end
  end

  return evt
end

local function pushEvent(evt)
  table.insert(ReplayNet.queue, evt)
  dbgEvent("enqueue", evt.type, "seq=" .. tostring(evt.meta and evt.meta.seq), "q=" .. tostring(#ReplayNet.queue))
end

local function httpPostJson(url, payloadTable, onOk, onFail)
  local ok, payload = pcall(function()
    return JSON.encode(payloadTable)
  end)

  if not ok then
    err("JSON.encode failed:", payload)
    return
  end

  dbg("----- HTTP POST BEGIN -----")
  dbg("URL:", url)
  dbg("Payload bytes:", #payload)
  dbg("Payload JSON:")
  dbg(payload)

  local headers = { ["Content-Type"] = "application/json" }

  WebRequest.post(url, payload, function(request)
    dbg("----- HTTP RESPONSE -----")

    if request.is_error then
      err("HTTP ERROR:", request.error)
      err("URL:", url)
      err("RAW RESPONSE:", request.text or "<nil>")
      if onFail then onFail(request.error, tonumber(request.response_code) or 0, request.text or "") end
      return
    end

    local code = tonumber(request.response_code) or 0
    local body = request.text or ""

    dbg("Status:", code)
    dbg("Body bytes:", #body)
    dbg("Body raw:")
    dbg(body)

    if code < 200 or code >= 300 then
      err("Non-2xx status:", code)
      err("Body:", body)
      if onFail then onFail("http_" .. tostring(code), code, body) end
      return
    end

    local decoded = nil
    if body ~= "" then
      local ok2, res = pcall(function() return JSON.decode(body) end)
      if ok2 then
        decoded = res
        dbg("Decoded JSON:")
        dbg(JSON.encode(decoded))
      else
        err("JSON.decode failed:", res)
      end
    else
      dbg("Empty body")
    end

    if onOk then onOk(decoded) end
  end, headers)
end


function ReplayNet.clear()
  if not replay_log_enabled then return end
  ReplayNet.seq = 0
  ReplayNet.queue = {}
  ReplayNet.flushScheduled = false
  ReplayNet.flushInFlight = false
  ReplayNet.matchId = nil
  ReplayNet.token = nil
  ReplayNet.finalized = false
  ReplayNet.startTime = os.clock()
  dbg("cleared")
end

function ReplayNet.ensureStarted()
  if not replay_log_enabled then return end
  if ReplayNet.finalized then
    dbg("ensureStarted ignored (finalized)")
    return
  end

  -- If we already have a matchId+token, we're started.
  if ReplayNet.matchId and ReplayNet.token then return end

  -- If queue is empty, seed a REPLAY_START so the first flush always includes it.
  if ReplayNet.seq == 0 then
    pushEvent(buildEvent("REPLAY_START", "Global", "public", {}, {}))
  end
end

local function scheduleFlush()
  if not replay_log_enabled then return end
  if ReplayNet.flushScheduled then return end
  ReplayNet.flushScheduled = true

  Wait.time(function()
    ReplayNet.flushScheduled = false
    ReplayNet.flush()
  end, ReplayNet.flushDelaySec)
end

local function splitBatch(events, chunkSize)
  local chunks = {}
  local n = #events

  if n == 0 then return chunks end
  if chunkSize < 1 then chunkSize = 1 end

  for i = 1, n, chunkSize do
    local chunk = {}
    local last = math.min(i + chunkSize - 1, n)
    for j = i, last do
      chunk[#chunk + 1] = events[j]
    end
    chunks[#chunks + 1] = chunk
  end

  return chunks
end

local function prependEvents(events)
  if #events == 0 then return end
  local newQueue = {}
  for i = 1, #events do newQueue[i] = events[i] end
  for i = 1, #ReplayNet.queue do newQueue[#newQueue + 1] = ReplayNet.queue[i] end
  ReplayNet.queue = newQueue
end

local function flattenChunks(chunks, startIndex)
  local out = {}
  for i = startIndex, #chunks do
    local chunk = chunks[i]
    for j = 1, #chunk do
      out[#out + 1] = chunk[j]
    end
  end
  return out
end

local function isBatchTooLargeResponse(statusCode, body)
  if tonumber(statusCode) ~= 400 then return false end
  local txt = string.lower(tostring(body or ""))
  return txt:find("batch too large", 1, true) ~= nil
end

function ReplayNet.log(eventType, playerColor, visibility, data, cards)
  if not replay_log_enabled then return end
  if not GA_DGCrystalRecorder then return end
  if ReplayNet.finalized then
    dbg("drop event (finalized):", eventType)
    return
  end

  ReplayNet.ensureStarted()

  local evt = buildEvent(eventType, playerColor, visibility, data, cards)
  pushEvent(evt)

  if replayDebugAtLeast(3) and shouldInspectReplayEvent(eventType) then
    local ok, encoded = pcall(function() return JSON.encode(evt) end)
    if ok then
      dbgInspect("event payload", eventType, encoded)
    else
      dbgInspect("event payload", eventType, "<encode failed>")
    end
  end

  if #ReplayNet.queue >= ReplayNet.maxBatchSize then
    ReplayNet.flush()
  else
    scheduleFlush()
  end
end

-- ------------------------------------------------------------
-- Upload protocol:
--   If no matchId/token yet -> POST start with initial batch
--   Else -> POST events with batch + matchId + token
-- ------------------------------------------------------------
function ReplayNet.flush()
  if not replay_log_enabled then return end
  if ReplayNet.flushInFlight then
    dbg("flush skipped (in flight)")
    return
  end

  if ReplayNet.finalized then
    dbg("flush skipped (finalized)")
    return
  end

  if #ReplayNet.queue == 0 then
    return
  end

  ReplayNet.flushInFlight = true

  -- Snapshot and clear queue immediately (so gameplay keeps logging)
  local batch = ReplayNet.queue
  ReplayNet.queue = {}
  local chunks = splitBatch(batch, ReplayNet.serverMaxBatchSize)
  local chunkIndex = 1

  local function finishFlush()
    ReplayNet.flushInFlight = false
    if #ReplayNet.queue > 0 then
      ReplayNet.flush()
    end
  end

  local function splitCurrentChunkAndRetry(statusCode, body)
    if chunkIndex > #chunks then return false end
    if not isBatchTooLargeResponse(statusCode, body) then return false end

    local current = chunks[chunkIndex]
    if not current or #current <= 1 then return false end

    local nextSize = math.max(1, math.floor(#current / 2))
    local splitChunks = splitBatch(current, nextSize)
    table.remove(chunks, chunkIndex)
    for i = #splitChunks, 1, -1 do
      table.insert(chunks, chunkIndex, splitChunks[i])
    end

    dbg("split oversized batch", "old=" .. tostring(#current), "new=" .. tostring(#splitChunks[1]) .. "+" .. tostring(#splitChunks[2]))
    return true
  end

  local function requeueRemainingAndFail(message)
    local remaining = flattenChunks(chunks, chunkIndex)
    prependEvents(remaining)
    ReplayNet.flushInFlight = false
    err(message)
  end

  local sendNextChunk
  sendNextChunk = function()
    if chunkIndex > #chunks then
      finishFlush()
      return
    end

    local chunk = chunks[chunkIndex]

    if not (ReplayNet.matchId and ReplayNet.token) then
      local url = urlJoin(ReplayNet.baseUrl, ReplayNet.startPath)
      local payload = { events = chunk }

      dbg("flush START", "chunk=" .. tostring(chunkIndex) .. "/" .. tostring(#chunks), "size=" .. tostring(#chunk))
      httpPostJson(url, payload,
        function(res)
          if not res then
            requeueRemainingAndFail("start: empty response")
            return
          end

          ReplayNet.matchId = res.matchId or res.id or ReplayNet.matchId
          ReplayNet.token = res.token or res.writeToken or ReplayNet.token

          if not (ReplayNet.matchId and ReplayNet.token) then
            requeueRemainingAndFail("start: missing matchId/token in response")
            dbg("start response keys:", JSON.encode(res))
            return
          end

          dbg("started:", "matchId=" .. tostring(ReplayNet.matchId), "token=" .. tostring(string.sub(ReplayNet.token, 1, 6)) .. "…")
          chunkIndex = chunkIndex + 1
          sendNextChunk()
        end,
        function(failReason, statusCode, body)
          if splitCurrentChunkAndRetry(statusCode, body) then
            sendNextChunk()
            return
          end
          requeueRemainingAndFail("start failed: " .. tostring(failReason))
        end
      )
      return
    end

    local url = urlJoin(ReplayNet.baseUrl, ReplayNet.eventsPath)
    local payload = {
      matchId = ReplayNet.matchId,
      token = ReplayNet.token,
      events = chunk,
    }

    dbg("flush EVENTS", "matchId=" .. tostring(ReplayNet.matchId), "chunk=" .. tostring(chunkIndex) .. "/" .. tostring(#chunks), "size=" .. tostring(#chunk))
    httpPostJson(url, payload,
      function(res)
        if res and res.ok == false then
          requeueRemainingAndFail("events: server ok=false")
          return
        end

        dbg("events uploaded ok", "sent=" .. tostring(#chunk))
        chunkIndex = chunkIndex + 1
        sendNextChunk()
      end,
      function(failReason, statusCode, body)
        if splitCurrentChunkAndRetry(statusCode, body) then
          sendNextChunk()
          return
        end
        requeueRemainingAndFail("events failed: " .. tostring(failReason))
      end
    )
  end

  sendNextChunk()
end

function ReplayNet.startPeriodicFlush()
  if not replay_log_enabled then return end
  local function periodic()
    if replay_log_enabled and not ReplayNet.finalized then
      ReplayNet.flush()
      Wait.time(periodic, 60)
    end
  end

  Wait.time(periodic, 60)
end


-- ------------------------------------------------------------
-- Finalize:
--  - Flush remaining events
--  - POST finalize { matchId, token }
--  - Receive { code } and broadcast it
-- ------------------------------------------------------------
function ReplayNet.finalizeAndGetCode()
  if not replay_log_enabled then return end
  if ReplayNet.finalized then
    dbg("finalize ignored (already finalized)")
    return
  end

  if not replay_log_enabled then
    dbg("finalize ignored (logging disabled)")
    return
  end

  ReplayNet.ensureStarted()

  -- Make best effort to flush first; then finalize after a short delay.
  ReplayNet.flush()

  Wait.time(function()
    if not (ReplayNet.matchId and ReplayNet.token) then
      err("cannot finalize: missing matchId/token")
      return
    end

    local url = urlJoin(ReplayNet.baseUrl, ReplayNet.finalizePath)
    local payload = {
      matchId = ReplayNet.matchId,
      token = ReplayNet.token,
    }

    dbg("FINALIZE", "matchId=" .. tostring(ReplayNet.matchId))

    httpPostJson(url, payload,
      function(res)
        if not res or (not res.Red and not res.Blue) then
          err("finalize: missing codes in response")
          if res then dbg("finalize response:", JSON.encode(res)) end
          return
        end

        ReplayNet.finalized = true
        for _, player_color in ipairs({"Red", "Blue", "Green", "Purple"}) do
          local code = tostring(res[player_color] or "")
          if code ~= "" then
            if Player[player_color].seated then
              broadcastToColor("[Replay] Each player got a code. Put your code in at dungeongui.de to claim and view your replay: " .. code, player_color, {0.9, 0.9, 0.9})
            end
          end
          dbg("finalized, code=", code)
        end
      end,
      function(failReason)
        err("finalize failed:", tostring(failReason))
      end
    )

  end, 0.5)
end

-- ============================================================
-- Example usage:
--   ReplayNet.log("DIE_PLACED_ON_CARD", player_color, {...}, "public")
--   ReplayNet.finalizeAndGetCode()
-- ============================================================


-- =====================================================================
-- Global Lifecycle + Setup/UI Helpers
-- =====================================================================

function onLoad()
  analyticsSessionID = os.time()
  sendAnalytics("load", Player["White"], nil)
  print("Type 'index cardname' to spawn a card with that name.")
  print("Type 'tutor cardname' to tutor a card with that name from your deck.")
  ReplayNet.startPeriodicFlush()
  Wait.time(function() refreshLifeCounterButtons(nil, true) end, 1.0)
  Wait.time(function() refreshLifeCounterButtons(nil, true) end, 5.0)
end

function toggleAnalytics(player,value,index)
  enableAnalytics = not enableAnalytics
  print("Analytics collected? - " .. tostring(enableAnalytics))
end

function onPlayerConect(player_id)
  player_id.promote()
end

function onPlayerDisconnect(player_id)
  sendAnalytics("disconnect", player_id, nil)
end

-- Snappoints
local left_col0_x_off = 1.92
local left_col_x_off = 1.495
local left_col2_x_off = 1.14
local right_col0_x_off = -left_col0_x_off
local right_col_x_off = -left_col_x_off
local right_col2_x_off = -left_col2_x_off

local left_mid_col_x_off = 0.425
local right_mid_col_x_off = -left_mid_col_x_off

local top_row_z_off = -0.68
local middle_row_z_off = -0.16
local bottom_row_z_off = 0.445

local banish_offset_x = 0.061
local banish_offset_y = -0.072

local memory_row_z = 0.7

deck_position = {
  material = {left_col_x_off, 0.5, middle_row_z_off},
  song = {left_col_x_off, 0, bottom_row_z_off},
  main = {right_col_x_off, 0.5, middle_row_z_off},
  sideboard = {left_col0_x_off, 0, bottom_row_z_off}, --{left_col_x_off, 0, top_row_z_off},
  token = {left_col0_x_off, 0, top_row_z_off},
  generated = {left_col0_x_off, 0, middle_row_z_off},
  references = {left_col0_x_off, 0, middle_row_z_off},
  extra = {left_col0_x_off, 0, middle_row_z_off},
  spawn = {right_col0_x_off, 0, middle_row_z_off},
  graveyard = {right_col_x_off, 0.5, bottom_row_z_off},
  banishment = {right_col_x_off+banish_offset_x, 0.5, top_row_z_off+banish_offset_y},
  mastery = {right_col0_x_off, 0, middle_row_z_off},
  lesser_boon = {left_col_x_off, 0, top_row_z_off},
  greater_boon = {left_col2_x_off, 0, top_row_z_off},
}

-- =====================================================================
-- Token/Dice Helpers
-- =====================================================================

function dice_colors()
  local colors = {
      Damage      = {r=0.9, g=0.0, b=0.0},
      Prevention  = {r=0.1, g=0.3, b=0.8},
      Buff        = {r=0.0, g=0.0, b=0.0},
      Durability  = {r=0.3, g=0.3, b=0.3},
      Level       = {r=0.6, g=0.1, b=0.6},
      Preparation = {r=0.2, g=0.7, b=0.2},
      Enlighten   = {r=0.7, g=0.4, b=0.1},
      Quest       = {r=0.8, g=0.4, b=0.9},
      Glimmer     = {r=0.5, g=0.4, b=0.9},
      Age         = {r=0.6, g=0.6, b=0.2},
      Lash        = {r=0.2, g=0.2, b=0.8},
      Debuff      = {r=0.8, g=0.2, b=0.4},
      Wither      = {r=0.0, g=0.8, b=0.8},
      Aim         = {r=0.7, g=0.7, b=0.7},
      Refinement  = {r=0.4, g=0.7, b=0.9},
      Charge      = {r=0.8, g=0.6, b=0.9},
      Tactic      = {r=0.6, g=0.7, b=0.8},
      Music       = {r=0.6, g=0.3, b=0.5},
  }
  return colors
end

function dice_types()
    local types = {}
    for k, _ in pairs(dice_colors()) do
        table.insert(types, k)
    end
    return types
end

function token_colors()
  local colors = {
      Distant       = {r=0.9, g=0.7, b=0.7},
      Imbued        = {r=0.0, g=0.7, b=0.0},
      Fostered      = {r=0.3, g=0.3, b=0.3},
      Fracturized   = {r=0.3, g=0.75, b=0.8},
      Suppressed    = {r=0.2, g=0.7, b=0.2},
      Stealth       = {r=0.7, g=0.4, b=0.1},
      Ephemeral     = {r=0.8, g=0.4, b=0.9},
      Used_Up       = {r=0.5, g=0.4, b=0.9},
      Omen          = {r=0.6, g=0.6, b=0.2},
      Frenzy        = {r=0.2, g=0.2, b=0.8},
      Distortion    = {r=0.8, g=0.2, b=0.4},
      Dontwake      = {r=0.0, g=0.8, b=0.8},
      Immortality   = {r=0.7, g=0.7, b=0.7},
      True_Sight    = {r=0.4, g=0.7, b=0.9},
      Spellshroud   = {r=0.8, g=0.6, b=0.9},
      Brewed        = {r=0.6, g=0.7, b=0.8},
      Woh           = {r=0.6, g=0.3, b=0.5},
  }
  return colors
end

function token_types()
    local types = {}
    for k, _ in pairs(token_colors()) do
        table.insert(types, k)
    end
    return types
end

QUICK_ACTION_BUTTONS = {
  { label = "Wake Up",          fn = "wakeUpEverythingOnPlaymat", },
  { label = "Recollect",        fn = "recollectMemory", },
  { label = "Reserve",          fn = "reserveAndReorganizeMemory", },
  { label = "Glimpse 1",         fn = "glimpseQuickAction", },
  { label = "Banish 1 Random",  fn = "banishOneMemoryCard", },
  { label = "Reveal 1",         fn = "revealRandomMemoryCard", },
  { label = "Mill 1",           fn = "millTopCard", },
  { label = "Debug Dump Mat",   fn = "debugDumpMaterialDeck", },
  { label = "Clear Mat",        fn = "clearPlaymat", },
  { label = "GG Go Next",       fn = "resetToGameStart", },
}

function getSnapPosition (mat, position)
  basic_position = deck_position[position]
  scale = mat.getScale()
  scaleFactor = scale.z / scale.x

  return {basic_position[1] * scaleFactor, basic_position[2], basic_position[3]}
end

card_rotations = {
  up = {0,0,0},
  right = {0,90,0},
  down = {0,180,0},
  left = {0,270,0}
}

function setMatSnapPoints(mat, scaleFactor)
  local inverseScale = 1 / (scaleFactor or 1)
  local snap_points = {
    {
      position = getSnapPosition(mat, "material"),
      rotation = card_rotations["up"],
      rotation_snap = true
    },
    {
      position = getSnapPosition(mat, "banishment"),
      rotation = card_rotations["left"],
      rotation_snap = true
    },
    {
      position = getSnapPosition(mat, "main"),
      rotation = card_rotations["up"],
      rotation_snap = true
    },
    {
      position = getSnapPosition(mat, "graveyard"),
      rotation = card_rotations["up"],
      rotation_snap = true
    },
    {
      position = getSnapPosition(mat, "lesser_boon"),
      rotation = card_rotations["up"],
      rotation_snap = true
    },
    {
      position = getSnapPosition(mat, "greater_boon"),
      rotation = card_rotations["up"],
      rotation_snap = true
    }
  }

  local memory_start = -0.975 * inverseScale
  local memory_offset = 0.150 * inverseScale
  local memory_count = 14

  for memory_index = 0, memory_count - 1 do
    local memory_snap_point = {
      position = {
        memory_start + (memory_index * memory_offset),
        0,
        memory_row_z
      },
      rotation = {0, 0, 0},
      rotation_snap = true
    }
    table.insert(snap_points, memory_snap_point)
  end

  mat.setSnapPoints(snap_points)
  mat.interactable = false
end

function toggleOptionsLayout(player)
  toggleVisibility(player, "options_layout")
  toggleVisibility(player, "menu_layout")
end

function toggleQuickHelp(player)
  toggleVisibility(player, "quick_quick_actions_help")
end

function toggleHelpersLayout(player)
  toggleVisibility(player, "helpers_layout")
  toggleVisibility(player, "menu_layout")
end

function toggleImportLayout(player)
  toggleVisibility(player, "import_layout")
  toggleVisibility(player, "fullscreen_import_container")

  toggleVisibility(player, "menu_layout")
end

function toggleMoreLayout(player)
  toggleVisibility(player, "import_sleeve_layout")
end

function veryCool(player)
  log(player.color .. " was noticed by senpai. Very cool!")
end

playmats = {
    Red    = "35894d",
    Blue   = "f0607e",
    Green  = "53ddd0",
    Purple = "a251c2",
}

playmatoverlays = {
    Red    = "d4a332",
    Blue   = "d4a333",
    Green  = "d4a334",
    Purple = "d4a335",
}

bags = {
    firstD6    = "5ddb44",
    secondD6   = "457b02",
    firstD12   = "f27d35",
    purpleD20  = "9231d7",
}

lifecounterslarge = {
    Red    = "96b1d6",
    Blue   = "e72fa8",
    Green  = "4c7d29",
    Purple = "8d42db"
}

function refreshLifeCounterButtons(player_color, silent)
  local refreshed = 0
  for _, color in ipairs({"Red", "Blue", "Green", "Purple"}) do
    local obj = getObjectFromGUID(lifecounterslarge[color])
    if obj then
      obj.call("refreshButtonsRemote", {})
      refreshed = refreshed + 1
    end
  end

  if not silent then
    local msg = "Life counter buttons refreshed (" .. tostring(refreshed) .. "/4)."
    if player_color and Player[player_color] then
      broadcastToColor(msg, player_color, {0.7, 1, 0.7})
    else
      print(msg)
    end
  end
end
playerhandzones = {
    Red    = "9e87d8",
    Blue   = "32941e",
    Green = "c6b5a0",
    Purple  = "2c30da"
}

playerglimpsezones = {
    Red    = "7b7b42",
    Blue   = "d45d18",
    Green = "fab8ed",
    Purple  = "6b7af4"
}

playerfields = {
    Red    = "e5fb87",
    Blue   = "1236a0",
    Green  = "5fd0e9",
    Purple = "936992"
}

playermemoryzones = {
    Red    = "70b7c0",
    Blue   = "db3661",
    Green  = "980a93",
    Purple = "82dc50"
}

playermaterialdeckzones = {
  Red    = "f19275",
  Blue   = "06c960",
  Green  = "a5b274",
  Purple = "2eb031"
}

notshuffledmarkers = {
  Red = "d80f44",
  Blue = "b5216f",
  Green = "6bfa05",
  Purple = "52ab11"
}

preplacedquickactions = {
    Red    = "3afac9",
    Blue   = "552c1f",
}

function glimpseQuickAction(player, value, index)
  Global.call("glimpse1", player.color)
end

function glimpse1(playerColor)

  local deck = findPlayerDeckByName(playerColor, "main")
  if not deck then return end

  -- 1) Take the top card (index=0) off the deck,
  --    dropping it just above the deck so it spawns in view
  local spawnPos = deck.getPosition() + Vector(0, 2, 0)
  local card = deck.takeObject({
    index    = 0,
    position = spawnPos,
    smooth   = false
  })

  if card then
    Wait.condition(function()
      -- send it to the player’s hand (hand #2 here),
      -- then register it with the Encoder
      card.deal(1, playerColor, 2)
      Encoder.call("APIencodeObject", { obj = card })
      Encoder.call("APIobjEnableProp", { obj = card, propID = "πGlimpse" })

    end, function()
      return not card.spawning
    end)
  end
end

deckcounts = {
  Red = {12, 60},
  Blue = {12, 60},
  Green = {12, 60},
  Purple = {12, 60}
}

function showSitDownHelp(player, value, id)
  broadcastToColor(
    "To start, SIT DOWN. (Click your name, then click one of the empty player spots at the table)\r\nThen IMPORT A DECK. then use the Import button!",
    player.color,
    {1,1,0}
  )
end

function isFourPlayerMode()
    local redMat = getObjectFromGUID(playmats.Red)
    if not redMat then return true end
    local posX = redMat.getPosition().x
    return posX < -10
end

function isStillSwitching()
  local redMat = getObjectFromGUID(playmats.Red)
  if not redMat then return true end
  return redMat.isSmoothMoving()
end

function toggleBigMat(player, value, index)
    local mat = getObjectFromGUID(playmats[player.color])
    if not mat then return end

    local handzone = getObjectFromGUID(playerhandzones[player.color])
    if not handzone then return end

    local currentScale = mat.getScale().x
    local newScale = 22 - currentScale
    mat.setScale({newScale, 1, newScale})

    local pos = handzone.getPosition()
    pos.z = (pos.z > 0) and 57-pos.z or -57-pos.z
    handzone.setPosition(pos)
end

-- =====================================================================
-- Metadata Helpers
-- =====================================================================

function parseGMNotes(gmNotes)
    if not gmNotes or gmNotes == "" then
        return {}
    end

    local success, data = pcall(JSON.decode, gmNotes)
    if success and type(data) == "table" then
        return data
    end

    return {}
end

local function getVisibleDeckEntry(deck)
  if not deck or deck.tag ~= "Deck" then return nil end
  local list = deck.getObjects() or {}
  if #list == 0 then return nil end

  local pick, maxIndex = list[1], (list[1].index or -1)
  for _, e in ipairs(list) do
    local idx = e.index or -1
    if idx > maxIndex then
      pick, maxIndex = e, idx
    end
  end
  return pick or list[#list]
end

function util__parse_gm_notes(args)
  if not args then return {} end

  local notes = args.notes
  if notes == nil and args.card and args.card.getGMNotes then
    notes = args.card.getGMNotes()
  end

  return parseGMNotes(notes)
end

function util__get_visible_deck_entry(args)
  if not args then return nil end
  return getVisibleDeckEntry(args.deck)
end

function util__slugify_name(args)
  if not args then return "" end
  return slugify(args.name or "")
end

function util__subject_card_name(args)
  if not args then return nil end
  local obj = args.obj
  if not obj then return nil end

  if obj.tag == "Card" then
    return obj.getName and obj.getName() or nil
  elseif obj.tag == "Deck" then
    local entry = getVisibleDeckEntry(obj)
    if entry then
      return entry.nickname or entry.name
    end
  end

  return nil
end

function isCardFaceDown(card)
  if not card then return false end
  local rot = card.getRotation()
  return rot.z > 90 and rot.z < 270
end

local function subjectCardName(obj)
  local name = obj.getName() or ""
  local front, back = name:match("^%s*(.-)%s*/%s*(.-)%s*$")
  if not front then
    return name, "front" -- single-sided (or already a clean name)
  end
  local isFaceDown = isCardFaceDown(obj)
  return isFaceDown and back, "back" or front, "front"
end

function setPlayuatOverlay(guid, newUrl)
    local mat = getObjectFromGUID(guid)
    local data = mat.getCustomObject()
    data.face = newUrl
    mat.setCustomObject(data)
    Wait.condition(function() mat.reload() end,
    function() return not mat.isSmoothMoving() end)
end

function togglePlayerCount()

    if isStillSwitching() then
      print ("Wait for switching to finish first!")
      return
    end

    local playmat_overlay_url = isFourPlayerMode() and playmat_overlay_basic or playmat_overlay_pantheon

    local moveDistance = -20
    local hideDistance = -200
    local swapsidesDistance = -65
    local shouldLock = false

    if isFourPlayerMode() then
      moveDistance = 20
      hideDistance = 200
      swapsidesDistance = 65
      shouldLock = true
    end

    print("[INFO] Switching between 2p/4p mode")

    moveObjectX(playmats.Red,   moveDistance)
    moveObjectX(playmats.Blue,  moveDistance)

    moveObjectX(playmatoverlays.Red,   moveDistance)
    moveObjectX(playmatoverlays.Blue,  moveDistance)

    moveObjectX(lifecounterslarge.Red,   moveDistance)
    moveObjectX(lifecounterslarge.Blue,  moveDistance)

    moveObjectX(playerhandzones.Red,  moveDistance)
    moveObjectX(playerhandzones.Blue, moveDistance)
    moveObjectX(playerglimpsezones.Red,  moveDistance)
    moveObjectX(playerglimpsezones.Blue, moveDistance)
    moveObjectX(playerfields.Red,  moveDistance)
    moveObjectX(playerfields.Blue, moveDistance)
    moveObjectX(playermemoryzones.Red,  moveDistance)
    moveObjectX(playermemoryzones.Blue, moveDistance)
    moveObjectX(playermaterialdeckzones.Red,  moveDistance)
    moveObjectX(playermaterialdeckzones.Blue, moveDistance)

    moveObjectX(preplacedquickactions.Red,  swapsidesDistance)
    moveObjectX(preplacedquickactions.Blue, moveDistance)

    for _, bagGUID in pairs(bags) do
        --moveObjectX(bagGUID, moveDistance)
    end

    moveObjectX(playmats.Green, hideDistance)
    moveObjectX(playmats.Purple, hideDistance)

    moveObjectX(playmatoverlays.Green,   hideDistance)
    moveObjectX(playmatoverlays.Purple,  hideDistance)

    moveObjectXSnap(lifecounterslarge.Green, hideDistance)
    moveObjectXSnap(lifecounterslarge.Purple, hideDistance)

    moveObjectX(playerhandzones.Green, hideDistance)
    moveObjectX(playerhandzones.Purple, hideDistance)
    moveObjectX(playerglimpsezones.Green, hideDistance)
    moveObjectX(playerglimpsezones.Purple, hideDistance)
    moveObjectX(playerfields.Green, hideDistance)
    moveObjectX(playerfields.Purple, hideDistance)
    moveObjectX(playermemoryzones.Green, hideDistance)
    moveObjectX(playermemoryzones.Purple, hideDistance)
    moveObjectX(playermaterialdeckzones.Green, hideDistance)
    moveObjectX(playermaterialdeckzones.Purple, hideDistance)

    setPlayuatOverlay(playmatoverlays.Red, playmat_overlay_url)
    setPlayuatOverlay(playmatoverlays.Blue, playmat_overlay_url)
    Wait.time(function() refreshLifeCounterButtons(nil, true) end, 1.2)
end

function moveObjectX(guid, deltaX)
    local obj = getObjectFromGUID(guid)
    if not obj then return end

    local pos = obj.getPosition()
    pos.x = pos.x + deltaX
    obj.setPositionSmooth(pos,false, false)
end

function moveObjectXSnap(guid, deltaX)
    local obj = getObjectFromGUID(guid)
    if not obj then return end

    local pos = obj.getPosition()
    pos.x = pos.x + deltaX
    obj.setPosition(pos)
end

function moveObjectToX(guid, targetX)
    local obj = getObjectFromGUID(guid)
    if not obj then return end

    local pos = obj.getPosition()
    pos.x = targetX
    obj.setPositionSmooth(pos)
end

function setObjectLock(guid, locked)
  local obj = getObjectFromGUID(guid)
  Wait.condition(function() obj.setLock(locked) end,
  function() return obj and not obj.isDestroyed() and not obj.isSmoothMoving() and not obj.spawning end)
end

-- =====================================================================
-- Deck Import/Spawn Flows
-- =====================================================================

function doneSideboarding(player, value, button_id)
  sendDeckSnapshotForReplay(player.color)
end

function toggleVisibility(player, id)
  local visibility = Global.UI.getAttribute(id, "visibility")
  local visible = visibility:find(player.color) ~= nil
  if visible then
    Global.UI.setAttribute(id, "visibility", visibility:gsub("|" .. player.color, ""))
  else
    Global.UI.setAttribute(id, "visibility", visibility .. "|" .. player.color)
  end
end

defaultsleeveurls = {
  Red = "https://steamusercontent-a.akamaihd.net/ugc/11450893679523766295/8BE25AF374D66D7C0C571E741BBD9122CB93F88D/",
  Blue = "https://steamusercontent-a.akamaihd.net/ugc/14889497675574970191/8BE25AF374D66D7C0C571E741BBD9122CB93F88D/",
  Green = "https://steamusercontent-a.akamaihd.net/ugc/11450893679523766295/8BE25AF374D66D7C0C571E741BBD9122CB93F88D/",
  Purple = "https://steamusercontent-a.akamaihd.net/ugc/17460589519970759216/8BE25AF374D66D7C0C571E741BBD9122CB93F88D/",
}
GA_FALLBACK_SLEEVE_URL = "https://steamusercontent-a.akamaihd.net/ugc/11450893679523766295/8BE25AF374D66D7C0C571E741BBD9122CB93F88D/"

function setSleeve(player, value)
  ui_sleeve_state[player.color] = value
end

function setMaterialDeckSleeve(player, value)
  ui_material_deck_sleeve_state[player.color] = value
end

target_playmat_width = 35.6

function setPlaymatImage(player, imageUrl)
    local player_color = player.color
    local guid = playmats[player_color]
    local originalObj = getObjectFromGUID(guid)
    if not originalObj then
        print("No playmat found for color: " .. player_color)
        return
    end

    if imageUrl=="" then
      return
    end

    -- Update the image
    local custom = originalObj.getCustomObject()
    custom.image = imageUrl
    originalObj.setCustomObject(custom)
    originalObj.reload()

    -- Wait a bit for reload, then re-fetch by GUID
    Wait.time(function()

            local obj = getObjectFromGUID(guid)
            if not obj then
                print("Waiting for object to reload...")
                return false  -- Try again
            end

            local bounds = obj.getBounds().size
            local actualWidth = bounds.x
            if actualWidth == 0 then
                print("Bounds not ready yet...")
                return false  -- Try again
            end

            -- Rescale X to match target width
            local currentScale = obj.getScale()
            local scaleFactor = target_playmat_width / actualWidth
            obj.setScale({
                x = currentScale.x * scaleFactor,
                y = currentScale.y,
                z = currentScale.z
            })

            setMatSnapPoints(obj, scaleFactor)
            return true  -- Done
    end, 0.5)
end

function setDecklist(player, value)
  ui_decklist_state[player.color] = value
end

-- Decks/Cards
function getSleeves(player)
  sleeve = ui_sleeve_state[player.color]
  if sleeve == nil or sleeve == "" then
    sleeve = defaultsleeveurls[player.color]
  end
  if sleeve == nil or sleeve == "" then
    sleeve = GA_FALLBACK_SLEEVE_URL
  end
  return sleeve
end

-- Decks/Cards
function getMaterialDeckSleeves(player)
  sleeve = ui_material_deck_sleeve_state[player.color]
  if sleeve == nil or sleeve == "" then
    sleeve = getSleeves(player)
  end
  if sleeve == nil or sleeve == "" then
    sleeve = GA_FALLBACK_SLEEVE_URL
  end
  return sleeve
end

function getDeckBag(name, deck, player)
  local colorRGB = Color.fromString(player.color)
  return {
    Name = "Infinite_Bag",
    Transform = {
      scaleX = 1,
      scaleY = 1,
      scaleZ = 1,
      rotX = 0,
      rotY = 0,
      rotZ = 0
    },
    ColorDiffuse = {
      r = colorRGB.r,
      g = colorRGB.g,
      b = colorRGB.b
    },
    Nickname = name,
    ContainedObjects = {deck}
  }
end

global_offset = 0

function getCustomCard(image, sleeve)
  return {
    FaceURL = image,
    BackURL = sleeve,
    NumWidth = 1,
    NumHeight = 1,
    BackIsHidden = true,
    UniqueBack = false,
    Type = 0
  }
end

function getCard(custom_card, name, index)
  card_index = index + 100
  return {
    Name = "CardCustom",
    Transform = {
      scaleX = card_scale,
      scaleY = 1,
      scaleZ = card_scale
    },
    Nickname = name,
    CardID = card_index * 100,
    CustomDeck = {
      [card_index] = custom_card
    }
  }
end

extraDecks = {
    references = {},
    token = {},
    generated = {},
    mastery = {}
}
shouldSpawnExtraDecks=false

function spawnDeck(name, cards, player, as_bag)
    if name == "references" or name == "token" or name == "generated" or name == "mastery" then
        for _, card in ipairs(cards) do
            table.insert(extraDecks[name], card)
            shouldSpawnExtraDecks=true
        end
        return -- Delay spawning until all are gathered
    end

    if name == "extra" then
        local combined = {}
        for _, group in pairs(extraDecks) do
            for _, card in ipairs(group) do
                table.insert(combined, card)
            end
        end
        cards = combined
    end

    local playmatGUID = playmats[player.color]
    if(playmatGUID==nil) then
      playmatGUID = playmats["Red"]
    end
    local playmat = getObjectFromGUID(playmatGUID)
    local rotation = playmat.getRotation()
    local position = playmat.positionToWorld(getSnapPosition(playmat, name))
    local bounds = playmat.getBounds()

    local deck = getDeck(name, cards, player)
    if as_bag or name == "extra" then
        deck = getDeckBag(name, deck, player)
    end

    deck.Transform = deck.Transform or {}
    deck.Transform.posX = position.x
    deck.Transform.posY = playmat.getPosition().y + bounds.size.y + bounds.offset.y + 1
    deck.Transform.posZ = position.z
    deck.Transform.rotY = rotation.y

    local spawned = spawnObjectData({data = deck})
    if spawned and player and player.color then
      cacheDeckGuid(player.color, name, spawned)
    end
    return spawned
end

function tableContains(table, value)
  for i = 1,#table do
    if (table[i]:lower() == value) then
      return true
    end
  end
  return false
end

local function getShoutSpoilerUuid(image)
  local slug = image and image:match("^https?://shoutatyourdecks%.com/images/(.+)%.jpg$")
  return slug and "shoutspoiler:" .. slug
end

local function isAuxiliaryHomeDeck(zoneName)
  return zoneName == "song" or zoneName == "lesser_boon" or zoneName == "greater_boon"
end

function getDeck(name, cards, player)
    global_offset = (global_offset % 30) + 1

    local main_sleeves = getSleeves(player)
    local material_sleeves = getMaterialDeckSleeves(player)
    if not main_sleeves or main_sleeves == "" then
      main_sleeves = GA_FALLBACK_SLEEVE_URL
    end
    if not material_sleeves or material_sleeves == "" then
      material_sleeves = GA_FALLBACK_SLEEVE_URL
    end
    local sleeve = material_sleeves
    if name == "main" then
      sleeve = main_sleeves
    end


    local deckOffset = global_offset * 1000

    local deck_ids       = {}
    local custom_deck    = {}
    local contained_objs = {}

    local idx = 1
    for _, card in ipairs(cards) do
        local cardstomake = (card.quantity == 0 and 1) or (card.quantity or 1)

        for i = 1, cardstomake do
            local orientation = (card.orientation or ""):lower()
            local frontSide, backSide = nil, nil
            local hasOrientations = (type(card.orientations) == "table" and #card.orientations > 0)
            local isMultiState = false

            if hasOrientations then
                isMultiState = true
                local oppositeNeeded = (orientation == "front") and "back"
                    or (orientation == "back") and "front"
                    or nil

                if oppositeNeeded then
                    for b, alt in ipairs(card.orientations) do
                        if (alt.orientation==nil) or (type(alt.orientation) == "string"
                          and alt.orientation:lower() == oppositeNeeded) then
                            backSide = alt
                            break
                        end
                    end
                end
            end

            local hasTypes = (type(card.types) == "table" and #(card.types) > 0)
            if hasTypes then
              if tableContains(card.types, "regalia") or tableContains(card.types, "champion") then
                sleeve = material_sleeves
              else
                sleeve = main_sleeves
              end
            end

            if orientation == "front" and backSide then
                frontSide = card

            elseif orientation == "back" and backSide then
                -- the user put the back side in their deck so we'll just flip it for them
                frontSide = backSide
                backSide  = card
            end

            if isMultiState then
                local frontKey    = (deckOffset + idx)
                local frontBackKey= frontKey + 1
                local frontID     = frontKey * 100
                local frontBackID = frontBackKey * 100

                table.insert(deck_ids, frontID)


                local frontURL = frontSide.image or sleeve
                local backURL  = backSide.image  or sleeve

                local frontSideuuid = frontSide.uuid
                local entry = GA_EffectLibrary.call("getEntry", { slug = slugify(frontSide.name), orientation="front" })
                if not frontSideuuid then
                  if entry then
                    frontSideuuid = entry["default-uuid"]
                  else
                    frontSideuuid = frontSide.image -- last resort backup for non-uuid cards so they can still show in replays
                  end
                end

                local frontSidegmNotesExtraInfo = JSON.encode({
                  uuid = frontSideuuid,
                  image = frontSide.image,
                  owner = player.color,
                  ["home-deck"] = isAuxiliaryHomeDeck(name) and name or (entry and (entry["home_deck"] or entry["home-deck"]) or name),
                  types = entry and entry["types"] or nil,
                  subtypes = entry and entry["subtypes"] or nil,
                })

                local entry = GA_EffectLibrary.call("getEntry", { slug = slugify(backSide.name), orientation="back" })
                local backSideuuid = backSide.uuid
                if not backSideuuid then
                  if entry then
                    backSideuuid = entry["default-uuid"]
                  else
                    backSideuuid = backSide.image -- backup for non-uuid cards so they can still show in replays
                  end
                end

                local backSidegmNotesExtraInfo = JSON.encode({
                  uuid = backSideuuid,
                  image = backSide.image,
                  owner = player.color,
                  ["home-deck"] = isAuxiliaryHomeDeck(name) and name or (entry and (entry["home_deck"] or entry["home-deck"]) or name),
                  types = entry and entry["types"] or nil,
                  subtypes = entry and entry["subtypes"] or nil,
                })

                custom_deck[tostring(frontKey)] = {
                    FaceURL      = frontURL .. "?format="..playformat,
                    BackURL      = sleeve,
                    NumWidth     = 1,
                    NumHeight    = 1,
                    BackIsHidden = true,
                    HideWhenFaceDown = true,
                    UniqueBack   = false,
                    Type         = 0
                }
                custom_deck[tostring(frontBackKey)] = {
                    FaceURL      = frontURL,
                    BackURL      = backURL,
                    NumWidth     = 1,
                    NumHeight    = 1,
                    BackIsHidden = false,
                    HideWhenFaceDown = false,
                    UniqueBack   = false,
                    Type         = 0
                }

                table.insert(contained_objs, {
                    GUID = randomGUID(),
                    Name = "CardCustom",
                    Transform = { scaleX = card_scale, scaleY = 1, scaleZ = card_scale },
                    GMNotes = frontSidegmNotesExtraInfo,
                    Nickname = frontSide.name or "(NoName)",
                    CardID   = frontID,
                    HideWhenFaceDown = true,
                    CustomDeck = {
                        [tostring(frontKey)] = custom_deck[tostring(frontKey)]
                    },
                    States = {
                        ["2"] = {
                            GUID = randomGUID(),
                            Name = "CardCustom",
                            Transform = { scaleX = card_scale, scaleY = 1, scaleZ = card_scale },
                            GMNotes = backSidegmNotesExtraInfo,
                            Nickname = frontSide.name .. " / " .. backSide.name or "(NoName)",
                            CardID   = frontBackID,
                            HideWhenFaceDown = false,
                            CustomDeck = {
                                [tostring(frontBackKey)] = custom_deck[tostring(frontBackKey)]
                            }
                        }
                    }
                })
                idx = idx + 3
            else
                local singleKey = deckOffset + idx
                local singleID  = singleKey * 100

                table.insert(deck_ids, singleID)

                local entry = GA_EffectLibrary.call("getEntry", { slug = slugify(card.name), orientation="front" })
                local faceUrl = card.image or sleeve

                local uuid = card.uuid
                if not uuid then
                  if entry then
                    uuid = entry["default-uuid"]
                  else
                    uuid = getShoutSpoilerUuid(card.image) or card.image
                  end
                end
                local gmNotesExtraInfo = JSON.encode({
                  uuid = uuid,
                  image = card.image,
                  owner = player.color,
                  ["home-deck"] = isAuxiliaryHomeDeck(name) and name or (entry and (entry["home_deck"] or entry["home-deck"]) or name),
                  types = entry and entry["types"] or nil,
                  subtypes = entry and entry["subtypes"] or nil,
                })


                custom_deck[tostring(singleKey)] = {
                    FaceURL      = faceUrl .. "?format="..playformat,
                    BackURL      = sleeve,
                    NumWidth     = 1,
                    NumHeight    = 1,
                    BackIsHidden = true,
                    HideWhenFaceDown = true,
                    UniqueBack   = false,
                    Type         = 0
                }

                table.insert(contained_objs, {
                    GUID = randomGUID(),
                    Name = "CardCustom",
                    Transform = { scaleX = card_scale, scaleY = 1, scaleZ = card_scale },
                    GMNotes = gmNotesExtraInfo,
                    Nickname = card.name,
                    CardID   = singleID,
                    HideWhenFaceDown = true,
                    CustomDeck = {
                        [tostring(singleKey)] = custom_deck[tostring(singleKey)]
                    }
                })
                idx = idx + 1
            end
        end
    end

    if #contained_objs == 1 then
        contained_objs[1].Transform.rotX = 0
        contained_objs[1].Transform.rotZ = 180
        return contained_objs[1]
    else
        return {
            GUID = randomGUID(),
            Name = "Deck",
            Transform = {
                rotX = 360, rotY = 180, rotZ = 180,
                scaleX = card_scale, scaleY = 1, scaleZ = card_scale
            },
            Nickname = name,
            DeckIDs = deck_ids,
            CustomDeck = custom_deck,
            ContainedObjects = contained_objs
        }
    end
end

-- =====================================================================
-- Replay Bridge Entry Points (called from object scripts)
-- =====================================================================

function onAdjustChampionDamageRemote(params)
  ReplayNet.log("ADJUST_CHAMPION_DAMAGE", params.player_color, "public",
    { damage = params.new_score }, {})
end

function onLoadCardRemote(params)
  onLoadCard(params.unit_object, params.gear_object, params.player_color)
end

local function buildLoadTargetReplayData(load_zone_object)
  local data = {}
  if load_zone_object and load_zone_object.tag == "Deck" then
    data.load_target_type = "stack"
    data.load_target_stack_guid = load_zone_object.guid
  else
    data.load_target_type = "card"
    if load_zone_object and load_zone_object.guid then
      data.load_target_card_guid = load_zone_object.guid
    end
  end
  return data
end

function onLoadCard(load_zone_object, loaded_object, player_color)
  local data = buildLoadTargetReplayData(load_zone_object)
  ReplayNet.log("CARD_LOADED", player_color, "public",
    data, { load_zone = load_zone_object, loaded = loaded_object })
end

function onUnloadCardRemote(params)
  onUnloadCard(params.unit_object, params.gear_object, params.player_color)
end

function onUnloadCard(load_zone_object, loaded_object, player_color)
  local data = buildLoadTargetReplayData(load_zone_object)
  ReplayNet.log("CARD_UNLOADED", player_color, "public",
    data, { load_zone = load_zone_object, loaded = loaded_object })
end

function importDeckFromPlaymatRemote(params)
    for color, mat in pairs(playmats) do
      if mat == params.playmat.guid then
        params.player.changeColor(color)
        importDeck(Player[color], nil, nil, params.deck_text)
        params.playmat.call("ImportFinished", {})
      end
    end
end

function importDeck(player, value, index, deck_text)
    local deck_text = deck_text or ui_decklist_state[player.color]
    deck_text = trimSpaces(deck_text)

    if deck_text == "" then
        broadcastToColor("No Decklist URL provided!", player.color, {255,0,0})
        return
    end

    if deck_text:match("^{") then
      local json = JSON.decode(deck_text)
      if json then
          if json.error == nil then
              SpawnDeckFromJson(json, player, value, index)
              setDeckSnapshotForPlayer(player.color, makeDeckSnapshotFromImportJson(json))
              return
          end
      end
    end

    if importDeckFromURL(deck_text, player, value, index) then
        return
    end    -- deck_text:match("^https?://")

    broadcastToColor("Invalid deck input! Provide a valid JSON decklist or a URL.", player.color, {255,0,0})
end

local function getPantheonDeckNameForCard(card)
  if not card then return nil end

  local types = card.types
  if type(types) == "table" then
    if tableContains(types, "lesser boon") then
      return "lesser_boon"
    end
    if tableContains(types, "greater boon") then
      return "greater_boon"
    end
  end

  local name = (card.name or ""):lower()
  if name:find("lesser boon", 1, true) then
    return "lesser_boon"
  end
  if name:find("greater boon", 1, true) then
    return "greater_boon"
  end

  return nil
end

local function buildImportDeckSections(json)
  local cardsByZone = (json and json.cards) or {}
  local sections = {}

  for deckName, cards in pairs(cardsByZone) do
    if deckName ~= "pantheon" then
      sections[deckName] = cards
    end
  end

  if type(cardsByZone.pantheon) == "table" then
    for _, card in ipairs(cardsByZone.pantheon) do
      local deckName = getPantheonDeckNameForCard(card)
      if deckName then
        sections[deckName] = sections[deckName] or {}
        table.insert(sections[deckName], card)
      end
    end
  end

  return sections
end

local function spawnDecksFromImportJson(json, player, as_bag)
  local firstSpawned = nil

  for deckName, cards in pairs(buildImportDeckSections(json)) do
    if type(cards) == "table" and #cards > 0 then
      local spawned = spawnDeck(deckName, cards, player, as_bag)
      if not firstSpawned then
        firstSpawned = spawned
      end
      if spawned and deckName:lower() == "main" then
        placeNotShuffledMarker(spawned, player.color)
      end
    end
  end

  return firstSpawned
end

local function adaptFanOfInDeck(response)
  local deck = response.deck
  if type(deck) ~= "table" or type(deck.main) ~= "table" or type(deck.material) ~= "table" then
    return nil, "FanOfIn returned invalid deck data."
  end

  local cards = {}
  local missing = {}
  for _, section in ipairs({"main", "material", "sideboard", "song", "pantheon", "lesser_boon", "greater_boon"}) do
    local lines = deck[section]
    if lines ~= nil and type(lines) ~= "table" then
      return nil, "FanOfIn returned invalid deck data."
    end

    if lines ~= nil or section == "main" or section == "material" or section == "sideboard" or section == "song" then
      cards[section] = {}
      for _, line in ipairs(lines or {}) do
        if type(line) ~= "table" or type(line.name) ~= "string" or line.name == "" then
          return nil, "FanOfIn returned invalid deck data."
        end
        if type(line.imageUrl) ~= "string" or line.imageUrl == "" then
          table.insert(missing, line.name)
        else
          local card = { name = line.name, quantity = line.quantity, image = line.imageUrl, types = line.types }
          if type(line.backImageUrl) == "string" and line.backImageUrl ~= "" then
            card.orientation = "front"
            card.orientations = {
              { name = line.name, orientation = "back", image = line.backImageUrl },
            }
          end
          table.insert(cards[section], card)
        end
      end
    end
  end

  if #missing > 0 then
    return nil, "FanOfIn card art unavailable: " .. table.concat(missing, ", ")
  end
  return { cards = cards }
end

function importDeckFromURL(deck_url, player, value, index)

  if deck_url ~= nil and deck_url:len() > 0 then
    if deck_url:sub(1, 4) ~= "http" then
      deck_url = "https://" .. deck_url
    end

    local isDungeonGuideUrl =
      deck_url:find("dungeongui.de", 1, true) ~= nil
      or deck_url:find("dungeonguide", 1, true) ~= nil
      or deck_url:find("/deckbuilder/json/", 1, true) ~= nil

    local site = ""
    local host = (deck_url:match("^https?://([^/?#]+)") or ""):lower()
    if host == "fanofin.site" or host == "www.fanofin.site" then
      local cleanUrl = deck_url:match("^[^?#]+"):gsub("/$", "")
      local slug = cleanUrl:match("^https?://[^/]+/decks/(%x+)$")
      if not slug or #slug ~= 32 then
        broadcastToColor("Use a published FanOfIn deck link: fanofin.site/decks/<slug>.", player.color, {255,0,0})
        return true
      end
      deck_url = "https://accounts.fanofin.site/v1/tts/decks/" .. slug:lower()
      site = "fanofin.site"
    elseif isDungeonGuideUrl then
      deck_url = deck_url:gsub("/deck/", "/json/")
      deck_url = deck_url:gsub("/deckbuilder/deck/", "/deckbuilder/json/")
      site = "dungeonguide"
    elseif deck_url:find("silvie.org") ~= nil or deck_url:find("silv.ie") then
        if deck_url:find("format=json") == nil then
            if deck_url:find("?") == nil then
              deck_url = deck_url .. "?format=json"
            else
              deck_url = deck_url .. "&format=json"
            end
        end
        site = "silvie.org"
    elseif deck_url:find("shoutatyourdecks.com") ~= nil then
        deck_url = deck_url:gsub("/decks/", "/api/")
        site = "shoutatyourdecks.com"
    elseif deck_url:find("silvie.gg") ~= nil then
        deck_url = deck_url:gsub("silvie.gg/decklist%?deck=", "silvie.gg/api/tts/export")
        deck_url = deck_url:gsub("silvie.gg/decklist/", "silvie.gg/api/tts/export")
        site = "silvie.gg"
    elseif deck_url:find("sleeved.gg") ~= nil then
        if deck_url:find("format=ga%-tts") == nil then
            if deck_url:find("?", 1, true) == nil then
              deck_url = deck_url .. "?format=ga-tts"
            else
              deck_url = deck_url .. "&format=ga-tts"
            end
        end
        site = "sleeved.gg"
    elseif deck_url:find("jsonblob.com") ~= nil then
        deck_url = deck_url:gsub("jsonblob.com/", "jsonblob.com/api/jsonBlob/")
        site = "jsonblob.com"
    elseif deck_url:find("tcgarchitect.com") ~= nil then
        deck_url = deck_url:gsub("tcgarchitect.com/grand%-archive/decks/", "api.tcgarchitect.com/tts/grand-archive/deck/")
        deck_url = deck_url:gsub("tcgarchitect.com/grand%-archive/tournaments/decklists/", "api.tcgarchitect.com/tts/grand-archive/tournament-deck/")
        site = "tcgarchitect.com"
    elseif deck_url:find("fractalofin.site") ~= nil then
        local event_id, player_id,suffix
        local patterns = {
            { pattern = "/player/(%d+).html#deck_(%d+)", swap = true, suffix=""  }, -- player page
            { pattern = "#deck_(%d+)_(%d+)",             swap = false, suffix="" }, -- card/archetype page
            { pattern = "/%w+/(%d+).html#deck_(%d+)_topcut",    swap = false, suffix="_topcut" },  -- event page
            { pattern = "/%w+/(%d+).html#deck_(%d+)",    swap = false, suffix="" },  -- event page
        }

        for _, entry in ipairs(patterns) do
            local first, second = deck_url:match(entry.pattern)
            if first and second then
                player_id = entry.swap and tonumber(first) or tonumber(second)
                event_id = entry.swap and tonumber(second) or tonumber(first)
                suffix = entry.suffix
                break
            end
        end

        if event_id and player_id then
            deck_url = "https://fractalofin.site/tts/event_" .. event_id .. "/" .. player_id .. suffix .. ".json"
        else
            broadcastToColor("Invalid Fractalofin URL format!", player.color, {255,0,0})
            return
        end
        site = "fractalofin.site"
    else
        broadcastToColor("Invalid Decklist URL!", player.color, {255,0,0})
        return false
    end

    WebRequest.get(deck_url, function(req)
      local responseCode = tonumber(req.response_code or req.status_code or 0) or 0
      if site == "fanofin.site" then
        if responseCode == 403 or responseCode == 404 then
          broadcastToColor("This published FanOfIn deck is unavailable.", player.color, {255,0,0})
          return
        elseif req.is_error or responseCode >= 400 then
          broadcastToColor("Could not load the FanOfIn deck. Please try again.", player.color, {255,0,0})
          return
        end
      end

      if req.is_error then
        log(req.error)
      else
        local responseText = tostring(req.text or "")
        local normalizedText = responseText:gsub("^%s+", ""):gsub("%s+$", "")

        if responseCode == 403 or normalizedText:find("Deck is private", 1, true) ~= nil then
          broadcastToColor("Deck import failed: this DungeonGuide deck is private.", player.color, {255,0,0})
          return false
        end

        local ok, json = pcall(JSON.decode, responseText)
        if not ok or type(json) ~= "table" then
          broadcastToColor("Deck import failed: server returned invalid deck data.", player.color, {255,0,0})
          log("Deck import decode failed for " .. tostring(deck_url) .. " code=" .. tostring(responseCode) .. " body=" .. normalizedText)
          return false
        end

        if site == "fanofin.site" and json.error == nil then
          local adapted, message = adaptFanOfInDeck(json)
          if not adapted then
            broadcastToColor(message, player.color, {255,0,0})
            return
          end
          json = adapted
        end

        if json.error ~= nil then
          log(json.error)
          if json.error == "silvie/bad-request" then
            broadcastToColor("Invalid Silvie.org Decklist!", player.color, {255,0,0})
          else
            broadcastToColor("Unknown Error :(", player.color, {255,0,0})
          end
          return false
        else
          local mainCardCount = 0
          decklist={
          }
          for deck, cards in pairs(buildImportDeckSections(json)) do
            decklist[deck]={}
            for card, info in pairs(cards) do
              if deck == "main" then
                mainCardCount = mainCardCount + ((info.quantity == 0 and 1) or (info.quantity or 1))
              end
              decklist[deck][info.uuid or slugify(info.name)]=
              {
                count=info.quantity,
                name=info.name
              }
            end
          end
          spawnDecksFromImportJson(json, player, index=="import_deck_bag")
          sendAnalytics("importDeck", player, { site = site })
          ReplayNet.log("IMPORT_DECK", player.color, "private",
            { analyticdata = {site = site}, decklist=decklist}, {})
          if shouldSpawnExtraDecks then
            spawnDeck("extra", {}, player, true)
          end
          extraDecks = {
              references = {},
              token = {},
              generated = {},
              mastery = {}
          }
          shouldSpawnExtraDecks=false
          deckcounts[player.color][2] = math.max(60, mainCardCount)
          toggleImportLayout(player)
          setDeckSnapshotForPlayer(player.color, makeDeckSnapshotFromImportJson(json))
        end
      end
    end)
    return true
  end
end



-- =====================================================================
-- Spawn Deck RPC Surface
-- =====================================================================

function spawnDeckRemote(payload)
    local deck = SpawnDeckFromJson(payload.json, payload.player, 0, 0)
    if (payload.locationOverride) then deck.setPosition(payload.locationOverride) end
    if (payload.rotationOverride) then deck.setRotation(payload.rotationOverride) end
    return deck
end

function SpawnDeckFromJson(json, player, value, index)
  return spawnDecksFromImportJson(json, player, index=="import_deck_bag")
end


cameraPositions2P = {
    Red    = { position = Vector(0, -2.5, -1), rotation = {x = 45, y = 0, z = 0} },
    Blue   = { position = Vector(0, -2.5, 1), rotation = {x = 45, y = 180, z = 0} },
}

cameraPositions4P = {
    Red    = { position = Vector(-20, -2.5, -1), rotation = {x = 45, y = 0, z = 0} },
    Blue   = { position = Vector(-20, -2.5, 1), rotation = {x = 45, y = 180, z = 0} },
    Green  = { position = Vector(20, -2.5, -1), rotation = {x = 45, y = 0, z = 0} },
    Purple = { position = Vector(20, -2.5, 1), rotation = {x = 45, y = 180, z = 0} }
}

function resetCamera(player, value, index)
    local player_color = player.color
    local cameraPositions = cameraPositions2P
    if isFourPlayerMode() then
      cameraPositions = cameraPositions4P
    end

    local camData = cameraPositions[player_color]
    if camData then
        local player = nil
        for _, p in pairs(Player.getPlayers()) do
            if p.color == player_color then
                player = p
                break
            end
        end
        if not player then
            return
        end

        player.lookAt({
            position = camData.position,
            pitch = camData.rotation.x,
            yaw = camData.rotation.y,
            roll = camData.rotation.z
        })
    end
end

-- =====================================================================
-- Memory/Banish Queue + Reorganize
-- =====================================================================

-- ================= BANISH QUEUE + REORGANIZE =================

banishQueue   = banishQueue   or {}
isBanishBusy  = isBanishBusy  or false

local function getMemoryZone(color)
  return getObjectFromGUID(playermemoryzones[color])
end

local function getPlaymat(color)
  return getObjectFromGUID(playmats[color])
end

local function getMemoryCards(zone)
  local t = {}
  for _, o in ipairs(zone.getObjects() or {}) do
    if o.tag == "Card" and o.interactable then table.insert(t, o) end
  end
  return t
end

local function zoneHasDecks(zone)
  for _, o in ipairs(zone.getObjects() or {}) do
    if o.tag == "Deck" then return true end
  end
  return false
end

local function objectIsInZone(obj, zone)
  if not zone then return false end
  for _, o in ipairs(zone.getObjects() or {}) do
    if o == obj then return true end
  end
  return false
end

-- Wait until: (a) no Decks remain in the zone and (b) all cards are not smooth-moving
local function waitMemoryCalm(zone, cb)
  Wait.condition(cb, function()
    if zoneHasDecks(zone) then return false end
    for _, c in ipairs(getMemoryCards(zone)) do
      if c.isSmoothMoving() then return false end
    end
    return true
  end)
end

-- Only reorganize when there WERE stacks
local function reorganizeMemoryZoneOnly(color, done)
  local zone = getMemoryZone(color)
  if not zone then if done then done() end return end

  local hadDecks = zoneHasDecks(zone)
  if not hadDecks then
    if done then done() end
    return
  end

  splitDecksInZone(zone)

  -- brief delay for spawned singles, then lay out evenly and wait until calm
  Wait.time(function()
    local memPos      = zone.getPosition()
    local memoryCards = getMemoryCards(zone)
    reorganizeMemoryForTotal(memoryCards, memPos, #memoryCards)

    waitMemoryCalm(zone, function()
      if done then done() end
    end)
  end, 0.2)
end


function performBanishRoulette(cardsInMemory, targetCard, onDone)
  local cfg = banishAnim or {
    enabled     = true,
    totalTime   = 0.6,
    flashTime   = 0.12,
    perStepMin  = 0.04,
    perStepMax  = 0.12,
    maxCards    = 30,
    colorAll    = {1.0, 0.9, 0.2},  -- yellow
    colorOut    = {1.0, 0.35, 0.35},-- red
    colorTarget = {0.35, 1.0, 0.55} -- green
  }

  if not cfg.enabled or #cardsInMemory <= 1 or #cardsInMemory > cfg.maxCards then
    if onDone then onDone() end
    return
  end

  -- Build elimination order (all non-targets, shuffled)
  local pool = {}
  for _, c in ipairs(cardsInMemory) do if c ~= targetCard then table.insert(pool, c) end end
  for i = #pool, 2, -1 do local j = math.random(i); pool[i], pool[j] = pool[j], pool[i] end

  local flashT  = cfg.flashTime or 0.12
  local steps   = #pool
  local budget  = math.max(0, (cfg.totalTime or 0.6) - flashT)
  local perStep = (steps > 0) and (budget / steps) or 0
  perStep       = math.max(cfg.perStepMin or 0.04, math.min(cfg.perStepMax or 0.12, perStep))
  local keepAll = flashT + steps * perStep + 0.25  -- keep yellow long enough to cover eliminations

  -- Stage A: keep EVERYONE yellow for the whole sequence
  for _, c in ipairs(cardsInMemory) do
    if c and not c.isDestroyed() then c.highlightOn(cfg.colorAll, keepAll) end
  end

  -- Stage B: elimination — flash red then turn OFF each non-target
  Wait.time(function()
    for idx, c in ipairs(pool) do
      Wait.time(function()
        if c and not c.isDestroyed() then
          local pulse = math.max(0.06, perStep * 0.6)
          c.highlightOn(cfg.colorOut, pulse)
          Wait.time(function()
            if c and not c.isDestroyed() then c.highlightOff() end
          end, pulse)
        end
      end, (idx - 1) * perStep)
    end

    -- Stage C: crown the target, then finish
    Wait.time(function()
      if targetCard and not targetCard.isDestroyed() then
        -- If target was kept yellow, overwrite with a short green crown
        targetCard.highlightOn(cfg.colorTarget, 0.8)
      end
      if onDone then onDone() end
    end, steps * perStep + 0.02)

  end, flashT)
end


-- Actually move the selected card to banish
local function banishCardToZone(player_color, card)
  local mat = getPlaymat(player_color)
  if not (mat and card) then return end
  local banishPos = mat.positionToWorld(deck_position["banishment"])
  card.setPositionSmooth(banishPos)
  Wait.condition(function()
    ReplayNet.log("CARD_RANDOM_BANISHED", player_color, "public",
      {}, {card=card})
  end,
    function() return card and not card.isDestroyed() and not card.isSmoothMoving() end)
  card.setRotationSmooth(card_rotations["left"])
end

-- Process a single queued banish request
local function processNextBanish()
  if isBanishBusy then return end
  if #banishQueue == 0 then return end

  -- lock first to avoid races from multiple callers
  isBanishBusy = true
  local job = table.remove(banishQueue, 1)
  if not job then isBanishBusy = false; return end

  local color = job.color
  local zone  = getMemoryZone(color)
  if not zone then isBanishBusy = false; processNextBanish(); return end

  -- if there are stacks, split & re-layout; otherwise skip straight to pick
  local function afterReady()
    local cards = getMemoryCards(zone)
    if #cards == 0 then
      isBanishBusy = false
      processNextBanish()
      return
    end
    local target = cards[math.random(#cards)]
    performBanishRoulette(cards, target, function()
      banishCardToZone(color, target)
      isBanishBusy = false
      processNextBanish()
    end)
  end

  if zoneHasDecks(zone) then
    reorganizeMemoryZoneOnly(color, afterReady)
  else
    -- no decks; optionally ensure nothing is still moving
    Wait.condition(afterReady, function()
      for _, c in ipairs(getMemoryCards(zone)) do
        if c.isSmoothMoving() then return false end
      end
      return true
    end)
  end
end

-- Call this instead of the old banishOneMemoryCard body
function banishOneMemoryCard(player, value, index)
  table.insert(banishQueue, { color = player.color })
  processNextBanish()
end

function resetLifeCounter(player_color)
  local life_counter = getObjectFromGUID(lifecounterslarge[player_color])

  if(life_counter ~= nil) then
    life_counter.call("setValueRemote", {value=0, player_color=player_color})
  end
end

function clearPlaymat(player, value, index)
    clearFieldAndHand(player, value, index)
    clearSideboardAndExtra(player, value, index)
    resetLifeCounter(player.color)
    sendNotShuffledMarkersAway(player.color)
    getObjectFromGUID(playmatoverlays[player.color]).setGMNotes("")
    if replay_snapshot_cache then
      replay_snapshot_cache[player.color] = nil
    end
    if GA_DGCrystalRecorder then
      REPLAY_STATE=2 -- Attract
      GA_DGCrystalRecorder.call("refreshReplayState")
    end
    ReplayNet.log("CLEAR_PLAYSPACE", player.color, "public",
      {}, {})
end

-- =====================================================================
-- Deck/Zone Lookup + Container Transition Handling
-- =====================================================================

deck_guid_cache = deck_guid_cache or {
  Red = {},
  Blue = {},
  Green = {},
  Purple = {}
}

function normalizeDeckName(name_fragment)
  if not name_fragment then return nil end
  return tostring(name_fragment):lower()
end

function cacheDeckGuid(player_color, deck_name, obj)
  local key = normalizeDeckName(deck_name)
  if not key or not deck_guid_cache[player_color] then return end

  if obj and obj.getGUID and (obj.tag == "Deck" or obj.tag == "Card") then
    deck_guid_cache[player_color][key] = obj.getGUID()
  else
    deck_guid_cache[player_color][key] = nil
  end
end

function getCachedDeckByName(player_color, name_fragment)
  local key = normalizeDeckName(name_fragment)
  local cache = deck_guid_cache[player_color]
  if not key or not cache then return nil end

  local guid = cache[key]
  if not guid then return nil end

  local obj = getObjectFromGUID(guid)
  if not obj or (obj.tag ~= "Deck" and obj.tag ~= "Card") or not obj.interactable then
    cache[key] = nil
    return nil
  end

  local minBound, maxBound = getPlaymatBounds(player_color)
  if not isPointInBounds(obj.getPosition(), minBound, maxBound) then
    cache[key] = nil
    return nil
  end

  return obj
end

function findPlayerZoneByNameRemote(packet)
  return findPlayerZoneByName(packet[1], packet[2])
end

function findPlayerZoneByName(player_color, name_fragment)
  local playmat = getObjectFromGUID(playmats[player_color])
  if not playmat then return end

  local snap_offset = getSnapPosition(playmat, name_fragment:lower())

  if not snap_offset then return nil end  -- unknown type

  local targetPos = playmat.positionToWorld(snap_offset)

  return targetPos
end

function classifyPlayerDeck(deck, player_color)
  for _, target_deck_name in ipairs({"main","graveyard","banishment","material"}) do
    local deck_to_check = findPlayerDeckByName(player_color, target_deck_name)
    if deck_to_check == deck then
      return target_deck_name
    end
  end
end

function findPlayerDeckByNameRemote(packet)
  return findPlayerDeckByName(packet[1], packet[2])
end

function findPlayerDeckByName(player_color, name_fragment)
    local playmat = getObjectFromGUID(playmats[player_color])
    if not playmat then return end

    local cached = getCachedDeckByName(player_color, name_fragment)
    if cached then
      return cached
    end

    local minBound, maxBound = getPlaymatBounds(player_color)

    -- Try first by name matching
    for _, obj in ipairs(getAllObjects()) do
        local pos = obj.getPosition()
        if obj.tag == "Deck" and obj.interactable
        and obj.getName():lower():find(name_fragment:lower())
        and isPointInBounds(pos, minBound, maxBound) then
            cacheDeckGuid(player_color, name_fragment, obj)
            return obj
        end
    end

    -- If no deck with matching name, fallback to position check

    local snap_offset = getSnapPosition(playmat, name_fragment:lower())
    if not snap_offset then return nil end  -- unknown type

    local targetPos = playmat.positionToWorld(snap_offset)

    -- Find closest deck to the expected snap point
    local bestDeck = nil
    local bestDist = 1 -- usually like 0.3ish

    for _, obj in ipairs(getAllObjects()) do
        if obj.tag == "Deck" or obj.tag == "Card" and obj.interactable then
          local p1 = obj.getPosition()
          local p2 = targetPos
          p1.y = 0
          p2.y = 0
          local dist = (p1 - p2):magnitude()
          if dist < bestDist then

              bestDeck = obj
              bestDist = dist
          end
        end
    end

    if bestDeck then
      cacheDeckGuid(player_color, name_fragment, bestDeck)
    end
    return bestDeck
end

function placeNotShuffledMarker(obj, player_color)
  local markerGUID = notshuffledmarkers[player_color]
  local marker = getObjectFromGUID(markerGUID)
  if marker then
    local playmatGUID = playmats[player_color]
    local playmat = getObjectFromGUID(playmatGUID)

    if playmat then
      local rot = playmat.getRotation()
      marker.setRotation(rot)
      if(rot.y>90) then
        marker.setPosition(obj.getPosition() + Vector(6, 0, 0))
      else
        marker.setPosition(obj.getPosition() + Vector(-6, 0, 0))
      end
    end

    marker.setName("Not Shuffled Marker")
    marker.setVar("ownerColor", player_color)
  end
end

function sendNotShuffledMarkersAway(player_color)

  local markerGUID = notshuffledmarkers[player_color]
  local marker = getObjectFromGUID(markerGUID)
  local markerPos = marker.getPosition()
  if not marker then return end

  if (marker.getPosition().x>-100) then
    marker.setPosition(marker.getPosition() + Vector(-200, 0, 0))
  end
end

function onObjectRandomize(object, player_color)
    if object.tag ~= "Deck" then return end

    sendNotShuffledMarkersAway(player_color)

    local mainDeck = findPlayerDeckByName(player_color, "main")
end

local function hostHasAnyAttachment(host)
  if not host or not host.getAttachments then return false end
  return #(host.getAttachments() or {}) > 0
end

local function getLoadMenuObject()
  return getObjectFromGUID("7deec9")
end

local function callLoadMenuUnequipAll(host, player_color)
  if not host then return end
  local loadMenu = getLoadMenuObject()
  if not loadMenu then return end
  loadMenu.call("unequip_all", { host = host, player_color = player_color })
end

-- Container transitions and deck state/replay reconciliation.
function onObjectLeaveContainer(container, leavingObject)
    if not leavingObject or leavingObject.tag ~= "Card" then return end
    local cardName      = (leavingObject.getName() or ""):lower()
    local containerName = (container.getName()     or ""):lower()

    if container ~= nil and container.tag == "Deck" then
      local remainingCount = #(container.getObjects() or {})
      if remainingCount <= 2 and hostHasAnyAttachment(container) then
        callLoadMenuUnequipAll(container, getOwnerColor(container))
      end

      local isSpiritAction = false
      local cardIsFaceUp = leavingObject.getRotation().z<90
      local containerIsFaceUp = container.getRotation().z<90
      if containerIsFaceUp then -- for champion stacks
        local visibledeckentry = getVisibleDeckEntry(container)
        if visibledeckentry ~= nil then
          local slugoverride = slugify(visibledeckentry.name)
          inscriptCardRulesText(container, slugoverride)
        end
      end
      if cardName:find("spirit of") and containerName:find("material") then
        for _, color in ipairs({"Red", "Blue", "Green", "Purple"}) do
          local matDeck = findPlayerDeckByName(color, "material")
          if matDeck == container then
            isSpiritAction = true

            if GA_DGCrystalRecorder then
              if REPLAY_STATE==0 then -- finalized
                ReplayNet.clear()
              end
              REPLAY_STATE=1 -- recording
              GA_DGCrystalRecorder.call("refreshReplayState")
            end

            sendAnalytics("playedSpirit", Player[color])
            sendDeckSnapshotForReplay(color)
            ReplayNet.log("SPIRIT_PLAYED", color, cardIsFaceUp and "public" or "private",
              { deck = container.getName()}, {card=leavingObject} )
          end
        end
      end
      if not isSpiritAction then
        for _, color in ipairs({"Red", "Blue", "Green", "Purple"}) do
          if container == being_searched_decks[color] then
            for _, target_deck_name in ipairs({"main","graveyard","banishment","material"}) do
              local deck_to_check = findPlayerDeckByName(color, target_deck_name)
              if deck_to_check == container then
                ReplayNet.log("CARD_TUTORED_FROM_DECK", color, cardIsFaceUp and "public" or "private",
                  { deck = target_deck_name }, {card=leavingObject})
              end
            end
          elseif container == findPlayerDeckByName(color, "main") or container == findPlayerDeckByName(color, "material")  then
            ReplayNet.log("CARD_LEAVES_DECK", color, cardIsFaceUp and "public" or "private",
              { deck = container.getName() }, {card=leavingObject})
          end
        end
      end
    end
end

function getCardPositionWithinDeck(deck, card)
  if not deck or deck.tag ~= "Deck" or not card then
      return nil
  end

  local guid = card.getGUID()
  local objects = deck.getObjects()

  for i, entry in ipairs(objects) do
      if entry.guid == guid then
          return i, #objects
      end
  end

  return nil
end

function getOwnerColor(obj)
  for _, player_color in ipairs({"Red", "Blue", "Green", "Purple"}) do
    local minBoundPlaymat, maxBoundPlaymat = getPlaymatBounds (player_color)
    if isPointInBounds(obj.getPosition(), minBoundPlaymat, maxBoundPlaymat) then
      return player_color
    end
  end
end

card_home_deck_library = card_home_deck_library or {}

function recordCardHomeDeck(card, target_home_deck)
  if target_home_deck ~= "main" and target_home_deck ~= "material" then return end
  local home_deck = extractfromgmnotes(card, "home-deck")
  if home_deck ~= "sideboard" then return end

  local slug = slugify(card.getName())
  local uuid = extractfromgmnotes(card, "uuid")
  card_home_deck_library[slug] = target_home_deck
  card_home_deck_library[uuid] = target_home_deck
end

function tryObjectEnterContainer(container, enteringObject)
  if container and enteringObject then
    local ownerColor = getOwnerColor(container) or getOwnerColor(enteringObject)
    if container.tag == "Card" and enteringObject.tag == "Card" then
      if hostHasAnyAttachment(container) then
        callLoadMenuUnequipAll(container, ownerColor)
      end
    elseif container.tag == "Deck" and enteringObject.tag == "Card" then
      if hostHasAnyAttachment(enteringObject) then
        callLoadMenuUnequipAll(enteringObject, ownerColor)
      elseif hostHasAnyAttachment(container) then
        callLoadMenuUnequipAll(container, ownerColor)
      end
    end
  end

  if container.tag ~= "Deck" or enteringObject.tag ~= "Deck" then
    return true
  end

  local containerName = container.getName()
  local enteringName  = enteringObject.getName()

  -- Case A: main dropped onto packet
  if containerName == "" and (enteringName == "main" or enteringName == "material" or enteringName == "banishment" or enteringName == "graveyard") then
    local mainCount = #enteringObject.getObjects()
    local packetCards = container.getObjects()

    for i, entry in ipairs(packetCards) do
      ReplayNet.log("CARD_ENTERS_DECK", getOwnerColor(enteringObject), "public",
        { deck = enteringName, position = mainCount + i }, { card = getObjectFromGUID(entry.guid) })
      recordCardHomeDeck(getObjectFromGUID(entry.guid), enteringName)
    end
    return true
  end

  -- Case B: packet dropped onto main
  if containerName == "main" or containerName == "material" or containerName == "banishment" or containerName == "graveyard" then
    local sourceCards = enteringObject.getObjects()

    for i, entry in ipairs(sourceCards) do
      ReplayNet.log("CARD_ENTERS_DECK", getOwnerColor(container), "public",
        { deck = containerName, position = i }, { card = getObjectFromGUID(entry.guid) })
      recordCardHomeDeck(getObjectFromGUID(entry.guid), enteringName)
    end
    return true
  end

  -- Case C: packet dropped onto packet
  if true then
    local sourceCards = enteringObject.getObjects()

    local transferred_cards = {}
    ReplayNet.log("STACKS_COMBINED", getOwnerColor(container), "public",
      { source_stack_guid = enteringObject.guid, target_stack_guid = container.guid }, { })

    for i, entry in ipairs(sourceCards) do
      ReplayNet.log("CARD_ADDED_TO_STACK", getOwnerColor(container), "public",
        {stack_guid = container.guid}, {card = getObjectFromGUID(entry.guid)})
    end
    return true
  end
end

function setCardHomeDeck(card, homeDeck)
  if not card or card.tag ~= "Card" then return end

  local notes = card.getGMNotes()
  local data = {}

  if notes and notes ~= "" then
    data = parseGMNotes(notes) or {}
  end

  if data["home-deck"] == homeDeck then
    return -- already correct, avoid churn
  end

  data["home-deck"] = homeDeck
  card.setGMNotes(JSON.encode(data))
end

function onObjectEnterContainer(container, enteringObject)
  if container.tag == "Deck" and enteringObject.tag == "Deck" then
    local containerName = container.getName()
    local enteringName  = enteringObject.getName()

    if containerName == "" and enteringName ~= "" then
      container.setName(enteringName)
      local ownerColor = getOwnerColor(container)
      if ownerColor then
        cacheDeckGuid(ownerColor, enteringName, container)
      end
    end
  end
   if (container.tag == "Deck" and enteringObject.tag == "Card") then
      local isFaceUp = container.getRotation().z<90
      Wait.frames(function()

        local target_player_color = nil
        for _, player_color in ipairs({"Red", "Blue", "Green", "Purple"}) do
            local minBoundPlaymat, maxBoundPlaymat = getPlaymatBounds (player_color)
            if isPointInBounds(container.getPosition(), minBoundPlaymat, maxBoundPlaymat) then
                target_player_color = player_color
                for _, target_deck_name in ipairs({"main","graveyard","banishment","material","sideboard"}) do
                  local deck_to_check = findPlayerDeckByName(player_color, target_deck_name)
                  if deck_to_check == container then
                    recordCardHomeDeck(enteringObject, target_deck_name)
                    ReplayNet.log("CARD_ENTERS_DECK", player_color, isFaceUp and "public" or "private",
                     { deck=target_deck_name, position=getCardPositionWithinDeck(deck_to_check, enteringObject) }, {card=enteringObject})
                     local container_name = container.getName()
                     if not container_name:lower():find(target_deck_name) then
                         container.setName(container_name .. target_deck_name)
                     end
                     cacheDeckGuid(player_color, target_deck_name, container)
                    return
                  end
                end
            end
        end

        if target_player_color then
          local fieldGUID = playerfields[target_player_color]
          local isInFieldZone = objectIsInZone(container, getObjectFromGUID(fieldGUID))
          if isFaceUp and isInFieldZone then
            local visibleCard = getVisibleDeckEntry(container)
            local slugoverride = slugify(visibleCard.name)
            inscriptCardRulesText(container, slugoverride)
            ReplayNet.log("CARD_ADDED_TO_STACK", target_player_color, "public",
              {stack_guid = container.guid}, {card=enteringObject})
          end
        end
      end, 1)

   end
end

function extractfromgmnotes(obj, key)
  if not obj then return nil end

  local notes = nil

  if type(obj) == "userdata" and obj.getGMNotes then
    notes = obj.getGMNotes()

  elseif type(obj) == "table" then
    notes = obj.gm_notes
  end

  if not notes or notes == "" then return nil end

  local gmnotes = parseGMNotes(notes)
  return gmnotes[key]
end

local function getCardName(obj)
  if not obj then return nil end

  if type(obj) == "userdata" and obj.getName then
    local name = obj.getName()
    return (name ~= "") and name or nil

  elseif type(obj) == "table" then
    local name = obj.nickname or obj.name
    return (name and name ~= "") and name or nil
  end

  return nil
end

local function getCardIdAndFields(obj)
  if not obj then return nil end

  local notes = nil
  if type(obj) == "userdata" and obj.getGMNotes then
    notes = obj.getGMNotes()
  elseif type(obj) == "table" then
    notes = obj.gm_notes
  end

  local gmnotes = (notes and notes ~= "") and parseGMNotes(notes) or {}
  local uuid = gmnotes.uuid
  local image = gmnotes.image
  local home_deck = gmnotes["home-deck"]
  local name = getCardName(obj)

  if (not uuid or uuid == "") and (not name or name == "") then
    return nil
  end

  local id = nil
  if uuid and uuid ~= "" then
    id = uuid
  else
    id = slugify(name)
  end

  return id, uuid, name, image, home_deck
end

local function bump(out, id, uuid, name, image, home_deck)
  local cur = out[id]
  if not cur then
    out[id] = {
      name = name,
      uuid = uuid,
      image = image,
      ["home-deck"] = home_deck,
      count = 1
    }
    return
  end

  cur.count = cur.count + 1
  if not cur.uuid and uuid then cur.uuid = uuid end
  if not cur.name and name then cur.name = name end
  if not cur.image and image then cur.image = image end
  if not cur["home-deck"] and home_deck then cur["home-deck"] = home_deck end
end

local function accumulateFromObject(obj, out)
  if not obj then return end

  if obj.tag == "Deck" then
    for _, entry in ipairs(obj.getObjects()) do
      local id, uuid, name, image, home_deck = getCardIdAndFields(entry)
      if id then
        bump(out, id, uuid, name, image, home_deck)
      end
    end

  elseif obj.tag == "Card" then
    local id, uuid, name, image, home_deck = getCardIdAndFields(obj)
    if id then
      bump(out, id, uuid, name, image, home_deck)
    end
  end
end


local function collectLooseMaterialCards(player_color, out)
  local minBound, maxBound = getPlaymatBounds(player_color)

  for _, obj in ipairs(getAllObjects()) do
    if obj.tag == "Card" and obj.interactable then
      if isPointInBounds(obj.getPosition(), minBound, maxBound) then
        local id, uuid, name, image, home_deck = getCardIdAndFields(obj)
        if id then
          bump(out, id, uuid, name, image, home_deck)
        end
      end
    end
  end
end

-- =====================================================================
-- Replay Deck Snapshots + Reset Flow
-- =====================================================================

replay_snapshot_cache = replay_snapshot_cache or {
  Red = nil,
  Blue = nil,
  Green = nil,
  Purple = nil
}

local SNAPSHOT_ZONES = {"main", "material", "sideboard", "lesser_boon", "greater_boon", "song"}

function makeDeckSnapshotForReplay(playerColor)
  local snapshot = readDeckSnapshotFromOverlay(playerColor)
  if snapshot then
    local original = flattenSnapshot(snapshot)
    local sideboardObj = findPlayerDeckByName(playerColor, "sideboard")
    local liveSideboard = flattenLiveDeck(sideboardObj)
    local remaining = subtractSets(original, liveSideboard)

    local decklist = {
      main = {},
      material = {},
      sideboard = {},
      lesser_boon = {},
      greater_boon = {},
      song = {}
    }

    for id, entry in pairs(remaining) do
      local home = resolveHomeDeck(id, entry)
      if home ~= "sideboard" and decklist[home] then
        decklist[home][id] = {
          name = entry.name,
          uuid = entry.uuid,
          image = entry.image,
          ["home-deck"] = home,
          count = entry.count
        }
      end
    end

    for id, entry in pairs(liveSideboard) do
      decklist.sideboard[id] = {
        name = entry.name,
        uuid = entry.uuid,
        image = entry.image,
        ["home-deck"] = "sideboard",
        count = entry.count
      }
    end

    return decklist
  end

  local decklist = {
    main = {},
    material = {},
    sideboard = {},
    lesser_boon = {},
    greater_boon = {},
    song = {},
  }

  local mainDeck = findPlayerDeckByName(playerColor, "main")
  local materialDeck = findPlayerDeckByName(playerColor, "material")
  local sideboardDeck = findPlayerDeckByName(playerColor, "sideboard")

  accumulateFromObject(mainDeck, decklist.main)
  accumulateFromObject(materialDeck, decklist.material)
  accumulateFromObject(sideboardDeck, decklist.sideboard)

  collectLooseMaterialCards(playerColor, decklist.material)
  return decklist
end

local function resolveSnapshotHomeDeck(card, zoneName)
  if isAuxiliaryHomeDeck(zoneName) then return zoneName end

  if GA_EffectLibrary and GA_EffectLibrary.call then
    local entry = GA_EffectLibrary.call("getEntry", { slug = slugify(card.name), orientation = "front" })
    if entry and (entry["home_deck"] or entry["home-deck"]) then
      return entry["home_deck"] or entry["home-deck"]
    end
  end
  return zoneName
end

local function resolveSnapshotCardId(card, zoneName)
  if not card then return nil, nil end

  local uuid = card.uuid
  if (not uuid or uuid == "") and GA_EffectLibrary and GA_EffectLibrary.call then
    local entry = GA_EffectLibrary.call("getEntry", { slug = slugify(card.name), orientation = "front" })
    if entry and entry["default-uuid"] then
      uuid = entry["default-uuid"]
    end
  end

  if (not uuid or uuid == "") and zoneName == "song" then
    uuid = getShoutSpoilerUuid(card.image) or card.image
  end

  if uuid and uuid ~= "" then
    return uuid, uuid
  end

  local slug = slugify(card.name)
  if slug and slug ~= "" then
    return slug, nil
  end

  return nil, nil
end

local function addImportedCardToSnapshotZone(zoneMap, zoneOrder, card, zoneName)
  if not card then return end

  local id, resolvedUuid = resolveSnapshotCardId(card, zoneName)
  if not id or id == "" then
    return
  end

  local count = (card.quantity == 0 and 1) or (card.quantity or 1)
  local cur = zoneMap[id]
  if not cur then
    zoneMap[id] = {
      name = card.name,
      uuid = resolvedUuid,
      image = card.image,
      ["home-deck"] = resolveSnapshotHomeDeck(card, zoneName),
      count = count
    }
    table.insert(zoneOrder, id)
    return
  end

  cur.count = cur.count + count
  if not cur.name and card.name then cur.name = card.name end
  if not cur.uuid and resolvedUuid then cur.uuid = resolvedUuid end
  if not cur.image and card.image then cur.image = card.image end
end

function makeDeckSnapshotFromImportJson(json)
  local snapshot = {
    version = 2,
    main = {},
    main_order = {},
    material = {},
    material_order = {},
    sideboard = {},
    sideboard_order = {},
    lesser_boon = {},
    lesser_boon_order = {},
    greater_boon = {},
    greater_boon_order = {},
    song = {},
    song_order = {}
  }

  local cardsByZone = buildImportDeckSections(json)
  for _, zoneName in ipairs(SNAPSHOT_ZONES) do
    local zoneMap = snapshot[zoneName]
    local zoneOrder = snapshot[zoneName .. "_order"]
    for _, card in ipairs(cardsByZone[zoneName] or {}) do
      addImportedCardToSnapshotZone(zoneMap, zoneOrder, card, zoneName)
    end
  end

  return snapshot
end

function setDeckSnapshotForPlayer(playerColor, snapshot)
  replay_snapshot_cache[playerColor] = snapshot

  local overlay = getObjectFromGUID(playmatoverlays[playerColor])
  if not overlay then return end
  overlay.setGMNotes(JSON.encode(snapshot))
end

function sendDeckSnapshotForReplay(playerColor)
  local decklist = makeDeckSnapshotForReplay(playerColor)
  for deck_name, deck in pairs(decklist) do
    decklist[deck_name] = {}
    for card_key, card in pairs(deck) do
      decklist[deck_name][card_key] =
      {
        name = card.name,
        count = card.count
      }
    end
  end
  ReplayNet.log("DECK_SNAPSHOT", playerColor, "private", {
    decklist = decklist
  }, {})
end

function debugDumpMaterialDeck(player, value, id)
  if not player or not player.color then
    print("Debug Dump Mat: missing player context")
    return
  end

  local material = findPlayerDeckByName(player.color, "material")
  if not material then
    broadcastToColor("Debug Dump Mat: material deck not found.", player.color, {1, 0.5, 0.5})
    return
  end

  local ok, data = pcall(function() return material.getData() end)
  if not ok or not data then
    broadcastToColor("Debug Dump Mat: failed to read material deck data.", player.color, {1, 0.5, 0.5})
    return
  end

  local encoded = JSON.encode(data) or ""
  local objects = material.getObjects() or {}
  local contained = data.ContainedObjects or {}

  local containedDescBytes = 0
  local containedNotesBytes = 0
  local containedNicknameBytes = 0
  for _, obj in ipairs(contained) do
    containedDescBytes = containedDescBytes + #(obj.Description or "")
    containedNotesBytes = containedNotesBytes + #(obj.GMNotes or "")
    containedNicknameBytes = containedNicknameBytes + #(obj.Nickname or "")
  end

  local lines = {
    "Debug Dump Mat [" .. player.color .. "]",
    "Object=" .. tostring(material.tag) .. " Name=" .. tostring(material.getName() or ""),
    "Cards=" .. tostring(#objects) .. " SerializedBytes=" .. tostring(#encoded),
    "DeckDescBytes=" .. tostring(#(data.Description or "")) .. " DeckGMNotesBytes=" .. tostring(#(data.GMNotes or "")),
    "ContainedObjects=" .. tostring(#contained) .. " ContainedDescBytes=" .. tostring(containedDescBytes),
    "ContainedGMNotesBytes=" .. tostring(containedNotesBytes) .. " ContainedNicknameBytes=" .. tostring(containedNicknameBytes)
  }

  for _, line in ipairs(lines) do
    print(line)
    broadcastToColor(line, player.color, {0.7, 0.95, 1})
  end
end


function readDeckSnapshotFromOverlay(playerColor)
  local cached = replay_snapshot_cache[playerColor]
  if cached then
    return cached
  end

  local overlay = getObjectFromGUID(playmatoverlays[playerColor])
  if not overlay then return nil end

  local notes = overlay.getGMNotes()
  if not notes or notes == "" then return nil end

  local decoded = JSON.decode(notes)
  replay_snapshot_cache[playerColor] = decoded
  return decoded
end

function flattenSnapshot(snapshot)
  local out = {}

  for _, zone in ipairs(SNAPSHOT_ZONES) do
    for id, entry in pairs(snapshot[zone] or {}) do
      local cur = out[id]
      if not cur then
        out[id] = {
          name          = entry.name,
          uuid          = entry.uuid,
          image         = entry.image,
          count         = entry.count,
          ["home-deck"] = entry["home-deck"]
        }
      else
        cur.count = cur.count + entry.count
      end
    end
  end

  return out
end



function flattenLiveDeck(obj)
  local out = {}
  accumulateFromObject(obj, out)

  -- normalize to {id={name,uuid,count}}
  local norm = {}
  for id, entry in pairs(out) do
    norm[id] = {
      name  = entry.name,
      uuid  = entry.uuid,
      image = entry.image,
      ["home-deck"] = entry["home-deck"],
      count = entry.count,
    }
  end

  return norm
end


function subtractSets(a, b)
  local out = {}

  for id, entry in pairs(a) do
    local remaining = entry.count - (b[id] and b[id].count or 0)
    if remaining > 0 then
      out[id] = {
        name  = entry.name,
        uuid  = entry.uuid,
        image = entry.image,
        ["home-deck"] = entry["home-deck"],
        count = remaining
      }
    end
  end

  return out
end


local function toSpawnDeckCards(set)
  local cards = {}

  for _, entry in pairs(set) do
    table.insert(cards, {
      name     = entry.name,
      uuid     = entry.uuid,
      image    = entry.image,
      quantity = entry.count
    })
  end

  return cards
end

local function toSpawnDeckCardsByOrder(set, orderIds)
  local cards = {}
  local emitted = {}

  for _, id in ipairs(orderIds or {}) do
    local entry = set[id]
    if entry and entry.count > 0 and not emitted[id] then
      table.insert(cards, {
        name     = entry.name,
        uuid     = entry.uuid,
        image    = entry.image,
        quantity = entry.count
      })
      emitted[id] = true
    end
  end

  local leftovers = {}
  for id, entry in pairs(set) do
    if entry.count > 0 and not emitted[id] then
      table.insert(leftovers, id)
    end
  end
  table.sort(leftovers)

  for _, id in ipairs(leftovers) do
    local entry = set[id]
    table.insert(cards, {
      name     = entry.name,
      uuid     = entry.uuid,
      image    = entry.image,
      quantity = entry.count
    })
  end

  return cards
end

function resolveHomeDeck(id, snapshotEntry)
  if snapshotEntry and snapshotEntry["home-deck"] and snapshotEntry["home-deck"] ~= "sideboard" then
    return snapshotEntry["home-deck"]
  end

  if card_home_deck_library and card_home_deck_library[id] then
    return card_home_deck_library[id]
  end

  return nil
end


function computeResetDecksFromSnapshot(playerColor)
  local snapshot = readDeckSnapshotFromOverlay(playerColor)
  if not snapshot then return nil end

  local original = flattenSnapshot(snapshot)

  local sideboardObj = findPlayerDeckByName(playerColor, "sideboard")
  local liveSideboard = flattenLiveDeck(sideboardObj)

  -- remove live sideboard cards
  local remaining = subtractSets(original, liveSideboard)

  local resetSets = {
    main = {},
    material = {},
    lesser_boon = {},
    greater_boon = {},
    song = {},
  }

  for id, entry in pairs(remaining) do
    local home = resolveHomeDeck(id, entry)

    if resetSets[home] then
      resetSets[home][id] = entry
    end
  end

  local decks = {}
  for zone, cards in pairs(resetSets) do
    decks[zone] = toSpawnDeckCardsByOrder(cards, snapshot[zone .. "_order"])
  end
  return decks
end

local function spawnResetAuxiliaryDecks(decks, player)
  for _, zone in ipairs({"lesser_boon", "greater_boon", "song"}) do
    if #decks[zone] > 0 then
      spawnDeck(zone, decks[zone], player, false)
    end
  end
end


function deckDiffSpawn(player, value, button_id)
  local reset_decks = computeResetDecksFromSnapshot(player.color)

  resetLifeCounter(player.color)
  clearFieldAndHand(player, value, index)

  spawnDeck("material", reset_decks["material"], player, false)
  spawnDeck("main", reset_decks["main"], player, false)
  spawnResetAuxiliaryDecks(reset_decks, player)
end

lastResetTimes = {
  Red = 0,
  Blue = 0,
  Green = 0,
  Purple = 0
}

rebounceProtectionTime = 60

-- =====================================================================
-- Reset/Cleanup Flows
-- =====================================================================

function resetToGameStart(player, value, index)

    local now = os.time()
    if lastResetTimes[player.color] and now - lastResetTimes[player.color] > rebounceProtectionTime then
      sendAnalytics("GG Go Next", player.color)
      lastResetTimes[player.color] = now
    end

    local reset_decks = computeResetDecksFromSnapshot(player.color)

    resetLifeCounter(player.color)
    clearFieldAndHand(player, value, index)

    local materialDeck = spawnDeck("material", reset_decks["material"], player, false)
    local mainDeck = spawnDeck("main", reset_decks["main"], player, false)
    spawnResetAuxiliaryDecks(reset_decks, player)

    performResetFlourish(player, materialDeck, card_back)
    performResetFlourish(player, mainDeck, card_back)

    if GA_DGCrystalRecorder then
      REPLAY_STATE=2 -- Attract
      GA_DGCrystalRecorder.call("refreshReplayState")
    end

    ReplayNet.log("GG_GO_NEXT", player.color, "public",
      {}, {})
end

function performResetFlourish(player, deck, sleeve_url)
    if not deck or deck.tag ~= "Deck" then return end

    local count = #deck.getObjects()
    if count < 3 then return end

    local center = deck.getPosition()
    local radius = 5
    local fixedCount = 12
    local angleStep = (2 * math.pi) / fixedCount

    local total = math.min(count, 30)
    local cardsToAnimate = total - 2
    local animDuration = 0.5
    local delayPerCard = animDuration / cardsToAnimate

    for i = 1, cardsToAnimate do
        local angle = angleStep * i
        local offset = Vector(math.cos(angle) * radius, 2, math.sin(angle) * radius)
        local delay = (i - 1) * delayPerCard

        Wait.time(function()
            local ghost = spawnObject({
                type = "Card",
                position = center + offset,
                rotation = {0, 0, 180},
                scale = {0.95, 0.95, 0.95},
                sound = false,
                gm_notes = "Reset-Flourish"
            })

            if ghost then
                ghost.setCustomObject({
                  face = sleeve_url,
                  back = sleeve_url
                })

                ghost.setLock(true)
                ghost.setDescription("")
                ghost.setName("Reset-Flourish")

                Wait.time(function()
                    ghost.setPositionSmooth(center + Vector(0, 2 + i * 0.1, 0), false, true)
                end, 0.2)

                Wait.time(function()
                    if ghost then ghost.destruct() end
                end, 1.0)
            end
        end, delay)
    end
end


function clearFieldAndHand(player, value, index)
  local playmat = getObjectFromGUID(playmats[player.color])
  if not playmat then return end

  local minBound, maxBound = getPlaymatBounds(player.color)
  destroyEverythingInBounds(minBound, maxBound)

  -- destroy anything in *all* of their hand zones (hand 1 and hand 2)
  local p = Player[player.color]
  for handIdx = 1, p.getHandCount() do
    for _, obj in ipairs(p.getHandObjects(handIdx) or {}) do
      obj.destruct()
    end
  end
end

function getBoundsOfDeckZone (player_color, zoneName)
  local playmat = getObjectFromGUID(playmats[player_color])
  local localPos = getSnapPosition(playmat, zoneName)

  if playmat and localPos then

      local worldPos = playmat.positionToWorld(localPos)

      local halfSizeX = 2.0
      local halfSizeY = 2.0
      local halfSizeZ = 2.0

      local minBound = Vector(worldPos.x - halfSizeX, worldPos.y - halfSizeY, worldPos.z - halfSizeZ)
      local maxBound = Vector(worldPos.x + halfSizeX, worldPos.y + halfSizeY, worldPos.z + halfSizeZ)

      return minBound, maxBound

  end
end

function clearSideboardAndExtra(player, value, index)
  local additional_zones_to_clear = {
    "sideboard", "extra"
  }
  for _, zoneName in ipairs(additional_zones_to_clear) do
      local minBound, maxBound = getBoundsOfDeckZone( player.color, zoneName )
      if minBound then
        destroyEverythingInBounds(minBound, maxBound)
      end
  end
end

function getEverythingInBounds(minBound, maxBound)
  local listOfThings = {}
  for _, obj in ipairs(getAllObjects()) do

      local pos = obj.getPosition()
      local tag = obj.tag

      -- Check if the object is inside the playmat's area
      if isPointInBounds(pos, minBound, maxBound) then
          -- Delete only specific object types
          if tag == "Card" or tag == "Dice" or tag == "Chip" or tag == "Infinite" or tag == "Token" or tag == "Deck" or tag == "GoPiece" then
              if obj.interactable then
                listOfThings.append(obj)
              end
          end
      end
  end
  return listOfThings
end

function destroyEverythingInBounds(minBound, maxBound)
  -- Iterate through all objects and delete only cards, dice, and tokens
  for _, obj in ipairs(getAllObjects()) do

      local pos = obj.getPosition()
      local tag = obj.tag

      -- Check if the object is inside the playmat's area
      if isPointInBounds(pos, minBound, maxBound) then
          -- Delete only specific object types
          if tag == "Card" or tag == "Dice" or tag == "Chip" or tag == "Infinite" or tag == "Token" or tag == "Deck" or tag == "GoPiece" then
              if obj.interactable then
                obj.destroy()
              end
          end
      end
  end
end

function getPlaymatBounds(color)
  local mat    = getObjectFromGUID(playmats[color])
  if not mat then return end
  local b, c   = mat.getBounds(), mat.getPosition()
  local hx, hy, hz = b.size.x/2, 50, b.size.z/2
  return Vector(c.x - hx, c.y - hy, c.z - hz), Vector(c.x + hx, c.y + hy, c.z + hz)
end

function wakeUpEverythingOnPlaymat(player, value, index)
    local playmat = getObjectFromGUID(playmats[player.color])
    if not playmat then return end

    local minBound, maxBound = getPlaymatBounds (player.color)
    local minBoundBanish, maxBoundBanish = getBoundsOfDeckZone (player.color, "banishment")

    for _, obj in ipairs(getAllObjects()) do
        if obj.tag == "Card" and obj.interactable or obj.tag == "Deck" then
            local pos = obj.getPosition()

            if isPointInBounds(pos, minBound, maxBound) and not isPointInBounds(pos, minBoundBanish, maxBoundBanish) then

                local rot = obj.getRotation()
                local isFaceDown = isCardFaceDown(obj)

                local newRot = {
                    x = playmat.getRotation().x,
                    y = playmat.getRotation().y,
                    z = isFaceDown and 180 or 0
                }

                obj.setRotationSmooth(newRot)
            end
        end
    end

    ReplayNet.log("WAKE_UP_EVERYTHING", player.color, "public",
     {}, {})
end

function isPointInBounds(point, minBound, maxBound)
  if not point or not minBound or not maxBound then
    return false
  end

  return point.x >= minBound.x and point.x <= maxBound.x and
     point.y >= minBound.y and point.y <= maxBound.y and
     point.z >= minBound.z and point.z <= maxBound.z
end

function revealRandomMemoryCard(player, value, index)

  local memoryGuid = playermemoryzones[player.color]
  local memoryZone = getObjectFromGUID(memoryGuid)
  if memoryZone == nil then log("Memory Zone for player " .. player.color ..  " is nil.") return end

  local memoryCards = 0
  local memoryCheck = 0

  if (memoryZone.getObjects()) ~= nil then
    for _,item in ipairs(memoryZone.getObjects()) do
      if item.tag == "Card" and item.interactable then
        local rot = item.getRotation()
        if math.abs(item.getRotation().z) > 90 then
            memoryCards=memoryCards+1
        end
      end
    end
 end

 if memoryCards == 0 then
   log("No Face Down Cards in Memory")
 else
    local randomCard = math.random(memoryCards)
    for _,item in ipairs(memoryZone.getObjects()) do
      if item.tag == "Card" and item.interactable then
        if math.abs(item.getRotation().z) > 90 then
          memoryCheck = memoryCheck + 1
          if memoryCheck == randomCard then
            item.flip()
            log("Player " .. player.color .. " revealed a card at random: " .. item.name)
          end
        end
      end
    end
  end
end

function millTopCard(player, value, index)
  local playerColor= player.color
  local deck = findPlayerDeckByName(playerColor, "main")
  if not deck then return end
  local gravPos = findPlayerZoneByName( playerColor, "graveyard" )
  local target  = {x=gravPos.x, y=3, z=gravPos.z}

  local spawnPos = deck.getPosition() + Vector(0, 2, 0)
  local card = deck.takeObject({
    index    = 0,
    position = spawnPos,
    smooth   = false
  })
  local cardPosition = card.getPosition()

  local midTarget  = {x=(gravPos.x+cardPosition.x)/2, y=6, z=(gravPos.z+cardPosition.z)/2}

  local cardRot = card.getRotation()
  cardRot.z = 0
  card.setRotationSmooth(cardRot,false,true)
  Wait.time(function() card.setPositionSmooth(midTarget,false,true) end, 0.2)
  Wait.time(function() card.setPositionSmooth(target,false,true) end, 0.5)
  ReplayNet.log("CARD_FLIPPED", player.color, "public",
    {faceup=true}, { card=card })
end

function reorganizeMemory(player, value, index)
    local memoryGuid = playermemoryzones[player.color]
    local memoryZone = getObjectFromGUID(memoryGuid)
    if not memoryZone then
        log("Memory Zone for " .. player.color .. " is nil.")
        return
    end

    local memPos = memoryZone.getPosition()
    local memObjects = memoryZone.getObjects()
    local cardsInMemory = {}

    for _, obj in ipairs(memObjects) do
        if obj.tag == "Card" and obj.interactable then
            table.insert(cardsInMemory, obj)
        end
    end

    local count = #cardsInMemory
    if count == 0 then return end

    local baseCount = 7
    local baseSpacing = 3.2
    local maxWidth = (baseCount - 1) * baseSpacing  -- distance for 7 cards is 6 * 3.2 = 19.2
    local spacingSign = (memPos.z < 0) and -1 or 1
    local initial = (memPos.z > 0) and -9.5 or 9.5

    -- if count <= 7, use normal spacing; else shrink spacing so they all fit within the same total width
    local effectiveSpacing
    if count <= baseCount then
        effectiveSpacing = baseSpacing * spacingSign
    else
        effectiveSpacing = (maxWidth / (count - 1)) * spacingSign
    end

    for i, card in ipairs(cardsInMemory) do
        -- place them from left to right
        local offset = i - 1
        local finalPos = {
            x = memPos.x + initial + (offset * effectiveSpacing),
            y = memPos.y + 2,
            z = memPos.z
        }
        card.setPositionSmooth(finalPos)
    end
end

-- Helper: split any Deck in the zone into single cards, laid out in a line
function splitDecksInZone(zone)
    local pos = zone.getPosition()
    for _, obj in ipairs(zone.getObjects()) do
        if obj.tag == "Deck" then
            local contents = obj.getObjects() or {}
            local n        = #contents
            if n > 0 then
                local spacing = 0.6                       -- distance between cards
                local startX  = pos.x - spacing*(n-1)/2  -- center the line
                for i = 1, n do
                    local x = startX + (i-1)*spacing
                    obj.takeObject({
                        index    = 1,
                        position = { 4*x, pos.y + 2, pos.z+0.5 },
                        smooth   = false
                    })
                end
            end
            obj.destruct()
        end
    end
end

function reserveAndReorganizeMemory(player, value, index)
    -- 1) get the memory zone
    local memZone = getObjectFromGUID(playermemoryzones[player.color])
    if not memZone then
        log("Memory Zone for " .. player.color .. " is nil.")
        return
    end

    -- 2) split any decks into cards
    splitDecksInZone(memZone)

    -- 3) wait a moment for those new cards to appear
    Wait.time(function()
        local memPos = memZone.getPosition()

        -- 4) gather all cards now in memory
        local memoryCards = {}
        for _, o in ipairs(memZone.getObjects()) do
            if o.tag == "Card" and o.interactable then
                table.insert(memoryCards, o)
            end
        end
        local memCount = #memoryCards

        -- 5) find face-down cards in hand
        local handZone = getObjectFromGUID(playerhandzones[player.color])
        if not handZone then
            log("Hand Zone for " .. player.color .. " is nil.")
            return
        end
        local cardsToMove = {}
        for _, c in ipairs(handZone.getObjects() or {}) do
            if c.tag == "Card" and c.interactable and math.abs(c.getRotation().z) > 90 then
                table.insert(cardsToMove, c)
            end
        end
        local handCount = #cardsToMove

        -- 6) compute total and reorganize existing memory
        local totalCount = memCount + handCount
        reorganizeMemoryForTotal(memoryCards, memPos, totalCount)

        -- 7) if no new cards, we’re done
        if handCount == 0 then
            return
        end

        -- 8) otherwise wait a bit more, then move the new cards in place
        Wait.time(function()
            for i, card in ipairs(cardsToMove) do
                local offset   = memCount + (i - 1)
                local finalPos = getMemoryPosition(memPos, offset, totalCount)

                -- quick mid-air reposition
                local cp = card.getPosition()
                card.setPosition({
                    x = (cp.x + finalPos.x) / 2,
                    y = (cp.y + finalPos.y + 40) / 2,
                    z = (cp.z + finalPos.z) / 2,
                })
                card.setPositionSmooth(finalPos)
                local faceup = not isCardFaceDown(card)

                Wait.condition(function()
                  ReplayNet.log("CARD_DROPPED_MEMORY", player.color, faceup and "public" or "private",
                    {}, { card=card })
                 end,
                  function() return card and not card.isDestroyed() and not card.isSmoothMoving() end)
            end
        end, 0.5)

    end, 0.2)
end


-------------------------------------------------------------------------------
-- Helper: Reorganize existing memory cards for a future total
-------------------------------------------------------------------------------
function reorganizeMemoryForTotal(cardsInMemory, memPos, futureTotal)
    if #cardsInMemory == 0 then return end

    local spacingSign = (memPos.z < 0) and 1 or -1

    table.sort(cardsInMemory, function(a, b)
      return a.getPosition().x*spacingSign < b.getPosition().x*spacingSign
    end)

    local baseCount = 7
    local baseSpacing = 3.2
    local ySpacing = 0.05
    local maxWidth = (baseCount - 1) * baseSpacing


    local effectiveSpacing
    if futureTotal <= baseCount then
        effectiveSpacing = baseSpacing * spacingSign
    else
        effectiveSpacing = (maxWidth / (futureTotal - 1)) * spacingSign
    end

    -- same centered layout logic
    local startOffset = (futureTotal - 1) / 2
    local initial = memPos.x - startOffset * effectiveSpacing
    local yPos = memPos.y + 1
    local zPos = memPos.z

    for i, card in ipairs(cardsInMemory) do
        local offset = (i - 1)
        local finalPos = {
            x = initial + offset * effectiveSpacing,
            y = yPos + offset * ySpacing,
            z = zPos
        }
        card.setPositionSmooth(finalPos)
    end
end

-------------------------------------------------------------------------------
-- Helper: Calculate final position for a new card offset
-------------------------------------------------------------------------------
function getMemoryPosition(memPos, offset, futureTotal)
    local baseCount = 7
    local baseSpacing = 3.2
    local maxWidth = (baseCount - 1) * baseSpacing
    local spacingSign = (memPos.z < 0) and 1 or -1

    local effectiveSpacing
    if futureTotal <= baseCount then
        effectiveSpacing = baseSpacing * spacingSign
    else
        effectiveSpacing = (maxWidth / (futureTotal - 1)) * spacingSign
    end

    local startOffset = (futureTotal - 1) / 2
    local initialX = memPos.x - startOffset * effectiveSpacing
    return {
        x = initialX + offset * effectiveSpacing,
        y = memPos.y + 2,
        z = memPos.z
    }
end


function recollectMemory(player, value, index)

  local memoryGuid = playermemoryzones[player.color]
  local memoryZone = getObjectFromGUID(memoryGuid)

  if memoryZone == nil then log("Memory Zone for player " .. player.color ..  " is nil.") return end


  if (memoryZone.getObjects()) ~= nil then
    for _,item in ipairs(memoryZone.getObjects()) do
      if item.tag == "Card" and item.interactable then
        item.deal(1,player.color)
      elseif item.tag == "Deck" and item.interactable then
        item.deal(99, player.color)
      end
    end
  end

end

function transformCardWhenStable(obj, newState, thenFn)
  if not obj or obj.isDestroyed() then return end

  local newObj

  local function stable(o)
    return o
      and not o.isDestroyed()
      and not o.isSmoothMoving()
      and not o.spawning
  end

  local function afterSettled()
    if thenFn then thenFn(newObj) end
  end

  local cur = obj.getStateId()
  if cur ~= newState then
    newObj = obj.setState(newState)
    -- First: wait for state to actually change + settle
    Wait.condition(function()
     -- After condition succeeds, do side effects
      Wait.time(function()
        waitUntilStable(newObj, function()
          inscriptCardRulesText(newObj)
          afterSettled()
        end)
      end, 0.05)
    end, function()
      return stable(newObj) and newObj.getStateId() == newState
    end)
  end
end



function getLastStateIndex(obj)
  local states = obj.getStates()
  if states ~= nil then
    return #states+1
  end
  return 1
end

local function hasGameplayObjectOnPlaymat(player_color)
  local minBound, maxBound = getPlaymatBounds(player_color)

  for _, obj in ipairs(getAllObjects()) do
    if obj.interactable then
      local tag = obj.tag
      if tag == "Card" or tag == "Deck" or tag == "Token" or tag == "Dice" or tag == "Chip" or tag == "GoPiece" or tag == "Infinite" then
        if isPointInBounds(obj.getPosition(), minBound, maxBound) then
          return true
        end
      end
    end
  end

  return false
end


-- =====================================================================
-- TTS Object Event Handlers
-- =====================================================================

function onObjectLeaveZone(zone, obj)
  if not obj or obj.tag ~= "Card" or (obj.getName() == "Quick Actions Panel" ) then return end
  for player_color, z in pairs(playerhandzones) do
    if zone == getObjectFromGUID(z) then
      if hasGameplayObjectOnPlaymat(player_color) then
        ReplayNet.log("CARD_LEAVES_HAND", player_color, "private",
          {}, { card=obj })
      end
    end
  end
  if obj.getStateId() == getLastStateIndex(obj) then
    if zone.getName() == "Field" then
      for player_color, z in pairs(playerfields) do
        if zone == getObjectFromGUID(z) then
          if not obj.isDestroyed() then
            local lastIdx = getLastStateIndex(obj)
            if lastIdx and lastIdx > 1 and obj.getStateId() > 1 then
              transformCardWhenStable(obj, 1, function(newObject)
                ReplayNet.log("CARD_TRANSFORMED", player_color, "public",
                  {orientation="front"}, {card=newObject})
              end)
            end
          end
        end
      end
    end
  end
end

cachedCardJson = {}
allowPullFromIndex = true

local function inscriptWhenStable(o)
  Wait.condition(function() inscriptCardRulesText(o) end,
    function() return o and not o.isDestroyed() and not o.isSmoothMoving() and not o.spawning end)
end

function inscriptCardRulesText(obj, slugoverride)
  local name, orientation = slugoverride or subjectCardName(obj)
  local slug = slugify(name)

  local ok, effect = pcall(function()
    return GA_EffectLibrary and GA_EffectLibrary.call("getEntry", { slug = slug, orientation = orientation })["effect"]
  end)
  if ok and effect and obj and not obj.isDestroyed() then
    pcall(function() obj.setDescription(effect) end)
  end
end

being_searched_decks={
  Red=nil,
  Blue=nil,
  Green=nil,
  Purple=nil
}

function onObjectSearchStart(object, player_color)
  being_searched_decks[player_color]=object
end

function onObjectSearchEnd(object, player_color)
  being_searched_decks[player_color]=nil
end


function onObjectEnterZone(zone, obj)
    if not (obj.tag == "Card" or obj.tag == "Deck") then return end
    if obj.getName() == "Reset-Flourish" then return end
    if not obj.hasTag("StatusToken") then
        if obj.tag == "Card" and zone.getName() == "MaterialDeckZone" and obj.getStateId() ~= 1 then
          for player_color, z in pairs(playermaterialdeckzones) do
            if zone == getObjectFromGUID(z) then
              local lastIdx = getLastStateIndex(obj)
              if lastIdx and lastIdx > 1 and obj.getStateId() > 1 then
                transformCardWhenStable(obj, 1, function(newObject)
                  ReplayNet.log("CARD_TRANSFORMED", player_color, "public",
                    {orientation="front"}, {card=newObject})
                end)
              end
            end
          end
        end
        if zone.getName() == "Field" then
          Encoder.call("APIencodeObject", { obj = obj })
        end
    end

    if not obj or obj.tag ~= "Card" then return end

    local faceup = not isCardFaceDown(obj)
    local gm_notes = parseGMNotes(obj.getGMNotes())

    local colors_to_iterate = isFourPlayerMode() and {"Red", "Blue", "Green", "Purple"} or {"Red", "Blue"}

    for _, color in ipairs(colors_to_iterate) do
      if zone.guid == playerhandzones[color] then
        ReplayNet.log("CARD_ENTERS_HAND", color, "private",
          { faceup = faceup },{card = obj} )
      elseif zone.guid == playerglimpsezones[color] then
        ReplayNet.log("CARD_ENTERS_PEEK", color, "private",
          { faceup = faceup },{card = obj} )
      elseif zone.guid == playerfields[color] and obj.getVelocity() == vector(0, 0, 0) then -- Hack to detect direct drops T-T
        if gm_notes.spawned then
            -- do nothing for now -the card was not tutored, it was spawned.
        elseif obj.getStateId()>1 then
            -- do nothing, the card was not tutoried, it was state swapped
        else
            ReplayNet.log("CARD_TUTORED_TO_FIELD", color, faceup and "public" or "private",
              { faceup = faceup },{card = obj} )
        end
      end
    end



end

local function findCardUnderObject(obj)
  if not obj then return nil end

  local hits = Physics.cast({
    origin       = obj.getPosition() + Vector(0, 0.2, 0),
    direction    = {0, -1, 0},
    max_distance = 7,
    type         = 3, -- box
    size         = {.4, 0.2, .4},
    debug        = true,
  })

  local best = nil
  local bestY = -math.huge

  for _, hit in ipairs(hits) do
    local hitObj = hit.hit_object
    if hitObj
      and hitObj.tag == "Card"
      and hitObj.interactable
      and not hitObj.is_face_down
      and hitObj.getPosition().y < obj.getPosition().y
    then
      local y = hitObj.getPosition().y
      if y > bestY then
        best = hitObj
        bestY = y
      end
    end
  end
  return best
end

local tokensLastCards = {}

function waitUntilPhysicsSettled(obj, thenFn)
  if not obj or obj.isDestroyed() then return end

  local stillFrames = 0

  Wait.condition(
    function()
      thenFn(obj)
    end,
    function()
      if not obj or obj.isDestroyed() then return false end
      if not obj.getVelocity then return false end

      local v = obj.getVelocity()
      if v and v:magnitude() < 0.01 then
        stillFrames = stillFrames + 1
      else
        stillFrames = 0
      end

      return stillFrames >= 3
    end
  )
end

function onObjectDrop(player_color, droppedObject)
    -- First: if they dropped a Quick Actions Panel itself, ignore
    if droppedObject.getName() == "Quick Actions Panel" then
        return
    end

    if droppedObject.tag == "Dice"then
      local card = findCardUnderObject(droppedObject)
      if not card then
        if tokensLastCards[droppedObject.guid] then
          local card = getObjectFromGUID(tokensLastCards[droppedObject.guid])
          if not card then return end
          local object_guid   = droppedObject.guid
          ReplayNet.log("DIE_REMOVED_FROM_CARD", player_color, "public",
            {die_guid=object_guid}, {card=card} )
          tokensLastCards[droppedObject.guid] = nil
        end
      return end
      local object_guid   = droppedObject.guid
      ReplayNet.log("DIE_PLACED_ON_CARD", player_color, "public",
        {die_guid=object_guid, value=droppedObject.getValue(), identity=droppedObject.getName() }, { card=card })
      tokensLastCards[droppedObject.guid] = card.guid
    end

    if droppedObject.tag == "GoPiece" or droppedObject.hasTag("StatusToken") then
      local card = findCardUnderObject(droppedObject)
      if not card then
        if tokensLastCards[droppedObject.guid] then
          local card = getObjectFromGUID(tokensLastCards[droppedObject.guid])
          if not card then return end
          ReplayNet.log("MARKER_REMOVED_FROM_CARD", player_color, "public",
            { marker_guid = droppedObject.guid }, { card = card })
          tokensLastCards[droppedObject.guid] = nil
        end
        return
      end
      ReplayNet.log("MARKER_PLACED_ON_CARD", player_color, "public",
        { marker_guid = droppedObject.guid, identity=droppedObject.getName() }, {card=card})
      tokensLastCards[droppedObject.guid] = card.guid
      return
    end

    -- Bottoming cards or decks
    if droppedObject.tag == "Card" or droppedObject.tag == "Deck" then
        local name = droppedObject.getName()
        local rotation = droppedObject.getRotation()
        local fieldGUID = playerfields[player_color]
        if not fieldGUID then return end
        if name ~= "Reset-Flourish" and rotation.z<90 and objectIsInZone(droppedObject, getObjectFromGUID(fieldGUID)) then
          inscriptWhenStable(droppedObject)
        end
        for _, obj in ipairs(getAllObjects()) do
            if obj.getName() == "Quick Actions Panel" then
                if obj.getScale().x ~= 1.0 then
                    local quickBottomPosition = obj.positionToWorld({-2.8,0,0})
                    local distance = (droppedObject.getPosition() - quickBottomPosition):magnitude()
                    if distance < 3.3 then
                        handleBottomDeck(droppedObject, player_color)
                        return
                    end
                end
            end
        end
    end

    -- Auto-rename decks dropped onto playmat --- do this part for main, GY, banishment, and materialm,
    if droppedObject.tag == "Deck" then
      for _, zone in ipairs({"main","graveyard","banishment","material"}) do
        local minBound, maxBound = getBoundsOfDeckZone(player_color, zone)
        local pos = droppedObject.getPosition()
        if isPointInBounds(pos, minBound, maxBound) then
            local name = droppedObject.getName()
            if not name:lower():find(zone) then
                droppedObject.setName(name .. zone)
            end
            cacheDeckGuid(player_color, zone, droppedObject)
        end
      end
    end

    -- CARD ONLY FROM HERE
    if (droppedObject.tag ~= "Card") then return end -- and (obj.tag ~= "Deck")

    waitUntilPhysicsSettled(droppedObject, function(resultObj)

        local faceup = not isCardFaceDown(resultObj)

        -- otherwise, card still exists → check memory
        local playermemoryzone = getObjectFromGUID(playermemoryzones[player_color])
        if playermemoryzone and objectIsInZone(resultObj, playermemoryzone) then
          ReplayNet.log("CARD_DROPPED_MEMORY", player_color, faceup and "public" or "private",
            {faceup=faceup}, {card=resultObj})
          return
        end

        -- check field
        local is_transformed = resultObj.getStates() and resultObj.getStateId() > 1

        local playerfield = getObjectFromGUID(playerfields[player_color])
        if playerfield and objectIsInZone(resultObj, playerfield) then
          ReplayNet.log("CARD_DROPPED_FIELD", player_color, (faceup or is_transformed) and "public" or "private",
            {faceup=faceup}, {card=resultObj})
          return
        end

        --Is it the first card in a new deck?
        local deck_name = classifyPlayerDeck(resultObj, player_color)
        if deck_name then
          ReplayNet.log("CARD_ENTERS_DECK", player_color, faceup and "public" or "private",
           { deck=deck_name, position=1 }, {card=resultObj})
          return
        end

      end)

end

function onObjectDestroy(destroyedObject)
  if destroyedObject and destroyedObject.getGUID then
    local destroyedGuid = destroyedObject.getGUID()
    for _, player_color in ipairs({"Red", "Blue", "Green", "Purple"}) do
      local cache = deck_guid_cache[player_color]
      if cache then
        for deck_name, guid in pairs(cache) do
          if guid == destroyedGuid then
            cache[deck_name] = nil
          end
        end
      end
    end
  end

  if not destroyedObject or not destroyedObject.getPosition then return end
  local okPos, destroyedPos = pcall(function()
    return destroyedObject.getPosition()
  end)
  if not okPos or not destroyedPos then return end

  for _, player_color in ipairs({"Red", "Blue", "Green", "Purple"}) do
    local minBoundPlaymat, maxBoundPlaymat = getPlaymatBounds (player_color)
    if isPointInBounds(destroyedPos, minBoundPlaymat, maxBoundPlaymat) then
      if destroyedObject.tag == "Dice"then
        local card = getObjectFromGUID(tokensLastCards[destroyedObject.guid])
        if not card then return end
        local object_guid   = destroyedObject.guid
        ReplayNet.log("DIE_REMOVED_FROM_CARD", player_color, "public",
          { die_guid=object_guid}, {card=card})
        tokensLastCards[destroyedObject.guid] = nil
      end
      if destroyedObject.tag == "GoPiece" or destroyedObject.hasTag("StatusToken") then
        local card = findCardUnderObject(destroyedObject)
        if not card then return end
        local object_guid   = destroyedObject.guid
        ReplayNet.log("MARKER_REMOVED_FROM_CARD", player_color, "public",
          { marker_guid=object_guid }, {card=card})
        tokensLastCards[destroyedObject.guid] = nil
      end
    end
  end
end

function onDieSetValueRemote(params)
  onDieSetValue(params.die, params.player_color, params.number)
end

function onDieSetValue(die, player_color, number)
  if die.tag == "Dice"then
    local card = getObjectFromGUID(tokensLastCards[die.guid])
    if not card then return end
    local object_guid   = die.guid
    ReplayNet.log("DIE_VALUE_SET_ON_CARD", player_color, "public",
      {die_guid=object_guid, value=number}, {card=card})
  end
end

function onDieSetIdentityRemote(params)
  onDieSetIdentity(params.die, params.player_color, params.number)
end

function onDieSetIdentity(die, player_color, number)
  if die.tag == "Dice"then
    local card = getObjectFromGUID(tokensLastCards[die.guid])
    if not card then return end
    local object_guid   = die.guid
    ReplayNet.log("DIE_IDENTITY_SET_ON_CARD", player_color, "public",
      { die_guid=object_guid, identity=die.getName() }, {card=card})
  end
end

function onMarkerSetIdentityRemote(params)
  onMarkerSetIdentity(params.marker, params.player_color)
end

function onMarkerSetIdentity(marker, player_color)
  if marker.tag == "GoPiece" or marker.hasTag("StatusToken") then
    local card = getObjectFromGUID(tokensLastCards[marker.guid])
    if not card then return end
    ReplayNet.log("MARKER_IDENTITY_SET_ON_CARD", player_color, "public",
      { marker_guid = marker.guid, identity = marker.getName() }, { card = card })
  end
end

function handleBottomDeckRemote(packet)
  handleBottomDeck(packet[1], packet[2])
end

function handleBottomDeck(droppedObject, player_color)
    local deck = findPlayerDeckByName(player_color, "main")
    local deckPos = nil
    if deck then
        deckPos = deck.getPosition()
    else
        broadcastToColor("Cannot find your main deck - making a new one!", player_color, {0.8,0.8,0.8})
        deckPos = findPlayerZoneByName(player_color, "main")
    end

    if droppedObject.tag == "Deck" then
      for _, card in ipairs(droppedObject.getObjects()) do
        if card then
          ReplayNet.log("CARD_RECYCLE", player_color, "public",
            {}, { card=card })
        end
      end
    else
        if droppedObject then
          ReplayNet.log("CARD_RECYCLE", player_color, "public",
            {}, { card=droppedObject })
        end
    end

    local liftedPos = Vector(deckPos.x, 4, deckPos.z)  -- Lift even higher

    if deck then
      -- Step 1: Lock and Lift the deck
      deck.setLock(true)
      deck.setPositionSmooth(liftedPos, false, true)
    end

    Wait.time(function()
        -- Flip face-up cards face-down
        if not droppedObject.is_face_down then
            droppedObject.flip()
        end
        -- Step 2: Move dropped object under deck
        droppedObject.setPositionSmooth(Vector(deckPos.x, 2, deckPos.z), false, true)


        Wait.time(function()
            if deck then
              -- Step 3: Move deck back down
              deck.setLock(false)
              deck.setPositionSmooth(Vector(deckPos.x, 2, deckPos.z), false, true)
            end

            -- Step 4: After short delay, unlock the deck
            Wait.time(function()


                -- Step 5: Correct the name afterward
                Wait.time(function()
                    local newDeck = findPlayerDeckByName(player_color, "main")
                    if newDeck then
                        local name = newDeck.getName()
                        if not name:lower():find("main") then
                            newDeck.setName(name .. "main")
                        end
                    end
                end, 0.5)

            end, 0.6)

        end, 0.5)

    end, 0.5)

end

function waitUntilStable(obj, fn)
  if not obj or obj.isDestroyed() then return end
  Wait.condition(fn, function()
    return obj
      and not obj.isDestroyed()
      and not obj.isSmoothMoving()
      and not obj.spawning
  end)
end

function onObjectRotate(rotated_object, spin, flip, player_color, old_spin, old_flip)
  if not rotated_object then return end
  if rotated_object.tag ~= "Card" and rotated_object.tag ~= "Deck" then return end

  local faceup = flip ~= 180
  local isTapped = not ((old_spin > 45) and math.abs(old_spin - 180) > 45)

  local fieldGUID = playerfields[player_color]
  if not fieldGUID then return end

  -- Check if the card should transform or not
  local wasTransform = false
  if faceup == false and rotated_object.tag == "Card" then
    local inField = false
    local zones = rotated_object.getZones() or {}
    for _, z in ipairs(zones) do
      if z.guid == fieldGUID then inField = true; break end
    end
    if inField then
      waitUntilStable(rotated_object, function()
        local lastIdx = getLastStateIndex(rotated_object)
        if lastIdx and lastIdx > 1 and rotated_object.getStateId() ~= lastIdx then
          transformCardWhenStable(rotated_object, lastIdx, function(newObject)
            ReplayNet.log("CARD_TRANSFORMED", player_color, "public",
              {orientation="frontback"}, {card=newObject})
          end)
        end
      end)
    end
  end

  local is_transformed = rotated_object.getStates() and rotated_object.getStateId() > 1

  if(flip~=old_flip)then
    ReplayNet.log("CARD_FLIPPED", player_color, (faceup or is_transformed) and "public" or "private",
      { faceup = faceup }, {card=rotated_object} )
  end
  if rotated_object.tag == "Card" and (spin~=old_spin)then
    ReplayNet.log("CARD_ROTATED", player_color, (faceup or is_transformed) and "public" or "private",
      { rested = isTapped, faceup = faceup }, {card=rotated_object} )
  elseif rotated_object.tag == "Deck" and (spin~=old_spin)then
    ReplayNet.log("STACK_ROTATED", player_color, (faceup or is_transformed) and "public" or "private",
      { rested = isTapped, faceup = faceup }, {card=rotated_object} )
  end

  -- tiny delay helps ensure name/state/description are all “live”
  Wait.time(function()
    waitUntilStable(rotated_object, function()
      inscriptCardRulesText(rotated_object)
    end)
  end, 0.05)

end

-- =====================================================================
-- UI Selection / Index / Tutor Utilities
-- =====================================================================

function linkToDeckBottom(player, value, index)
  broadcastToColor("Drop cards here to send them to the bottom of your main deck!", player.color, {255,0,0})
end

function selectPlaymat(player, value, id)
  local playmatURLs = {
          ["Black GA"] = "https://steamusercontent-a.akamaihd.net/ugc/14211659387223185286/FB0C35E72925B4DB17212E5AC7BAB19BC61A36C1/",
          ["Arisanna"] = "https://steamusercontent-a.akamaihd.net/ugc/11901204711413625779/B0F3B8813E63CA1BE09DB7CB64DF5882FA30319B/",
          ["Diana"] = "https://steamusercontent-a.akamaihd.net/ugc/14090345314454859862/9792FD80BCEB0289914ABFD3940AAA2CE1A88CA0/",
          ["Tonoris"] = "https://steamusercontent-a.akamaihd.net/ugc/10411458735809392115/7A288BAEBEEB943536206BDE0A50EB033BC8B2FC/",
          ["Liminal Guide"] = "https://steamusercontent-a.akamaihd.net/ugc/16474385305275212987/2DC4BE2B11D540FEBAD0C0070C5BFE13B2FB6909/",
          ["Tricastles"] = "https://steamusercontent-a.akamaihd.net/ugc/14928816797804784766/345C77A1DA280AA673B62C1361514D900AB34A9C/",
          ["Tea Party"] = "https://steamusercontent-a.akamaihd.net/ugc/16966428356840180871/94928CA4F955392508AD48C3FEE9CE9C713DBD0A/",
      }

      local name = tostring(id)
      local url = playmatURLs[name]
      if url then
          UI.setAttribute("playmat_input", "text", url)
          setPlaymatImage(player, url)
      else
          broadcastToAll("Unknown playmat: " .. name, {1,0,0})
      end
  end

lastSleeveInputWasMain = false

function selectSleeve(player, value, id)
  local sleeveURLs = {
          ["Lorraine"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820642128650/8090E6E580C110C2A504F20E34FF1DA14F3474AD/",
          ["Rai"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820642303524/E1E9C89E7737B662AC1D0D3D9B7CEA1CD68CDFCB/",
          ["Silvie"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820641183625/4D5A90A448637EE7737E96A4E6A1FECDBBE65F48/",
          ["Zander"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820642371517/592E4B4C38CFEFB5BF24ACB2930508060E1DA542/",
          ["Allen"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820642357446/5D7ED67C5C547BFDBAE959DC37B63BB8599E9C51/",
          ["Merlin"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820641183554/ABBEF9A8FBB08AB0D0BE8BA78EB23652BC62D012/",
          ["Mordred"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820642357716/C71E85D675F077A6B6B00F48A682FA623D3C5338/",
          ["Tristan"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820641183654/E1D865805D939FB6C2AD6E0389E7B3ED39CA69A1/",
          ["Arisanna"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820641197658/366D6F77EA0D307D68DEBAC28B05F4977CF6C319/",
          ["Diana"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820641197698/AB469A8F47B1E593389EB886EF9DFC18E36A8AB7/",
          ["Tonoris"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820641197629/672CD365E76778A24C95E157A6F2D8B9ADB50D88/",
          ["Nico"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820642153354/0A7054769BAF08D73C233F0CABD0680E85EE2405/",
          ["Polkhawk"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820642160300/F02D48E73EB50C450776A58D34850C481ECD1CB6/",
          ["Vanitas"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820642160265/D27A9BD6206FFB39EB3DE1DA52C46FA2EC9A41CA/",
          ["Jin"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820641183587/2C9EF590E0C2AED9211C35CFC4BF83103D2AB239/",
          ["Kongming"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820641183595/F0A276A933AF4B6D9E5B88830FAB0E1C9CCECCF4/",
          ["Diao Chan"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820641183583/6ABAE834900D804BE46B87C7B1861DA295D3CF1A/",
          ["Guo Jia"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820641183607/8EF51BFA344C52BF8620496E18CD1522A4A1289B/",
          ["Ciel"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820642382376/8752F4E606D34971BCD9C2899B01A4A751818784/",
          ["Moonpiercer"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820642372042/2EC5AD4998A58E0AEF4EAF41D7A8D682526682AD/",
          ["Worlds Blue"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820641197575/4ADC16E5A7B9E079D16331C04ACC14174CDD7CAD/",
          ["Worlds Red"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820641197521/8C9EAAFF0028E6AE59D43953E0E3BF8C3834FDBB/",
          ["Frostbind"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820642405421/06E18F5D9D3761958941F9FE659BFDB57F409452/",
          ["Dahlia"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820640978227/524588F9858F40CF4436E32FA4C467E444B7CF88/",
          ["Rose"] = "https://steamusercontent-a.akamaihd.net/ugc/1797820640978197/256869051651EAB7CD2873EE30FC354BDAB23AA3/",
          ["True Champ"] = "https://steamusercontent-a.akamaihd.net/ugc/17105425714156301418/22DFB9BAA466E38A2105B01ED2309C770D494FDA/",
          ["Chess Club"] = "https://steamusercontent-a.akamaihd.net/ugc/11341689993305798342/2AA2706E9BF9470CA7735E1760E57C69B61660CC/",
          ["Maindeck"] = "https://steamusercontent-a.akamaihd.net/ugc/10352463346810835761/FC9BA19E28767B192F3428BE7E819EE1510EC0A4/",
          ["Creative Shock"] = "https://steamusercontent-a.akamaihd.net/ugc/12852568587522785659/1799B220B75E63E928A96AF31FE2FFB3CBD69CF3/",
          ["Apex"] = "https://steamusercontent-a.akamaihd.net/ugc/14619862711092582963/6F2F0365E302DAEC6A75AF05E078C3C0E7A20415/",
          ["Grey Wolf"] = "https://steamusercontent-a.akamaihd.net/ugc/17962936717221986166/D5114398B63C9376C69B24A087ACBE40EDC108FC/",
      }

      local name = tostring(id)
      local url = sleeveURLs[name]
      if url then
          if lastSleeveInputWasMain then
              UI.setAttribute("material_deck_sleeve_input", "text", url)
              setMaterialDeckSleeve(player, url)
          else
              UI.setAttribute("sleeve_input", "text", url)
              setSleeve(player, url)
          end
          lastSleeveInputWasMain = not lastSleeveInputWasMain
      else
          broadcastToAll("Unknown sleeve: " .. name, {1,0,0})
      end
  end

  -- ---------- helpers ----------
  local function urlencode(s)
    return (tostring(s):gsub("\n", "\r\n"):gsub("([^%w _%-%.~])", function(c)
      return string.format("%%%02X", string.byte(c))
    end):gsub(" ", "%%20"))
  end

  local function clean(s)
    s = (s or ""):lower()
    s = s:gsub("[%p]", " "):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    return s
  end


  GA_NameIndex = GA_NameIndex or nil

  local function buildGANameIndex()
    local lib = GA_EffectLibrary or Global.getVar("GA_EffectLibrary")
    if not lib then
      print("ERROR: GA_EffectLibrary not set")
      return false
    end

    local ok, map = pcall(lib.call, "getMap")
    if not ok or not map then
      print("ERROR: getMap() failed on GA_EffectLibrary")
      return false
    end

    local index = {}

    for key, entry in pairs(map) do
      local slug = key:match("^(.-)$")
      if slug and entry and entry.name then
        table.insert(index, {
          slug = slug,
          name = entry.name,
          uuid = entry["default-uuid"],
          ["home-deck"] = entry["home-deck"]
        })
      end
    end

    GA_NameIndex = index
    print("GA name index built with " .. tostring(#index) .. " entries.")
    return true
  end


  -- rankName (Riftbound-style)
  -- 1   exact match
  -- 2.x full-word match, biased by earlier word index
  -- 3.x word startswith, biased by earlier word index
  -- 4.x contains, biased by earliest position
  -- 100 fallback
  local function rankName(name, q)
    local n = clean(name)
    local qn = clean(q)

    if n == qn then
      return 1
    end

    local qlen = #qn

    -- Scan words with positions
    local wordIndex = 0
    for startPos, word in n:gmatch("()(%S+)") do
      wordIndex = wordIndex + 1

      if word == qn then
        -- Rank 2, bias earlier words
        return 2 + wordIndex * 0.001
      end

      if word:sub(1, qlen) == qn then
        -- Rank 3, bias earlier words
        return 3 + wordIndex * 0.001
      end
    end

    -- Contains fallback (earliest position wins)
    local pos = n:find(qn, 1, true)
    if pos then
      return 4 + pos * 0.001
    end

    return 100
  end


  local function resolveGASlugFromNameFragment(fragment)
    if not GA_NameIndex then
      if not buildGANameIndex() then
        return nil
      end
    end

    local bestEntry = nil
    local bestRank = nil

    for _, entry in ipairs(GA_NameIndex) do
      local r = rankName(entry.name, fragment)
      if not bestRank
        or r < bestRank
        or (r == bestRank and #entry.name < #bestEntry.name)
      then
        bestRank = r
        bestEntry = entry
      end
    end

    return bestEntry
  end

local function spawnFromGASlug(entry, player, opts)
  local slug = entry.slug
  opts = opts or {}
  local uuid = opts.card_uuid or entry.uuid

  local urls = {}
  if uuid and uuid ~= "" then
    table.insert(urls, "https://grand-archive.tools/card/" .. tostring(uuid) .. "/json")
  end
  if slug and slug ~= "" then
    table.insert(urls, "https://grand-archive.tools/card/" .. tostring(slug) .. "/json")
  end
  if tostring(uuid) == "cDp9Ap6ASE" then
    table.insert(urls, "https://grand-archive.tools/card/tanky-specter/json")
  end

  local function spawnFromRawCardJson(raw)
    local blob = '{"cards":{"spawn":[' .. raw .. ']}}'
    local ok, cardData = pcall(JSON.decode, blob)
    if not ok or not cardData then return false end

    local location = opts.location_override or player.GetPointerPosition()
    location = { x = location.x, y = location.y, z = location.z }
    location.y = location.y + 1

    local spawned = Global.call("spawnDeckRemote", {
      json = cardData,
      player = player,
      locationOverride = location,
      rotationOverride = opts.rotation_override
    })
    if not spawned then
      return false
    end

    local gm_notes = parseGMNotes(spawned.getGMNotes())
    gm_notes["spawned"] = true
    spawned.setGMNotes(JSON.encode(gm_notes))

    local faceup = not isCardFaceDown(spawned)
    ReplayNet.log(
      "CARD_SPAWNED",
      player.color,
      faceup and "public" or "private",
      {},
      { card = spawned }
    )

    return true
  end

  local function tryFetch(index)
    if index > #urls then
      player.broadcast(
        "No card JSON for slug/uuid: " .. tostring(slug) .. " / " .. tostring(uuid),
        {1, 0.3, 0.3}
      )
      return
    end

    local url = urls[index]
    WebRequest.get(url, function(res)
      local code = res.response_code or res.status_code
      if (not res.is_error) and code == 200 and res.text and res.text ~= "" then
        if not spawnFromRawCardJson(res.text) then
          player.broadcast("Card JSON parse/spawn failed for: " .. tostring(slug), {1, 0.3, 0.3})
        end
        return
      end

      tryFetch(index + 1)
    end)
  end

  tryFetch(1)
end

function spawnFromGANameFragment(nameFragment, player_color)
  local player = Player[player_color]

  local entry = resolveGASlugFromNameFragment(nameFragment)
  if not entry then
    player.broadcast("No results for: " .. nameFragment, {1, 0.9, 0})
    return false
  end

  player.broadcast(
    "Spawning: " .. entry.name .. " [" .. entry.slug .. "]",
    {0.6, 1, 0.6}
  )

  spawnFromGASlug(entry, player)
  return true
end

local function tutorFromDeckByNameFragmentGA(nameFragment, player)
  local decks = {
    { name = "main",     deck = findPlayerDeckByName(player.color, "main") },
    { name = "material", deck = findPlayerDeckByName(player.color, "material") },
  }

  local best = {
    deck      = nil,
    deckName = nil,
    index    = nil,
    rank     = nil,
    name     = nil,
  }

  for _, d in ipairs(decks) do
    local deck = d.deck
    if deck and deck.tag == "Deck" then
      local objects = deck.getObjects()
      if objects then
        for i, entry in ipairs(objects) do
          local name = entry.nickname or entry.name or ""
          if name ~= "" then
            local r = rankName(name, nameFragment)
            if not best.rank
              or r < best.rank
              or (r == best.rank and #name < #best.name)
            then
              best.rank     = r
              best.index    = i
              best.name     = name
              best.deck     = deck
              best.deckName = d.name
            end
          end
        end
      end
    end
  end

  -- No usable match
  if not best.deck or not best.index or best.rank == 100 then
    player.broadcast("No match in deck for: " .. nameFragment, {1,0.9,0})
    return false
  end

  local taken = best.deck.takeObject({
    index    = best.index - 1, -- TTS uses 0-based indexing
    position = best.deck.getPosition() + Vector(0, 2.0, 0),
    rotation = {180, player.GetPointerRotation() + 180, 0},
    smooth   = true,
  })

  if not taken then
    player.broadcast("Failed to tutor card.", {1,0.3,0.3})
    return false
  end

  taken.setVelocity({0,0,0})
  taken.setAngularVelocity({0,0,0})

  Wait.frames(function()
    if taken then
      taken.setPositionSmooth(player.GetPointerPosition() + Vector(0, 1.5, 0))
    end
  end, 5)

  -- Private confirmation
  player.broadcast(
    "Tutored a card from your " .. best.deckName .. " deck.",
    {0.6, 1, 0.6}
  )

  -- Public anonymized notice
  for _, p in pairs(Player.getPlayers()) do
    if p.color ~= player.color then
      p.broadcast(
        player.steam_name .. " tutored a card.",
        {0.8, 0.8, 0.8}
      )
    end
  end

  -- Replay logging (identity handled lazily)
  ReplayNet.log(
    "CARD_TUTORED_FROM_DECK",
    player.color,
    "private",
    { source = best.deckName },
    { card = taken }
  )

  return taken
end

local function resolveGAEntryOrNotify(fragment, player)
  local entry = resolveGASlugFromNameFragment(fragment)
  if not entry then
    player.broadcast("No results for: " .. fragment, {1, 0.9, 0})
    return nil
  end
  return entry
end

function Replay_FinalizeFromWidget()
  ReplayNet.finalizeAndGetCode()
  REPLAY_STATE=0
  if GA_DGCrystalRecorder then
    GA_DGCrystalRecorder.call("refreshReplayState")
  end
end

GA_DEFAULT_BOOSTER_COLLATION = "CBL_9_CARD"
GA_UUIDIndex = GA_UUIDIndex or nil

local function buildGAUUIDIndex()
  local lib = GA_EffectLibrary or Global.getVar("GA_EffectLibrary")
  if not lib then
    print("ERROR: GA_EffectLibrary not set")
    return false
  end

  local ok, map = pcall(lib.call, "getMap")
  if not ok or not map then
    print("ERROR: getMap() failed on GA_EffectLibrary")
    return false
  end

  local idx = {}
  for slug, entry in pairs(map) do
    local uuid = entry and entry["default-uuid"] or nil
    if uuid and uuid ~= "" then
      local entry_ref = {
        uuid = uuid,
        slug = slug,
        name = entry.name or slug,
      }
      idx[uuid] = entry_ref
      local uuid_lc = string.lower(uuid)
      if uuid_lc ~= uuid then
        idx[uuid_lc] = entry_ref
      end
    end
  end
  GA_UUIDIndex = idx
  return true
end

local function resolveGAEntryFromUUID(uuid)
  if not uuid or uuid == "" then
    return nil
  end
  if not GA_UUIDIndex then
    if not buildGAUUIDIndex() then
      return nil
    end
  end
  local direct = GA_UUIDIndex[uuid]
  if direct then
    return direct
  end
  return GA_UUIDIndex[string.lower(uuid)]
end

local function resolveGAEntryFromCardData(uuid, card_data)
  local lib = GA_EffectLibrary or Global.getVar("GA_EffectLibrary")
  if lib and card_data and card_data.slug and card_data.slug ~= "" then
    local ok, entry = pcall(lib.call, "getEntry", { slug = card_data.slug })
    if ok and entry then
      return {
        uuid = uuid,
        slug = card_data.slug,
        name = entry.name or card_data.slug,
      }
    end
  end
  return resolveGAEntryFromUUID(uuid)
end

-- =====================================================================
-- Booster/Collation Workflows
-- =====================================================================

function RipBoosterPack(params)
  params = params or {}
  local player_color = params.player_color
  local player = player_color and Player[player_color] or nil
  if not player then return false end

  local collationlib = GA_CollationLibrary or Global.getVar("GA_CollationLibrary")
  if not collationlib then
    player.broadcast("GA_CollationLibrary not loaded.", {1, 0.4, 0.4})
    return false
  end

  local collation_name = params.collation_name or GA_DEFAULT_BOOSTER_COLLATION
  local ok, pack_contents = pcall(
    collationlib.call,
    "GeneratePack",
    { collation_name = collation_name }
  )

  if not ok or not pack_contents or #pack_contents == 0 then
    player.broadcast("No booster collation found for " .. tostring(collation_name), {1, 0.4, 0.4})
    return false
  end

  local spawn_list = {}
  local function normalizeImageUrl(url)
    if type(url) ~= "string" or url == "" then return "" end
    if url:match("^https?://") then return url end
    if url:sub(1, 1) == "/" then
      return "https://api.gatcg.com" .. url
    end
    return url
  end

  local function normalizeCardDataImages(card_data)
    if type(card_data) ~= "table" then
      return card_data
    end

    card_data.image = normalizeImageUrl(card_data.image)

    local has_orientations = false
    if type(card_data.orientations) == "table" then
      for _, o in pairs(card_data.orientations) do
        if type(o) == "table" then
          o.image = normalizeImageUrl(o.image)
          has_orientations = true
        end
      end
    end
    if type(card_data.other_orientations) == "table" then
      for _, o in pairs(card_data.other_orientations) do
        if type(o) == "table" then
          o.image = normalizeImageUrl(o.image)
          has_orientations = true
        end
      end
    end
    if has_orientations and (not card_data.orientation or card_data.orientation == "") then
      card_data.orientation = "front"
    end
    if not has_orientations and (not card_data.orientation or card_data.orientation == "") then
      card_data.orientation = "front"
    end
    return card_data
  end

  for _, card_uuid in ipairs(pack_contents) do
    local card_ok, card_data = pcall(collationlib.call, "getCardData", { uuid = card_uuid })
    if card_ok and card_data and card_data.image and card_data.image ~= "" then
      if not card_data.name or card_data.name == "" then
        local effect_entry = resolveGAEntryFromCardData(card_uuid, card_data)
        if effect_entry and effect_entry.name and effect_entry.name ~= "" then
          card_data.name = effect_entry.name
        end
      end
      normalizeCardDataImages(card_data)
      table.insert(spawn_list, card_data)
    else
      player.broadcast("Missing booster card data for uuid " .. tostring(card_uuid), {1, 0.4, 0.4})
    end
  end

  if #spawn_list == 0 then
    player.broadcast("No booster card data available for " .. tostring(collation_name), {1, 0.4, 0.4})
    return false
  end

  local blob = { cards = { spawn = spawn_list } }
  local locationOverride = player.GetPointerPosition()
  local rotationOverride = {180, 180 + player.GetPointerRotation(), 0}
  locationOverride.y = locationOverride.y + 1

  Global.call("spawnDeckRemote", {
    json = blob,
    player = player,
    locationOverride = locationOverride,
    rotationOverride = rotationOverride
  })

  ReplayNet.log(
    "GA_BOOSTER_OPENED",
    player.color,
    "public",
    { collation_name = collation_name, card_count = #pack_contents }
  )

  if params.object then
    if params.object.destruct then
      params.object.destruct()
    elseif params.object.destroy then
      params.object.destroy()
    end
  end

  return true
end

-- =====================================================================
-- Chat Command Router + Remaining Lifecycle Hooks
-- =====================================================================

GA_TEST = GA_TEST or {
  default_raccoon_iterations = 200,
  max_raccoon_iterations = 3000,
}

local function gaTestBroadcast(player, msg, color)
  color = color or {0.8, 0.8, 0.8}
  if player and player.broadcast then
    player.broadcast(msg, color)
  else
    print(msg)
  end
end

local function gaTestAssert(cond, msg)
  if not cond then
    error(msg or "assertion failed", 0)
  end
end

local function gaTestAssertEq(actual, expected, msg)
  if actual ~= expected then
    error((msg or "assertion failed") .. " expected=" .. tostring(expected) .. " actual=" .. tostring(actual), 0)
  end
end

local function gaTestWithReplayCapture(fn)
  local captured = {}
  local oldLog = ReplayNet.log
  ReplayNet.log = function(eventType, playerColor, visibility, data, cards)
    table.insert(captured, {
      eventType = eventType,
      playerColor = playerColor,
      visibility = visibility,
      data = data or {},
      cards = cards or {},
    })
  end

  local ok, err = pcall(fn, captured)
  ReplayNet.log = oldLog
  if not ok then error(err, 0) end
  return captured
end

-- Future extension note: add shared helpers for table-only suites here.

local function gaTestRunCases(suiteName, cases)
  local result = { suite = suiteName, total = #cases, passed = 0, failed = 0, failures = {} }
  for _, caseDef in ipairs(cases) do
    local ok, err = pcall(caseDef.fn)
    if ok then
      result.passed = result.passed + 1
    else
      result.failed = result.failed + 1
      table.insert(result.failures, caseDef.name .. " -> " .. tostring(err))
    end
  end
  return result
end

local function gaTestSuiteCore()
  local cases = {
    {
      name = "parseGMNotes_empty",
      fn = function()
        local v = parseGMNotes("")
        gaTestAssert(type(v) == "table", "parseGMNotes should return table")
        gaTestAssert(next(v) == nil, "empty gm notes should decode to empty table")
      end
    },
    {
      name = "parseGMNotes_invalid_json",
      fn = function()
        local v = parseGMNotes("{not json")
        gaTestAssert(type(v) == "table", "invalid json should still return table")
        gaTestAssert(next(v) == nil, "invalid json should return empty table")
      end
    },
    {
      name = "parseGMNotes_valid_json",
      fn = function()
        local v = parseGMNotes('{"uuid":"abc","types":["CHAMPION"]}')
        gaTestAssertEq(v.uuid, "abc", "uuid should decode")
        gaTestAssert(type(v.types) == "table", "types should decode as table")
      end
    },
    {
      name = "getVisibleDeckEntry_picks_highest_index",
      fn = function()
        local mockDeck = {
          getObjects = function()
            return {
              { index = 1, name = "low" },
              { index = 9, name = "top" },
              { index = 3, name = "mid" },
            }
          end
        }
        local top = getVisibleDeckEntry(mockDeck)
        gaTestAssert(top ~= nil, "top entry should exist")
        gaTestAssertEq(top.name, "top", "highest index should be treated as visible top")
      end
    },
    {
      name = "isCardFaceDown_boundary",
      fn = function()
        local up = { getRotation = function() return { z = 0 } end }
        local down = { getRotation = function() return { z = 180 } end }
        gaTestAssert(isCardFaceDown(up) == false, "z=0 should not be face-down for current table orientation rules")
        gaTestAssert(isCardFaceDown(down) == true, "z=180 should be face-down for current table orientation rules")
      end
    },
  }
  return gaTestRunCases("core", cases)
end

local function gaTestSuiteReplay()
  local cases = {
    {
      name = "onLoadCard_stack_target_payload",
      fn = function()
        local logs = gaTestWithReplayCapture(function(captured)
          onLoadCard({ tag = "Deck", guid = "STACK_1" }, { tag = "Card", guid = "LOAD_1" }, "Red")
          gaTestAssertEq(#captured, 1, "exactly one replay event expected")
        end)

        gaTestAssertEq(logs[1].eventType, "CARD_LOADED", "event type mismatch")
        gaTestAssertEq(logs[1].data.load_target_type, "stack", "stack target type mismatch")
        gaTestAssertEq(logs[1].data.load_target_stack_guid, "STACK_1", "stack guid mismatch")
        gaTestAssert(logs[1].data.load_target_card_guid == nil, "stack payload should not carry card guid")
      end
    },
    {
      name = "onUnloadCard_card_target_payload",
      fn = function()
        local logs = gaTestWithReplayCapture(function(captured)
          onUnloadCard({ tag = "Card", guid = "CARD_1" }, { tag = "Card", guid = "LOAD_2" }, "Blue")
          gaTestAssertEq(#captured, 1, "exactly one replay event expected")
        end)

        gaTestAssertEq(logs[1].eventType, "CARD_UNLOADED", "event type mismatch")
        gaTestAssertEq(logs[1].data.load_target_type, "card", "card target type mismatch")
        gaTestAssertEq(logs[1].data.load_target_card_guid, "CARD_1", "card guid mismatch")
        gaTestAssert(logs[1].data.load_target_stack_guid == nil, "card payload should not carry stack guid")
      end
    },
    {
      name = "remote_wrappers_forward_to_handlers",
      fn = function()
        local logs = gaTestWithReplayCapture(function(captured)
          onLoadCardRemote({
            unit_object = { tag = "Deck", guid = "STACK_REMOTE" },
            gear_object = { tag = "Card", guid = "LOAD_REMOTE_A" },
            player_color = "Green",
          })
          onUnloadCardRemote({
            unit_object = { tag = "Card", guid = "CARD_REMOTE" },
            gear_object = { tag = "Card", guid = "LOAD_REMOTE_B" },
            player_color = "Green",
          })
          gaTestAssertEq(#captured, 2, "two replay events expected")
        end)

        gaTestAssertEq(logs[1].eventType, "CARD_LOADED", "first event should be load")
        gaTestAssertEq(logs[2].eventType, "CARD_UNLOADED", "second event should be unload")
      end
    },
    {
      name = "nil_load_target_still_serializes",
      fn = function()
        local logs = gaTestWithReplayCapture(function(captured)
          onLoadCard(nil, { tag = "Card", guid = "LOAD_NIL" }, "Purple")
          gaTestAssertEq(#captured, 1, "exactly one replay event expected")
        end)
        gaTestAssertEq(logs[1].data.load_target_type, "card", "nil target should serialize as card type")
      end
    },
  }
  return gaTestRunCases("replay", cases)
end

local function gaTestSuiteRaccoon(opts)
  opts = opts or {}
  local iterations = tonumber(opts.iterations) or GA_TEST.default_raccoon_iterations
  local seed = tonumber(opts.seed) or os.time()

  if iterations < 1 then iterations = 1 end
  if iterations > GA_TEST.max_raccoon_iterations then
    iterations = GA_TEST.max_raccoon_iterations
  end

  -- Table-only fixture helpers. Keep these lightweight so this suite can run
  -- without spawning objects or depending on zone/physics timing.
  local function gaTestMockCard(opts)
    opts = opts or {}
    local state = {
      gm_notes = opts.gm_notes or "",
      name = opts.name or "",
      nickname = opts.nickname,
      tag = opts.tag or "Card",
      guid = opts.guid,
    }
    state.getGMNotes = function() return state.gm_notes end
    state.setGMNotes = function(v) state.gm_notes = v end
    state.getName = function() return state.name end
    return state
  end

  local function gaTestMockDeck(entries, guid)
    return {
      tag = "Deck",
      guid = guid,
      getObjects = function()
        return entries or {}
      end
    }
  end

  -- Cases are grouped by concern:
  -- 1) replay payload contract
  -- 2) metadata/GM notes helpers
  local cases = {
    {
      name = "fuzz_load_unload_payload_contract",
      fn = function()
        math.randomseed(seed)
        gaTestWithReplayCapture(function(captured)
          for i = 1, iterations do
            local useDeckTarget = (math.random(2) == 1)
            local useRemote = (math.random(2) == 1)
            local isLoad = (math.random(2) == 1)
            local includeGuid = (math.random(2) == 1)

            local target = nil
            if useDeckTarget then
              target = { tag = "Deck", guid = includeGuid and ("RAC_STACK_" .. tostring(i)) or nil }
            else
              target = { tag = "Card", guid = includeGuid and ("RAC_CARD_" .. tostring(i)) or nil }
            end
            local loaded = { tag = "Card", guid = "RAC_LOAD_" .. tostring(i) }
            local playerColor = (i % 2 == 0) and "Red" or "Blue"

            if useRemote then
              if isLoad then
                onLoadCardRemote({ unit_object = target, gear_object = loaded, player_color = playerColor })
              else
                onUnloadCardRemote({ unit_object = target, gear_object = loaded, player_color = playerColor })
              end
            else
              if isLoad then
                onLoadCard(target, loaded, playerColor)
              else
                onUnloadCard(target, loaded, playerColor)
              end
            end
          end

          gaTestAssertEq(#captured, iterations, "unexpected event count from fuzz run")
          for i, evt in ipairs(captured) do
            gaTestAssert(evt.eventType == "CARD_LOADED" or evt.eventType == "CARD_UNLOADED", "unexpected event type at #" .. tostring(i))
            gaTestAssertEq(evt.visibility, "public", "visibility drift at #" .. tostring(i))
            local t = evt.data.load_target_type
            gaTestAssert(t == "card" or t == "stack", "invalid load_target_type at #" .. tostring(i))
            if t == "stack" then
              gaTestAssert(evt.data.load_target_card_guid == nil, "stack payload has card guid at #" .. tostring(i))
            else
              gaTestAssert(evt.data.load_target_stack_guid == nil, "card payload has stack guid at #" .. tostring(i))
            end
          end
        end)
      end
    },
    {
      name = "gmnotes_extract_from_table",
      fn = function()
        local obj = { gm_notes = '{"uuid":"uuid_1","home-deck":"main"}' }
        gaTestAssertEq(extractfromgmnotes(obj, "uuid"), "uuid_1", "uuid should decode from table gm_notes")
        gaTestAssertEq(extractfromgmnotes(obj, "home-deck"), "main", "home-deck should decode from table gm_notes")
      end
    },
    {
      name = "gmnotes_extract_handles_invalid_or_missing",
      fn = function()
        gaTestAssert(extractfromgmnotes(nil, "uuid") == nil, "nil object should return nil")
        gaTestAssert(extractfromgmnotes({ gm_notes = "" }, "uuid") == nil, "empty gm notes should return nil")
        gaTestAssert(extractfromgmnotes({ gm_notes = "{not json" }, "uuid") == nil, "invalid gm notes should return nil")
      end
    },
    {
      name = "setCardHomeDeck_mutates_mock_card_notes",
      fn = function()
        local card = gaTestMockCard({ gm_notes = '{"uuid":"u1"}' })
        setCardHomeDeck(card, "material")
        local decoded = parseGMNotes(card.getGMNotes())
        gaTestAssertEq(decoded.uuid, "u1", "existing metadata should be preserved")
        gaTestAssertEq(decoded["home-deck"], "material", "home-deck should be written")
      end
    },
    {
      name = "card_identity_prefers_uuid_over_slug",
      fn = function()
        local cardWithUuid = { gm_notes = '{"uuid":"card_uuid","image":"img.png"}', nickname = "Some Name" }
        local id, uuid, name, image = getCardIdAndFields(cardWithUuid)
        gaTestAssertEq(id, "card_uuid", "id should prefer uuid")
        gaTestAssertEq(uuid, "card_uuid", "uuid should surface")
        gaTestAssertEq(name, "Some Name", "name should come from nickname")
        gaTestAssertEq(image, "img.png", "image should surface")

        local cardNoUuid = { gm_notes = "{}", nickname = "Arcane Blast" }
        local id2, uuid2 = getCardIdAndFields(cardNoUuid)
        gaTestAssertEq(id2, "arcane-blast", "id should fall back to slugified name")
        gaTestAssert(uuid2 == nil, "uuid should remain nil when absent")
      end
    },
    {
      name = "accumulateFromObject_counts_card_and_deck_entries",
      fn = function()
        local out = {}

        local single = gaTestMockCard({
          nickname = "Solo Card",
          gm_notes = '{"uuid":"solo_uuid","home-deck":"main"}'
        })
        accumulateFromObject(single, out)

        local deckEntries = {
          { gm_notes = '{"uuid":"stack_a","home-deck":"graveyard"}', nickname = "Stack A" },
          { gm_notes = '{"uuid":"stack_a","home-deck":"graveyard"}', nickname = "Stack A" },
          { gm_notes = "{}", nickname = "Fallback Name" },
        }
        local deck = gaTestMockDeck(deckEntries, "DECK_MOCK")
        accumulateFromObject(deck, out)

        gaTestAssert(out["solo_uuid"] ~= nil, "single card entry should exist")
        gaTestAssertEq(out["solo_uuid"].count, 1, "single card count mismatch")
        gaTestAssert(out["stack_a"] ~= nil, "deck uuid entry should exist")
        gaTestAssertEq(out["stack_a"].count, 2, "deck duplicate uuid should aggregate")
        gaTestAssert(out["fallback-name"] ~= nil, "name-slug fallback entry should exist")
        gaTestAssertEq(out["fallback-name"].count, 1, "fallback entry count mismatch")
      end
    },
    {
      name = "getVisibleDeckEntry_prefers_highest_index",
      fn = function()
        local deck = gaTestMockDeck({
          { index = 2, name = "lower" },
          { index = 8, name = "top" },
          { index = 4, name = "middle" },
        })
        local top = getVisibleDeckEntry(deck)
        gaTestAssert(top ~= nil, "expected visible deck entry")
        gaTestAssertEq(top.name, "top", "top visible entry mismatch")
      end
    }
  }

  local result = gaTestRunCases("raccoon", cases)
  result.iterations = iterations
  result.seed = seed
  return result
end

local function gaTestRunSuites(requestedSuite, opts)
  local suite = (requestedSuite or "all"):lower()
  local results = {}

  local function add(r) table.insert(results, r) end
  if suite == "core" then
    add(gaTestSuiteCore())
  elseif suite == "replay" then
    add(gaTestSuiteReplay())
  elseif suite == "raccoon" then
    add(gaTestSuiteRaccoon(opts))
  elseif suite == "all" then
    add(gaTestSuiteCore())
    add(gaTestSuiteReplay())
    add(gaTestSuiteRaccoon(opts))
  else
    return nil, "Unknown suite '" .. tostring(requestedSuite) .. "'. Use core|replay|raccoon|all."
  end

  return results, nil
end

local function gaTestSummarize(results)
  local total, passed, failed = 0, 0, 0
  for _, r in ipairs(results) do
    total = total + (r.total or 0)
    passed = passed + (r.passed or 0)
    failed = failed + (r.failed or 0)
  end
  return total, passed, failed
end

local function gaTestHandleChat(player, rawMessage)
  local msg = rawMessage or ""
  local lower = msg:lower()
  if lower:sub(1, 8) ~= "!ga-test" then
    return false
  end

  local words = {}
  for w in string.gmatch(msg, "%S+") do
    table.insert(words, w)
  end

  local suite = (words[2] or "all"):lower()
  local iterations = nil
  local seed = nil

  local p3, p4 = words[3], words[4]
  local n3, n4 = tonumber(p3), tonumber(p4)
  iterations = n3
  seed = n4

  gaTestBroadcast(player, "[GA Test] Running suite=" .. suite .. (iterations and (" iterations=" .. tostring(iterations)) or "") .. (seed and (" seed=" .. tostring(seed)) or ""), {0.6, 0.9, 1})

  local ok, resultsOrErr, maybeErr = pcall(function()
    return gaTestRunSuites(suite, { iterations = iterations, seed = seed, player = player })
  end)

  if not ok then
    gaTestBroadcast(player, "[GA Test] Harness crashed: " .. tostring(resultsOrErr), {1, 0.3, 0.3})
    return true
  end

  local results, suiteErr = resultsOrErr, maybeErr
  if not results then
    gaTestBroadcast(player, "[GA Test] " .. tostring(suiteErr), {1, 0.5, 0.2})
    gaTestBroadcast(player, "[GA Test] Usage: !ga-test [core|replay|raccoon|all] [iterations] [seed]", {0.9, 0.9, 0.9})
    return true
  end

  local total, passed, failed = gaTestSummarize(results)
  for _, r in ipairs(results) do
    local suffix = ""
    if r.suite == "raccoon" then
      suffix = " (iterations=" .. tostring(r.iterations) .. ", seed=" .. tostring(r.seed) .. ")"
    end
    local color = (r.failed == 0) and {0.45, 0.95, 0.45} or {1, 0.45, 0.45}
    gaTestBroadcast(player, "[GA Test] " .. r.suite .. ": " .. tostring(r.passed) .. "/" .. tostring(r.total) .. " passed" .. suffix, color)
    for _, f in ipairs(r.failures or {}) do
      gaTestBroadcast(player, "[GA Test] FAIL " .. f, {1, 0.4, 0.4})
    end
  end

  local sumColor = (failed == 0) and {0.5, 1, 0.5} or {1, 0.4, 0.4}
  gaTestBroadcast(player, "[GA Test] Summary: " .. tostring(passed) .. "/" .. tostring(total) .. " passed (" .. tostring(failed) .. " failed)", sumColor)
  return true
end

function onChat(message, player)
  local m = message or ""

  if gaTestHandleChat(player, m) then
    return false
  end

  if m == "!begin-replay" then
    ReplayNet.clear()
    for _, player_color in ipairs({"Red", "Blue", "Green", "Purple"}) do
      sendDeckSnapshotForReplay(player_color)
    end
    return false
  end

  if m == "!finalize-replay" then
    ReplayNet.finalizeAndGetCode()
    return false
  end

  local lower = m:lower()

  if lower == "!fix-life" or lower == "!fix-lifecounters" or lower == "!refresh-life" then
    refreshLifeCounterButtons(player.color, false)
    return false
  end

  -- SPAWN / INDEX
  if lower:sub(1,6) == "index " or lower:sub(1,6) == "spawn " then
    local query = m:sub(7):gsub("^%s+",""):gsub("%s+$","")
    if query == "" then
      player.broadcast("Usage: index <card name>", {1,0.9,0})
      return false
    end

    local entry = resolveGAEntryOrNotify(query, player)
    if not entry then return false end

    player.broadcast(
      "Spawning: " .. entry.name .. " [" .. entry.slug .. "]",
      {0.6,1,0.6}
    )

    spawnFromGASlug(entry, player)
    return false
  end

  -- TUTOR
  if lower:sub(1,6) == "tutor " then
    local query = m:sub(7):gsub("^%s+",""):gsub("%s+$","")
    if query == "" then
      player.broadcast("Usage: tutor <card name>", {1,0.9,0})
      return false
    end

    tutorFromDeckByNameFragmentGA(query, player)
    return false
  end

  if lower == "booster" or lower == "rip booster" or lower == "rip-pack" then
    RipBoosterPack({
      player_color = player.color,
      collation_name = GA_DEFAULT_BOOSTER_COLLATION
    })
    return false
  end

  if lower:sub(1,8) == "booster " then
    local collation_name = m:sub(9):gsub("^%s+",""):gsub("%s+$","")
    if collation_name == "" then
      player.broadcast("Usage: booster <collation_name>", {1, 0.9, 0})
      return false
    end
    RipBoosterPack({
      player_color = player.color,
      collation_name = collation_name
    })
    return false
  end

  return
end




-- Misc lifecycle + scripting hotkeys.
function onPlayerChangeColor(player_color)
    Wait.time(function()
        resetCamera(player_color)
    end, 0.5) -- Delay allows default camera animation to complete
end

hotkey_table =
{
  [1] = banishOneMemoryCard,
  [2] = reserveAndReorganizeMemory,
  [3] = wakeUpEverythingOnPlaymat,
  [4] = revealRandomMemoryCard,
  [5] = glimpseQuickAction,
  [6] = millTopCard,
  [7] = veryCool, -- replace later lol
  --[8] = loadHoveredCard, // reserved by load menu
  [9] = resetCamera,
  [10] = recollectMemory,
}


function onScriptingButtonUp(index, player_color)
    local player = Player[player_color]
    local functionToDo = hotkey_table[index]
    if(functionToDo) then
        functionToDo(player, index, index)
    end
end
