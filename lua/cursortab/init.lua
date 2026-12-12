-- Next-edit completions in the smelt prompt, from the cursortab engine
-- (`cursortab-server`). The plugin speaks the engine's frontend protocol: the
-- prompt is the document, each submitted message starts a new one, and what
-- the server shows is the prompt's suggestion.

local document = require("cursortab.document")
local display = require("cursortab.display")
local context = require("cursortab.context")
local stats = require("cursortab.stats")

local M = {}

local PROTOCOL = 2

-- Options of the plugin. The other options of `setup` (`log_level`,
-- `contribute_data`, `behavior`, `provider`) belong to the server, which
-- defaults and checks them; `provider.api_key_env` names the variable that
-- holds the API key.
local DEFAULTS = {
  cmd = "cursortab-server",
  -- Directory of the server log and state. Defaults to `cursortab` in the
  -- XDG state directory.
  state_dir = nil,
  -- Up to three earlier requests that start like the text at the cursor.
  matching_prompts = 0,
  predict_next_prompt = false,
}

-- Options of `setup`: those of the plugin, then those of the server.
local OPTIONS = {
  cmd = true, state_dir = true, matching_prompts = true, predict_next_prompt = true,
  log_level = true, contribute_data = true, behavior = true, provider = true,
}

-- Behavior the prompt needs whatever the user sets: it completes only while
-- typing, has no cursor jumps, and a typing pause ends an edit since the prompt
-- rarely leaves insert mode.
local PROMPT_BEHAVIOR = {
  idle_completion_delay = -1,
  edit_commit_delay = 1000,
  complete_in_insert = true,
  complete_in_normal = false,
  cursor_prediction = { enabled = false },
}

local config
local client ---@type smelt.rpc.Client?
local status = { state = "Stopped", pending = false }
local regs = {}
local pending_turn -- The turn whose conversation is still being read.

local function merge(base, over)
  local out = {}
  for k, v in pairs(base) do out[k] = v end
  for k, v in pairs(over or {}) do
    if type(v) == "table" and type(base[k]) == "table" then
      out[k] = merge(base[k], v)
    else
      out[k] = v
    end
  end
  return out
end

local function state_dir()
  if config.state_dir then return smelt.path.expand(config.state_dir) end
  local xdg = smelt.os.getenv("XDG_STATE_HOME")
  local base = (xdg and xdg ~= "") and xdg or smelt.path.expand("~/.local/state")
  return smelt.path.join(base, "cursortab")
end

-- The options of the session: those the user set, over which the prompt
-- sets its behavior.
local function session_config(opts)
  local session = {
    log_level = opts.log_level,
    contribute_data = opts.contribute_data,
    behavior = merge(opts.behavior or {}, PROMPT_BEHAVIOR),
  }
  local provider = merge(opts.provider or {}, {})
  if provider.api_key_env then
    provider.api_key = smelt.os.getenv(provider.api_key_env) or ""
    provider.api_key_env = nil
  end
  if next(provider) then session.provider = provider end
  return session
end

-- Forget the server, once it stopped.
local function stopped()
  pending_turn = nil
  client = nil
  document.detach()
  display.reset()
  status = { state = "Stopped", pending = false }
end

local function stop()
  if client then client:remove() end
  stopped()
end

local function start(opts)
  stop()
  local dir = state_dir()
  local log = smelt.path.join(dir, ("cursortab-smelt-%d.log"):format(smelt.time.now_ms()))
  local new_client, err
  new_client, err = smelt.rpc.start(config.cmd, { "-log", log }, {
    cwd = smelt.os.cwd(),
    on_notification = function(method, params)
      if method == "show" or method == "clear" then
        display.handlers[method](params)
      elseif method == "status" then
        status = { state = params.state, pending = params.pending, log = status.log }
      elseif method == "resync" and params.doc == document.current() then
        display.reset()
        document.open()
      end
    end,
    on_request = {
      ["context/related"] = function()
        local doc, version = document.current(), document.version()
        if document.predicting() or not document.matches(doc, version) then return smelt.json.array() end
        local cursor = smelt.prompt.cursor()
        local files = context.related(config.matching_prompts)
        if cursor ~= smelt.prompt.cursor() or not document.matches(doc, version) then
          return smelt.json.array()
        end
        return files
      end,
    },
    on_exit = function(exit, stderr)
      if client ~= new_client then return end
      stopped()
      local how = exit.code and ("code " .. exit.code) or ("signal " .. tostring(exit.signal))
      smelt.notify.warn(("cursortab server exited (%s)%s"):format(how,
        stderr ~= "" and (": " .. stderr:gsub("%s+$", "")) or ""), "cursortab")
    end,
  })
  if not new_client then
    smelt.notify.error("cursortab: " .. tostring(err), "cursortab")
    return
  end
  client = new_client
  status = { state = "Starting", pending = false, log = log }
  smelt.spawn(function()
    local result, init_err = new_client:request("initialize", {
      protocol = PROTOCOL,
      client = { name = "smelt", version = smelt.version or "", os = smelt.os.platform() },
      capabilities = { diagnostics = false, syntax = false, related = true, copilot = false, windsurf = false },
      config = session_config(opts),
    })
    if client ~= new_client then return end
    if not result then
      smelt.notify.error("cursortab: " .. tostring(init_err), "cursortab")
      stop()
      return
    end
    status = { state = "Idle", pending = false, log = result.log }
    -- The server takes the document only after initialize.
    document.attach(new_client)
  end)
