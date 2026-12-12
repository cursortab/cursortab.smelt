-- The prompt as the cursortab document: one document per message, its
-- copy of the text as the server has it, and the editor state of events.

local text_math = require("cursortab.text")
local stats = require("cursortab.stats")

local M = {}

---@type smelt.rpc.Client?
local client
local serial = 0
local doc ---@type string?
local version = 0
local text = "" -- The text the server has.
local predicting = false
-- The state of the last event sent, so a cursor move it already reported is
-- not reported again.
local last_state ---@type string?

local function array(list)
  local out = smelt.json.array()
  for i, value in ipairs(list) do out[i] = value end
  return out
end

--- Whether typing inserts text: Vim's Insert mode, or no Vim.
function M.insert()
  local mode = smelt.vim.mode()
  return mode == nil or mode == "insert"
end

--- Only prose is a completion document. Check again on replies: a picker
--- can take the prompt without changing its text or document version.
function M.input()
  if smelt.prompt.is_modal() then return end
  local input = smelt.prompt.text()
  local first = input:match("%S")
  if not first or first == "/" or first == "!" then return end
  -- File search may still be loading, or have no matches yet.
  if input:find("@", 1, true) then
    local before = input:sub(1, smelt.prompt.cursor())
    if before:find("^@%S*$") or before:find("%s@%S*$") then return end
  end
  return input
end

--- Start the session of `rpc_client` with the prompt as it is now.
function M.attach(rpc_client)
  client = rpc_client
  M.next()
  M.open()
end

function M.detach()
  client = nil
  M.next()
end

function M.current() return doc end

function M.version() return version end

function M.text() return text end

function M.predicting() return predicting end

function M.can_predict()
  return client and M.insert() and not smelt.prompt.is_modal()
    and smelt.prompt.text() == "" and #smelt.prompt.queued() == 0
end

--- Whether the server's document still describes an eligible prompt.
function M.matches(id, rev)
  if not doc or doc ~= id or version ~= rev then return false end
  if predicting then return M.can_predict() end
  return M.insert() and M.input() == text
end

-- A rejected write leaves no safe base for incremental edits. Reopen with
-- the full prompt on the next event, under a fresh document id.
local function notify(method, params)
  if client:notify(method, params) then return true end
  doc, text, last_state, predicting = nil, nil, nil, false
  return false
end

--- Send `new_text` as the document, a new one unless it is open. Its
--- history starts from it.
local function open(new_text)
  if not doc then serial = serial + 1 end
  local id = "prompt-" .. serial
  local cwd = smelt.os.cwd()
  if not notify("document/open", {
    doc = id,
    version = version + 1,
    path = smelt.path.join(cwd, ".smelt", "prompt.md"),
    workspace = cwd,
    language = "markdown",
    lines = array(text_math.split(new_text)),
  }) then return false end
  doc, text, last_state = id, new_text, nil
  version = version + 1
  return true
end

--- Send the prompt as it is now, when the server asks for it again.
function M.open()
  if not client then return end
  if predicting then M.next() end
  local now = M.input()
  if now then open(now) else M.next() end
end

--- Invalidate outstanding replies. The next eligible edit starts a fresh
--- document, even if it restores exactly the text we had before.
function M.next()
  doc, text, last_state, predicting = nil, "", nil, false
end

--- Send one edit of the bytes between the common start and end. Return
--- whether the text changed, or nil if there is no synced document.
local function sync(now)
  if not now then M.next(); return nil end
  if text == nil then
    if open(now) then return true end
    return nil
  end
  if not doc and not open(text) then return nil end
  if now == text then return false end
  local prefix, suffix = text_math.common_ends(text, now)
  if not notify("document/change", {
    doc = doc,
    version = version + 1,
    changes = { {
      range = { start = text_math.position(text, prefix), ["end"] = text_math.position(text, #text - suffix) },
      text = now:sub(prefix + 1, #now - suffix),
    } },
  }) then return nil end
  version = version + 1
  text = now
  return true
end

--- The editor state of an event about display `shown`.
local function state(shown)
  local cursor = text_math.position(text, predicting and #text or smelt.prompt.cursor())
  local _, newlines = text:gsub("\n", "")
  return {
    doc = doc,
    version = version,
    cursor = cursor,
    mode = M.insert() and "insert" or "normal",
    modified = true,
    viewport = { top = 0, bottom = newlines },
    shown = shown or 0,
  }
end

function M.predict(transcript)
  M.next()
  if not open(transcript) then return end
  predicting = true
  notify("event", { type = "trigger_completion", state = state() })
end

local function state_key(now)
  return table.concat({ now.version, now.cursor.line, now.cursor.col, now.mode }, ":")
end

-- Report the edit against the temporary document, then switch back to the
-- actual prompt. The transcript must never be part of a typing request.
local function end_prediction(kind, shown)
  local accepted = kind == "accept" and smelt.prompt.text()
  if accepted and not sync(text .. accepted) then return end
  if not notify("event", { type = kind, state = state(shown) }) then return end
  M.next()
  if accepted and M.input() and open(accepted) then last_state = state_key(state()) end
end

-- A text change also reports the cursor. Whichever callback runs first
-- reports both, unless the edit belongs to an accept.
function M.send(kind, shown)
  if not client then return end
  if predicting then return end_prediction(kind, shown) end
  local changed = sync(M.input())
  if changed == nil or (kind == "text_changed" and not changed) then return end
  if changed and kind == "cursor_moved" then kind = "text_changed" end
  if changed and kind == "text_changed" then stats.changed() end
  if changed and kind ~= "text_changed" and kind ~= "accept" and kind ~= "partial_accept" then
    if not notify("event", { type = "text_changed", state = state() }) then return end
  end
  local now = state(shown)
  local key = state_key(now)
  if kind == "cursor_moved" and key == last_state then return end
  if notify("event", { type = kind, state = now }) then last_state = key end
end

return M
