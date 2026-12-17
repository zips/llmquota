local check = require("check")
local FakeRedis = require("fakeredis")

local function source(name)
  local file = assert(io.open("scripts/" .. name .. ".lua", "rb"))
  local text = file:read("*a")
  file:close()
  return text
end

local ACQUIRE, SETTLE, PEEK = source("acquire"), source("settle"), source("peek")
local KEYS = { "q:{u}:requests", "q:{u}:tokens" }

-- 2 requests and 1000 tokens a minute
local function acquire(r, tokens, keys)
  return r:eval(ACQUIRE, 2, (keys or KEYS)[1], (keys or KEYS)[2], 2, 60000, 1, 1000, 60000, tokens)
end

local T = {}

function T.test_allows_and_charges_every_limit()
  local r = FakeRedis.new()
  check.same({ 1, 0, 0, 1, 400 }, acquire(r, 600))
  check.same({ level = "1", ts = tostring(r.now) }, r:call("HGETALL", KEYS[1]))
  check.same("400", r:call("HGETALL", KEYS[2]).level)
end

function T.test_denies_without_charging_and_says_how_long_to_wait()
  local r = FakeRedis.new()
  acquire(r, 600)
  -- 200 tokens short; tokens come back at 1000 a minute, so 12 seconds
  check.same({ 0, 12000, 2, 1, 400 }, acquire(r, 600))
  check.same("1", r:call("HGETALL", KEYS[1]).level, "the request limit was not charged")
  r:advance(11999)
  check.same(0, acquire(r, 600)[1])
  r:advance(1)
  check.same({ 1, 0, 0, 0, 0 }, acquire(r, 600))
end

function T.test_the_longest_wait_wins()
  local r = FakeRedis.new()
  acquire(r, 0)
  acquire(r, 900)
  -- requests: empty, 30 s until one is back; tokens: 100 left, 900 short = 54 s
  check.same({ 0, 54000, 2, 0, 100 }, acquire(r, 1000))
end

function T.test_a_cost_above_capacity_never_fits()
  local r = FakeRedis.new()
  check.same({ 0, -1, 2, 2, 1000 }, acquire(r, 1001))
end

function T.test_refills_evenly_and_stops_at_capacity()
  local r = FakeRedis.new()
  acquire(r, 1000)
  r:advance(30000)
  check.same({ 1, 0, 0, 1, 100 }, acquire(r, 400), "half a minute brings back 500 tokens and 1 request")
  r:advance(600000)
  check.same({ 1, 0, 0, 1, 1000 }, acquire(r, 0), "never more than capacity")
end

function T.test_keys_expire_once_full_again()
  local r = FakeRedis.new()
  acquire(r, 500)
  -- 500 tokens to refill at 1000 a minute = 30 s, plus a second of slack
  check.same(31000, r:call("PTTL", KEYS[2]))
  check.same(31000, r:call("PTTL", KEYS[1]), "1 request at 2 a minute is also 30 s")
  r:advance(31000)
  check.same(-2, r:call("PTTL", KEYS[2]))
  check.same({ 1, 0, 0, 1, 1000 }, acquire(r, 0))
end

function T.test_one_limit_works_alone()
  local r = FakeRedis.new()
  check.same({ 1, 0, 0, 4 }, r:eval(ACQUIRE, 1, "q:{v}:r", 5, 1000, 1))
end

function T.test_settle_charges_and_refunds()
  local r = FakeRedis.new()
  acquire(r, 600)
  check.same({ 700 }, r:eval(SETTLE, 1, KEYS[2], 1000, 60000, -300), "the answer was 300 tokens shorter")
  check.same({ 200 }, r:eval(SETTLE, 1, KEYS[2], 1000, 60000, 500))
  check.same({ 1000 }, r:eval(SETTLE, 1, KEYS[2], 1000, 60000, -5000), "never above capacity")
  check.same({ -1000 }, r:eval(SETTLE, 1, KEYS[2], 1000, 60000, 9999), "debt is capped at one capacity")
  check.same({ 0, 120000, 2, 1, -1000 }, acquire(r, 1000), "a user in debt waits for the debt to refill too")
end

function T.test_settle_several_limits()
  local r = FakeRedis.new()
  check.same({ 90, 990 }, r:eval(SETTLE, 2, "a", "b", 100, 60000, 10, 1000, 86400000, 10))
end

function T.test_peek_takes_nothing()
  local r = FakeRedis.new()
  check.same({ 2, 0, 1000, 0 }, r:eval(PEEK, 2, KEYS[1], KEYS[2], 2, 60000, 1000, 60000))
  acquire(r, 250)
  r:advance(6000)
  check.same({ 1, 24000, 850, 9000 }, r:eval(PEEK, 2, KEYS[1], KEYS[2], 2, 60000, 1000, 60000))
  local calls = #r.calls
  r:eval(PEEK, 1, KEYS[1], 2, 60000)
  for i = calls + 1, #r.calls do
    check.truthy(r.calls[i] ~= "HSET" and r.calls[i] ~= "PEXPIRE", "peek wrote " .. r.calls[i])
  end
end

function T.test_fractions_of_a_token_add_up()
  local r = FakeRedis.new()
  r:eval(ACQUIRE, 1, "f", 3, 1000, 3)
  for _ = 1, 3 do
    r:advance(111)
  end
  -- 333 ms at 3 per second is 0.999 tokens: not yet one
  check.same({ 0, 1, 1, 0 }, r:eval(ACQUIRE, 1, "f", 3, 1000, 1))
  r:advance(1)
  check.same({ 1, 0, 0, 0 }, r:eval(ACQUIRE, 1, "f", 3, 1000, 1))
end

function T.test_bad_arguments_are_refused()
  local r = FakeRedis.new()
  check.fails(function() r:eval(ACQUIRE, 1, "k", 1, 2) end, "three arguments per key")
  check.fails(function() r:eval(ACQUIRE, 0) end, "three arguments per key")
  check.fails(function() r:eval(ACQUIRE, 1, "k", 0, 1000, 1) end, "limit 1 needs a capacity")
  check.fails(function() r:eval(ACQUIRE, 2, "a", "b", 1, 1, 1, 5, 1000, -1) end, "limit 2")
  check.fails(function() r:eval(SETTLE, 1, "k", 1, 1000, "x") end, "a number for the change")
  check.fails(function() r:eval(PEEK, 1, "k", 1) end, "two arguments per key")
  check.same(nil, r.data.k, "nothing was written")
end

return T
