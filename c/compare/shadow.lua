-- Runs the C validator in the shadow of the Lua library: every spec the Lua library compiles is
-- compiled by apigenie.openapi.native too, and every request and response it validates is
-- validated by both and compared (as differential.lua compares them). The Lua library's answers
-- are returned unchanged, so a Lua test suite runs as before and every check it makes compares
-- the two libraries on its own documents and messages.
--
--   LUA_CPATH=<dir of the native library>/?.so luajit -e 'package.path="packages/c/compare/?.lua;"..package.path' \
--     -lshadow packages/lua/tools/run-specs.lua packages/lua/api-genie-openapi/spec/request_spec.lua
--
-- At exit it prints how many compilations, requests and responses were compared and every
-- disagreement, and exits 1 when there was one.

local here = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]*$") or "."
package.path = here .. "/../../lua/api-genie-openapi/src/?.lua;" .. here .. "/../lua/?.lua;" .. package.path

local spec_mod = require("apigenie.openapi.spec")
local native = require("apigenie.openapi.native")

local stats = { specs = 0, requests = 0, responses = 0 }
local disagreements = {}

local function lines(list)
  local out = {}
  for i, e in ipairs(list or {}) do
    local message = e.code == "malformed-json" and "(message)" or e.message
    -- a NUL byte is "\0" in the C library's messages, which are C strings
    out[i] = (tostring(e.where) .. " | " .. tostring(e.location) .. " | " .. tostring(e.code) .. " | "
      .. tostring(message)):gsub("%z", "\\0")
  end
  table.sort(out)
  return table.concat(out, "\n      ")
end

local function summary(ok, r)
  return table.concat({
    "valid=" .. tostring(ok), "status=" .. tostring(r.status),
    "operation=" .. tostring(r.operation and r.operation.pointer),
    "allowed=" .. (r.allowed and table.concat(r.allowed, ",") or "nil"), "response=" .. tostring(r.response),
    "errors:\n      " .. lines(r.errors), "warnings:\n      " .. lines(r.warnings),
  }, "\n    ")
end

local function differ(what, a, b)
  disagreements[#disagreements + 1] = what .. "\n  lua:\n    " .. a .. "\n  native:\n    " .. b
end

local function where()
  local info = debug.getinfo(4, "Sl")
  return info and (info.short_src .. ":" .. tostring(info.currentline)) or "?"
end

-- the native operation of a Lua one
local function native_op(nspec, op)
  if not op then
    return nil
  end
  for _, o in ipairs(nspec.operations) do
    if o.pointer == op.pointer then
      return o
    end
  end
end

-- what a request or response table holds, copied: the Lua library may change a header table
local function copy(t, seen)
  if type(t) ~= "table" then
    return t
  end
  seen = seen or {}
  if seen[t] then
    return seen[t]
  end
  local out = {}
  seen[t] = out
  for k, v in pairs(t) do
    out[k] = copy(v, seen)
  end
  return setmetatable(out, getmetatable(t))
end

local original_new = spec_mod.new
spec_mod.new = function(doc, version, options)
  local lspec, lerr = original_new(doc, version, options)
  if options and (options.custom_formats or options.lazy) then
    return lspec, lerr
  end
  local nspec, nerr = native.compile_spec(doc, version, options)
  stats.specs = stats.specs + 1
  if (lspec == nil) ~= (nspec == nil) or (lspec == nil and lerr ~= nerr) then
    differ("compile at " .. where(), tostring(lspec ~= nil) .. " " .. tostring(lerr),
      tostring(nspec ~= nil) .. " " .. tostring(nerr))
  end
  if not (lspec and nspec) then
    return lspec, lerr
  end
  local validate_request, validate_response = lspec.validate_request, lspec.validate_response
  lspec.validate_request = function(self, req)
    local mine = copy(req)
    local lok, lres = validate_request(self, req)
    local nok, nres = nspec:validate_request(mine)
    stats.requests = stats.requests + 1
    local a, b = summary(lok, lres), summary(nok, nres)
    if a ~= b then
      differ("request at " .. where(), a, b)
    end
    return lok, lres
  end
  lspec.validate_response = function(self, request, res)
    local mine_req = copy(request)
    mine_req.operation = native_op(nspec, request.operation)
    if request.operation and not mine_req.operation then
      mine_req.operation = nil
    end
    local mine = copy(res)
    local lok, lres = validate_response(self, request, res)
    local nok, nres = nspec:validate_response(mine_req, mine)
    stats.responses = stats.responses + 1
    local a, b = summary(lok, lres), summary(nok, nres)
    if a ~= b then
      differ("response at " .. where(), a, b)
    end
    return lok, lres
  end
  return lspec, lerr
end

-- report at exit
local exit = os.exit
os.exit = function(code, ...)
  print(string.format("shadow: %d specs, %d requests and %d responses compared, %d disagreements", stats.specs,
    stats.requests, stats.responses, #disagreements))
  for _, d in ipairs(disagreements) do
    print("DIFFERENT " .. d)
  end
  if #disagreements > 0 and (code == nil or code == 0 or code == true) then
    code = 1
  end
  return exit(code, ...)
end
