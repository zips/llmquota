-- Assertions that say what they expected.
local check = {}

local function show(value)
  if type(value) == "number" then return string.format("%.14g", value) end -- 12 and 12.0 are the same
  if type(value) ~= "table" then return type(value) == "string" and string.format("%q", value) or tostring(value) end
  local keys = {}
  for k in pairs(value) do keys[#keys + 1] = k end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  local parts = {}
  for _, k in ipairs(keys) do
    parts[#parts + 1] = (type(k) == "number" and "" or tostring(k) .. "=") .. show(value[k])
  end
  return "{" .. table.concat(parts, ", ") .. "}"
end
check.show = show

function check.same(expected, actual, message)
  if show(expected) ~= show(actual) then
    error((message and message .. "\n" or "") .. "expected " .. show(expected) .. "\n     got " .. show(actual), 2)
  end
end

function check.truthy(value, message)
  if not value then error(message or "expected a true value", 2) end
end

function check.fails(fn, needle)
  local ok, err = pcall(fn)
  if ok then error("expected an error", 2) end
  if needle and not tostring(err):find(needle, 1, true) then
    error("expected an error containing " .. needle .. ", got " .. tostring(err), 2)
  end
end

function check.between(low, high, value, message)
  if type(value) ~= "number" or value < low or value > high then
    error((message and message .. ": " or "") .. "expected " .. low .. " to " .. high .. ", got " .. tostring(value), 2)
  end
end

return check
