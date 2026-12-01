-- JSON Schema validation, compiled into Lua code.
--
-- `compile(root, options)` walks the schema once to find its resources (`$id`), anchors and
-- dynamic anchors, then plans every schema object: the checks its keywords make, in the order they
-- run. `schema_code` writes one Lua function per plan and loads them (ADR-295). References are
-- compiled ahead of time too, so a bad pattern or a dangling `$ref` is a compile error, not a
-- request-time surprise.
--
-- Dialects: "draft4", "draft6", "draft7", "2019-09", "2020-12", and OpenAPI's "oas30" (draft 7's
-- keywords plus `nullable`, `$ref` hiding its siblings, boolean `exclusiveMinimum`/`exclusiveMaximum`
-- accepted) and "oas31" (2020-12). A `$schema` naming another meta-schema that the resolver serves
-- is read for its `$vocabulary` (see `Compiler:custom_dialect`).
--
-- `unevaluatedProperties` and `unevaluatedItems` need to know what the other keywords evaluated.
-- Those annotations are collected only below a schema that has one of them; everywhere else
-- validation passes `nil` and pays nothing for them.

local value = require("apigenie.openapi.value")
local pointer = require("apigenie.openapi.pointer")
local uri = require("apigenie.openapi.uri")
local regex = require("apigenie.openapi.regex")
local formats = require("apigenie.openapi.formats")
local ids = require("apigenie.openapi.ids")
local code_writer = require("apigenie.openapi.schema_code")

local json_type = value.json_type
local type, pairs, ipairs, next, tostring, floor, sub, format =
  type, pairs, ipairs, next, tostring, math.floor, string.sub, string.format
local concat = table.concat

local M = {}

-- API Genie's extension that limits how deeply a value nests (`Compiler:max_depth`)
local MAX_DEPTH = "x-apigenie-max-depth"

-- Dialects ---------------------------------------------------------------------------------

local DIALECTS = {
  ["draft4"] = { id = "id", ref_alone = true, bool_exclusive = true, legacy_items = true, dependencies = true,
    format_asserts = true, defs = "definitions" },
  ["draft6"] = { id = "$id", ref_alone = true, legacy_items = true, dependencies = true, const = true, contains = true,
    property_names = true, format_asserts = true, defs = "definitions", legacy_anchor = true },
  ["draft7"] = { id = "$id", ref_alone = true, legacy_items = true, dependencies = true, const = true, contains = true,
    property_names = true, conditionals = true, content_asserts = true, format_asserts = true, defs = "definitions",
    legacy_anchor = true },
  -- `items` as an array and `additionalItems` as in draft 7, `$recursiveRef` and `$recursiveAnchor`,
  -- and `contains` evaluates no item for `unevaluatedItems`
  ["2019-09"] = { id = "$id", const = true, contains = true, property_names = true, conditionals = true, modern = true,
    legacy_items = true, recursive = true, defs = "$defs", dependencies = true },
  -- `dependencies` stays, as most 2020-12 validators keep it for schemas written for draft 7
  ["2020-12"] = { id = "$id", const = true, contains = true, property_names = true, conditionals = true, modern = true,
    dynamic = true, contains_evaluates = true, defs = "$defs", dependencies = true },
}
DIALECTS["oas30"] = setmetatable({ nullable = true, bool_exclusive = true, num_exclusive = true },
  { __index = DIALECTS["draft7"] })
DIALECTS["oas31"] = DIALECTS["2020-12"]
-- Swagger 2.0's Schema Object: draft 4's keywords, `x-nullable` adding null to `type`, and
-- `type: file` (a form part) read as a string
DIALECTS["swagger20"] = setmetatable({ x_nullable = true, file_type = true }, { __index = DIALECTS["draft4"] })

local DIALECT_URIS = {
  ["http://json-schema.org/draft-04/schema"] = "draft4",
  ["http://json-schema.org/draft-06/schema"] = "draft6",
  ["http://json-schema.org/draft-07/schema"] = "draft7",
  ["https://json-schema.org/draft/2019-09/schema"] = "2019-09",
  ["https://json-schema.org/draft/2020-12/schema"] = "2020-12",
  ["https://spec.openapis.org/oas/3.1/dialect/base"] = "oas31",
  ["https://spec.openapis.org/oas/3.1/dialect/2024-11-10"] = "oas31",
}

local function dialect_from_uri(s)
  local doc = uri.split(s)
  return DIALECT_URIS[doc] or DIALECT_URIS[(doc:gsub("#$", ""))]
end
M.dialect_from_uri = dialect_from_uri

-- The vocabularies a meta-schema's `$vocabulary` may list, by the dialect they belong to, and what
-- leaving one out or adding one changes.
local VOCABULARIES = {
  ["https://json-schema.org/draft/2020-12/vocab/core"] = "core",
  ["https://json-schema.org/draft/2020-12/vocab/applicator"] = "applicator",
  ["https://json-schema.org/draft/2020-12/vocab/unevaluated"] = "unevaluated",
  ["https://json-schema.org/draft/2020-12/vocab/validation"] = "validation",
  ["https://json-schema.org/draft/2020-12/vocab/meta-data"] = "meta-data",
  ["https://json-schema.org/draft/2020-12/vocab/format-annotation"] = "format-annotation",
  ["https://json-schema.org/draft/2020-12/vocab/format-assertion"] = "format-assertion",
  ["https://json-schema.org/draft/2020-12/vocab/content"] = "content",
  ["https://json-schema.org/draft/2019-09/vocab/core"] = "core",
  ["https://json-schema.org/draft/2019-09/vocab/applicator"] = "applicator",
  ["https://json-schema.org/draft/2019-09/vocab/validation"] = "validation",
  ["https://json-schema.org/draft/2019-09/vocab/meta-data"] = "meta-data",
  ["https://json-schema.org/draft/2019-09/vocab/format"] = "format-annotation",
  ["https://json-schema.org/draft/2019-09/vocab/content"] = "content",
  -- OpenAPI 3.1's own vocabulary: discriminator, xml, externalDocs and example annotate
  ["https://spec.openapis.org/oas/3.1/vocab/base"] = "meta-data",
}

-- The keywords of the validation and applicator vocabularies, which a dialect without them ignores.
local VALIDATION = { "type", "enum", "const", "multipleOf", "maximum", "exclusiveMaximum", "minimum",
  "exclusiveMinimum", "maxLength", "minLength", "pattern", "maxItems", "minItems", "uniqueItems", "maxContains",
  "minContains", "maxProperties", "minProperties", "required", "dependentRequired" }
local APPLICATOR = { "prefixItems", "items", "additionalItems", "contains", "additionalProperties", "properties",
  "patternProperties", "dependentSchemas", "propertyNames", "if", "then", "else", "allOf", "anyOf", "oneOf", "not" }

-- Subschema keywords, for walking: single schemas, arrays of schemas, maps of schemas.
local SINGLE = { "additionalProperties", "additionalItems", "contains", "propertyNames", "not", "if", "then", "else",
  "unevaluatedProperties", "unevaluatedItems", "contentSchema" }
local ARRAYS = { "allOf", "anyOf", "oneOf", "prefixItems" }
local MAPS = { "properties", "patternProperties", "$defs", "definitions", "dependentSchemas", "dependencies" }
-- The compiler -----------------------------------------------------------------------------

local Compiler = {}
Compiler.__index = Compiler

-- What compilers that share their functions have in common: see `Compiler:signature`.
local function new_pool(options)
  return {
    ids = {}, -- a schema's signature -> its number
    count = 0,
    fns = {}, -- that number -> the number of its function in `code`
    code = code_writer.new(options.max_depth or 256, not options.all_errors),
  }
