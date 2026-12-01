-- Reads an OpenAPI document from JSON or YAML text into the value model of `value.lua`, and tells
-- its version.
--
-- JSON goes through lua-cjson. YAML goes through libyaml's event parser (the `yaml` module of
-- lyaml, which Kong ships) rather than `lyaml.load`, because `lyaml.load` can't tell an empty
-- sequence from an empty mapping and reads `yes` and `0x10` the YAML 1.1 way. Scalars follow the
-- YAML 1.2 core schema; anchors, aliases and `<<` merge keys work.

local value = require("apigenie.openapi.value")

local null, array_mt = value.null, value.array_mt
local match, lower, tonumber = string.match, string.lower, tonumber

local M = {}

local function decode_json(text)
  local ok, cjson = pcall(require, "cjson.safe")
  if not ok then
    return nil, "lua-cjson is not available"
  end
  local decoder = cjson.new()
  decoder.decode_array_with_array_mt(true)
  local doc, err = decoder.decode(text)
  if doc == nil then
    return nil, "invalid JSON: " .. tostring(err)
  end
  return doc
end

-- YAML 1.2 core schema resolution of a plain scalar.
local function plain_scalar(s)
  if s == "" or s == "~" or s == "null" or s == "Null" or s == "NULL" then
    return null
  end
  if s == "true" or s == "True" or s == "TRUE" then
    return true
  end
  if s == "false" or s == "False" or s == "FALSE" then
    return false
  end
  if match(s, "^[-+]?%d+$") then
    return tonumber(s)
  end
  local octal = match(s, "^0o([0-7]+)$")
  if octal then
    return tonumber(octal, 8)
  end
  local hex = match(s, "^0x(%x+)$")
  if hex then
    return tonumber(hex, 16)
  end
  if match(s, "^[-+]?%.%d+$") or match(s, "^[-+]?%d+%.?%d*$") or match(s, "^[-+]?%.?%d+[eE][-+]?%d+$")
    or match(s, "^[-+]?%d+%.%d*[eE][-+]?%d+$") then
    return tonumber(s)
  end
  local l = lower(s)
  if l == ".inf" or l == "+.inf" then
    return math.huge
  elseif l == "-.inf" then
    return -math.huge
  elseif l == ".nan" then
    return 0 / 0
  end
  return s
end

local function scalar(ev)
  local tag = ev.tag
  local v = ev.value
  if tag then
    if tag == "tag:yaml.org,2002:str" then
      return v
    elseif tag == "tag:yaml.org,2002:int" or tag == "tag:yaml.org,2002:float" then
      return tonumber(v) or v
    elseif tag == "tag:yaml.org,2002:bool" then
      return v == "true"
    elseif tag == "tag:yaml.org,2002:null" then
      return null
    end
  end
  if ev.style ~= "PLAIN" then
    return v
  end
  return plain_scalar(v)
end

-- Decoding YAML keeps its state in a table, `{ anchors, stack, root, documents }`, that the two
-- functions below are given, and not in locals they would close over: LuaJIT writes a closure
-- whose code it has seen instantiated only once or twice into the machine code that calls it, and
-- that would keep the first documents a process decodes on the heap for good.

