-- lua-resty-openapi-validator (api7, the validator of Apache APISIX's oas-validator plugin):
-- requests only, OpenAPI 3.0 and 3.1, JSON documents. Takes the query as ngx.req.get_uri_args()
-- returns it and the headers as ngx.req.get_headers() does; both are decoded here, outside the
-- timed part, as nginx decodes them before a plugin runs.
local validator = require("resty.openapi_validator")

local M = {
  label = "lua-resty-openapi-validator",
  rock = "lua-resty-openapi-validator",
  kind = "requests",
  versions = { ["3.0"] = true, ["3.1"] = true },
  responses = false,
}

-- Its router takes a server URL without a path ("https://api.github.com") for a path prefix, and
-- then routes nothing; such a URL gets the "/" it implies, before the timed compilation.
function M.document(text)
  local cjson = require("cjson.safe")
  local doc = cjson.decode(text)
  local changed = false
  if type(doc) == "table" and type(doc.servers) == "table" then
    for _, server in ipairs(doc.servers) do
      if type(server.url) == "string" and server.url:match("^https?://[^/]+$") then
        server.url = server.url .. "/"
        changed = true
      end
    end
  end
  return changed and cjson.encode(doc) or text
end

function M.compile(ctx)
  return assert(validator.compile(ctx.text))
end

function M.prepare(_, case)
  if case.response then
    return nil, "validates no responses"
  end
  local r = case.request
  local headers = {}
  for _, h in ipairs(r.headers) do
    local key = h[1]:lower()
    local old = headers[key]
    if old == nil then
      headers[key] = h[2]
    elseif type(old) == "table" then
      old[#old + 1] = h[2]
    else
      headers[key] = { old, h[2] }
    end
  end
  return { method = r.method, path = r.path, query = ngx.decode_args(r.query or "", 0), headers = headers,
    body = r.body, content_type = headers["content-type"] }
end

function M.check(v, input)
  return (v:validate_request(input))
end

return M
