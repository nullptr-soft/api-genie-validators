-- Runs busted-style specs where busted isn't installed:
--
--   luajit tools/run-specs.lua api-genie-openapi/spec/*_spec.lua kong-plugin-apigenie-validator/spec/*_spec.lua
--
-- It provides `describe`, `it` and the part of luassert the specs use (`assert.are.same`,
-- `assert.are.equal`, `assert.is_true`, `assert.is_false`, `assert.is_nil`, `assert.is_not_nil`,
-- `assert.truthy`, `assert.falsy`), so the same files run under busted unchanged. Exits 1 when a
-- spec fails.

local here = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]*$") or "."
package.path = here .. "/../api-genie-openapi/src/?.lua;" .. here .. "/../kong-plugin-apigenie-validator/?.lua;"
  .. package.path

local function show(v, depth)
  depth = depth or 0
  if type(v) == "string" then
    return string.format("%q", v)
  elseif type(v) ~= "table" or depth > 3 then
    return tostring(v)
  end
  local keys = {}
  for k in pairs(v) do
    keys[#keys + 1] = k
  end
  table.sort(keys, function(a, b)
    return tostring(a) < tostring(b)
  end)
  local parts = {}
  for _, k in ipairs(keys) do
    parts[#parts + 1] = tostring(k) .. " = " .. show(v[k], depth + 1)
  end
  return "{ " .. table.concat(parts, ", ") .. " }"
end

local function same(a, b)
  if a == b then
    return true
  end
  if type(a) ~= "table" or type(b) ~= "table" then
    return false
  end
  for k, v in pairs(a) do
    if not same(v, b[k]) then
      return false
    end
  end
  for k in pairs(b) do
    if a[k] == nil then
      return false
    end
  end
  return true
end

local function check(ok, message)
  if not ok then
    error(message, 3)
  end
end

local luassert = {
  are = {
    same = function(expected, actual)
      check(same(expected, actual), "expected " .. show(expected) .. "\n  got " .. show(actual))
    end,
    equal = function(expected, actual)
      check(expected == actual, "expected " .. show(expected) .. "\n  got " .. show(actual))
    end,
  },
  is_true = function(v)
    check(v == true, "expected true, got " .. show(v))
  end,
  is_false = function(v)
    check(v == false, "expected false, got " .. show(v))
  end,
  is_nil = function(v)
    check(v == nil, "expected nil, got " .. show(v))
  end,
  is_not_nil = function(v)
    check(v ~= nil, "expected a value, got nil")
  end,
  truthy = function(v)
    check(v, "expected a truthy value, got " .. show(v))
  end,
  falsy = function(v)
    check(not v, "expected a falsy value, got " .. show(v))
  end,
}
setmetatable(luassert, {
  __call = function(_, v, message, ...)
    if not v then
      error(message or "assertion failed!", 2)
    end
    return v, message, ...
  end,
})

local passed, failed = 0, {}
local prefix = {}

function describe(name, body)
  prefix[#prefix + 1] = name
  body()
  prefix[#prefix] = nil
end

function it(name, body)
  local full = table.concat(prefix, " ") .. " " .. name
  local ok, err = xpcall(body, debug.traceback)
  if ok then
    passed = passed + 1
  else
    failed[#failed + 1] = full .. "\n  " .. tostring(err)
  end
end

_G.assert = luassert

for _, file in ipairs(arg) do
  local chunk, err = loadfile(file)
  if not chunk then
    failed[#failed + 1] = file .. ": " .. err
  else
    chunk()
  end
end

for _, f in ipairs(failed) do
  io.stdout:write("FAILED " .. f .. "\n\n")
end
io.stdout:write(string.format("%d passed, %d failed\n", passed, #failed))
os.exit(#failed == 0 and 0 or 1)
