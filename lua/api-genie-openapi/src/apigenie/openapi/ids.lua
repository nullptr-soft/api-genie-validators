-- The schema resources of an OpenAPI 3.1 document: every object with an `$id`, `$anchor` or
-- `$dynamicAnchor`, by the absolute URI that names it, so that a `$ref` anywhere in the document
-- can name a schema by its `$id` ("https://example.com/schemas/pet") or its anchor
-- (".../pet#tag") rather than by its place ("#/components/schemas/Pet").
--
-- The index is made on the first reference that needs it, by one pass over the document, and
-- kept for the document's table (weakly: a dropped document is collected). Next to each URI it
-- keeps, keyed by the schema itself, the base URI around the schema, which its own `$id` resolves
-- against.

local uri = require("apigenie.openapi.uri")
local pointer = require("apigenie.openapi.pointer")
local value = require("apigenie.openapi.value")

local json_type = value.json_type
local type, pairs, sub = type, pairs, string.sub

local M = {}

local indexes = setmetatable({}, { __mode = "k" })

-- Fills `index` from `node`, whose base URI is `base`. A resource keeps the first object that
-- claims its URI, so the components (walked first) win over an example that happens to hold `$id`.
local function scan(node, base, index, seen)
  if seen[node] then
    return
  end
  seen[node] = true
  if json_type(node) == "object" then
    local id = node["$id"]
    if type(id) == "string" then
      local doc, frag = uri.split(uri.resolve(base, id))
      if frag == nil or frag == "" then
        if index[doc] == nil then
          index[doc] = node
          index[node] = base
        end
        base = doc
      end
    end
    for _, kw in ipairs({ "$anchor", "$dynamicAnchor" }) do
      local name = node[kw]
      if type(name) == "string" and index[base .. "#" .. name] == nil then
        index[base .. "#" .. name] = node
        if index[node] == nil then
          index[node] = base
        end
      end
    end
  end
  for _, v in pairs(node) do
    if type(v) == "table" then
      scan(v, base, index, seen)
    end
  end
end

-- The index of `root`: absolute URI -> schema, and schema -> the base URI around it. `base` is the
-- document's own URI ("" when it has none).
function M.index(root, base)
  local index = indexes[root]
  if index == nil then
    index = {}
    local components = json_type(root) == "object" and root.components
    local seen = {}
    if type(components) == "table" then
      scan(components, base or "", index, seen)
    end
    if type(root) == "table" then
      scan(root, base or "", index, seen)
    end
    indexes[root] = index
  end
  return index
end

-- Lets `other` (a slimmer root holding part of `root`, ADR-290) answer as `root` does.
function M.share(root, other)
  local index = indexes[root]
  if index then
    indexes[other] = index
  end
end

-- The schema `absolute` names, or nil: a resource, an anchor in one, or a JSON Pointer into one.
function M.find(index, absolute)
  local found = index[absolute]
  if found ~= nil then
    return found
  end
  local doc, frag = uri.split(absolute)
  local resource = index[doc]
  if resource == nil then
    return nil
  end
  if frag == nil or frag == "" then
    return resource
  end
  if sub(frag, 1, 1) == "/" then
    return pointer.get_fragment(resource, frag)
  end
  return nil
end

return M
