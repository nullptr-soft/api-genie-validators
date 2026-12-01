-- Reading parameters and form bodies from their text in the styles of OpenAPI 3.x (4.8.12.4), and
-- typing text values by what their schema allows.
--
-- What a schema says about a value's shape is looked up through local references and into allOf,
-- then anyOf and oneOf: `allOf: [$ref Base, {...}]` composes objects, and a schema without `type`
-- takes the type of a member. The same rules as API Genie's mock server, so both read a request the
-- same way.

local value = require("apigenie.openapi.value")
local pointer = require("apigenie.openapi.pointer")
local ids = require("apigenie.openapi.ids")

local json_type, array, null = value.json_type, value.array, value.null
local byte, char, sub, find = string.byte, string.char, string.sub, string.find

local M = {}

-- allOf, anyOf and oneOf are looked into this deep at most (a cycle of references)
local MAX_DEPTH = 16

-- Schema shapes ------------------------------------------------------------------------------

-- What a schema says about values doesn't change once the document is compiled: each answer is
-- kept per document and schema table.
local weak_keys = { __mode = "k" }
local facts = setmetatable({}, weak_keys)
local NONE = {}
local function facts_of(root, schema)
  if type(schema) ~= "table" then
    return nil
  end
  local by_root = facts[root]
  if not by_root then
    by_root = setmetatable({}, weak_keys)
    facts[root] = by_root
  end
  local f = by_root[schema]
  if not f then
    f = { types = {}, props = {} }
    by_root[schema] = f
  end
  return f
end

-- The schema a `$ref` chain ends at, or nil (a dangling or external reference). A reference that
-- isn't a fragment names a schema by its `$id` (OpenAPI 3.1).
local function resolve_uncached(root, schema)
  local hops = 0
  while json_type(schema) == "object" and type(schema["$ref"]) == "string" do
    local ref = schema["$ref"]
    if hops > 32 then
      return nil
    end
    if sub(ref, 1, 1) == "#" then
      schema = pointer.get_fragment(root, sub(ref, 2))
    else
      schema = ids.find(ids.index(root), ref)
    end
    hops = hops + 1
  end
  return schema
end
function M.resolve(root, schema)
  local f = facts_of(root, schema)
  if not f then
    return schema
  end
  local r = f.resolved
  if r == nil then
    r = resolve_uncached(root, schema)
    f.resolved = r == nil and NONE or r
    return r
  end
  if r == NONE then
    return nil
  end
  return r
end
local resolve = M.resolve

-- Calls `visit` with the members of allOf, then anyOf and oneOf, until it returns a value.
local function any_member(schema, visit)
  for _, kw in ipairs({ "allOf", "anyOf", "oneOf" }) do
    local list = schema[kw]
    if json_type(list) == "array" then
      for _, member in ipairs(list) do
        local found = visit(member)
        if found then
          return found
        end
      end
    end
  end
  return nil
end

local has_type_uncached
local function has_type(root, schema, name, depth)
  if depth and depth > 0 then
    return has_type_uncached(root, schema, name, depth)
  end
  local f = facts_of(root, schema)
  if not f then
    return has_type_uncached(root, schema, name, 0)
  end
  local r = f.types[name]
  if r == nil then
    r = has_type_uncached(root, schema, name, 0)
    f.types[name] = r
  end
  return r
end
function has_type_uncached(root, schema, name, depth)
  depth = depth or 0
  local s = resolve(root, schema)
  if s == true then
    return true
  end
  if json_type(s) ~= "object" or depth > MAX_DEPTH then
    return false
  end
  local t = s.type
  if type(t) == "string" then
    return t == name
  elseif json_type(t) == "array" and t[1] ~= nil then
    for _, v in ipairs(t) do
      if v == name then
        return true
      end
    end
    return false
  end
  return any_member(s, function(member)
    return has_type(root, member, name, depth + 1) or nil
  end) or false
end
M.has_type = has_type

local item_schema_uncached
local function item_schema(root, schema, depth)
  if depth and depth > 0 then
    return item_schema_uncached(root, schema, depth)
  end
  local f = facts_of(root, schema)
  if not f then
    return item_schema_uncached(root, schema, 0)
  end
  local r = f.item
  if r == nil then
    r = item_schema_uncached(root, schema, 0)
    f.item = r == nil and NONE or r
    return r
  end
  if r == NONE then
    return nil
  end
  return r
