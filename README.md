# llmquota

[![CI](https://github.com/zips/llmquota/actions/workflows/ci.yml/badge.svg)](https://github.com/zips/llmquota/actions/workflows/ci.yml)

Per-user limits for apps that call LLMs: "20 requests and 40,000 tokens a minute, and 500,000 tokens a day" for each user, checked and charged in one step in Redis. When the answer comes back, settle the real token count, so short answers give tokens back and long ones cost more.

The limits are three small Lua scripts that run inside Redis or Valkey, so every server and every language shares the same counts with no race between checking and charging. A Lua module wraps them for OpenResty and Kong; from Python, Node, Go or anything else, load the scripts with your Redis client.

```lua
local llmquota = require "llmquota"

local limiter = llmquota.new{
  limits = {
    { name = "requests", capacity = 20, per = 60 },
    { name = "tokens", capacity = 40000, per = 60, counts = "tokens" },
    { name = "daily", capacity = 500000, per = 86400, counts = "tokens" },
  },
}

local result = limiter:acquire(red, user_id, estimated_tokens)
if not result.allowed then
  -- result.limit is "tokens", result.retry_after is 12.4 (seconds)
  return ngx.exit(429)
end
-- ... call the model ...
limiter:settle(red, user_id, estimated_tokens, usage.total_tokens)
```

## How the limits work

Each limit is a bucket that holds up to its capacity and refills evenly over its period: 40,000 tokens a minute come back at about 667 a second, so users get a steady allowance instead of a burst at the top of each minute and a wall after it. A request goes ahead only if every bucket has enough, and then all of them are charged together; if any is short, none is charged and the reply says which limit refused and how many milliseconds until the request would fit. A request larger than a limit's whole capacity gets "never" (-1) rather than a wait.

Token counts aren't known until the answer is written, so acquire charges an estimate, and settle charges or refunds the difference. A limit never refills above its capacity, and a badly low estimate can put a user at most one full period in debt.

Keys look like `llmquota:{user42}:tokens`. The braces keep a user's keys on one Redis Cluster node, which Redis requires for a script that touches several keys. Each key expires as soon as its bucket would be full again, so idle users take no memory.

## The scripts

| Script | KEYS | ARGV | Returns |
| --- | --- | --- | --- |
| [`acquire.lua`](scripts/acquire.lua) | one per limit | per key: capacity, period in ms, cost | `allowed, retry_after_ms, limit, remaining...` |
| [`settle.lua`](scripts/settle.lua) | the token limits | per key: capacity, period in ms, real cost minus the estimate | `remaining...` |
| [`peek.lua`](scripts/peek.lua) | one per limit | per key: capacity, period in ms | per key: `remaining, ms_until_full` |

`allowed` is 1 or 0. `limit` is 0 when allowed, otherwise the position of the limit that refused. `retry_after_ms` is -1 when the request can never fit. The clock is Redis's own `TIME`, so your servers' clocks don't matter.

### Python (redis-py)

```python
import redis

r = redis.Redis()
acquire = r.register_script(open("scripts/acquire.lua").read())
settle = r.register_script(open("scripts/settle.lua").read())

keys = [f"llmquota:{{{user}}}:requests", f"llmquota:{{{user}}}:tokens"]
allowed, wait_ms, limit, *left = acquire(keys=keys, args=[20, 60_000, 1, 40_000, 60_000, estimate])
if not allowed:
    raise TooManyRequests(retry_after=wait_ms / 1000)
reply = client.chat.completions.create(...)
settle(keys=keys[1:], args=[40_000, 60_000, reply.usage.total_tokens - estimate])
```

### Node (ioredis)

```js
redis.defineCommand("llmAcquire", { lua: fs.readFileSync("scripts/acquire.lua", "utf8") });
const [allowed, waitMs] = await redis.llmAcquire(2,
  `llmquota:{${user}}:requests`, `llmquota:{${user}}:tokens`,
  20, 60000, 1, 40000, 60000, estimate);
```

## The Lua module

Copy `lua/llmquota.lua` onto your `lua_package_path`, or `luarocks make` in this folder. It works with [lua-resty-redis](https://github.com/openresty/lua-resty-redis) and any client whose connection has `eval(script, numkeys, ...)`; it uses `EVALSHA` when the client has it, loads scripts on first use and after Redis restarts, and falls back to `EVAL` when `SCRIPT LOAD` isn't allowed.

| Call | Returns |
| --- | --- |
| `llmquota.new{ limits = {...}, prefix = "llmquota" }` | a limiter, or nil and a message saying what is wrong with the settings |
| `limiter:acquire(red, user, tokens)` | `{ allowed, retry_after = seconds or nil for never, limit = name, remaining = { name = n } }` |
| `limiter:settle(red, user, estimated, actual)` | `{ name = remaining }` for the token limits |
| `limiter:status(red, user)` | `{ name = { remaining, full_in = seconds } }` |
| `limiter:headers(result)` | `x-ratelimit-limit-*`, `x-ratelimit-remaining-*` and `retry-after` headers |

Each limit `counts` either `"requests"` (1 per call, the default) or `"tokens"` (the estimate). Errors from Redis come back as `nil, message`, so you can choose to let traffic through when Redis is down; [examples/openresty.lua](examples/openresty.lua) does that in a complete gateway.

## Tests

```bash
lua test/run.lua                 # Lua 5.1 to 5.4 or LuaJIT, against an in-memory stand-in for Redis
bash test/integration.sh         # against a real server: REDIS_HOST, REDIS_PORT
```

CI runs the unit tests on Lua 5.1, 5.4 and LuaJIT, and the integration test on Redis 6, Redis 7 and Valkey 8.

MIT licensed.
