package = "llmquota"
version = "0.1.0-1"
source = {
  url = "git+https://github.com/zips/llmquota.git",
  tag = "v0.1.0",
}
description = {
  summary = "Per-user request and token limits for LLM apps, enforced atomically in Redis",
  detailed = [[
    Token-bucket limits such as 20 requests and 40,000 tokens a minute per user, checked and
    charged together by a Redis Lua script, with a way to settle the real token count after
    the answer. Works with lua-resty-redis in OpenResty and Kong.
  ]],
  homepage = "https://github.com/zips/llmquota",
  license = "MIT",
}
dependencies = {
  "lua >= 5.1",
}
build = {
  type = "builtin",
  modules = {
    llmquota = "lua/llmquota.lua",
  },
}