end
function item_schema_uncached(root, schema, depth)
  depth = depth or 0
  local s = resolve(root, schema)
  if json_type(s) ~= "object" or depth > MAX_DEPTH then
    return nil
  end
  local items = s.items
  if json_type(items) == "object" or type(items) == "boolean" then
    return items
  elseif json_type(items) == "array" and items[1] ~= nil then
    return items[1]
  end
  return any_member(s, function(member)
    return item_schema(root, member, depth + 1)
  end)
end
M.item_schema = item_schema

local function declared_property(root, schema, name, depth)
  local s = resolve(root, schema)
  if json_type(s) ~= "object" or depth > MAX_DEPTH then
    return nil
  end
  if json_type(s.properties) == "object" and s.properties[name] ~= nil then
    return s.properties[name]
  end
  return any_member(s, function(member)
    return declared_property(root, member, name, depth + 1)
  end)
end

local function additional_properties(root, schema, depth)
  local s = resolve(root, schema)
  if json_type(s) ~= "object" or depth > MAX_DEPTH then
    return nil
  end
  if s.additionalProperties ~= nil then
    return s.additionalProperties
  end
  return any_member(s, function(member)
    return additional_properties(root, member, depth + 1)
  end)
end

-- A property's schema: declared in `properties` (also of the members), else additionalProperties.
local function property_schema_uncached(root, schema, name)
  local p = declared_property(root, schema, name, 0)
  if p ~= nil then
    return p
  end
  return additional_properties(root, schema, 0)
end
function M.property_schema(root, schema, name)
  local f = facts_of(root, schema)
  if not f then
    return property_schema_uncached(root, schema, name)
  end
  local r = f.props[name]
  if r == nil then
    r = property_schema_uncached(root, schema, name)
    f.props[name] = r == nil and NONE or r
    return r
  end
  if r == NONE then
    return nil
  end
  return r
end
local property_schema = M.property_schema

local function has_properties(root, schema, depth)
  local s = resolve(root, schema)
  if json_type(s) ~= "object" or depth > MAX_DEPTH then
    return false
  end
  if json_type(s.properties) == "object" and next(s.properties) ~= nil then
    return true
  end
  return any_member(s, function(member)
    return has_properties(root, member, depth + 1) or nil
  end) or false
end

-- "array", "object" or "primitive": the kind of value the schema wants.
local shape_uncached
function M.shape(root, schema)
  local f = facts_of(root, schema)
  if not f then
    return shape_uncached(root, schema)
  end
  local r = f.shape
  if not r then
    r = shape_uncached(root, schema)
    f.shape = r
  end
  return r
end
function shape_uncached(root, schema)
  if schema == nil then
    return "primitive"
  end
  if has_type(root, schema, "array") then
    return "array"
  elseif has_type(root, schema, "object") then
    return "object"
  elseif item_schema(root, schema) ~= nil then
    return "array"
  elseif has_properties(root, schema, 0) then
    return "object"
  end
  return "primitive"
end
local shape_of = M.shape

-- An optional sign and digits, read by bytes: LuaJIT compiles that, and not a pattern match.
local function to_int(text)
  local len = #text
  local first = byte(text, 1)
  local i = (first == 45 or first == 43) and 2 or 1
  if i > len then
    return nil
  end
  for k = i, len do
    local c = byte(text, k)
    if c < 48 or c > 57 then
      return nil
    end
  end
  local n = tonumber(text)
  if n == nil or n ~= n or math.abs(n) >= 2 ^ 63 then
    return nil
  end
  return n
end

local function to_double(text)
  local mantissa, exp = text:match("^([-+]?[%d%.]+)(.*)$")
  if not mantissa or not mantissa:find("%d") or select(2, mantissa:gsub("%.", "")) > 1 then
    return nil
  end
  if exp ~= "" and not exp:match("^[eE][-+]?%d+$") then
    return nil
  end
  local n = tonumber((text:gsub("^%+", "")))
  if n == nil or n ~= n or n == math.huge or n == -math.huge then
    return nil
  end
  return n
end

-- What a text may be read as for the schema, as { integer, number, boolean, null }, or false when
-- it stays text: one lookup per value instead of four.
local function kinds_of(root, schema)
  local f = facts_of(root, schema)
  local k = f and f.kinds
  if k == nil then
    k = { integer = has_type(root, schema, "integer"), number = has_type(root, schema, "number"),
      boolean = has_type(root, schema, "boolean"), null = has_type(root, schema, "null") }
    if not (k.integer or k.number or k.boolean or k.null) then
      k = false
    end
    if f then
      f.kinds = k
    end
  end
  return k
