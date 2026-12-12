-- Run from the repository root with lua tests/adapter.lua.
package.path = "lua/?.lua;lua/?/init.lua;" .. package.path

-- Mock only the smelt boundary. The adapter handles real protocol messages.
local handlers, messages = {}, {}
local text, cursor, suggestion = "", 0, nil
local modal, mode = false, nil
local server
local function on(name, fn)
  handlers[name] = fn
  return { remove = function() handlers[name] = nil end }
end
local client = {}
function client:request(method, params)
  assert(method == "initialize" and params.protocol == 2)
  return { log = "test.log" }
end
local reject
function client:notify(method, params)
  if reject == method then return false, "stdin queue is full" end
  messages[#messages + 1] = { method = method, params = params }
  return true
end

smelt = {
  prompt = {
    win = { on = function(_, name, fn) return on(name, fn) end },
    text = function() return text end,
    cursor = function() return cursor end,
    is_modal = function() return modal end,
    suggest = function(spec)
      suggestion = spec
      return { remove = function() if suggestion == spec then suggestion = nil end end }
    end,
  },
  rpc = { start = function(_, _, opts) server = opts; return client end },
  spawn = function(fn) fn() end,
  signal = { on = on }, events = { on = on },
  vim = { mode = function() return mode end },
  cmd = { register = on },
  session = { conversation = function() return {} end },
  text = { truncate = function(s, n) return #s > n and s:sub(-n) or s end },
  history = {},
  json = { array = function() return {} end },
  path = { join = function(...) return table.concat({ ... }, "/") end, expand = tostring },
  os = { cwd = function() return "/workspace" end, platform = function() return "linux" end, getenv = function() end },
  time = { now_ms = function() return 1 end, monotonic_ms = function() return 1 end },
  notify = { warn = function() end, error = error }, log = { error = error, info = function() end },
}

local function take(method, kind)
  local msg = assert(table.remove(messages, 1), "missing " .. method)
  assert(msg.method == method, msg.method .. " instead of " .. method)
  if kind then assert(msg.params.type == kind, msg.params.type .. " instead of " .. kind) end
  return msg.params
end

local function pos(line, col) return { line = line, col = col } end
local function change(line, from, to, replacement)
  return { range = { start = pos(line, from), ["end"] = pos(line, to) }, text = replacement }
end
local function show(doc, version, accept, partial)
  server.on_notification("show", {
    doc = doc, version = version, id = 42, kind = "completion", accept = accept, partial = partial,
  })
end
local function accept(reason, expected)
  local target = reason == "partial" and suggestion.partial or suggestion
  text, cursor = target.text, target.cursor or #target.text
  local done = suggestion.on_end
  suggestion = nil
  done(reason)
  handlers.text_changed()
  handlers.cursor_moved()
  local update = take("document/change")
  local state = take("event", expected).state
  assert(state.shown == 42 and state.version == update.version and #messages == 0)
  return state
end

require("cursortab").setup({})
assert(not handlers.turn_end, "next-prompt prediction is opt-in")
text, cursor = "/", 1
handlers.ready()
assert(#messages == 0, "attaching during a command must leave it local")
local related = server.on_request["context/related"]
smelt.session.conversation = function() error("inactive documents must not read the conversation") end
assert(#related() == 0)
text, cursor = "check results", 13
handlers.text_changed()
take("document/open")
take("document/change")
take("event", "text_changed")

-- Keep the user's wording separate from the latest answer, without chat labels.
smelt.session.conversation = function()
  return {
    { role = "user", content = "older" },
    { role = "user", content = "check ranking" },
    { role = "assistant", content = "Looking into it." },
    { role = "user", content = "try again\nwith accents" },
    { role = "user", content = "what changed?" },
    { role = "assistant", content = "Fixed CaféScore." },
    { role = "assistant", content = "" },
  }
end
local conversation = smelt.session.conversation
smelt.session.conversation = function()
  cursor = 0 -- Cursor movement alone does not change the document version.
  return conversation()
end
assert(#related() == 0)
smelt.session.conversation = conversation
cursor = #text
smelt.history.continuations = function() error("history must be opt-in") end
local files = related()
smelt.history.continuations = nil
assert(#files == 2 and files[1].path == ".smelt/last_response.md")
assert(table.concat(files[1].lines, "\n") == "Fixed CaféScore.")
assert(files[2].path == ".smelt/previous_prompts.txt")
assert(table.concat(files[2].lines, "\n") == "check ranking\n\ntry again\nwith accents\n\nwhat changed?")

modal = true
assert(#related() == 0, "a picker owns the unchanged prompt")
modal = false
handlers.input_submit()
assert(#related() == 0, "a submitted document no longer supplies context")

-- A host without async completions keeps session context. Never fall back
-- to scanning history synchronously while typing.
local context = require("cursortab.context")
text, cursor = "check results", 7
assert(#context.related(3) == 2)
local reads, extra = 0, false
smelt.history.continuations = function(query, opts)
  assert(opts.limit <= 50 and opts.max_bytes == 160)
  reads = reads + 1
  if query == "check rendering" then
    return extra and { query .. " next" } or {}
  end
  if query == "Check   results " then return { "check results again" } end
  assert(query == "check r")
  return {
    "check ranking", "check results for token abc", "check results for user@example.org",
    "check results\nand more", "check request https://example.org", "check repo KEY=example",
    "check reports <|file_sep|>", "check results in /home/user",
    "CHECK   ranking again", "check results", "check rendering", "check rules",
  }
end
text, cursor = "check results", 3
assert(#context.related(3) == 2 and reads == 0)
text, cursor = "check r later", 7
local matched = context.related(3)
assert(matched[1].path == ".smelt/prompt_history.md")
assert(table.concat(matched[1].lines, "\n") == "CHECK   ranking again\n\ncheck results\n\ncheck rendering")
text, cursor = "check rendering", 15
assert(#context.related(3) == 2 and reads == 2)
extra = true
handlers.input_submit()
assert(context.related(3)[1].lines[1] == "check rendering next")
text, cursor = "Check   results ", #"Check   results "
assert(context.related(3)[1].lines[1] == "check results again")

-- Cursor and text callbacks may arrive in either order for the same edit.
text, cursor = "é", 2
handlers.cursor_moved()
handlers.text_changed()
local opened = take("document/open")
local first = take("document/change")
assert(first.changes[1].text == "é")
assert(take("event", "text_changed").state.cursor.col == 2 and #messages == 0)
text, cursor = "é\ngo", 5
handlers.text_changed()
handlers.cursor_moved()
local second = take("document/change")
assert(second.changes[1].range.start.col == 2)
assert(take("event", "text_changed").state.cursor.line == 1 and #messages == 0)

local full = { changes = { change(1, 2, 2, " home"), change(0, 0, 2, "É") }, cursor = pos(1, 3) }
local part = { changes = { change(0, 0, 2, "É") }, cursor = pos(0, 2) }
show(opened.doc, first.version, full)
assert(not suggestion)
show(opened.doc, second.version, full, part)
assert(suggestion.text == "É\ngo home" and suggestion.cursor == 6)
assert(suggestion.partial.text == "É\ngo" and suggestion.partial.cursor == 5)
local state = accept("partial", "partial_accept")
assert(state.cursor.line == 1 and state.cursor.col == 2)
show(opened.doc, state.version, { changes = { change(1, 2, 2, " home") } })
assert(not suggestion.partial)
state = accept("accept", "accept")
assert(state.cursor.line == 1 and state.cursor.col == 7)

-- Corrections preserve the typing position in the unchanged suffix, not
-- the old byte offset or the end of the prompt.
text, cursor = "run old tests today", #"run old tests"
handlers.text_changed()
local before = take("document/change")
take("event", "text_changed")
show(opened.doc, before.version, { changes = { change(0, 4, 7, "café") }, cursor = pos(0, #"run café") })
state = accept("accept", "accept")
assert(text == "run café tests today" and state.cursor.col == #"run café tests")
show(opened.doc, state.version, { changes = { change(0, 4, #"run café ", "") }, cursor = pos(0, 4) })
state = accept("accept", "accept")
assert(text == "run tests today" and state.cursor.col == #"run tests")

-- An edit at the cursor advances it before the unchanged text, even when
-- partial acceptance replaces the whole line.
show(opened.doc, state.version,
  { changes = { change(0, 4, 9, "suite") }, cursor = pos(0, #"run suite") },
  { changes = { change(0, 0, #text, "run suite today") }, cursor = pos(0, #"run suite today") })
assert(suggestion.cursor == #"run suite" and suggestion.partial.cursor == #"run suite")

local logged
smelt.log.info = function(event, counts)
  assert(event == "cursortab.suggestions")
  for _, n in pairs(counts) do assert(type(n) == "number") end
  logged = counts
end
suggestion.on_end("dismiss")
take("event", "esc")
handlers.input_submit()
assert(logged.shown == 5 and logged.accept == 3 and logged.partial == 1 and logged.dismiss == 1)
assert(logged.timed == 2)
text, cursor = "next", 4
handlers.text_changed()
local next_doc = take("document/open")
assert(next_doc.doc ~= opened.doc and next_doc.lines[1] == "")
local last = take("document/change")
assert(last.doc == next_doc.doc and last.changes[1].text == "next")
take("event", "text_changed")
show(next_doc.doc, last.version, { changes = { change(0, 4, 4, " step") } })
assert(suggestion.text == "next step")
local preview = suggestion
text, cursor = "next s", 6
handlers.text_changed()
take("document/change")
take("event", "text_changed")
show(next_doc.doc, last.version, { changes = { change(0, 4, 4, " step") } })
assert(suggestion == preview, "a late reply must not blank the preview")
-- Even an identical prompt in another session must reject the old display.
local previous = require("cursortab.document").version()
handlers.session_epoch()
show(next_doc.doc, previous, { changes = { change(0, 6, 6, "tep") } })
assert(not suggestion)

-- No edits or events may refer to a document the server never received.
reject = "document/open"
handlers.cursor_moved()
assert(#messages == 0)
reject = nil
text, cursor = "retry", 5
handlers.text_changed()
local reopened = take("document/open")
assert(reopened.doc ~= next_doc.doc and reopened.lines[1] == text)
assert(take("event", "text_changed").state.version == reopened.version)
reject = "document/change"
text, cursor = "retry!", 6
handlers.text_changed()
show(reopened.doc, reopened.version, { changes = { change(0, 5, 5, "?") } })
assert(not suggestion and #messages == 0)
reject = nil
handlers.cursor_moved()
local recovered = take("document/open")
assert(recovered.lines[1] == text and recovered.doc ~= reopened.doc)
assert(take("event", "text_changed").state.version == recovered.version)
reject = "event"
cursor = 3
handlers.cursor_moved()
reject = nil
handlers.cursor_moved()
local retried = take("document/open")
assert(retried.lines[1] == text)
assert(take("event", "text_changed").state.cursor.col == cursor)
show(retried.doc, retried.version, { changes = { change(0, 6, 6, "!") } })
assert(suggestion.text == "retry!!")

-- Entering a command removes ghost text and keeps every edit local, even
-- after Tab closes the command picker and the user types arguments.
for _, input in ipairs({ "/", "/mo", "/model ", "  /model arg", "!echo test", "", " \n", "see @src" }) do
  text, cursor = input, #input
  handlers.cursor_moved()
  handlers.text_changed()
  assert(not suggestion and #messages == 0)
end
text, cursor = "retry!", 6
handlers.text_changed()
local resumed = take("document/open")
assert(resumed.doc ~= retried.doc)
local update = take("document/change")
take("event", "text_changed")
local edit = { changes = { change(0, 6, 6, "!") } }
show(retried.doc, retried.version, edit)
assert(not suggestion, "a reply from before the command must stay hidden")

-- A picker or Vim mode change may win the race with a reply for unchanged text.
modal = true
show(resumed.doc, update.version, edit)
assert(not suggestion)
modal, mode = false, "normal"
show(resumed.doc, update.version, edit)
assert(not suggestion)
mode = "insert"
text = "see @src/file and user@example.org /path"
cursor = #text
handlers.text_changed()
local prose = take("document/change")
take("event", "text_changed")
show(resumed.doc, prose.version, { changes = { change(0, cursor, cursor, " please") } })
assert(suggestion.text == text .. " please")
server.on_exit({ code = 0 }, "")
assert(not suggestion and #messages == 0)
-- Only predict after a successful turn with an empty, available prompt.
local queue = {}
smelt.prompt.queued = function() return queue end
text, cursor = "", 0
require("cursortab").setup({ predict_next_prompt = true, matching_prompts = 3 })
handlers.ready()
smelt.session.conversation = function() error("ineligible turns must not read history") end
handlers.turn_end({ cancelled = true })
handlers.turn_end({ error_kind = "failed" })
mode = "normal"
handlers.turn_end({})
mode, modal = "insert", true
handlers.turn_end({})
modal, queue = false, { "queued" }
handlers.turn_end({})
queue, text = {}, "draft"
handlers.turn_end({})
text = ""
smelt.session.conversation = function() return { { role = "user", content = "unanswered" } } end
handlers.turn_end({})
assert(#messages == 0)

-- A keystroke cancels even a pending history read, including when the
-- prompt is empty again by the time the read returns.
smelt.session.conversation = function()
  text, cursor = "/", 1
  handlers.text_changed()
  text, cursor = "", 0
  handlers.text_changed()
  return conversation()
end
handlers.turn_end({})
assert(#messages == 0)
smelt.session.conversation = conversation
local function predict()
  handlers.turn_end({})
  local doc = take("document/open")
  local trigger = take("event", "trigger_completion").state
  assert(trigger.doc == doc.doc and trigger.version == doc.version)
  assert(trigger.cursor.line == 4 and trigger.cursor.col == 6)
  return doc
end
local prediction = predict()
assert(table.concat(prediction.lines, "\n") == "User: what changed?\n\nAssistant: Fixed CaféScore.\n\nUser: ")
assert(#server.on_request["context/related"]() == 0)
local followup = { changes = { change(4, 6, 6, "Yes, please.") } }
show(prediction.doc, prediction.version, followup, part)
assert(text == "" and suggestion.text == "Yes, please." and not suggestion.partial)

-- Tab accepts against the hidden document, then typing sees only the message.
text, cursor = suggestion.text, #suggestion.text
suggestion.on_end("accept")
suggestion = nil
handlers.cursor_moved()
handlers.text_changed()
local appended = take("document/change")
assert(appended.doc == prediction.doc and appended.changes[1].text == text)
local accepted = take("event", "accept").state
assert(accepted.shown == 42 and accepted.version == appended.version and accepted.cursor.col == 6 + #text)
local actual = take("document/open")
assert(actual.doc ~= prediction.doc and #actual.lines == 1 and actual.lines[1] == text and #messages == 0)
handlers.input_submit()
text, cursor = "", 0

for _, invalid in ipairs({ " /quit", "!echo", "User: again", "<|cursor|>", "yes\nAssistant: OK" }) do
  prediction = predict()
  show(prediction.doc, prediction.version, { changes = { change(4, 6, 6, invalid) } })
  assert(not suggestion and take("event", "display_failed").state.shown == 42)
end
prediction = predict()
show(prediction.doc, prediction.version, { changes = { change(0, 0, 4, "Test") } })
assert(not suggestion and take("event", "display_failed").state.shown == 42)

prediction = predict()
show(prediction.doc, prediction.version, followup)
suggestion.on_end("dismiss")
suggestion = nil
assert(take("event", "esc").state.shown == 42)
show(prediction.doc, prediction.version, followup)
assert(not suggestion)

-- Typing instead starts a regular completion, even for a matching prefix.
prediction = predict()
show(prediction.doc, prediction.version, followup)
text, cursor = "Y", 1
handlers.text_changed()
take("event", "esc")
assert(take("document/open").lines[1] == "")
assert(take("document/change").changes[1].text == "Y")
take("event", "text_changed")
text, cursor = "", 0
handlers.text_changed()
show(prediction.doc, prediction.version, followup)
assert(not suggestion and #messages == 0)
print("adapter tests passed")
