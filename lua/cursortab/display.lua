-- What the server shows, as the prompt's suggestion.

local document = require("cursortab.document")
local stats = require("cursortab.stats")
local text = require("cursortab.text")

local M = {}

-- The `Reg` of the suggestion shown.
local suggestion

-- A partial accept may replace a whole line for a change to just one word.
-- Use the unchanged suffix to keep the typing position past a correction.
local function target(edit)
  local old, at = document.text(), smelt.prompt.cursor()
  local new = text.apply(old, edit.changes)
  local cursor = edit.cursor and text.offset(new, edit.cursor) or #new
  local prefix, suffix = text.common_ends(old, new)
  if at > #old - suffix then
    cursor = at + #new - #old
  elseif at >= prefix then
    cursor = math.min(cursor, #new - suffix)
  end
  return { text = new, cursor = cursor }
end

--- Remove the suggestion, as on the server's `clear` or when it stops.
function M.reset()
  if suggestion then suggestion:remove() end
  suggestion = nil
end

-- The event that tells the server how its display ended.
local EVENTS = {
  accept = "accept",
  partial = "partial_accept",
  dismiss = "esc",
  -- Another plugin's suggestion took the prompt: to the server, the display
  -- no longer shows.
  replaced = "display_failed",
}

-- Only an appended, single-line user message is a prediction. Never apply
-- rewrites of the conversation or turn a prediction into a command.
local function prediction(edit)
  local prefix = document.text()
  local result = text.apply(prefix, edit.changes)
  if result:sub(1, #prefix) ~= prefix then return end
  local message = result:sub(#prefix + 1)
  if not message:find("%S") or message:find("%c") or message:find("^%s*[/!]")
    or message:find("<|") or message:find("^%s*User:") or message:find("^%s*Assistant:") then return end
  return { text = message }
end

local function on_show(params)
  -- An intermediate reply may already be behind the next keystroke. Keep
  -- the local preview until a current show or an explicit clear arrives.
  if not document.matches(params.doc, params.version) then return end
  M.reset()
  if params.kind ~= "completion" then return end
  local id = params.id
  local ok, err = pcall(function()
    local spec
    if document.predicting() then
      spec = prediction(params.accept)
      if not spec then return document.send("display_failed", id) end
    else
      spec = target(params.accept)
      if params.partial then spec.partial = target(params.partial) end
    end
    spec.on_end = function(reason)
      suggestion = nil
      stats.ended(reason)
      document.send(EVENTS[reason], id)
    end
    suggestion = smelt.prompt.suggest(spec)
    stats.shown()
  end)
  if not ok then
    smelt.log.error("cursortab.display_failed", { error = tostring(err) })
    document.send("display_failed", id)
  end
end

M.handlers = { show = on_show, clear = M.reset }

return M
