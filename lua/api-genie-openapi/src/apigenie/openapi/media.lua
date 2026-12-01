-- Media types: parsing a Content-Type and picking the declared media type a request or response
-- body is read with.

local lower, match, gmatch = string.lower, string.match, string.gmatch

local M = {}

local function trim(s)
  return (s:gsub("^[ \t]+", ""):gsub("[ \t]+$", ""))
end

-- { type, subtype, params = { name = value } } with type, subtype and parameter names in lower
-- case, or nil when `text` isn't `type/subtype`.
local parse_uncached
-- Content-Types repeat: the last ones parsed are kept (at most 256 at a time).
local parsed, parsed_count = {}, 0
function M.parse(text)
  if type(text) ~= "string" then
    return nil
  end
  local m = parsed[text]
  if m == nil then
    m = parse_uncached(text) or false
    if parsed_count >= 256 then
      parsed, parsed_count = {}, 0
    end
    parsed[text] = m
    parsed_count = parsed_count + 1
  end
  return m or nil
end

function parse_uncached(text)
  local essence, rest = match(text, "^([^;]*)(.*)$")
  essence = trim(essence)
  local t, s = match(essence, "^([^/]+)/(.+)$")
  if not t then
    return nil
  end
  t, s = lower(trim(t)), lower(trim(s))
  if t == "" or s == "" or t:find(" ", 1, true) or s:find(" ", 1, true) or s:find("/", 1, true) then
    return nil
  end
  local params = {}
  for item in gmatch(rest, ";([^;]*)") do
    local name, value = match(item, "^%s*([^=%s]+)%s*=%s*(.-)%s*$")
    if name then
      local quoted = match(value, '^"(.*)"$')
      params[lower(name)] = quoted and quoted:gsub("\\(.)", "%1") or value
    end
  end
  return { type = t, subtype = s, params = params }
end

function M.is_json(m)
  return (m.type == "application" and m.subtype == "json") or m.subtype:sub(-5) == "+json"
end

function M.is_xml(m)
  return ((m.type == "application" or m.type == "text") and m.subtype == "xml") or m.subtype:sub(-4) == "+xml"
end

function M.is_form(m)
  return m.type == "application" and m.subtype == "x-www-form-urlencoded"
end

-- The entry of `declared` (a list of { key = "application/json", media = parsed, ... }) that a
-- body of the media type `actual` (parsed, or nil when the message has none) is read with: an
-- exact match, else the first `type/*`, else the first `*/*`. Without a Content-Type, the only
-- declared media type when `single_without` is set and there is one.
function M.match_declared(declared, actual, single_without)
  local range, any
  for _, entry in ipairs(declared) do
    local d = entry.media
    if d then
      if not actual then
        if single_without and #declared == 1 then
          return entry
        end
      elseif d.type == actual.type and d.subtype == actual.subtype then
        return entry
      else
        if not range and d.subtype == "*" and d.type == actual.type then
          range = entry
        end
        if not any and d.type == "*" then
          any = entry
        end
      end
    end
  end
  return range or any
end

-- The declared keys joined by ", ", for messages.
function M.declared_list(declared)
  local keys = {}
  for i, entry in ipairs(declared) do
    keys[i] = entry.key
  end
  return table.concat(keys, ", ")
end

return M
