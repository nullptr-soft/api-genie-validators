-- apigenie.openapi: OpenAPI 3.x and Swagger 2.0 validation for Lua, OpenResty and Kong.
--
-- Loads documents, validates values against their schemas, and validates HTTP requests and
-- responses against the document's operations.
--
--   local openapi = require("apigenie.openapi")
--   local doc, version = assert(openapi.load(spec_text))
--   local pet = assert(openapi.compile_schema(doc, version, "/components/schemas/Pet"))
--   local ok, errors = pet:validate(value)
--
--   local spec = assert(openapi.compile_spec(doc, version))
--   local ok, result = spec:validate_request({ method = "GET", path = "/v1/pets", query = "limit=3" })
--   local ok, checked = spec:validate_response(result, { status = 200, headers = ..., body = ... })

local loader = require("apigenie.openapi.loader")
local schema = require("apigenie.openapi.schema")
local spec = require("apigenie.openapi.spec")

local M = {
  _VERSION = "0.1.0",
  null = require("apigenie.openapi.value").null,
}

-- Decodes JSON or YAML text and checks it is OpenAPI 3.x or Swagger 2.0: returns the document and
-- "2.0", "3.0" or "3.1" (3.1 for 3.2 too), or nil and a message. `format` is "json", "yaml" or nil to guess.
M.load = loader.load

-- Compiles the schema at `pointer` of a loaded document. `options` are those of
-- `apigenie.openapi.schema.compile` (formats, usage, all_errors, ...); the dialect comes from the
-- document. Returns a validator with `validate(value)`, or nil and a message.
function M.compile_schema(doc, version, pointer, options)
  local o = {}
  for k, v in pairs(options or {}) do
    o[k] = v
  end
  o.dialect = loader.dialect(doc, version)
  o.pointer = pointer
  if schema.DIALECTS[o.dialect].modern then
    -- a reference may name a schema by its `$id` or anchor, wherever it is in the document
    o.document = doc
  end
  return schema.compile(doc, o)
end

-- Builds the operations of a loaded document and compiles every schema they use, for
-- `validate_request` and `validate_response`. `options` are those of `apigenie.openapi.spec.new`
-- (formats, base_path, strict_base_path, reject_unknown_query, all_errors, strict, lazy,
-- share_results). Returns
-- the spec, or nil and a message naming every problem found.
function M.compile_spec(doc, version, options)
  return spec.new(doc, version, options)
end

return M
