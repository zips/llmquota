-- llmquota settle: correct the charge once the real cost is known.
--
-- acquire charges an estimate, because the length of an answer is not known before it is
-- written. Once the API reports the real usage, settle takes the difference.
--
-- KEYS    the same keys as acquire, or only the ones whose cost changed
-- ARGV    three numbers per key: capacity, period in milliseconds, and the change, which is
--         the real cost minus what acquire charged. Positive takes more, negative gives back.
--
-- A limit never goes above its capacity, and never below minus its capacity, so even a
-- badly wrong estimate holds the user back by at most one more period.
--
-- Returns what each limit has left, rounded down, in KEYS order.

pcall(function() redis.replicate_commands() end)

local n = #KEYS
if n == 0 or #ARGV ~= n * 3 then
  return redis.error_reply("llmquota: give one key per limit and three arguments per key: capacity, period in ms, change")
end

local time = redis.call("TIME")
local now = tonumber(time[1]) * 1000 + math.floor(tonumber(time[2]) / 1000)

local result = {}
for i = 1, n do
  local capacity = tonumber(ARGV[i * 3 - 2])
  local period = tonumber(ARGV[i * 3 - 1])
  local change = tonumber(ARGV[i * 3])
  if not capacity or capacity <= 0 or not period or period <= 0 or not change then
    return redis.error_reply("llmquota: limit " .. i .. " needs a capacity and a period above 0 and a number for the change")
  end
  local saved = redis.call("HMGET", KEYS[i], "level", "ts")
  local level = tonumber(saved[1]) or capacity
  local at = tonumber(saved[2]) or now
  if now > at then
    level = math.min(capacity, level + (now - at) * capacity / period)
  end
  level = math.max(-capacity, math.min(capacity, level - change))
  redis.call("HSET", KEYS[i], "level", string.format("%.17g", level), "ts", now)
  redis.call("PEXPIRE", KEYS[i], math.ceil((capacity - level) * period / capacity) + 1000)
  result[i] = math.floor(level)
end
return result
