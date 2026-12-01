-- lua-resty-ljsonschema (Kong's JSON Schema validator): draft 4, 6 and 7, compiled to Lua code.
-- As for jsonschema.lua, the schema is the document with a `$ref` at its root, and only OpenAPI
-- 3.1 documents are read; arrays are told from objects by cjson's array metatable.
local ljsonschema = require("resty.ljsonschema")
local cjson = require("cjson.safe")

local M = {
  label = "lua-resty-ljsonschema (Kong)",
  rock = "lua-resty-ljsonschema",
  kind = "schemas",
  versions = { ["3.1"] = true },
}

function M.compile(ctx)
  return assert(ljsonschema.generate_validator(ctx.ref_root, { array_mt = cjson.array_mt,
    null = cjson.null }))
end

function M.check(v, instance)
  return (v(instance))
end

return M