end

-- `pool` is given when schemas that check the same compile to one function: the errors then come
-- without the place in the schema, which is all that tells such schemas apart.
-- `code` is given when the compiler adds to code that other compilers write to too.
local function new_compiler(options, pool, code)
  return setmetatable({
    options = options,
    resources = {}, -- absolute URI without fragment -> schema
    anchors = {}, -- "uri#name" -> schema
    dynamic = {}, -- resource URI -> { name -> schema }
    info = {}, -- schema -> { base, dialect, resource, ptr }
    recursive = {}, -- resource URI -> its root, for the roots with `"$recursiveAnchor": true`
    -- dialect name -> its keywords: the built-in ones, and those custom meta-schemas define
    dialects = setmetatable({}, { __index = DIALECTS }),
    meta_dialects = {}, -- meta-schema URI -> the name of its dialect, or false
    compiled = {}, -- schema -> the number of its function in `code`
    -- the functions' plans and code, shared with the compilers of the pool
    code = code or pool and pool.code or code_writer.new(options.max_depth or 256, not options.all_errors),
    pending = {}, -- references to compile
    next_pending = 1,
    errors = {},
    loading = {},
    pool = pool,
    signatures = {}, -- schema -> its signature's number, or false for one that isn't shared
  }, Compiler)
end

