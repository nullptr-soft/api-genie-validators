-- API Genie's C validator through LuaJIT's FFI (apigenie.openapi.native, this repository's
-- packages/c): requests and responses, OpenAPI 3.0, 3.1 and Swagger 2.0, with the API and the
-- answers of apigenie.openapi. Its memory is in C, outside the Lua heap this benchmark counts.
local openapi = require("apigenie.openapi.native")

local M = {
  label = "API Genie (C, FFI)",
  version = openapi._VERSION,
  kind = "requests",
  versions = { ["2.0"] = true, ["3.0"] = true, ["3.1"] = true },
  responses = true,
  -- its compiled document is on the C heap, which bench.lua measures apart
  c_heap = true,
}

function M.compile(ctx)
  local doc, version = openapi.load(ctx.text, "json")
  if not doc then
    error(version)
  end
  return assert(openapi.compile_spec(doc, version))
end

-- name -> list of values, as validate_request takes headers
local function header_map(list)
  local headers = {}
  for _, h in ipairs(list) do
    local key = h[1]:lower()
    local values = headers[key]
    if not values then
      values = {}
      headers[key] = values
    end
    values[#values + 1] = h[2]
  end
  return headers
end

function M.prepare(_, case)
  local r = case.request
  local input = { request = { method = r.method, path = r.path, query = r.query, headers = header_map(r.headers),
    body = r.body } }
  if case.response then
    local res = case.response
    input.response = { status = res.status, headers = header_map(res.headers), body = res.body }
  end
  return input
end

function M.check(spec, input)
  local ok, result = spec:validate_request(input.request)
  if not ok then
    return false
  end
  if input.response then
    return (spec:validate_response(result, input.response))
  end
  return true
end

return M
