-- llmquota acquire: take what a request needs from one or more limits at once, or take nothing.
--
-- KEYS    one hash per limit, for example "llmquota:{user42}:tokens". Keep the user's id in
--         {braces} so Redis Cluster stores all of that user's keys together.
-- ARGV    three numbers per key, in the same order as KEYS:
--           capacity  the most the limit allows per period, for example 40000 tokens
--           period    the period in milliseconds, for example 60000 for a minute
--           cost      what this request takes, for example 1 request or 1200 tokens
--
-- Each limit is a bucket that holds up to capacity and refills evenly over the period, so
-- 40000 tokens a minute come back at about 667 a second. The request goes ahead only if
-- every bucket has enough, and then all of them are charged together.
--
-- Returns {allowed, retry_after_ms, limit, remaining...}
--   allowed         1 if the request may go ahead, 0 if not
--   retry_after_ms  0 if allowed; otherwise the wait until it would be, or -1 if it never
--                   can be because the cost is more than the capacity
--   limit           0 if allowed; otherwise the position in KEYS of the limit that said no
--   remaining...    what each limit has left after this request, rounded down, in KEYS order

pcall(function() redis.replicate_commands() end) -- needed before Redis 5, harmless after

local n = #KEYS
if n == 0 or #ARGV ~= n * 3 then
  return redis.error_reply("llmquota: give one key per limit and three arguments per key: capacity, period in ms, cost")
end

local time = redis.call("TIME")
local now = tonumber(time[1]) * 1000 + math.floor(tonumber(time[2]) / 1000)

local capacity, period, cost, level = {}, {}, {}, {}
for i = 1, n do
  capacity[i] = tonumber(ARGV[i * 3 - 2])
  period[i] = tonumber(ARGV[i * 3 - 1])
  cost[i] = tonumber(ARGV[i * 3])
  if not capacity[i] or capacity[i] <= 0 or not period[i] or period[i] <= 0 or not cost[i] or cost[i] < 0 then
    return redis.error_reply("llmquota: limit " .. i .. " needs a capacity and a period above 0 and a cost of 0 or more")
  end
  local saved = redis.call("HMGET", KEYS[i], "level", "ts")
  local was = tonumber(saved[1]) or capacity[i]
  local at = tonumber(saved[2]) or now
  if now > at then
    was = math.min(capacity[i], was + (now - at) * capacity[i] / period[i])
  end
  level[i] = was
end

local wait, blocker = 0, 0
for i = 1, n do
  if cost[i] > level[i] then
    if cost[i] > capacity[i] then
      wait, blocker = -1, i
      break
    end
    local ms = math.ceil((cost[i] - level[i]) * period[i] / capacity[i])
    if ms > wait then
      wait, blocker = ms, i
    end
  end
end

local result = { blocker == 0 and 1 or 0, wait, blocker }
for i = 1, n do
  if blocker == 0 then
    level[i] = level[i] - cost[i]
    redis.call("HSET", KEYS[i], "level", string.format("%.17g", level[i]), "ts", now)
    redis.call("PEXPIRE", KEYS[i], math.ceil((capacity[i] - level[i]) * period[i] / capacity[i]) + 1000)
  end
  result[#result + 1] = math.floor(level[i])
end
return result
