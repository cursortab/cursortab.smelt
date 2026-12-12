-- Keep examples of user writing separate from the answer they may refer to.
-- A next-edit model can copy role labels and tool calls from a transcript.
local text = require("cursortab.text")
local M = {}

local function normalize(s)
  return (s:lower():gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""))
end

-- Only reuse short prose. Reject paths, links, assignments, pasted blocks,
-- credentials and provider delimiters rather than trying to redact them.
local function eligible(s)
  if #s > 160 or s:find("[%c/@=<>\\`]") or s:find("^%s*[!:]") then return false end
  local lower = s:lower()
  if lower:find("%d%d%d%d%d%d") or lower:find("api[%s_%-]*key") then return false end
  for word in lower:gmatch("[%w_%-]+") do
    if #word >= 24 or word:find("token") or word:find("secret") or word:find("password")
      or word:find("bearer") or word:find("credential") or word:find("passwd") then return false end
  end
  return true
end

local function matches(prefix, count, seen)
  if #prefix > 160 or prefix:find("[\r\n]") or #normalize(prefix) < 6 then return end

  -- Pass the original prefix: trailing whitespace matters to the index.
  local prompts = {}
  for _, prompt in ipairs(smelt.history.continuations(prefix, { limit = 50, max_bytes = 160 })) do
    if eligible(prompt) and not seen[normalize(prompt)] then
      prompts[#prompts + 1] = prompt
      if #prompts == count then break end
    end
  end
  return table.concat(prompts, "\n\n")
end

-- Sweep repeats the document in its original, current and prefill sections.
-- Keep the last exchange small enough for a short context window.
local function line(content, bytes)
  local tail = smelt.text.truncate(content, bytes, { keep = "tail" })
  return (tail:gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""))
end

--- A temporary document for predicting the next message, never shown in the prompt.
function M.prediction()
  local messages = smelt.session.conversation({ limit = 16 }) or {}
  local reply
  for i = #messages, 1, -1 do
    local message = messages[i]
    if message.content:find("%S") then
      if message.role == "user" then
        if not reply then return end
        return "User: " .. line(message.content, 140) .. "\n\nAssistant: " .. reply .. "\n\nUser: "
      elseif message.role == "assistant" and not reply then
        reply = line(message.content, 340)
      end
    end
  end
end

--- Virtual files for `context/related`. Reading the conversation yields.
function M.related(matching_prompts)
  local matching = matching_prompts > 0 and smelt.history.continuations
  local prefix = matching and smelt.prompt.text():sub(1, smelt.prompt.cursor())
  local messages = smelt.session.conversation({ limit = 16 }) or {}
  local prompts, seen, reply = {}, {}, nil
  for i = #messages, 1, -1 do
    local message = messages[i]
    local content = message.content
    if content:find("%S") then
      if message.role == "user" and #prompts < 3 then
        table.insert(prompts, 1, smelt.text.truncate(content, matching and 200 or 1000, { keep = "tail" }))
        if matching and #content <= 160 then seen[normalize(content)] = true end
      elseif message.role == "assistant" and not reply then
        reply = smelt.text.truncate(content, matching and 600 or 1000, { keep = "tail" })
      end
    end
    if #prompts == 3 and reply then break end
  end

  local files = smelt.json.array()
  local function add(path, content)
    if content and content ~= "" then
      files[#files + 1] = { path = path, lines = text.split(content) }
    end
  end
  if matching then
    add(".smelt/prompt_history.md", matches(prefix, matching_prompts, seen))
  end
  add(".smelt/last_response.md", reply)
  add(".smelt/previous_prompts.txt", table.concat(prompts, "\n\n"))
  return files
end

return M
