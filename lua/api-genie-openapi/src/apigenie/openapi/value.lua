-- The JSON value model the library works on, and the operations JSON Schema needs on it.
--
-- Objects are plain tables. Arrays are tables with `value.array_mt` as their metatable, which is
-- lua-cjson's `array_mt` when cjson is present, so `cjson.decode` with
-- `decode_array_with_array_mt(true)` produces this model directly. JSON null is `value.null`
-- (`cjson.null`). A table without the metatable is taken as an array when it is non-empty and
-- holds only the keys 1..n, so values built by hand work too; an empty one is an object.

local ok_cjson, cjson = pcall(require, "cjson.safe")

local M = {}

M.null = ok_cjson and cjson.null or setmetatable({}, { __tostring = function() return "null" end })
M.array_mt = ok_cjson and cjson.array_mt or { __name = "array" }

local null = M.null
local array_mt = M.array_mt
local type, getmetatable, next, pairs, floor, huge = type, getmetatable, next, pairs, math.floor, math.huge
local byte = string.byte

local function is_sequence(t)
  local n = #t
  if n == 0 then
    return false
  end
  local count = 0
  for k in pairs(t) do
    if type(k) ~= "number" or k < 1 or k > n or floor(k) ~= k then
      return false
    end
    count = count + 1
  end
  return count == n
end

-- "null", "boolean", "object", "array", "number" or "string"; nil for anything else.
local function json_type(v)
  local t = type(v)
  if t == "table" then
    if v == null then
      return "null"
    end
    local mt = getmetatable(v)
    if mt == array_mt then
      return "array"
    end
    if mt == nil and is_sequence(v) then
      return "array"
    end
    return "object"
  elseif t == "string" or t == "boolean" or t == "number" then
    return t
  elseif v == null then
    return "null" -- cjson.null is a light userdata
  end
  return nil
end
M.json_type = json_type

function M.is_integer(n)
  return n == n and n ~= huge and n ~= -huge and floor(n) == n
end

function M.array(t)
  return setmetatable(t or {}, array_mt)
end

-- The number of Unicode code points of a UTF-8 string: every byte that doesn't continue a sequence.
function M.utf8_length(s)
  local n = 0
  for i = 1, #s do
    local b = byte(s, i)
    if b < 0x80 or b >= 0xC0 then
      n = n + 1
    end
  end
  return n
end

local function equal(a, b)
  if a == b then
    return true
  end
  local ta, tb = json_type(a), json_type(b)
  if ta ~= tb then
    return false
  end
  if ta == "array" then
    local n = #a
    if n ~= #b then
      return false
    end
    for i = 1, n do
      if not equal(a[i], b[i]) then
        return false
      end
    end
    return true
  elseif ta == "object" then
    for k, v in pairs(a) do
      local w = b[k]
      if w == nil or not equal(v, w) then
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
  return false
end
M.equal = equal

-- Whether the object has no members. `next` sees through the array metatable, so check the type
-- first.
function M.is_empty(t)
  return next(t) == nil
end

-- Sorted keys, for messages and anything else that must not depend on hash order.
function M.sorted_keys(t)
  local keys = {}
  for k in pairs(t) do
    keys[#keys + 1] = k
  end
  table.sort(keys)
  return keys
end

-- Converts what a YAML or other loader produced (sequences possibly marked differently, its own
-- null) into this model, in place where it can. `is_seq(t)` and `is_null(v)` tell the loader's
-- conventions.
function M.normalize(v, is_seq, is_null)
  if is_null and is_null(v) then
    return null
  end
  if type(v) ~= "table" then
    return v
  end
  if is_seq(v) then
    local out = setmetatable({}, array_mt)
    for i = 1, #v do
      out[i] = M.normalize(v[i], is_seq, is_null)
    end
    return out
  end
  local out = {}
  for k, x in pairs(v) do
    out[type(k) == "string" and k or tostring(k)] = M.normalize(x, is_seq, is_null)
  end
  return out
end

return M
