--- llmquota: per-user request and token limits for LLM apps, enforced atomically in Redis.
--
-- Works with lua-resty-redis in OpenResty and Kong, and with any client whose connection
-- object has eval(script, numkeys, ...) and, optionally, script("load", ...) and evalsha.
--
--   local llmquota = require "llmquota"
--   local limiter = llmquota.new{
--     limits = {
--       { name = "requests", capacity = 20, per = 60, counts = "requests" },
--       { name = "tokens", capacity = 40000, per = 60, counts = "tokens" },
--       { name = "daily", capacity = 500000, per = 86400, counts = "tokens" },
--     },
--   }
--   local result, err = limiter:acquire(red, user_id, estimated_tokens)
--   if not result then error(err) end
--   if not result.allowed then return ngx.exit(429) end
--   ...call the model...
--   limiter:settle(red, user_id, estimated_tokens, usage.total_tokens)

local unpack = table.unpack or unpack

local llmquota = { _VERSION = "0.1.0" }

-- The Redis scripts, the same text as the files in scripts/, so other languages can load those.
llmquota.scripts = {
  acquire = [==[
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
]==],
  settle = [==[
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
]==],
  peek = [==[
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
]==],
}

local Limiter = {}
Limiter.__index = Limiter

local COUNTS = { requests = true, tokens = true }

--- Make a limiter.
-- @param options table with:
--   limits  list of { name = text, capacity = number, per = seconds, counts = "requests" or "tokens" }
--   prefix  start of every Redis key, "llmquota" by default
function llmquota.new(options)
  if type(options) ~= "table" or type(options.limits) ~= "table" or #options.limits == 0 then
    return nil, "llmquota.new needs a list of limits"
  end
  local prefix = options.prefix or "llmquota"
  if type(prefix) ~= "string" or prefix == "" or prefix:find("[{}]") then
    return nil, "the prefix must be text without braces"
  end
  local limits, seen = {}, {}
  for i, limit in ipairs(options.limits) do
    local where = "limit " .. i
    if type(limit) ~= "table" then
      return nil, where .. " must be a table"
    end
    if type(limit.name) ~= "string" or not limit.name:match("^[%w_%-]+$") then
      return nil, where .. " needs a name made of letters, digits, - and _"
    end
    if seen[limit.name] then
      return nil, "two limits are called " .. limit.name
    end
    if type(limit.capacity) ~= "number" or limit.capacity <= 0 then
      return nil, limit.name .. " needs a capacity above 0"
    end
    if type(limit.per) ~= "number" or limit.per <= 0 then
      return nil, limit.name .. " needs per, the period in seconds, above 0"
    end
    local counts = limit.counts or "requests"
    if not COUNTS[counts] then
      return nil, limit.name .. ": counts must be \"requests\" or \"tokens\""
    end
    seen[limit.name] = true
    limits[i] = { name = limit.name, capacity = limit.capacity, period = math.floor(limit.per * 1000), counts = counts }
  end
  return setmetatable({ prefix = prefix, limits = limits, shas = {} }, Limiter)
end

--- The Redis key of each limit for one user, in the order of the limits.
function Limiter:keys(subject)
  subject = tostring(subject)
  if subject == "" or #subject > 200 or subject:find("[{}]") then
    return nil, "the user id must be 1 to 200 characters without braces"
  end
  local keys = {}
  for i, limit in ipairs(self.limits) do
    keys[i] = self.prefix .. ":{" .. subject .. "}:" .. limit.name
  end
  return keys
end

