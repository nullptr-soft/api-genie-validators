-- API Genie's C schema engine through LuaJIT's FFI (apigenie.openapi.native's compile_schema):
-- OpenAPI 3.0 and 3.1 schemas in their own dialects. Each check writes the Lua value as JSON for
-- the C library, which is counted in its time.
local openapi = require("apigenie.openapi.native")

local M = {
  label = "API Genie (C, FFI)",
  version = openapi._VERSION,
  kind = "schemas",
  versions = { ["3.0"] = true, ["3.1"] = true },
  -- its compiled document is on the C heap, which bench.lua measures apart
  c_heap = true,
}

function M.compile(ctx)
  return assert(openapi.compile_schema(ctx.doc, ctx.version, ctx.pointer, { formats = "assert", usage = "request" }))
end

function M.check(v, instance)
  return (v:validate(instance))
end

return M
