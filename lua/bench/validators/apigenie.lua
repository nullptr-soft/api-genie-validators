-- API Genie for Lua (apigenie.openapi, this repository's packages/lua): requests and responses,
-- OpenAPI 3.0, 3.1 and Swagger 2.0. Compiled as the Kong plugin compiles a document, with
-- `share_results` (ADR-289): the benchmark only reads the results.
local openapi = require("apigenie.openapi")

local M = {
  label = "API Genie (Lua)",
  version = openapi._VERSION,
  kind = "requests",
  versions = { ["2.0"] = true, ["3.0"] = true, ["3.1"] = true },
  responses = true,
}

function M.compile(ctx)
  local doc, version = openapi.load(ctx.text, "json")
  if not doc then
    error(version)
  end
  return assert(openapi.compile_spec(doc, version, { share_results = true }))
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
