-- Runs every test_* function in the test files: lua test/run.lua (Lua 5.1 to 5.4, or LuaJIT).

package.path = "./lua/?.lua;./test/?.lua;" .. package.path

local failed, count = 0, 0
for _, file in ipairs({ "test_scripts", "test_module" }) do
  local tests = require(file)
  local names = {}
  for name in pairs(tests) do
    if name:match("^test_") then names[#names + 1] = name end
  end
  table.sort(names)
  for _, name in ipairs(names) do
    count = count + 1
    local ok, err = xpcall(tests[name], debug.traceback)
    if ok then
      io.write(".")
    else
      failed = failed + 1
      io.write("\nFAIL " .. file .. "." .. name .. ": " .. tostring(err) .. "\n")
    end
  end
end
io.write(string.format("\n%d tests, %d failed (%s)\n", count, failed, jit and jit.version or _VERSION))
os.exit(failed == 0 and 0 or 1)
