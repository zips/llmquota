-- llmquota peek: see what each limit has left, without taking anything.
--
-- KEYS    one key per limit
-- ARGV    two numbers per key: capacity and period in milliseconds
--
-- Returns two numbers per limit, in KEYS order: what is left, rounded down, and the
-- milliseconds until the limit is full again.

local n = #KEYS
if n == 0 or #ARGV ~= n * 2 then
  return redis.error_reply("llmquota: give one key per limit and two arguments per key: capacity, period in ms")
end

local time = redis.call("TIME")
local now = tonumber(time[1]) * 1000 + math.floor(tonumber(time[2]) / 1000)

local result = {}
for i = 1, n do
  local capacity = tonumber(ARGV[i * 2 - 1])
  local period = tonumber(ARGV[i * 2])
  if not capacity or capacity <= 0 or not period or period <= 0 then
    return redis.error_reply("llmquota: limit " .. i .. " needs a capacity and a period above 0")
  end
  local saved = redis.call("HMGET", KEYS[i], "level", "ts")
  local level = tonumber(saved[1]) or capacity
  local at = tonumber(saved[2]) or now
  if now > at then
    level = math.min(capacity, level + (now - at) * capacity / period)
  end
  result[#result + 1] = math.floor(level)
  result[#result + 1] = math.ceil((capacity - level) * period / capacity)
end
return result