end

--- Start completions with `opts` over the defaults. Calling it again
--- restarts the server with the new options.
function M.setup(opts)
  opts = opts or {}
  for key in pairs(opts) do
    if OPTIONS[key] == nil then
      error("cursortab: unknown option " .. tostring(key), 2)
    end
  end
  if opts.predict_next_prompt ~= nil and type(opts.predict_next_prompt) ~= "boolean" then
    error("cursortab: predict_next_prompt must be a boolean", 2)
  end
  local count = opts.matching_prompts
  if count == nil then count = DEFAULTS.matching_prompts end
  if type(count) ~= "number" or count % 1 ~= 0 or count < 0 or count > 3 then
    error("cursortab: matching_prompts must be an integer between 0 and 3", 2)
  end
  for _, reg in ipairs(regs) do reg:remove() end
  regs = {}
  config = merge(DEFAULTS, opts)

  local function cancel_prediction()
    pending_turn = nil
    if not document.predicting() then return end
    display.reset()
    document.send("esc")
  end
  local function update(kind)
    if pending_turn or document.predicting() then
      if document.can_predict() then return end
      cancel_prediction()
    end
    document.send(kind)
    if not document.current() then display.reset() end
  end
  local prompt = smelt.prompt.win
  table.insert(regs, prompt:on("text_changed", function() update("text_changed") end))
  table.insert(regs, prompt:on("cursor_moved", function() update("cursor_moved") end))
  local insert = document.insert()
  table.insert(regs, smelt.signal.on("vim_mode", function()
    local now = document.insert()
    if now == insert then return end
    insert = now
    update(now and "insert_enter" or "insert_leave")
  end))
  table.insert(regs, smelt.events.on("unload", stats.flush))
  local function next_prompt()
    pending_turn = nil
    stats.flush()
    display.reset()
    document.next()
  end
  table.insert(regs, smelt.events.on("input_submit", next_prompt))
  table.insert(regs, smelt.signal.on("session_epoch", next_prompt))
  if config.predict_next_prompt then
    table.insert(regs, smelt.events.on("turn_start", cancel_prediction))
    table.insert(regs, smelt.signal.on("history_epoch", cancel_prediction))
    table.insert(regs, smelt.signal.on("prompt_queue_revision", cancel_prediction))
    table.insert(regs, smelt.events.on("turn_end", function(turn)
      if turn.cancelled or turn.error_kind or not document.can_predict() then return end
      -- Smelt retires the turn epoch just after turn_end. Invalidate the
      -- pending read on the next turn or prompt change instead.
      pending_turn = turn
      smelt.spawn(function()
        local transcript = context.prediction()
        if pending_turn ~= turn then return end
        pending_turn = nil
        if not transcript or not document.can_predict() then return end
        display.reset()
        document.predict(transcript)
      end)
    end))
  end
  table.insert(regs, smelt.events.on("ready", function() start(opts) end))
  table.insert(regs, smelt.cmd.register("cursortab", function(_, args)
    local sub = args and args[1]
    if sub == "restart" then
      start(opts)
    else
      smelt.notify.info(("cursortab: %s%s%s"):format(status.state,
        status.pending and " (request in flight)" or "",
        status.log and ("\nlog: " .. status.log) or ""), "cursortab")
    end
  end, { desc = "cursortab status, or `restart` the server", args = { "restart?" } }))
end

return M