end

-- The text as an integer, a number, a boolean or null where `k` (as `kinds_of` gives it) allows it
-- and the text reads as one, else the text.
local function typed_as(k, text)
  if k.integer or k.number then
    local n = to_int(text)
    if n then
      return n
    end
  end
  if k.number then
    local n = to_double(text)
    if n then
      return n
    end
  end
  if k.boolean and (text == "true" or text == "false") then
    return text == "true"
  end
  if k.null and (text == "null" or text == "") then
    return null
  end
  return text
end

-- The text as an integer, a number, a boolean or null where the schema allows it and the text
-- reads as one, else the text.
function M.typed(root, text, schema)
  if schema == nil then
    return text
  end
  local k = kinds_of(root, schema)
  if not k then
    return text
  end
  return typed_as(k, text)
end
local typed = M.typed

-- Most parameters are one primitive value in a style that writes it as it is. Reading one takes
-- only what its text may be read as, so that is worked out on the parameter's first use and kept
-- in its record: `kinds_of` its schema, TEXT when the text stays text, false for a parameter of
-- any other kind (an array or an object, `content`, the label, matrix and deepObject styles).
local TEXT = {}
local function plain_of(root, p)
  local plain = p.plain
  if plain == nil then
    plain = false
    local loc, style = p["in"], p.style
    if not p.content and M.shape(root, p.schema) == "primitive"
      and not (loc == "path" and style ~= nil and style ~= "simple")
      and not (loc == "query" and style == "deepObject") then
      plain = kinds_of(root, p.schema) or TEXT
    end
    p.plain = plain
  end
  return plain
end

-- Text ---------------------------------------------------------------------------------------

local function hex(b)
  if b >= 48 and b <= 57 then
    return b - 48
  elseif b >= 97 and b <= 102 then
    return b - 87
  elseif b >= 65 and b <= 70 then
    return b - 55
  end
  return nil
end

