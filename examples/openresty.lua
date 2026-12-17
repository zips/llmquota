-- An OpenResty gateway in front of an OpenAI-compatible API, with per-user limits.
-- nginx.conf:
--
--   lua_package_path "/path/to/llmquota/lua/?.lua;;";
--   location /v1/chat/completions {
--     access_by_lua_file /path/to/llmquota/examples/openresty.lua;
--     proxy_pass https://api.openai.com;
--   }
--
-- The user id comes from a header your own auth layer sets; never trust one sent by the client.

local redis = require "resty.redis"
local cjson = require "cjson.safe"
local llmquota = require "llmquota"

local limiter = assert(llmquota.new({
  limits = {
    { name = "requests", capacity = 20, per = 60 },
    { name = "tokens", capacity = 40000, per = 60, counts = "tokens" },
    { name = "daily", capacity = 500000, per = 86400, counts = "tokens" },
  },
}))

local user = ngx.var.http_x_user_id
if not user or user == "" then
  return ngx.exit(ngx.HTTP_UNAUTHORIZED)
end

-- Estimate the tokens: about 4 characters each for the prompt, plus the most the answer may use.
ngx.req.read_body()
local body = cjson.decode(ngx.req.get_body_data() or "") or {}
local estimate = math.ceil(#(ngx.req.get_body_data() or "") / 4) + (body.max_tokens or body.max_completion_tokens or 1024)

local red = redis:new()
red:set_timeout(200)
local ok, err = red:connect("127.0.0.1", 6379)
if not ok then
  ngx.log(ngx.ERR, "llmquota: redis: ", err)
  return -- let the request through rather than block everyone when Redis is down
end

local result, failure = limiter:acquire(red, user, estimate)
red:set_keepalive(10000, 100)
if not result then
  ngx.log(ngx.ERR, "llmquota: ", failure)
  return
end

for name, value in pairs(limiter:headers(result)) do
  ngx.header[name] = value
end
if not result.allowed then
  ngx.status = 429
  ngx.header["content-type"] = "application/json"
  ngx.say(cjson.encode({ error = { type = "rate_limit_exceeded", message = "Too many " .. result.limit .. ". Try again later." } }))
  return ngx.exit(429)
end

-- Remember the estimate so a log_by_lua or body_filter_by_lua handler can call
-- limiter:settle(red, user, estimate, usage.total_tokens) with the real usage.
ngx.ctx.llmquota_estimate = estimate
