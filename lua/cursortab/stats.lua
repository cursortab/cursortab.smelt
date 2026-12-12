-- Local counters only. A display does not imply acceptance or dismissal:
-- typing through a suggestion can also cause the engine to replace it.
local M = {}
local counts, changed_at

function M.flush()
  if counts and counts.shown > 0 then smelt.log.info("cursortab.suggestions", counts) end
  counts = { shown = 0, accept = 0, partial = 0, dismiss = 0, timed = 0, latency_ms = 0 }
  changed_at = nil
end

function M.changed()
  changed_at = smelt.time.monotonic_ms()
end

function M.shown()
  counts.shown = counts.shown + 1
  if changed_at then
    counts.timed = counts.timed + 1
    counts.latency_ms = counts.latency_ms + smelt.time.monotonic_ms() - changed_at
    changed_at = nil
  end
end

function M.ended(reason)
  if reason == "accept" or reason == "partial" or reason == "dismiss" then
    counts[reason] = counts[reason] + 1
  end
end

M.flush()
return M