-- %XX and, in form encoding, '+'. Malformed escapes stay as they are.
function M.decode(text, plus_is_space)
  -- plain searches: LuaJIT compiles those, not pattern ones
  if not find(text, "%", 1, true) and not (plus_is_space and find(text, "+", 1, true)) then
    return text
  end
  local out = {}
  local i, n = 1, #text
  while i <= n do
    local c = byte(text, i)
    if c == 43 and plus_is_space then
      out[#out + 1] = " "
    elseif c == 37 and i + 2 <= n then
      local h, l = hex(byte(text, i + 1)), hex(byte(text, i + 2))
      if h and l then
        out[#out + 1] = char(h * 16 + l)
        i = i + 2
      else
        out[#out + 1] = "%"
      end
    else
      out[#out + 1] = char(c)
    end
    i = i + 1
  end
  return table.concat(out)
end
local decode = M.decode

local function split(text, sep)
  local parts = {}
  if text == "" then
    return parts
  end
  local pos = 1
  while true do
    local at = find(text, sep, pos, true)
    if not at then
      parts[#parts + 1] = sub(text, pos)
      return parts
    end
    parts[#parts + 1] = sub(text, pos, at - 1)
    pos = at + 1
  end
end
M.split = split

local function trim(s)
  local first, last = byte(s, 1), byte(s, -1)
  if first ~= 32 and first ~= 9 and last ~= 32 and last ~= 9 then
    return s
  end
  return (s:gsub("^[ \t]+", ""):gsub("[ \t]+$", ""))
end

-- Query string pairs { name, value }: names decoded, values still encoded.
function M.split_query(query)
  local pairs_ = {}
  for _, item in ipairs(split(query or "", "&")) do
    if item ~= "" then
      local eq = find(item, "=", 1, true)
      if eq then
        pairs_[#pairs_ + 1] = { decode(sub(item, 1, eq - 1), true), sub(item, eq + 1) }
      else
        pairs_[#pairs_ + 1] = { decode(item, true), "" }
      end
    end
  end
  return pairs_
end
local split_query = M.split_query

-- The query string's pairs as two lists in `into` (or a new table): `names` decoded, `values`
-- still encoded, `n` how many. Unlike `split_query` it builds no table per pair, and a caller
-- that keeps `into` between requests builds none at all. What an earlier, longer query left in
-- `into` is removed.
-- It keeps the lists and the query's length out of locals, for the registers they would take in
-- `decode` (router.lua says more).
function M.scan_query(query, into)
  local q = into or { names = {}, values = {}, n = 0 }
  local before = q.n
  local n = 0
  query = query or ""
  local pos = 1
  while pos <= #query do
    local amp = find(query, "&", pos, true) or #query + 1
    if amp > pos then
      local eq = find(query, "=", pos, true)
      n = n + 1
      if eq and eq < amp then
        q.names[n] = decode(sub(query, pos, eq - 1), true)
        q.values[n] = sub(query, eq + 1, amp - 1)
      else
        q.names[n] = decode(sub(query, pos, amp - 1), true)
        q.values[n] = ""
      end
    end
    pos = amp + 1
  end
  for i = n + 1, before do
    q.names[i], q.values[i] = nil, nil
  end
  q.n = n
  return q
end
local scan_query = M.scan_query

-- Values ---------------------------------------------------------------------------------------

-- Items of a delimited value as an array, as name,value pairs (an object) or as one value.
local function from_items(root, items, shape, schema)
  if shape == "array" then
    local item = item_schema(root, schema)
    local out = array({})
    for i, text in ipairs(items) do
      out[i] = typed(root, text, item)
    end
    return out
  elseif shape == "object" then
    local err
    if #items % 2 ~= 0 then
      err = "an object needs name,value pairs"
    end
    local out = {}
    for i = 1, #items - 1, 2 do
      out[items[i]] = typed(root, items[i + 1], property_schema(root, schema, items[i]))
    end
    return out, err
  end
  return typed(root, items[1] or "", schema)
end

-- name=value items (exploded objects) as an object; a repeated name keeps its first value
local function from_pairs(root, list, schema)
  local out = {}
  for _, p in ipairs(list) do
    if out[p[1]] == nil then
      out[p[1]] = typed(root, p[2], property_schema(root, schema, p[1]))
    end
  end
  return out
end

local function decode_all(parts, plus)
  local out = {}
  for i, p in ipairs(parts) do
    out[i] = decode(p, plus)
  end
  return out
end

local function named_items(items, plus)
  local out = {}
  for i, item in ipairs(items) do
    local eq = find(item, "=", 1, true)
    if eq then
      out[i] = { decode(sub(item, 1, eq - 1), plus), decode(sub(item, eq + 1), plus) }
    else
      out[i] = { decode(item, plus), "" }
    end
  end
  return out
end

-- simple and label styles, and the delimited query styles
local function delimited(root, raw, sep, explode, shape, schema, plus)
  if shape == "primitive" then
    return typed(root, decode(raw, plus), schema)
  end
  local parts = split(raw, sep)
  if shape == "object" and explode then
    return from_pairs(root, named_items(parts, plus), schema)
  end
  return from_items(root, decode_all(parts, plus), shape, schema)
end

local function decode_path(root, p, raw)
  local schema = p.schema
  local shape = shape_of(root, schema)
  local style = p.style or "simple"
  if style == "label" then
    if sub(raw, 1, 1) ~= "." then
      return nil, "a label-style value starts with '.'"
    end
    return delimited(root, sub(raw, 2), p.explode and "." or ",", p.explode, shape, schema, false)
  elseif style == "matrix" then
    if sub(raw, 1, 1) ~= ";" then
      return nil, "a matrix-style value starts with ';'"
    end
    local items = named_items(split(sub(raw, 2), ";"), false)
    if shape == "object" and p.explode then
      return from_pairs(root, items, schema)
    end
    local values = {}
    for _, item in ipairs(items) do
      if item[1] ~= p.name then
        return nil, "a matrix-style value names '" .. item[1] .. "'"
      end
      if shape == "primitive" or p.explode then
        values[#values + 1] = item[2]
      else
        for _, part in ipairs(split(item[2], ",")) do
          values[#values + 1] = part
        end
      end
    end
    return from_items(root, values, shape, schema)
  end
  return delimited(root, raw, ",", p.explode, shape, schema, false)
end

-- value, error, present
-- `query` is the query as `scan_query` gives it.
local function decode_query(root, p, query)
  local schema = p.schema
  local shape = shape_of(root, schema)
  local name = p.name
  local style = p.style or "form"
  local names, raw, n = query.names, query.values, query.n
  if style == "deepObject" then
    local members = {}
    local prefix = name .. "["
    for i = 1, n do
      local key = names[i]
      if #key > #name + 2 and sub(key, 1, #prefix) == prefix and sub(key, -1) == "]" then
        members[#members + 1] = { sub(key, #name + 2, -2), decode(raw[i], true) }
      end
    end
    if #members == 0 then
      return nil, nil, false
    end
    return from_pairs(root, members, schema), nil, true
  end
  if style == "form" and shape == "object" and p.explode then
    -- the object's properties are parameters of their own
    local members = {}
    for i = 1, n do
      if property_schema(root, schema, names[i]) ~= nil then
        members[#members + 1] = { names[i], decode(raw[i], true) }
      end
    end
    if #members == 0 then
      return nil, nil, false
    end
    return from_pairs(root, members, schema), nil, true
  end
  local first
  for i = 1, n do
    if names[i] == name then
      first = raw[i]
      break
    end
  end
  if first == nil then
    return nil, nil, false
  end
  if shape == "array" and p.explode and style == "form" then
    local values = {}
    for i = 1, n do
      if names[i] == name then
        values[#values + 1] = raw[i]
      end
    end
    local v, err = from_items(root, decode_all(values, true), shape, schema)
    return v, err, true
  end
  local sep = ","
  if style == "spaceDelimited" then
    sep = " "
  elseif style == "pipeDelimited" then
    sep = "|"
  end
  if shape == "primitive" then
    return typed(root, decode(first, true), schema), nil, true
  end
  -- decoded first: %20 and + are the space of spaceDelimited
  local v, err = from_items(root, split(decode(first, true), sep), shape, schema)
  return v, err, true
end

local function cookies(headers)
  local out = {}
  for _, header in ipairs(headers) do
    for _, item in ipairs(split(header, ";")) do
      local t = trim(item)
      local eq = find(t, "=", 1, true)
      if eq then
        out[#out + 1] = { sub(t, 1, eq - 1), sub(t, eq + 1) }
      end
    end
  end
  return out
end

-- a parameter with `content` instead of `schema`
local function decode_content(p, text, decode_json)
  if p.content_json then
    local v = decode_json(text)
    if v == nil then
      return nil, "the value is not JSON"
    end
    return v
  end
  return text
end

-- Reads a path parameter from `raw`, what the path's template captured for it (still
-- percent-encoded), or nil. Returns as `read_parameter` does.
function M.read_path(root, p, raw, decode_json)
  if raw == nil then
    return false
  end
  local plain = plain_of(root, p)
  if plain then
    local text = decode(raw, false)
    if plain == TEXT then
      return true, text
    end
    return true, typed_as(plain, text)
  end
  if p.content then
    return true, decode_content(p, decode(raw, false), decode_json)
  end
  return true, decode_path(root, p, raw)
end

-- Reads one parameter from the request: present (a boolean), value, error. `query` is the query
-- as `scan_query` returns it, `cpairs` the cookies as `cookie_pairs` does (each needed only for a
-- parameter of theirs); `headers(name)` returns the list of values of a header; `captures` the raw
-- path parameters; `decode_json(text)` a JSON value or nil.
--
-- Where the parameter is and what the query holds is read where it is needed, not kept in
-- locals: every local here is one more value alive in the functions below, and LuaJIT compiles
-- no branch that has more of them than it has registers (router.lua says more).
function M.read_parameter(root, p, captures, query, cpairs, headers, decode_json)
  if p["in"] == "path" then
    return M.read_path(root, p, captures[p.name], decode_json)
  elseif p["in"] == "query" then
    local plain = plain_of(root, p)
    if plain then
      for i = 1, query.n do
        if query.names[i] == p.name then
          local text = decode(query.values[i], true)
          if plain == TEXT then
            return true, text
          end
          return true, typed_as(plain, text)
        end
      end
      return false
    end
    if p.content then
      for i = 1, query.n do
        if query.names[i] == p.name then
          return true, decode_content(p, decode(query.values[i], true), decode_json)
        end
      end
      return false
    end
    local v, err, present = decode_query(root, p, query)
    return present, v, err
  elseif p["in"] == "header" then
    local values = headers(p.name)
    if not values or #values == 0 then
      return false
    end
    local joined
    if #values == 1 then
      joined = trim(values[1])
    else
      local trimmed = {}
      for j, h in ipairs(values) do
        trimmed[j] = trim(h)
      end
      joined = table.concat(trimmed, ",")
    end
    if p.content then
      return true, decode_content(p, joined, decode_json)
    end
    local plain = plain_of(root, p)
    if plain then
      local text = decode(joined, false)
      if plain == TEXT then
        return true, text
      end
      return true, typed_as(plain, text)
    end
    return true, delimited(root, joined, ",", p.explode, shape_of(root, p.schema), p.schema, false)
  elseif p["in"] == "cookie" then
    for _, c in ipairs(cpairs) do
      if c[1] == p.name then
        if p.content then
          return true, decode_content(p, decode(c[2], false), decode_json)
        end
        local plain = plain_of(root, p)
        if plain then
          local text = decode(c[2], false)
          if plain == TEXT then
            return true, text
          end
          return true, typed_as(plain, text)
        end
        return true, delimited(root, c[2], ",", false, shape_of(root, p.schema), p.schema, false)
      end
    end
    return false
  end
  return false
end
local read_parameter = M.read_parameter

-- The request's cookies as { name, value } pairs.
function M.cookie_pairs(headers)
  return cookies(headers("cookie") or {})
end

-- Reads each parameter of `params` from the request. Each result is
-- { param, present = bool, value = ..., error = string|nil }; the arguments are those of
-- `read_parameter`, with the raw query string for the query.
function M.decode_parameters(root, params, captures, query, headers, decode_json)
  local scanned = scan_query(query)
  local cpairs
  local results = {}
  for i, p in ipairs(params) do
    if p["in"] == "cookie" and not cpairs then
      cpairs = M.cookie_pairs(headers)
    end
    local present, v, err = read_parameter(root, p, captures, scanned, cpairs, headers, decode_json)
    results[i] = { param = p, present = present, value = v, error = err }
  end
  return results
end

-- application/x-www-form-urlencoded fields as an object typed by the schema's properties;
-- repeated fields of array properties become arrays.
function M.decode_form(root, body, schema)
  local list = split_query(body)
  local out = {}
  for _, q in ipairs(list) do
    local name = q[1]
    if out[name] == nil then
      local property = property_schema(root, schema, name)
      if shape_of(root, property) == "array" then
        local item = item_schema(root, property)
        local values = array({})
        for _, other in ipairs(list) do
          if other[1] == name then
            for _, part in ipairs(split(decode(other[2], true), ",")) do
              values[#values + 1] = typed(root, part, item)
            end
          end
        end
        out[name] = values
      else
        out[name] = typed(root, decode(q[2], true), property)
      end
    end
  end
  return out
end

-- multipart/form-data parts as an object of text values typed by the schema's properties, or nil
-- when the body isn't a multipart body with that boundary.
function M.decode_multipart(root, body, boundary, schema)
  if not boundary or boundary == "" then
    return nil
  end
  local delimiter = "--" .. boundary
  local position = find(body, delimiter, 1, true)
  if not position then
    return nil
  end
  local fields = {}
  while true do
    position = position + #delimiter
    if sub(body, position, position + 1) == "--" then
      break
    end
    local nxt = find(body, delimiter, position, true)
    if not nxt then
      return nil
    end
    local part = sub(body, position, nxt - 1)
    if sub(part, 1, 2) == "\r\n" then
      part = sub(part, 3)
    end
    if sub(part, -2) == "\r\n" then
      part = sub(part, 1, -3)
    end
    local headers_end = find(part, "\r\n\r\n", 1, true)
    local head = headers_end and sub(part, 1, headers_end - 1) or part
    local content = headers_end and sub(part, headers_end + 4) or ""
    local lower_head = head:lower()
    local from = 1
    while true do
      local at = find(lower_head, 'name="', from, true)
      if not at then
        break
      end
      -- not the end of "filename="
      local before = at > 1 and sub(head, at - 1, at - 1) or nil
      if at == 1 or before == " " or before == ";" then
        local rest = sub(head, at + 6)
        local quote = find(rest, '"', 1, true)
        if quote then
          fields[#fields + 1] = { sub(rest, 1, quote - 1), content }
        end
        break
      end
      from = at + 1
    end
    position = nxt
  end
  local out = {}
  for _, f in ipairs(fields) do
    if out[f[1]] == nil then
      out[f[1]] = typed(root, f[2], property_schema(root, schema, f[1]))
    end
  end
  return out
end

return M
