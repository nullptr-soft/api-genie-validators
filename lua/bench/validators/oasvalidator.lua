-- lua-oasvalidator (a Lua binding of the C++ library cpp-oasvalidator, with a Kong plugin):
-- requests only, OpenAPI 3.x, JSON documents read from a file. Takes the path with its query
-- string and the headers as a table of names and values. It routes the document's paths without
-- the servers' path, so the workload's base path is taken off here.
local oasvalidator = require("oasvalidator")

local M = {
  label = "lua-oasvalidator",
  rock = "oasvalidator",
  kind = "requests",
  versions = { ["3.0"] = true, ["3.1"] = true },
  responses = false,
}

function M.compile(ctx)
  return oasvalidator.GetValidators(ctx.path)
end

function M.prepare(_, case, workload)
  if case.response then
    return nil, "validates no responses"
  end
  local r = case.request
  local headers = {}
  for _, h in ipairs(r.headers) do
    headers[h[1]] = h[2]
  end
  local path = r.path
  local base = workload.base_path or ""
  if base ~= "" and path:sub(1, #base) == base then
    path = path:sub(#base + 1)
  end
  if r.query and r.query ~= "" then
    path = path .. "?" .. r.query
  end
  return { method = r.method, path = path, body = r.body, headers = headers }
end

function M.check(v, input)
  return v:ValidateRequest(input.method, input.path, input.body, input.headers) == 0
end

return M
