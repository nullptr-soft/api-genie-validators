-- jsonschema (api7, used by Apache APISIX): JSON Schema draft 4, 6 and 7, compiled to Lua code.
-- It compiles the document with a `$ref` to the schema at its root (ctx.ref_root), so that local
-- references resolve; OpenAPI 3.1 schemas read as draft 7 (3.0's `nullable` and boolean exclusive bounds
-- aren't draft 7, so 3.0 documents are left out).
local jsonschema = require("jsonschema")

local M = {
  label = "jsonschema (api7)",
  rock = "jsonschema",
  kind = "schemas",
  versions = { ["3.1"] = true },
}

function M.compile(ctx)
  return assert(jsonschema.generate_validator(ctx.ref_root))
end

function M.check(v, instance)
  return (v(instance))
end

return M