-- Puts a value where the innermost open sequence or mapping wants it; `stack` has a frame
-- `{ node, is_seq, key }` for each.
local function attach(state, v)
  local stack = state.stack
  local top = stack[#stack]
  if not top then
    state.root = v
    return
  end
  if top.is_seq then
    top.node[#top.node + 1] = v
  elseif top.key == nil then
    if type(v) == "table" and v ~= null then
      top.key = "<complex key>"
    else
      top.key = tostring(v)
      if v == null then
        top.key = "null"
      end
    end
    top.raw_merge = v == "<<"
  else
    if top.raw_merge then
      -- `<<: *anchor` or `<<: [*a, *b]` merges mappings the node doesn't set itself
      local sources = (getmetatable(v) == array_mt) and v or { v }
      for _, src in ipairs(sources) do
        if type(src) == "table" and getmetatable(src) ~= array_mt then
          for k, x in pairs(src) do
            if top.node[k] == nil then
              top.node[k] = x
              top.merged = top.merged or {}
              top.merged[k] = true
            end
          end
        end
      end
    elseif top.node[top.key] == nil or (top.merged and top.merged[top.key]) then
      -- the first of repeated keys wins; a key the mapping sets itself wins over a merged one
      top.node[top.key] = v
      if top.merged then
        top.merged[top.key] = nil
      end
    end
    top.key = nil
    top.raw_merge = nil
  end
end

local function read_events(state, yaml, text)
  local anchors, stack = state.anchors, state.stack
  for ev in yaml.parser(text) do
    local t = ev.type
    if t == "DOCUMENT_START" then
      state.documents = state.documents + 1
      if state.documents > 1 then
        error("the text holds more than one YAML document", 0)
      end
    elseif t == "SCALAR" then
      local v = scalar(ev)
      if ev.anchor then
        anchors[ev.anchor] = v
      end
      attach(state, v)
    elseif t == "SEQUENCE_START" or t == "MAPPING_START" then
      local node = t == "SEQUENCE_START" and setmetatable({}, array_mt) or {}
      if ev.anchor then
        anchors[ev.anchor] = node
      end
      stack[#stack + 1] = { node = node, is_seq = t == "SEQUENCE_START" }
    elseif t == "SEQUENCE_END" or t == "MAPPING_END" then
      local frame = table.remove(stack)
      attach(state, frame.node)
    elseif t == "ALIAS" then
      local v = anchors[ev.anchor]
      if v == nil then
        error("unknown alias *" .. tostring(ev.anchor), 0)
      end
      attach(state, v)
    end
  end
end

local function decode_yaml(text)
  local ok, yaml = pcall(require, "yaml")
  if not ok then
    return nil, "the yaml module (lyaml) is not available"
  end
  local state = { anchors = {}, stack = {}, root = nil, documents = 0 }
  local ok_parse, err = pcall(read_events, state, yaml, text)
  if not ok_parse then
    return nil, "invalid YAML: " .. tostring(err)
  end
  if state.root == nil then
    return nil, "the YAML text is empty"
  end
  return state.root
end

-- Parses `text`; `format` is "json", "yaml" or nil to tell from the first character.
function M.decode(text, format)
  if type(text) ~= "string" then
    return nil, "the document must be a string"
  end
  if not format then
    local first = match(text, "^%s*(.)")
    format = (first == "{" or first == "[") and "json" or "yaml"
  end
  if format == "json" then
    return decode_json(text)
  elseif format == "yaml" then
    return decode_yaml(text)
  end
  return nil, "unknown format '" .. tostring(format) .. "'"
end

-- "2.0" (Swagger), "3.0" or "3.1" (3.2 reads as 3.1: its schemas are 2020-12 as well), or nil and
-- a message.
function M.version(doc)
  if value.json_type(doc) ~= "object" then
    return nil, "the document is not an object"
  end
  local v = doc.openapi
  if type(v) ~= "string" then
    if doc.swagger ~= nil then
      if doc.swagger == "2.0" then
        return "2.0"
      end
      return nil, "Swagger " .. tostring(doc.swagger) .. " is not supported"
    end
    return nil, "the document has no 'openapi' version"
  end
  local major, minor = match(v, "^(%d+)%.(%d+)")
  if major == "3" and minor == "0" then
    return "3.0"
  elseif major == "3" and (minor == "1" or minor == "2") then
    return "3.1"
  end
  return nil, "OpenAPI " .. v .. " is not supported"
end

-- Decodes and checks the version: returns the document and its version, or nil and a message.
function M.load(text, format)
  local doc, err = M.decode(text, format)
  if doc == nil then
    return nil, err
  end
  local version, verr = M.version(doc)
  if not version then
    return nil, verr
  end
  return doc, version
end

-- The schema dialect of a document: "swagger20", "oas30" or "oas31", or a 3.1 document's
-- `jsonSchemaDialect` when it names one this library knows.
function M.dialect(doc, version)
  if version == "2.0" then
    return "swagger20"
  elseif version == "3.0" then
    return "oas30"
  end
  local declared = doc.jsonSchemaDialect
  if type(declared) == "string" then
    local schema = require("apigenie.openapi.schema")
    return schema.dialect_from_uri(declared) or "oas31"
  end
  return "oas31"
end

return M
