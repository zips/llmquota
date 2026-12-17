-- A small stand-in for Redis that runs the scripts the way Redis does: KEYS and ARGV as
-- strings, redis.call, a clock the tests control, key expiry, and replies converted to
-- Redis types (numbers become integers by dropping the fraction).

local FakeRedis = {}
FakeRedis.__index = FakeRedis

local unpack = table.unpack or unpack

function FakeRedis.new()
  return setmetatable({ data = {}, expires = {}, now = 1700000000000, scripts = {}, calls = {} }, FakeRedis)
end

function FakeRedis:advance(ms)
  self.now = self.now + ms
end

function FakeRedis:alive(key)
  local at = self.expires[key]
  if at and self.now >= at then
    self.data[key] = nil
    self.expires[key] = nil
  end
  return self.data[key]
end

local function str(value)
  if type(value) == "number" then
    if value == math.floor(value) and math.abs(value) < 2 ^ 53 then
      return string.format("%d", value)
    end
    return string.format("%.17g", value)
  end
  return tostring(value)
end

function FakeRedis:call(command, ...)
  local args = { ... }
  command = command:upper()
  self.calls[#self.calls + 1] = command
  if command == "TIME" then
    local seconds = math.floor(self.now / 1000)
    return { str(seconds), str((self.now - seconds * 1000) * 1000) }
  elseif command == "HMGET" then
    local hash = self:alive(args[1]) or {}
    local out = {}
    for i = 2, #args do
      local value = hash[str(args[i])]
      out[i - 1] = value == nil and false or value
    end
    return out
  elseif command == "HSET" then
    assert(#args >= 3 and #args % 2 == 1, "ERR wrong number of arguments for 'hset' command")
    local hash = self:alive(args[1])
    if not hash then
      hash = {}
      self.data[args[1]] = hash
    end
    local added = 0
    for i = 2, #args, 2 do
      if hash[str(args[i])] == nil then added = added + 1 end
      hash[str(args[i])] = str(args[i + 1])
    end
    return added
  elseif command == "PEXPIRE" then
    local ms = tonumber(str(args[2]))
    assert(ms and ms == math.floor(ms), "ERR value is not an integer or out of range")
    if not self:alive(args[1]) then return 0 end
    self.expires[args[1]] = self.now + ms
    return 1
  elseif command == "PTTL" then
    if not self:alive(args[1]) then return -2 end
    local at = self.expires[args[1]]
    return at and at - self.now or -1
  elseif command == "DEL" then
    local removed = 0
    for _, key in ipairs(args) do
      if self:alive(key) then removed = removed + 1 end
      self.data[key] = nil
      self.expires[key] = nil
    end
    return removed
  elseif command == "HGETALL" then
    return self:alive(args[1]) or {}
  end
  error("ERR fake Redis does not know " .. command)
end

-- Convert a script's return value the way Redis does.
local function reply(value)
  local kind = type(value)
  if kind == "number" then
    return value >= 0 and math.floor(value) or math.ceil(value)
  elseif kind == "string" then
    return value
  elseif kind == "boolean" then
    return value and 1 or nil
  elseif kind == "table" then
    if value.err then error(value.err, 0) end
    if value.ok then return value.ok end
    local out = {}
    local i = 1
    while value[i] ~= nil do
      out[i] = reply(value[i])
      i = i + 1
    end
    return out
  end
  return nil
end

-- EVAL: run a script's source with KEYS, ARGV and redis in its environment.
function FakeRedis:eval(source, numkeys, ...)
  local all = { ... }
  local keys, argv = {}, {}
  for i = 1, numkeys do keys[i] = str(all[i]) end
  for i = numkeys + 1, #all do argv[#argv + 1] = str(all[i]) end
  local fake = self
  local api = {
    call = function(...) return fake:call(...) end,
    pcall = function(...)
      local ok, result = pcall(fake.call, fake, ...)
      if ok then return result end
      return { err = result }
    end,
    error_reply = function(message) return { err = message } end,
    status_reply = function(message) return { ok = message } end,
    replicate_commands = function() return true end,
  }
  local env = setmetatable({ KEYS = keys, ARGV = argv, redis = api }, { __index = _G })
  local chunk, err
  if setfenv then
    chunk, err = loadstring(source, "=script")
    if chunk then setfenv(chunk, env) end
  else
    chunk, err = load(source, "=script", "t", env)
  end
  if not chunk then
    error("ERR Error compiling script: " .. err, 0)
  end
  return reply(chunk())
end

-- A client in the style of lua-resty-redis: results, or nil and an error message.
local Client = {}
Client.__index = Client

function FakeRedis:client(options)
  return setmetatable({ redis = self, options = options or {}, loaded = {}, sent = {} }, Client)
end

local function protect(fn, ...)
  local results = { pcall(fn, ...) }
  if results[1] then
    return unpack(results, 2)
  end
  return nil, tostring(results[2])
end

function Client:eval(source, numkeys, ...)
  self.sent[#self.sent + 1] = "eval"
  return protect(self.redis.eval, self.redis, source, numkeys, ...)
end

function Client:script(sub, source)
  if self.options.no_script then return nil, "NOPERM this user has no permissions to run the 'script' command" end
  assert(sub == "load")
  self.sent[#self.sent + 1] = "load"
  local sha = string.format("%040x", #source + #self.loaded)
  self.redis.scripts[sha] = source
  self.loaded[#self.loaded + 1] = sha
  return sha
end

function Client:evalsha(sha, numkeys, ...)
  self.sent[#self.sent + 1] = "evalsha"
  local source = self.redis.scripts[sha]
  if not source then
    return nil, "NOSCRIPT No matching script. Please use EVAL."
  end
  return protect(self.redis.eval, self.redis, source, numkeys, ...)
end

-- A client with only eval.
function FakeRedis:plain_client()
  local c = self:client()
  return setmetatable(c, { __index = { eval = Client.eval } })
end

return FakeRedis
