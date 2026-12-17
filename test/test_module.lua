local check = require("check")
local FakeRedis = require("fakeredis")
local llmquota = require("llmquota")

local LIMITS = {
  { name = "requests", capacity = 2, per = 60 },
  { name = "tokens", capacity = 1000, per = 60, counts = "tokens" },
  { name = "daily", capacity = 5000, per = 86400, counts = "tokens" },
}

local T = {}

local function read(path)
  local file = assert(io.open(path, "rb"))
  local text = file:read("*a")
  file:close()
  return text
end

function T.test_embedded_scripts_match_the_files()
  for _, name in ipairs({ "acquire", "settle", "peek" }) do
    check.truthy(llmquota.scripts[name] == read("scripts/" .. name .. ".lua"),
      "lua/llmquota.lua has an old copy of scripts/" .. name .. ".lua")
  end
end

function T.test_acquire_settle_and_status()
  local r = FakeRedis.new()
  local red = r:client()
  local limiter = assert(llmquota.new({ limits = LIMITS }))
  local result = assert(limiter:acquire(red, "user-42", 600))
  check.same({ allowed = true, retry_after = 0, remaining = { daily = 4400, requests = 1, tokens = 400 } }, result)
  check.same("400", r:call("HGETALL", "llmquota:{user-42}:tokens").level)

  result = assert(limiter:acquire(red, "user-42", 600))
  check.same({ allowed = false, limit = "tokens", retry_after = 12, remaining = { daily = 4400, requests = 1, tokens = 400 } }, result)

  check.same({ daily = 4700, tokens = 700 }, assert(limiter:settle(red, "user-42", 600, 300)))
  check.same({}, assert(limiter:settle(red, "user-42", 300, 300)), "no change, no call")

  r:advance(6000)
  local status = assert(limiter:status(red, "user-42"))
  check.same({ remaining = 1, full_in = 24 }, status.requests)
  check.same({ remaining = 800, full_in = 12 }, status.tokens)
  check.same(4700, status.daily.remaining)
  check.between(5177, 5179, status.daily.full_in, "299.65 tokens at 5000 a day")
end

function T.test_a_request_too_large_never_fits()
  local limiter = assert(llmquota.new({ limits = LIMITS }))
  local result = assert(limiter:acquire(FakeRedis.new():client(), "u", 1500))
  check.same(false, result.allowed)
  check.same("tokens", result.limit)
  check.same(nil, result.retry_after)
end

function T.test_users_do_not_share_limits()
  local r = FakeRedis.new()
  local limiter = assert(llmquota.new({ limits = LIMITS, prefix = "app" }))
  local red = r:client()
  limiter:acquire(red, "a", 1000)
  check.same(true, limiter:acquire(red, "b", 1000).allowed)
  check.same(false, limiter:acquire(red, "a", 1).allowed)
  check.same({ "app:{a}:requests", "app:{a}:tokens", "app:{a}:daily" }, limiter:keys("a"))
end

function T.test_scripts_are_loaded_once_and_reloaded_after_a_flush()
  local r = FakeRedis.new()
  local red = r:client()
  local limiter = assert(llmquota.new({ limits = LIMITS }))
  limiter:acquire(red, "u", 1)
  limiter:acquire(red, "u", 1)
  check.same({ "load", "evalsha", "evalsha" }, red.sent)
  r.scripts = {}
  red.sent = {}
  check.same(true, limiter:acquire(red, "u2", 1).allowed)
  check.same({ "evalsha", "load", "evalsha" }, red.sent, "NOSCRIPT means load again and retry")
end

function T.test_clients_with_only_eval()
  local r = FakeRedis.new()
  local red = r:plain_client()
  local limiter = assert(llmquota.new({ limits = LIMITS }))
  check.same(true, limiter:acquire(red, "u", 10).allowed)
  check.same({ "eval" }, red.sent)

  local refused = r:client({ no_script = true })
  local other = assert(llmquota.new({ limits = LIMITS }))
  check.same(true, other:acquire(refused, "v", 10).allowed)
  check.same(true, other:acquire(refused, "v", 10).allowed)
  check.same({ "eval", "eval" }, refused.sent, "a server that refuses SCRIPT LOAD gets EVAL, asked once")
end

function T.test_errors_from_redis_are_returned()
  local limiter = assert(llmquota.new({ limits = LIMITS }))
  local broken = {
    eval = function() return nil, "connection refused" end,
  }
  local result, err = limiter:acquire(broken, "u", 1)
  check.same(nil, result)
  check.same("connection refused", err)
  check.same(nil, (limiter:status(broken, "u")))
  check.same(nil, (limiter:settle(broken, "u", 1, 5)))
end

function T.test_bad_settings_and_input()
  local cases = {
    { nil, "list of limits" },
    { { limits = {} }, "list of limits" },
    { { limits = { { name = "bad name", capacity = 1, per = 1 } } }, "letters, digits" },
    { { limits = { { name = "a", capacity = 0, per = 1 } } }, "capacity above 0" },
    { { limits = { { name = "a", capacity = 1 } } }, "per, the period" },
    { { limits = { { name = "a", capacity = 1, per = 1, counts = "words" } } }, "counts must be" },
    { { limits = { { name = "a", capacity = 1, per = 1 }, { name = "a", capacity = 1, per = 1 } } }, "two limits are called a" },
    { { limits = LIMITS, prefix = "a{b" }, "without braces" },
  }
  for _, case in ipairs(cases) do
    local limiter, err = llmquota.new(case[1])
    check.same(nil, limiter)
    check.truthy(err:find(case[2], 1, true), "expected " .. case[2] .. ", got " .. err)
  end
  local limiter = assert(llmquota.new({ limits = LIMITS }))
  local red = FakeRedis.new():client()
  check.same({ nil, "the user id must be 1 to 200 characters without braces" }, { limiter:acquire(red, "a}b", 1) })
  check.same(nil, (limiter:acquire(red, "", 1)))
  check.same(nil, (limiter:acquire(red, "u", -5)))
  check.same(nil, (limiter:settle(red, "u", 5)))
  check.same(true, limiter:acquire(red, 12345).allowed, "numeric ids and a missing estimate are fine")
end

function T.test_rate_limit_headers()
  local limiter = assert(llmquota.new({ limits = LIMITS }))
  local denied = { allowed = false, retry_after = 11.2, remaining = { requests = 0, tokens = -40, daily = 4000 } }
  check.same({
    ["retry-after"] = "12",
    ["x-ratelimit-limit-daily"] = "5000",
    ["x-ratelimit-limit-requests"] = "2",
    ["x-ratelimit-limit-tokens"] = "1000",
    ["x-ratelimit-remaining-daily"] = "4000",
    ["x-ratelimit-remaining-requests"] = "0",
    ["x-ratelimit-remaining-tokens"] = "0",
  }, limiter:headers(denied))
end

return T