function Compiler:error(location, message)
  self.errors[#self.errors + 1] = location .. ": " .. message
end

-- The dialect a `$schema` naming a meta-schema of its own stands for, by the meta-schema's URI, or
-- nil when the resolver doesn't serve it (the schema then keeps the dialect around it). The
-- meta-schema's own `$schema` gives the dialect it builds on (2019-09 or 2020-12), and its
-- `$vocabulary` what it keeps of that: without the validation vocabulary, `type`, `minimum`,
-- `required` and the rest are ignored; without the applicator one, `properties`, `allOf` and the
-- rest; without the unevaluated one, `unevaluated*`; with format-assertion, `format` asserts. A
-- required vocabulary this library doesn't know, or a dialect without the core vocabulary, is a
-- compile error.
function Compiler:custom_dialect(declared, location)
  local doc = uri.split(declared)
  local named = self.meta_dialects
  local known = named[doc]
  if known ~= nil then
    return known or nil
  end
  named[doc] = false -- until it is known, and for good when the resolver doesn't serve it
  local resolve = self.options.resolve
  local meta = resolve and resolve(doc)
  if json_type(meta) ~= "object" then
    return nil
  end
  local dialects = self.dialects
  -- a meta-schema that names itself (draft 2020-12's own vocabulary meta-schemas do) or that names
  -- none builds on 2020-12
  local parent = type(meta["$schema"]) == "string" and uri.split(meta["$schema"]) ~= doc
    and (dialect_from_uri(meta["$schema"]) or self:custom_dialect(meta["$schema"], location)) or "2020-12"
  local vocabulary = meta["$vocabulary"]
  if json_type(vocabulary) ~= "object" then
    named[doc] = parent
    return parent
  end
  local has = {}
  for name, required in pairs(vocabulary) do
    local kind = VOCABULARIES[name]
    if kind then
      has[kind] = true
    elseif required == true then
      self:error(location, "the meta-schema '" .. doc .. "' requires the vocabulary '" .. tostring(name)
        .. "', which is not supported")
    end
  end
  if not has.core then
    self:error(location, "the meta-schema '" .. doc .. "' leaves out the core vocabulary")
  end
  -- 2019-09 has `unevaluated*` in its applicator vocabulary
  local unevaluated = has.unevaluated or (not dialects[parent].dynamic and has.applicator)
  local spec = setmetatable({
    no_validation = not has.validation or nil,
    no_applicator = not has.applicator or nil,
    no_unevaluated = not unevaluated or nil,
    format_asserts = has["format-assertion"] or nil,
    content_asserts = false,
  }, { __index = dialects[parent] })
  dialects[doc] = spec
  named[doc] = doc
  return doc
end

-- Records where each schema below `node` is: its base URI, dialect, resource and pointer. The
-- pointer is given for the schema the walk starts at; a schema below it keeps its parent's record
-- and its own keyword and key instead, and `pointer_of` joins them when an error needs them.
function Compiler:walk(node, base, dialect, resource, ptr, parent, kw, key)
  if json_type(node) ~= "object" or self.info[node] then
    return
  end
  local d = dialect
  local declared = node["$schema"]
  if type(declared) == "string" then
    d = dialect_from_uri(declared) or self:custom_dialect(declared, (base or "") .. "#" .. (ptr or "")) or d
  end
  local spec = self.dialects[d]
  local id = node[spec.id]
  if type(id) == "string" and not (spec.ref_alone and node["$ref"] ~= nil) then
    local absolute = uri.resolve(base, id)
    local doc, frag = uri.split(absolute)
    if frag and frag ~= "" and not spec.modern then
      -- draft 6 and 7 `"$id": "#name"` names a location; `"$id": "other#name"` both moves the base
      -- and names it
      if sub(id, 1, 1) ~= "#" then
        base, resource, ptr, parent = doc, doc, "", nil
        self.resources[doc] = self.resources[doc] or node
      end
      self.anchors[doc .. "#" .. frag] = node
    elseif not spec.modern or not frag or frag == "" then
      base, resource, ptr, parent = doc, doc, "", nil
      self.resources[doc] = node
    end
  end
  if spec.modern then
    local anchor = node["$anchor"]
    if type(anchor) == "string" then
      self.anchors[base .. "#" .. anchor] = node
    end
    local dyn = spec.dynamic and node["$dynamicAnchor"]
    if type(dyn) == "string" then
      self.anchors[base .. "#" .. dyn] = self.anchors[base .. "#" .. dyn] or node
      self.dynamic[base] = self.dynamic[base] or {}
      self.dynamic[base][dyn] = node
    end
  end
  if spec.recursive and ptr == "" and node["$recursiveAnchor"] == true then
    self.recursive[base] = node
  end
  local info = { base = base, dialect = d, resource = resource, ptr = ptr, parent = parent, kw = kw, key = key }
  self.info[node] = info

  for i = 1, #SINGLE do
    local v = node[SINGLE[i]]
    if v ~= nil then
      self:walk(v, base, d, resource, nil, info, SINGLE[i])
    end
  end
  local items = node.items
  if items ~= nil then
    if json_type(items) == "array" then
      for i, v in ipairs(items) do
        self:walk(v, base, d, resource, nil, info, "items", i - 1)
      end
    else
      self:walk(items, base, d, resource, nil, info, "items")
    end
  end
  for i = 1, #ARRAYS do
    local list = node[ARRAYS[i]]
    if list ~= nil and json_type(list) == "array" then
      for j, v in ipairs(list) do
        self:walk(v, base, d, resource, nil, info, ARRAYS[i], j - 1)
      end
    end
  end
  for i = 1, #MAPS do
    local map = node[MAPS[i]]
    if map ~= nil and json_type(map) == "object" then
      for k, v in pairs(map) do
        self:walk(v, base, d, resource, nil, info, MAPS[i], k)
      end
    end
  end
end

-- Finds the schema an absolute URI names, loading a remote document when the resolver has it.
function Compiler:lookup(absolute, dialect)
  local doc, frag = uri.split(absolute)
  local root = self.resources[doc]
  if root == nil and self.options.resolve and not self.loading[doc] then
    self.loading[doc] = true
    local remote = self.options.resolve(doc)
    if remote ~= nil then
      local remote_dialect = self.options.remote_dialect or dialect
      self:walk(remote, doc, remote_dialect, doc, "")
      if self.resources[doc] == nil then
        self.resources[doc] = remote
      end
      root = self.resources[doc]
    end
  end
  -- in an OpenAPI document, a schema's `$id` may be anywhere in it: the index of them is made on
  -- the first reference the walked schemas don't answer
  local document = self.options.document
  if root == nil and document then
    local index = ids.index(document, self.options.base_uri)
    local node = index[doc]
    if node ~= nil then
      self:walk(node, index[node], dialect, index[node], nil)
      root = self.resources[doc]
    end
  end
  if root == nil then
    return nil
  end
  if frag == nil or frag == "" then
    return root
  end
  if sub(frag, 1, 1) == "/" then
    local target = pointer.get_fragment(root, frag)
    if target ~= nil and json_type(target) == "object" and not self.info[target] then
      local info = self.info[root]
      self:walk(target, doc, info and info.dialect or dialect, doc, pointer.percent_decode(frag))
    end
    return target
  end
  local found = self.anchors[doc .. "#" .. frag]
  if found == nil and document then
    local index = ids.index(document, self.options.base_uri)
    local node = index[absolute]
    if node ~= nil and not self.info[node] then
      self:walk(node, index[node], dialect, index[node], "")
      found = self.anchors[doc .. "#" .. frag]
    end
  end
  return found
end

-- The JSON Pointer of a walked schema inside its resource.
local function pointer_of(info)
  local ptr = info.ptr
  if ptr == nil then
    ptr = pointer_of(info.parent) .. "/" .. info.kw
    local key = info.key
    if key ~= nil then
      ptr = ptr .. "/" .. (type(key) == "number" and key or pointer.escape(key))
    end
    info.ptr = ptr
  end
  return ptr
end

local function location_of(info, extra)
  return (info.resource or info.base or "") .. "#" .. pointer_of(info) .. (extra or "")
end

-- The properties `required` may leave out: OpenAPI's readOnly ones in requests, writeOnly ones in
-- responses.
local function skippable(node, name, usage)
  if not usage then
    return false
  end
  local props = node.properties
  local prop = json_type(props) == "object" and props[name]
  if json_type(prop) ~= "object" then
    return false
  end
  if usage == "request" then
    return prop.readOnly == true
  elseif usage == "response" then
    return prop.writeOnly == true
  end
  return false
end

-- Sharing ----------------------------------------------------------------------------------

-- An API description repeats itself: of the 47,000 schemas in GitHub's, 4,100 are different,
-- and `{ "type": "string" }` alone is there 10,000 times. With a pool, schemas that accept the
-- same values compile to one function. Two schemas do when their signatures are equal: the
-- keywords that decide validity, in a fixed order, with each subschema as its own signature's
-- number and each reference as the URI it resolves to.

-- keywords that say nothing about which values are valid, and the definitions, which are only
-- compiled where a reference names them
local UNCHECKED = { title = true, description = true, default = true, example = true, examples = true,
  deprecated = true, externalDocs = true, xml = true, ["$comment"] = true, ["$defs"] = true, definitions = true }
-- keywords that make a schema a place of its own: it isn't shared, nor is a schema above it
local PLACED = { "$id", "id", "$schema", "$anchor", "$dynamicAnchor", "$dynamicRef", "$recursiveAnchor",
  "$recursiveRef" }
local SUBSCHEMA = { items = "either", dependencies = "map", properties = "map", patternProperties = "map",
  dependentSchemas = "map" }
for _, kw in ipairs(SINGLE) do
  SUBSCHEMA[kw] = "one"
end
for _, kw in ipairs(ARRAYS) do
  SUBSCHEMA[kw] = "list"
end

-- Writes a JSON value to `out` after its first `n` pieces, so that different values give
-- different text: returns the new count, or nil for a value that isn't JSON.
local function write_value(out, n, v)
  local t = type(v)
  if t == "string" then
    out[n + 1], out[n + 2], out[n + 3], out[n + 4] = "s", #v, ":", v
    return n + 4
  elseif t == "number" then
    out[n + 1], out[n + 2], out[n + 3] = "n", format("%.17g", v), ";"
    return n + 3
  elseif t == "boolean" then
    out[n + 1] = v and "t" or "f"
    return n + 1
  end
  t = json_type(v)
  if t == "null" then
    out[n + 1] = "z"
    return n + 1
  elseif t == "array" then
    n = n + 1
    out[n] = "["
    for i = 1, #v do
      n = write_value(out, n, v[i])
      if not n then
        return nil
      end
    end
    out[n + 1] = "]"
    return n + 1
  elseif t == "object" then
    local keys, count = {}, 0
    for k in pairs(v) do
      if type(k) ~= "string" then
        return nil
      end
      count = count + 1
      keys[count] = k
    end
    table.sort(keys)
    n = n + 1
    out[n] = "{"
    for i = 1, count do
      local k = keys[i]
      out[n + 1], out[n + 2], out[n + 3] = #k, ":", k
      n = write_value(out, n + 3, v[k])
      if not n then
        return nil
      end
    end
    out[n + 1] = "}"
    return n + 1
  end
  return nil
end

-- The same for a subschema: its signature's number.
function Compiler:write_subschema(out, n, v)
  if v == true then
    out[n + 1] = "T"
    return n + 1
  elseif v == false then
    out[n + 1] = "F"
    return n + 1
  end
  local id = json_type(v) == "object" and self:signature(v)
  if not id then
    return nil
  end
  out[n + 1], out[n + 2], out[n + 3] = "#", id, ";"
  return n + 3
end

-- The number of the signature of `node`, or false for a schema that isn't shared.
function Compiler:signature(node)
  local signatures = self.signatures
  local known = signatures[node]
  if known ~= nil then
    return known
  end
  -- false while it is worked out too: a table that holds itself isn't shared
  signatures[node] = false
  local info = self.info[node]
  if not info or (info.resource ~= nil and self.resources[info.resource] == node) then
    return false
  end
  for i = 1, #PLACED do
    if node[PLACED[i]] ~= nil then
      return false
    end
  end
  local usage = self.options.usage
  local out = { info.dialect, "|" }
  local n = 2
  local ref = node["$ref"]
  local ref_alone = false
  if type(ref) == "string" then
    -- what the target accepts can depend on the usage, and the target isn't compiled yet
    local absolute = uri.resolve(info.base, ref)
    out[3], out[4], out[5], out[6], out[7] = "$ref", usage or "", "|", #absolute, ":"
    out[8] = absolute
    n = 8
    ref_alone = self.dialects[info.dialect].ref_alone or false
  end
  if not ref_alone then
    local keys, count = {}, 0
    for k in pairs(node) do
      if type(k) ~= "string" then
        return false
      end
      if not UNCHECKED[k] and k ~= "$ref" and (sub(k, 1, 2) ~= "x-" or k == "x-nullable" or k == MAX_DEPTH) then
        count = count + 1
        keys[count] = k
      end
    end
    if count > 1 then
      table.sort(keys)
    end
    for i = 1, count do
      local k = keys[i]
      local v = node[k]
      local kind = SUBSCHEMA[k]
      out[n + 1], out[n + 2], out[n + 3] = #k, ":", k
      n = n + 3
      if kind == "either" then
        kind = json_type(v) == "array" and "list" or "one"
      end
      if kind == "one" then
        n = self:write_subschema(out, n, v)
      elseif kind == "list" and json_type(v) == "array" then
        n = n + 1
        out[n] = "["
        for j = 1, #v do
          n = self:write_subschema(out, n, v[j])
          if not n then
            return false
          end
        end
        n = n + 1
        out[n] = "]"
      elseif kind == "map" and json_type(v) == "object" then
        local names, members = {}, 0
        for name in pairs(v) do
          if type(name) ~= "string" then
            return false
          end
          members = members + 1
          names[members] = name
        end
        table.sort(names)
        n = n + 1
        out[n] = "{"
        for j = 1, members do
          local name = names[j]
          local member = v[name]
          out[n + 1], out[n + 2], out[n + 3] = #name, ":", name
          if k == "dependencies" and json_type(member) == "array" then
            n = write_value(out, n + 3, member)
          else
            n = self:write_subschema(out, n + 3, member)
          end
          if not n then
            return false
          end
        end
        n = n + 1
        out[n] = "}"
      elseif k == "required" and usage and json_type(v) == "array" then
        -- as `build_objects` reads it: without the names the usage lets a value leave out
        n = n + 1
        out[n] = "["
        for j = 1, #v do
          local name = v[j]
          if type(name) ~= "string" or not skippable(node, name, usage) then
            n = write_value(out, n, name)
            if not n then
              return false
            end
          end
        end
        n = n + 1
        out[n] = "]"
      else
        n = write_value(out, n, v)
      end
      if not n then
        return false
      end
    end
  end
  local text = concat(out, "", 1, n)
  local pool = self.pool
  local id = pool.ids[text]
  if not id then
    id = pool.count + 1
    pool.count = id
    pool.ids[text] = id
  end
  signatures[node] = id
  return id
end
-- Planning ---------------------------------------------------------------------------------

-- The number of the function that passes every value, and of the one that fails every value
-- without saying where (for shared schemas).
function Compiler:always()
  local code = self.code
  local index = code.always
  if not index then
    index = code_writer.add(code, { kind = "always" })
    code.always = index
  end
  return index
end

function Compiler:never()
  local code = self.code
  local index = code.never
  if not index then
    index = code_writer.add(code, { kind = "false" })
    code.never = index
  end
  return index
end

-- Plans the function of `node` and returns its number; a reference compiles its target later,
-- from `pending`.
function Compiler:compile(node, dialect, base, ptr)
  if node == true then
    return self:always()
  end
  if node == false then
    if self.pool then
      return self:never()
    end
    return code_writer.add(self.code, { kind = "false", where = (base or "") .. "#" .. (ptr or "") })
  end
  if json_type(node) ~= "object" then
    self:error((base or "") .. "#" .. (ptr or ""), "a schema must be an object or a boolean")
    return self:always()
  end
  local cached = self.compiled[node]
  if cached then
    return cached
  end
  local info = self.info[node]
  if not info then
    self:walk(node, base or "", dialect, base or "", ptr or "")
    info = self.info[node]
  end
  local pool = self.pool
  local id = pool and self:signature(node)
  if id then
    local shared = pool.fns[id]
    if shared then
      self.compiled[node] = shared
      return shared
    end
  end
  -- the number is known before the plan, for subschemas that hold the same table again
  local plan = { kind = "schema" }
  local index = code_writer.add(self.code, plan)
  self.compiled[node] = index
  self:plan(node, info, plan)
  if id then
    pool.fns[id] = index
  end
  return index
end

function Compiler:sub(node, info, token)
  if node == true then
    return self:always()
  end
  if node == false and self.pool then
    return self:never()
  end
  if json_type(node) == "object" and self.info[node] then
    return self:compile(node, info.dialect)
  end
  return self:compile(node, info.dialect, info.resource or info.base, pointer_of(info) .. "/" .. token)
end

-- A `$ref`: the target is looked up and compiled once everything else is, then called with the
-- dynamic scope moved into the target's resource.
function Compiler:reference(node, info)
  local ref = node["$ref"]
  local absolute = uri.resolve(info.base, ref)
  local max_depth = self.options.max_depth or 256
  local item = { keyword = "$ref", where = not self.pool and location_of(info, "/$ref") or nil,
    message = format("references nest deeper than %d levels", max_depth) }
  self.pending[#self.pending + 1] = { "finish_reference", item, absolute, info, ref }
  return item
end

-- The pending part of `reference`, once everything else is compiled.
function Compiler:finish_reference(item, absolute, info, ref)
  local target = self:lookup(absolute, info.dialect)
  if target == nil then
    self:error(location_of(info, "/$ref"), "cannot resolve reference '" .. ref .. "'")
    return
  end
  item.target = self:compile(target, info.dialect, uri.split(absolute), "")
  local target_info = self.info[target]
  item.resource = target_info and target_info.resource
end

function Compiler:dynamic_reference(node, info)
  local ref = node["$dynamicRef"]
  local absolute = uri.resolve(info.base, ref)
  local _, name = uri.split(absolute)
  local max_depth = self.options.max_depth or 256
  local dynamic = self.dynamic
  local slot = { F = self.code.F, keyword = "$dynamicRef", where = not self.pool and location_of(info, "/$dynamicRef") or nil,
    message = format("references nest deeper than %d levels", max_depth), max_depth = max_depth, dynamic = dynamic,
    compiled = self.compiled }
  self.pending[#self.pending + 1] = { "finish_dynamic_reference", slot, absolute, info, ref, name }
  return { kind = "dynamicRef", slot = slot }
end

function Compiler:finish_dynamic_reference(slot, absolute, info, ref, name)
  local target = self:lookup(absolute, info.dialect)
  if target == nil then
    self:error(location_of(info, "/$dynamicRef"), "cannot resolve reference '" .. ref .. "'")
    return
  end
  slot.index = self:compile(target, info.dialect)
  local target_info = self.info[target]
  slot.resource = target_info and target_info.resource
  -- the reference is dynamic only when it lands on a $dynamicAnchor of that name
  local dynamic = slot.dynamic
  if name and name ~= "" and sub(name, 1, 1) ~= "/" and target_info
    and dynamic[target_info.base] and dynamic[target_info.base][name] == target then
    slot.name = name
    -- every schema it might land on must be compiled too
    for _, anchors in pairs(dynamic) do
      if anchors[name] then
        self:compile(anchors[name], info.dialect)
      end
    end
  end
end

-- `$recursiveRef` (draft 2019-09): a `$ref` that, when its target is a resource root with
-- `"$recursiveAnchor": true`, goes instead to the outermost resource of the dynamic scope reached
-- from the innermost one through roots that all have `"$recursiveAnchor": true`.
function Compiler:recursive_reference(node, info)
  local ref = node["$recursiveRef"]
  local absolute = uri.resolve(info.base, ref)
  local max_depth = self.options.max_depth or 256
  local recursive = self.recursive
  local slot = { F = self.code.F, keyword = "$recursiveRef",
    where = not self.pool and location_of(info, "/$recursiveRef") or nil,
    message = format("references nest deeper than %d levels", max_depth), max_depth = max_depth, roots = recursive,
    compiled = self.compiled }
  self.pending[#self.pending + 1] = { "finish_recursive_reference", slot, absolute, info, ref }
  return { kind = "recursiveRef", slot = slot }
end

function Compiler:finish_recursive_reference(slot, absolute, info, ref)
  local target = self:lookup(absolute, info.dialect)
  if target == nil then
    self:error(location_of(info, "/$recursiveRef"), "cannot resolve reference '" .. ref .. "'")
    return
  end
  slot.index = self:compile(target, info.dialect, uri.split(absolute), "")
  local target_info = self.info[target]
  slot.resource = target_info and target_info.resource
  if json_type(target) == "object" and target["$recursiveAnchor"] == true then
    slot.recursive = true
    -- every root it might land on must be compiled too
    for _, root in pairs(slot.roots) do
      local root_info = self.info[root]
      self:compile(root, root_info and root_info.dialect or info.dialect)
    end
  end
end

local TYPE_NAMES = { "null", "boolean", "object", "array", "number", "integer", "string" }
local KNOWN_TYPES = {}
for _, name in ipairs(TYPE_NAMES) do
  KNOWN_TYPES[name] = true
end

-- A copy of `node` without the keywords of the vocabularies its dialect leaves out.
local function without_vocabularies(node, spec)
  local copy = {}
  for k, v in pairs(node) do
    copy[k] = v
  end
  if spec.no_validation then
    for i = 1, #VALIDATION do
      copy[VALIDATION[i]] = nil
    end
  end
  if spec.no_applicator then
    for i = 1, #APPLICATOR do
      copy[APPLICATOR[i]] = nil
    end
  end
  return copy
end

-- API Genie's extension `x-apigenie-max-depth`: a value that nests deeper than the limit fails the
-- schema with one error, and the schema's other keywords don't see it. Its value is a non-negative
-- integer; anything else is a compile error.
function Compiler:max_depth(node, info, plan)
  local levels = node[MAX_DEPTH]
  if type(levels) ~= "number" or levels < 0 or levels ~= floor(levels) then
    self:error(location_of(info, "/" .. MAX_DEPTH), "'" .. MAX_DEPTH .. "' must be a non-negative integer")
    return
  end
  if levels >= 2 ^ 53 then
    -- a limit this high is no limit
    return
  end
  plan.depth = { levels = levels, where = not self.pool and location_of(info, "/" .. MAX_DEPTH) or nil,
    message = format("value nests deeper than %s allows (%d levels)", MAX_DEPTH, levels) }
end

-- What the planners of a schema's keywords add to: its checks, and where its keywords are. Its
-- methods are the module's, not closures made for each schema (see `resolve_pending`).
local Planning = {}
Planning.__index = Planning

function Planning:add(check)
  if check then
    local checks = self.checks
    checks[#checks + 1] = check
  end
end

-- Where a keyword is, for the errors of values; with `always`, for a compile error too, which names
-- its place even when schemas are shared.
function Planning:loc(kw, always)
  if self.keep or always then
    return location_of(self.info, "/" .. kw)
  end
end

-- Fills `plan` with the checks of `node`, in the order they run: `plan.ref` first, then
-- `plan.checks`. Each check is a table with its `kind` (the keyword, mostly) and what its code
-- needs; subschemas are function numbers.
function Compiler:plan(node, info, plan)
  local spec = self.dialects[info.dialect]
  local checks = {}
  local p = setmetatable({ checks = checks, info = info, keep = not self.pool }, Planning)
  local reference = type(node["$ref"]) == "string" and self:reference(node, info) or nil

  if not (spec.ref_alone and reference) then
    if spec.dynamic and type(node["$dynamicRef"]) == "string" then
      p:add(self:dynamic_reference(node, info))
    end
    if spec.recursive and type(node["$recursiveRef"]) == "string" then
      p:add(self:recursive_reference(node, info))
    end
    local checked = (spec.no_validation or spec.no_applicator) and without_vocabularies(node, spec) or node
    self:plan_type(checked, info, spec, p)
    self:plan_values(checked, spec, p)
    self:plan_numbers(checked, spec, p)
    self:plan_strings(checked, info, spec, p)
    self:plan_arrays(checked, info, spec, p)
    self:plan_objects(checked, info, spec, p)
    self:plan_applicators(checked, info, spec, p)
  end

  local unevaluated = spec.modern and not spec.no_unevaluated
    and (node.unevaluatedProperties ~= nil or node.unevaluatedItems ~= nil)
  if unevaluated then
    self:plan_unevaluated(node, info, p)
  end

  local resource = info.resource
  if resource ~= nil and self.resources[resource] == node then
    plan.resource = resource
  end
  plan.unevaluated = unevaluated or nil
  plan.ref = reference
  plan.checks = checks
  if node[MAX_DEPTH] ~= nil and not (spec.ref_alone and type(node["$ref"]) == "string") then
    self:max_depth(node, info, plan)
  end
  if not reference and #checks == 0 and not plan.depth then
    plan.kind = "always"
  end
end

function Compiler:plan_type(node, info, spec, p)
  local declared = node.type
  if declared == nil then
    return
  end
  local names = {}
  if type(declared) == "string" then
    names[1] = declared
  elseif json_type(declared) == "array" then
    for i, name in ipairs(declared) do
      names[i] = name
    end
  else
    self:error(p:loc("type", true), "'type' must be a string or an array")
    return
  end
  if spec.nullable and node.nullable == true then
    names[#names + 1] = "null"
  end
  if spec.x_nullable and node["x-nullable"] == true then
    names[#names + 1] = "null"
  end
  for i, name in ipairs(names) do
    if spec.file_type and name == "file" then
      names[i] = "string"
    elseif not KNOWN_TYPES[name] then
      self:error(p:loc("type", true), "'type' names an unknown type '" .. tostring(name) .. "'")
      return
    end
  end
  p:add({ kind = "type", names = names, expected = concat(names, ", "), where = p:loc("type") })
end
M.TYPE_NAMES = TYPE_NAMES

-- An `enum` of at most this many values, none of them an object or an array, is compared in line.
local INLINE_ENUM = 8

function Compiler:plan_values(node, spec, p)
  local enum = node.enum
  if enum ~= nil then
    if json_type(enum) ~= "array" then
      self:error(p:loc("enum", true), "'enum' must be an array")
    else
      local scalars, tables, inline = {}, {}, {}
      for _, v in ipairs(enum) do
        local t = json_type(v)
        if t == "object" or t == "array" then
          tables[#tables + 1] = v
        else
          scalars[v] = true
          inline[#inline + 1] = v
        end
      end
      if #tables > 0 or #inline > INLINE_ENUM or #inline == 0 then
        inline = nil
      end
      p:add({ kind = "enum", scalars = scalars, tables = tables, inline = inline, where = p:loc("enum") })
    end
  end
  if spec.const and node.const ~= nil then
    local t = json_type(node.const)
    p:add({ kind = "const", value = node.const, scalar = t ~= "object" and t ~= "array", where = p:loc("const") })
  end
end

function Compiler:plan_numbers(node, spec, p)
  local minimum, maximum = node.minimum, node.maximum
  local xmin, xmax = node.exclusiveMinimum, node.exclusiveMaximum
  local min_excl, max_excl = false, false
  if spec.bool_exclusive then
    if xmin == true then
      min_excl = true
    end
    if xmax == true then
      max_excl = true
    end
  end
  if type(minimum) == "number" then
    p:add({ kind = "minimum", value = minimum, exclusive = min_excl,
      where = p:loc(min_excl and "exclusiveMinimum" or "minimum") })
  end
  if type(maximum) == "number" then
    p:add({ kind = "maximum", value = maximum, exclusive = max_excl,
      where = p:loc(max_excl and "exclusiveMaximum" or "maximum") })
  end
  if (not spec.bool_exclusive or spec.num_exclusive) and type(xmin) == "number" then
    p:add({ kind = "minimum", value = xmin, exclusive = true, where = p:loc("exclusiveMinimum") })
  end
  if (not spec.bool_exclusive or spec.num_exclusive) and type(xmax) == "number" then
    p:add({ kind = "maximum", value = xmax, exclusive = true, where = p:loc("exclusiveMaximum") })
  end
  local multiple = node.multipleOf
  if type(multiple) == "number" and multiple > 0 then
    p:add({ kind = "multipleOf", value = multiple, where = p:loc("multipleOf") })
  end
end

function Compiler:plan_strings(node, info, spec, p)
  local min_length, max_length = node.minLength, node.maxLength
  if type(min_length) == "number" then
    p:add({ kind = "minLength", value = min_length, where = p:loc("minLength") })
  end
  if type(max_length) == "number" then
    p:add({ kind = "maxLength", value = max_length, where = p:loc("maxLength") })
  end
  local pattern = node.pattern
  if type(pattern) == "string" then
    local matcher, err = regex.compile(pattern)
    if not matcher then
      self:error(p:loc("pattern", true), "pattern '" .. pattern .. "' is not supported: " .. tostring(err))
    else
      p:add({ kind = "pattern", match = matcher, where = p:loc("pattern") })
    end
  end
  local fmt = node.format
  if type(fmt) == "string" then
    local mode = self.options.formats
    local asserts
    if mode == "assert" then
      asserts = true
    elseif mode == "annotate" then
      asserts = false
    else
      asserts = spec.format_asserts or false
    end
    local check = asserts and formats.checker(fmt, self.options.custom_formats)
    if check then
      p:add({ kind = "format", check = check, where = p:loc("format") })
    end
  end
  if spec.content_asserts and self.options.content ~= false then
    local encoding, media = node.contentEncoding, node.contentMediaType
    if encoding == "base64" or media == "application/json" then
      local where_e, where_m = p:loc("contentEncoding"), p:loc("contentMediaType")
      local ok_cjson, cjson = pcall(require, "cjson.safe")
      local fail = code_writer.fail
      -- draft 7 only, and rare: a function of its own, which the code calls
      p:add({ kind = "content", check = function(inst, t, ctx)
        if t ~= "string" then
          return true
        end
        local text = inst
        if encoding == "base64" then
          if not formats.base64(inst) then
            return fail(ctx, where_e, "contentEncoding", "string does not match the required content encoding")
          end
          text = nil
          if media == "application/json" then
            local ok_mime, mime = pcall(require, "mime")
            if ngx and ngx.decode_base64 then
              text = ngx.decode_base64(inst)
            elseif ok_mime then
              text = (mime.unb64(inst))
            end
          end
        end
        if media == "application/json" and text and ok_cjson and cjson.decode(text) == nil and text ~= "null" then
          return fail(ctx, where_m, "contentMediaType", "string is not valid content for the media type")
        end
        return true
      end })
    end
  end
end

function Compiler:plan_arrays(node, info, spec, p)
  local min_items, max_items = node.minItems, node.maxItems
  if type(min_items) == "number" then
    p:add({ kind = "minItems", value = min_items, where = p:loc("minItems") })
  end
  if type(max_items) == "number" then
    p:add({ kind = "maxItems", value = max_items, where = p:loc("maxItems") })
  end
  if node.uniqueItems == true then
    p:add({ kind = "uniqueItems", where = p:loc("uniqueItems") })
  end

  -- prefix items: `items` as an array (draft 4 to 7) or `prefixItems` (2020-12)
  local prefix_list, rest, rest_kw
  if spec.legacy_items then
    if json_type(node.items) == "array" then
      prefix_list = node.items
      rest, rest_kw = node.additionalItems, "additionalItems"
    elseif node.items ~= nil then
      rest, rest_kw = node.items, "items"
    end
  else
    if json_type(node.prefixItems) == "array" then
      prefix_list = node.prefixItems
    end
    if node.items ~= nil then
      rest, rest_kw = node.items, "items"
    end
  end
  local prefix_fns = {}
  if prefix_list then
    local kw = spec.legacy_items and "items" or "prefixItems"
    for i, s in ipairs(prefix_list) do
      prefix_fns[i] = self:sub(s, info, kw .. "/" .. (i - 1))
    end
  end
  local rest_fn = rest ~= nil and self:sub(rest, info, rest_kw) or nil
  if #prefix_fns > 0 or rest_fn then
    p:add({ kind = "items", prefix = prefix_fns, rest = rest_fn })
  end

  if spec.contains and node.contains ~= nil then
    local contains_fn = self:sub(node.contains, info, "contains")
    local min_c = spec.modern and node.minContains or nil
    local max_c = spec.modern and node.maxContains or nil
    if type(min_c) ~= "number" then
      min_c = 1
    end
    if type(max_c) ~= "number" then
      max_c = nil
    end
    -- the items `contains` matches count as evaluated in 2020-12, not in 2019-09
    p:add({ kind = "contains", slot = { F = self.code.F, index = contains_fn, min = min_c, max = max_c,
      default_min = min_c == 1 and node.minContains == nil, evaluates = spec.contains_evaluates or false,
      where = p:loc("contains"), where_min = p:loc("minContains"), where_max = p:loc("maxContains") } })
  end
end

-- The names each property of `source` requires, added to `dep_required`.
local function add_required(p, dep_required, source, kw)
  for name, list in pairs(source) do
    local names = {}
    for _, n in ipairs(list) do
      names[#names + 1] = n
    end
    dep_required[#dep_required + 1] = { name = name, names = names, where = p:loc(kw .. "/" .. pointer.escape(name)),
      kw = kw }
  end
end

function Compiler:plan_objects(node, info, spec, p)
  local usage = self.options.usage
  local required = node.required
  if json_type(required) == "array" and #required > 0 then
    local names = {}
    for _, name in ipairs(required) do
      if type(name) == "string" and not skippable(node, name, usage) then
        names[#names + 1] = name
      end
    end
    if #names > 0 then
      p:add({ kind = "required", names = names, where = p:loc("required") })
    end
  end
  local min_p, max_p = node.minProperties, node.maxProperties
  if type(min_p) == "number" or type(max_p) == "number" then
    p:add({ kind = "propertyCount", min = type(min_p) == "number" and min_p or nil,
      max = type(max_p) == "number" and max_p or nil, where_min = p:loc("minProperties"), where_max = p:loc("maxProperties") })
  end

  -- properties, patternProperties and additionalProperties share one pass over the members
  local props = json_type(node.properties) == "object" and node.properties or nil
  local prop_fns = {}
  if props then
    for name, s in pairs(props) do
      prop_fns[name] = self:sub(s, info, "properties/" .. pointer.escape(name))
    end
  end
  local patterns = {}
  if json_type(node.patternProperties) == "object" then
    for _, pattern in ipairs(value.sorted_keys(node.patternProperties)) do
      local matcher, err = regex.compile(pattern)
      if not matcher then
        self:error(p:loc("patternProperties", true), "pattern '" .. pattern .. "' is not supported: " .. tostring(err))
      else
        patterns[#patterns + 1] = {
          match = matcher,
          index = self:sub(node.patternProperties[pattern], info, "patternProperties/" .. pointer.escape(pattern)),
        }
      end
    end
  end
  local additional = node.additionalProperties
  local additional_fn = additional ~= nil and self:sub(additional, info, "additionalProperties") or nil
  if props or #patterns > 0 or additional_fn then
    -- the declared properties in a fixed order, and their functions' numbers in the same order
    local names = props and value.sorted_keys(props) or {}
    local list = {}
    for i, name in ipairs(names) do
      list[i] = prop_fns[name]
    end
    p:add({ kind = "properties", descriptor = { names = names, list = list,
      patterns = #patterns > 0 and patterns or nil, additional = additional_fn,
      additional_false = additional == false or nil, where_additional = p:loc("additionalProperties"),
      where_patterns = p:loc("patternProperties") } })
  end

  if spec.property_names and node.propertyNames ~= nil then
    p:add({ kind = "propertyNames", slot = { F = self.code.F,
      index = self:sub(node.propertyNames, info, "propertyNames") } })
  end

  -- dependencies (draft 4 to 7), dependentRequired and dependentSchemas (2020-12)
  local dep_required, dep_schemas = {}, {}
  if spec.dependencies and json_type(node.dependencies) == "object" then
    local arrays = {}
    for name, d in pairs(node.dependencies) do
      if json_type(d) == "array" then
        arrays[name] = d
      else
        dep_schemas[#dep_schemas + 1] = { name = name,
          index = self:sub(d, info, "dependencies/" .. pointer.escape(name)) }
      end
    end
    add_required(p, dep_required, arrays, "dependencies")
  end
  if spec.modern then
    if json_type(node.dependentRequired) == "object" then
      add_required(p, dep_required, node.dependentRequired, "dependentRequired")
    end
    if json_type(node.dependentSchemas) == "object" then
      for name, d in pairs(node.dependentSchemas) do
        dep_schemas[#dep_schemas + 1] = { name = name,
          index = self:sub(d, info, "dependentSchemas/" .. pointer.escape(name)) }
      end
    end
  end
  if #dep_required > 0 or #dep_schemas > 0 then
    p:add({ kind = "dependencies", slot = { F = self.code.F, required = dep_required, schemas = dep_schemas } })
  end
end

-- The function numbers of the subschemas `node[kw]` lists, or nil when it isn't an array.
function Compiler:sub_list(node, info, kw)
  local l = node[kw]
  if json_type(l) ~= "array" then
    return nil
  end
  local fns = {}
  for i, s in ipairs(l) do
    fns[i] = self:sub(s, info, kw .. "/" .. (i - 1))
  end
  return fns
end

function Compiler:plan_applicators(node, info, spec, p)
  local all_of = self:sub_list(node, info, "allOf")
  if all_of then
    p:add({ kind = "allOf", children = all_of })
  end
  local any_of = self:sub_list(node, info, "anyOf")
  if any_of then
    p:add({ kind = "anyOf", children = any_of, slot = { F = self.code.F, fns = any_of, where = p:loc("anyOf") } })
  end
  local one_of = self:sub_list(node, info, "oneOf")
  if one_of then
    p:add({ kind = "oneOf", children = one_of, slot = { F = self.code.F, fns = one_of, where = p:loc("oneOf") } })
  end
  if node["not"] ~= nil then
    p:add({ kind = "not", child = self:sub(node["not"], info, "not"), where = p:loc("not") })
  end
  if spec.conditionals and node["if"] ~= nil then
    local if_fn = self:sub(node["if"], info, "if")
    local then_fn = node["then"] ~= nil and self:sub(node["then"], info, "then") or nil
    local else_fn = node["else"] ~= nil and self:sub(node["else"], info, "else") or nil
    -- `if` alone only contributes annotations
    if then_fn or else_fn or spec.modern then
      p:add({ kind = "if", cond = if_fn, then_ = then_fn, else_ = else_fn })
    end
  end
end

function Compiler:plan_unevaluated(node, info, p)
  if node.unevaluatedItems ~= nil then
    p:add({ kind = "unevaluatedItems", child = self:sub(node.unevaluatedItems, info, "unevaluatedItems"),
      where = p:loc("unevaluatedItems"), is_false = node.unevaluatedItems == false })
  end
  if node.unevaluatedProperties ~= nil then
    p:add({ kind = "unevaluatedProperties", child = self:sub(node.unevaluatedProperties, info, "unevaluatedProperties"),
      where = p:loc("unevaluatedProperties"), is_false = node.unevaluatedProperties == false })
  end
end

-- The public API ---------------------------------------------------------------------------

local RECURSION = code_writer.RECURSION
local render = code_writer.render
M.render_errors = render

local Validator = {}
Validator.__index = Validator

-- What a validator's quick function reads: references are counted from 0.
local QUICK_CTX = { depth = 0 }

-- Validates `instance`; returns true, or false and a list of errors
-- `{ instance_path, schema_path, keyword, message, causes }`.
-- A schema that recursion makes undefined for this instance gives false and one error with the
-- keyword "$ref".
-- One context per validator is reused while no validation of it is running (a format checker
-- may validate with the same validator).
function Validator:validate(instance)
  if not self.fn then
    self:load()
  end
  -- a schema whose checks need nothing below the value, as most parameters' do, is an expression
  local quick = self.quick
  if quick and quick(instance, QUICK_CTX) then
    return true
  end
  local ctx = self.idle
  if ctx then
    self.idle = nil
    ctx.depth = 0
    ctx.quiet = 0
    ctx.proven = nil
  else
    ctx = { errors = {}, all = self.all_errors, scope = { self.root_resource }, depth = 0, active = {}, quiet = 0 }
  end
  local ok, valid = pcall(self.fn, instance, ctx, nil)
  local errors = ctx.errors
  if ok and #errors == 0 and #ctx.scope == 1 then
    self.idle = ctx
  end
  if not ok then
    if type(valid) == "table" and valid[RECURSION] then
      return false, { { instance_path = "", schema_path = valid.location, keyword = "$ref",
        message = "a reference leads back to its own evaluation of the same instance" } }
    end
    error(valid, 0)
  end
  if valid then
    return true
  end
  local rendered = render(errors)
  if #ctx.scope == 1 then
    -- the rendered errors share nothing with the records: the context serves the next value
    for i = #errors, 1, -1 do
      errors[i] = nil
    end
    self.idle = ctx
  end
  return false, rendered
end

-- The functions of a validator from `Shared`, whose code is written once for all the schemas
-- compiled so far.
function Validator:load()
  local code = self.code
  local ok, err = code_writer.write(code)
  if not ok then
    error("the code written for the schemas does not load: " .. tostring(err), 0)
  end
  self.fn = code.F[self.index]
  self.quick = code.Q[self.index] or nil
  self.code, self.index = nil, nil
end

-- A validator of the same schema that stops at the first failure: this one, unless it reports
-- every failure.
function Validator:first_error()
  if not self.all_errors then
    return self
  end
  local first = self.first
  if not first then
    if not self.fn then
      self:load()
    end
    first = setmetatable({ fn = self.fn, quick = self.quick, all_errors = false, root_resource = self.root_resource },
      Validator)
    self.first = first
  end
  return first
end

-- Compiles the references met so far, and those their targets bring. A pending reference is a
-- record, the name of the method that finishes it and its arguments, not a closure: LuaJIT writes
-- a closure it has seen made only once or twice into the machine code that calls it, and that
-- would keep the compiler, and the document it reaches, after the spec is dropped.
function Compiler:resolve_pending()
  local pending = self.pending
  local i = self.next_pending
  while i <= #pending do
    local p = pending[i]
    Compiler[p[1]](self, p[2], p[3], p[4], p[5], p[6])
    pending[i] = false
    i = i + 1
  end
  self.next_pending = i
end

-- Writes and loads the code of what this compile planned, with the quick function of `index`.
-- Returns its function and quick function, or nil and the error.
function Compiler:finish(index)
  local code = self.code
  code_writer.want_quick(code, index)
  local ok, err = code_writer.write(code)
  if not ok then
    return nil, "the code written for the schemas does not load: " .. tostring(err)
  end
  return code.F[index], code.Q[index] or nil
end

local function without_sharing(options)
  local own = {}
  for k, v in pairs(options) do
    own[k] = v
  end
  own.schema_paths = nil
  return own
end

-- Options:
--   dialect      "draft4", "draft6", "draft7", "2019-09", "2020-12", "oas30", "oas31" or "swagger20"
--                (default "2020-12"),
--                for schemas without `$schema`
--   base_uri     the URI of `root`, against which references resolve
--   pointer      a JSON Pointer to the schema inside `root` (for an OpenAPI document)
--   resolve      function(uri) returning the decoded document at `uri`, or nil
--   document     the OpenAPI 3.1 document `root` is part of, where a reference may name a schema
--                by the `$id` or anchor it has anywhere in the document (`apigenie.openapi.ids`)
--   formats      "assert" or "annotate"; by default draft 4 to 7 and OpenAPI 3.0 assert
--   custom_formats  { name = { type = "string" | "number", check = function(v) } }
--   usage        "request" or "response": `required` skips readOnly or writeOnly properties
--   all_errors   report every failure instead of the first
--   max_depth    how deeply references may nest in one evaluation (default 256)
--   schema_paths false to leave `schema_path` out of the errors. Schemas that accept the same
--                values then compile to one function, which a document with many schemas needs
--                much less memory for.
-- Returns a validator, or nil and the compile errors joined by newlines.
function M.compile(root, options)
  options = options or {}
  local dialect = options.dialect or "2020-12"
  if not DIALECTS[dialect] then
    return nil, "unknown dialect '" .. tostring(dialect) .. "'"
  end
  local compiler = new_compiler(options, options.schema_paths == false and new_pool(options) or nil)
  local base = options.base_uri or ""
  if json_type(root) == "object" or type(root) == "boolean" then
    compiler.resources[base] = root
  end
  local entry = root
  local entry_ptr = options.pointer or ""
  if entry_ptr ~= "" then
    entry = pointer.get(root, entry_ptr)
    if entry == nil then
      return nil, "no schema at '" .. entry_ptr .. "'"
    end
    -- in a document that isn't a schema, walk only from the entry; references find the rest
    compiler:walk(entry, base, dialect, base, entry_ptr)
  else
    compiler:walk(root, base, dialect, base, "")
  end
  local index = compiler:compile(entry, dialect, base, entry_ptr)
  compiler:resolve_pending()
  if #compiler.errors > 0 then
    if compiler.pool then
      -- shared schemas report a mistake at the first place that has it: compile again for all
      return nil, select(2, M.compile(root, without_sharing(options)))
    end
    return nil, concat(compiler.errors, "\n")
  end
  local fn, quick = compiler:finish(index)
  if not fn then
    return nil, quick
  end
  local root_info = compiler.info[root]
  local root_resource = root_info and root_info.resource or base
  return setmetatable({ fn = fn, quick = quick, all_errors = options.all_errors or false,
    root_resource = root_resource }, Validator)
end

-- A compiler for many schemas of one document, by pointer: what they share (the components their
-- references reach) is compiled once.
--
-- Its methods are functions of the module that read the compiler's state from the object, not
-- closures made for each compiler. LuaJIT writes a closure whose code it has seen instantiated
-- only once or twice into the machine code that calls it, as a constant, and the constant keeps
-- the closure alive, with everything it reaches, until all machine code is thrown away: a
-- closure over the document would keep a dropped document on the heap for good. (The written
-- code instantiates each of its functions three times for the same reason.)
local Shared = {}
Shared.__index = Shared

-- The validator of the schema at `entry_ptr`, or nil and the compile errors. `usage` is "request"
-- or "response" for this schema; the option's when it is left out.
function Shared:compile(entry_ptr, usage)
  local root, options = self.root, self.options
  if usage == nil then
    usage = options.usage
  end
  if self.failed then
    -- A node that failed to compile stays cached without its errors, so a later schema reaching
    -- it would compile without them: from the first failure on, each schema compiles on its own.
    local own = {}
    for k, v in pairs(options) do
      own[k] = v
    end
    own.pointer = entry_ptr
    own.usage = usage
    return M.compile(root, own)
  end
  local entry = pointer.get(root, entry_ptr)
  if entry == nil then
    return nil, "no schema at '" .. entry_ptr .. "'"
  end
  local base, dialect = self.base, self.dialect
  local compiler = self.compilers[usage or ""]
  if not compiler then
    local own = options
    if usage ~= options.usage then
      own = {}
      for k, v in pairs(options) do
        own[k] = v
      end
      own.usage = usage
    end
    compiler = new_compiler(own, self.pool, self.code)
    local first = next(self.compilers) and self.compilers[next(self.compilers)]
    if first then
      -- where the schemas are doesn't depend on the usage
      compiler.resources, compiler.anchors, compiler.dynamic, compiler.info, compiler.loading =
        first.resources, first.anchors, first.dynamic, first.info, first.loading
      compiler.recursive, compiler.dialects, compiler.meta_dialects = first.recursive, first.dialects,
        first.meta_dialects
    elseif json_type(root) == "object" or type(root) == "boolean" then
      compiler.resources[base] = root
    end
    self.compilers[usage or ""] = compiler
  end
  local mark = #compiler.errors
  local planned = code_writer.mark(self.code)
  compiler:walk(entry, base, dialect, base, entry_ptr)
  local index = compiler:compile(entry, dialect, base, entry_ptr)
  compiler:resolve_pending()
  local errors = compiler.errors
  if #errors > mark then
    code_writer.discard(self.code, planned)
    self.failed = true
    if self.pool then
      -- shared schemas report a mistake at the first place that has it: compile again for all
      return self:compile(entry_ptr, usage)
    end
    local own = {}
    for i = mark + 1, #errors do
      own[#own + 1] = errors[i]
    end
    return nil, concat(own, "\n")
  end
  -- schemas that share their function share their validator, whose code is written with that of
  -- the schemas compiled after it: at `release`, or when one of them first validates
  local validator = self.validators[index]
  if not validator then
    code_writer.want_quick(self.code, index)
    local root_info = compiler.info[root]
    local root_resource = root_info and root_info.resource or base
    validator = setmetatable({ code = self.code, index = index, all_errors = options.all_errors or false,
      root_resource = root_resource }, Validator)
    self.validators[index] = validator
  end
  return validator
end

-- Writes the code of the schemas compiled so far, and drops what only compiling needs; the
-- validators keep what they use.
function Shared:release()
  for _, validator in pairs(self.validators) do
    if not validator.fn then
      validator:load()
    end
  end
  for _, compiler in pairs(self.compilers) do
    for k in pairs(compiler) do
      compiler[k] = nil
    end
  end
  self.compilers = {}
  self.validators = {}
  self.pool = nil
  self.code = code_writer.new(self.options.max_depth or 256, not self.options.all_errors)
  self.root = nil
end

-- Options as for `compile`, without `pointer`. Returns an object with `:compile(pointer, usage)`
-- -> validator, or nil and the compile errors, and `:release()` for when no more schemas follow.
function M.compiler(root, options)
  options = options or {}
  local dialect = options.dialect or "2020-12"
  if not DIALECTS[dialect] then
    return nil, "unknown dialect '" .. tostring(dialect) .. "'"
  end
  local pool = options.schema_paths == false and new_pool(options) or nil
  return setmetatable({ root = root, options = options, base = options.base_uri or "", dialect = dialect,
    compilers = {}, validators = {}, pool = pool,
    code = pool and pool.code or code_writer.new(options.max_depth or 256, not options.all_errors),
    failed = false }, Shared)
end

M.DIALECTS = DIALECTS

return M
