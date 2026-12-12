-- Text math of the protocol on the prompt's text: positions `{ line, col }`
-- (0-indexed line, byte column) and byte offsets, and text edits.

local M = {}

--- The lines of `s`.
function M.split(s)
  local out = {}
  for line in (s .. "\n"):gmatch("(.-)\n") do
    out[#out + 1] = line
  end
  return out
end

--- The position of byte offset `offset` (0-indexed) of `s`.
function M.position(s, offset)
  local line, line_start = 0, 1
  local newline = s:find("\n", 1, true)
  while newline and newline <= offset do
    line, line_start = line + 1, newline + 1
    newline = s:find("\n", newline + 1, true)
  end
  return { line = line, col = offset - line_start + 1 }
end

--- The byte offset (0-indexed) of position `pos` of `s`. A column past the
--- end of its line stands for the end of the line.
function M.offset(s, pos)
  local line_start = 1
  for _ = 1, pos.line do
    local newline = s:find("\n", line_start, true)
    if not newline then error(("line %d out of the text"):format(pos.line), 0) end
    line_start = newline + 1
  end
  local line_end = (s:find("\n", line_start, true) or #s + 1) - 1
  return math.min(line_start - 1 + pos.col, line_end)
end

--- `s` with `changes`, text edits, applied in order.
function M.apply(s, changes)
  for _, change in ipairs(changes) do
    local from = M.offset(s, change.range.start)
    local to = M.offset(s, change.range["end"])
    s = s:sub(1, from) .. change.text .. s:sub(to + 1)
  end
  return s
end

local function is_continuation(s, i)
  local byte = s:byte(i)
  return byte ~= nil and byte >= 0x80 and byte < 0xC0
end

--- The bytes `old` and `new` share at their start and at their end, on
--- UTF-8 boundaries and without overlapping.
function M.common_ends(old, new)
  local prefix = 0
  local limit = math.min(#old, #new)
  while prefix < limit and old:byte(prefix + 1) == new:byte(prefix + 1) do prefix = prefix + 1 end
  while prefix > 0 and (is_continuation(old, prefix + 1) or is_continuation(new, prefix + 1)) do
    prefix = prefix - 1
  end
  local suffix = 0
  limit = limit - prefix
  while suffix < limit and old:byte(#old - suffix) == new:byte(#new - suffix) do suffix = suffix + 1 end
  while suffix > 0 and (is_continuation(old, #old - suffix + 1) or is_continuation(new, #new - suffix + 1)) do
    suffix = suffix - 1
  end
  return prefix, suffix
end

return M
