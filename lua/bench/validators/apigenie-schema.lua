-- API Genie for Lua's schema engine (apigenie.openapi.compile_schema): OpenAPI 3.0 and 3.1
-- schemas in their own dialects.
local openapi = require("apigenie.openapi")

local M = {
  label = "API Genie (Lua)",
  version = openapi._VERSION,
  kind = "schemas",
  versions = { ["3.0"] = true, ["3.1"] = true },
}

function M.compile(ctx)
  return assert(openapi.compile_schema(ctx.doc, ctx.version, ctx.pointer, { formats = "assert", usage = "request" }))
end

function M.check(v, instance)
  return (v:validate(instance))
end

return M