-- Run a script by its SHA1 when the client can, loading it on first use and again after
-- Redis forgets it (NOSCRIPT). Clients without EVALSHA, and servers that refuse SCRIPT LOAD,
-- get the whole script with EVAL instead.
function Limiter:run(red, name, keys, args)
  local params = { #keys }
  for _, k in ipairs(keys) do params[#params + 1] = k end
  for _, a in ipairs(args) do params[#params + 1] = a end
  local source = llmquota.scripts[name]
  if red.evalsha and red.script and not self.eval_only then
    for _ = 1, 2 do
      local sha = self.shas[name]
      if not sha then
        sha = red:script("load", source)
        if type(sha) ~= "string" then
          self.eval_only = true
          break
        end
        self.shas[name] = sha
      end
      local result, err = red:evalsha(sha, unpack(params))
      if result ~= nil or not tostring(err):find("NOSCRIPT", 1, true) then
        return result, err
      end
      self.shas[name] = nil
    end
  end
  return red:eval(source, unpack(params))
end

local function seconds(ms)
  return ms / 1000
end

--- Take one request and the estimated tokens from every limit, or nothing if any limit is short.
-- @return { allowed = boolean, retry_after = seconds or nil if it never fits, limit = name or nil,
--           remaining = { [name] = number } }, or nil and an error
function Limiter:acquire(red, subject, tokens)
  tokens = tokens or 0
  if type(tokens) ~= "number" or tokens < 0 then
    return nil, "the token estimate must be a number of 0 or more"
  end
  local keys, err = self:keys(subject)
  if not keys then
    return nil, err
  end
  local args = {}
  for _, limit in ipairs(self.limits) do
    args[#args + 1] = limit.capacity
    args[#args + 1] = limit.period
    args[#args + 1] = limit.counts == "tokens" and math.ceil(tokens) or 1
  end
  local reply, failure = self:run(red, "acquire", keys, args)
  if type(reply) ~= "table" then
    return nil, failure or "unexpected reply from Redis"
  end
  local result = { allowed = tonumber(reply[1]) == 1, remaining = {} }
  local wait, blocker = tonumber(reply[2]), tonumber(reply[3])
  if not result.allowed then
    result.limit = self.limits[blocker] and self.limits[blocker].name
    result.retry_after = wait >= 0 and seconds(wait) or nil
  else
    result.retry_after = 0
  end
  for i, limit in ipairs(self.limits) do
    result.remaining[limit.name] = tonumber(reply[3 + i])
  end
  return result
end

--- Charge or refund the difference between the estimate and the real token count.
-- @return { [name] = remaining } for the token limits, or nil and an error
function Limiter:settle(red, subject, estimated, actual)
  if type(estimated) ~= "number" or type(actual) ~= "number" or actual < 0 then
    return nil, "settle needs the estimated and the actual token counts"
  end
  local all, err = self:keys(subject)
  if not all then
    return nil, err
  end
  local keys, args, names = {}, {}, {}
  local change = math.ceil(actual) - math.ceil(estimated)
  for i, limit in ipairs(self.limits) do
    if limit.counts == "tokens" then
      keys[#keys + 1] = all[i]
      names[#names + 1] = limit.name
      args[#args + 1] = limit.capacity
      args[#args + 1] = limit.period
      args[#args + 1] = change
    end
  end
  if #keys == 0 or change == 0 then
    return {}
  end
  local reply, failure = self:run(red, "settle", keys, args)
  if type(reply) ~= "table" then
    return nil, failure or "unexpected reply from Redis"
  end
  local remaining = {}
  for i, name in ipairs(names) do
    remaining[name] = tonumber(reply[i])
  end
  return remaining
end

--- What each limit has left and how long until it is full, without taking anything.
-- @return { [name] = { remaining = number, full_in = seconds } }, or nil and an error
function Limiter:status(red, subject)
  local keys, err = self:keys(subject)
  if not keys then
    return nil, err
  end
  local args = {}
  for _, limit in ipairs(self.limits) do
    args[#args + 1] = limit.capacity
    args[#args + 1] = limit.period
  end
  local reply, failure = self:run(red, "peek", keys, args)
  if type(reply) ~= "table" then
    return nil, failure or "unexpected reply from Redis"
  end
  local status = {}
  for i, limit in ipairs(self.limits) do
    status[limit.name] = { remaining = tonumber(reply[i * 2 - 1]), full_in = seconds(tonumber(reply[i * 2])) }
  end
  return status
end

--- Headers in the style of the OpenAI and Anthropic APIs, for a 429 or a successful reply.
function Limiter:headers(result)
  local headers = {}
  for _, limit in ipairs(self.limits) do
    local remaining = result.remaining and result.remaining[limit.name]
    if remaining then
      headers["x-ratelimit-limit-" .. limit.name] = tostring(limit.capacity)
      headers["x-ratelimit-remaining-" .. limit.name] = tostring(math.max(0, remaining))
    end
  end
  if result.allowed == false and result.retry_after then
    headers["retry-after"] = tostring(math.ceil(result.retry_after))
  end
  return headers
end

return llmquota
