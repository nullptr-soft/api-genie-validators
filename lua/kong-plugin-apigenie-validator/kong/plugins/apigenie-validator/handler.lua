-- apigenie-validator: validates requests, and optionally the upstream's responses, against an
-- OpenAPI 3.x or Swagger 2.0 document with the api-genie-openapi library (ADR-286), or with its C
-- port api-genie-openapi-native when `engine` is "native" (ADR-294).
--
-- access         validates the request; in "enforce" mode an invalid one is answered with the
--                status the library gives (400, 404, 405, 415, 422) and never reaches the
--                upstream. With validate_response, turns on buffered proxying.
-- header_filter  validates the buffered response; in "enforce" mode an invalid one becomes a
--                502 whose body body_filter writes.

local cjson = require("cjson.safe")

local Handler = {
  PRIORITY = 845,
  VERSION = "0.1.0",
}

-- The compiled document of each configuration. Kong makes a new configuration table when the
-- plugin's configuration changes, so the old one and its spec are collected with it.
local compiled = setmetatable({}, { __mode = "k" })

-- The libraries of the engines, loaded on first use: the native one only where it is installed.
local MODULES = { lua = "apigenie.openapi", native = "apigenie.openapi.native" }
local engines = {}

local function engine_of(name)
  local lib = engines[name]
  if lib == nil then
    local ok, loaded = pcall(require, MODULES[name] or MODULES.lua)
    lib = ok and loaded or false
    if not ok then
      kong.log.err("the ", name, " engine can't be loaded: ", loaded)
    end
    engines[name] = lib
  end
  return lib
end

local function spec_of(conf)
  local entry = compiled[conf]
  if entry == nil then
    local engine = conf.engine or "lua"
    local openapi = engine_of(engine)
    local doc, version, spec, err
    if openapi then
      doc, version = openapi.load(conf.spec)
    else
      version = ("the %s engine isn't installed"):format(engine)
    end
    if doc then
      spec, err = openapi.compile_spec(doc, version, {
        formats = conf.formats,
        reject_unknown_query = conf.reject_unknown_query,
        strict_base_path = conf.strict_base_path,
        all_errors = conf.all_errors,
        lazy = conf.lazy_compile,
        -- the plugin only reads results, so valid requests and responses share theirs (ADR-289)
        share_results = true,
      })
    else
      err = version
    end
    entry = { spec = spec, error = err, reported = 0 }
    compiled[conf] = entry
  end
  return entry.spec, entry.error, entry
end

-- With lazy_compile, a schema that can't be compiled is found on its first use, and its values
-- pass unchecked: logged once. The schema's check refuses such a document, so it only happens
-- where the control plane didn't have the library.
local function report_problems(entry)
  local problems = entry.spec.problems
  for i = entry.reported + 1, #problems do
    kong.log.err("a schema of the API description can't be used, its values aren't checked: ", problems[i])
  end
  entry.reported = #problems
end

local function public_errors(errors)
  local list = {}
  for i, e in ipairs(errors) do
    list[i] = { location = e.location, code = e.code, message = e.message }
  end
  return setmetatable(list, cjson.array_mt)
end

local function summary(errors)
  local parts = {}
  for i, e in ipairs(errors) do
    if i > 5 then
      parts[#parts + 1] = "..."
      break
    end
    parts[#parts + 1] = e.location .. ": " .. e.message
  end
  return table.concat(parts, "; ")
end

-- The upstream's response headers as the library looks them up: a function from a name to the
-- list of its values. With buffered proxying, Kong's table of them only answers lookups by name
-- (pairs finds nothing), so it can't be passed as it is.
local function service_headers()
  local headers = kong.service.response.get_headers(1000)
  return function(name)
    local v = headers[name]
    if v == nil then
      return nil
    end
    if type(v) ~= "table" then
      return { tostring(v) }
    end
    local list = {}
    for i, item in ipairs(v) do
      list[i] = tostring(item)
    end
    return list
  end
end

-- The request body, or nil and why it can't be read. Nginx writes a body larger than
-- client_body_buffer_size to a temporary file, which kong.request.get_raw_body only reads from
-- Kong 3.8 on (with its argument); the file is read here, so every Kong 3.x reads it the same way.
local function request_body(max_size)
  local body, err = kong.request.get_raw_body()
  if body then
    return body
  end
  local path = ngx.req.get_body_file()
  if not path then
    return nil, err
  end
  local file, open_err = io.open(path, "rb")
  if not file then
    return nil, open_err
  end
  local size = file:seek("end")
  if not size or size > max_size then
    file:close()
    return nil, ("the body has %s bytes, more than max_body_size (%d)"):format(tostring(size), max_size)
  end
  file:seek("set")
  body = file:read("*a")
  file:close()
  return body or ""
end

local MESSAGES = {
  [400] = "The request can't be read",
  [404] = "The API has no such path",
  [405] = "The API's path doesn't take this method",
  [413] = "The request body is too large to validate",
  [415] = "The API doesn't take this content type",
  [422] = "The request doesn't match the API description",
}

local function reject(conf, status, errors, headers)
  local body = { message = MESSAGES[status] or "The request doesn't match the API description" }
  if conf.include_errors and errors then
    body.errors = public_errors(errors)
  end
  return kong.response.exit(status, body, headers)
end

-- The configuration couldn't be compiled: the schema's check refuses that, so it only happens
-- where the control plane didn't have the library.
local function unusable(conf, err)
  kong.log.err("the API description can't be used: ", err)
  if conf.mode == "enforce" then
    return kong.response.exit(500, { message = "An unexpected error occurred" })
  end
end

function Handler:access(conf)
  local spec, err, entry = spec_of(conf)
  if not spec then
    return unusable(conf, err)
  end
  local state = kong.ctx.plugin
  local method = kong.request.get_method()
  local request = { method = method, path = kong.request.get_path() }
  state.request = request

  if conf.validate_request then
    request.query = kong.request.get_raw_query()
    request.headers = kong.request.get_headers(1000)
    local body, body_err = request_body(conf.max_body_size)
    if body == nil then
      kong.log.warn("the request body isn't validated: ", body_err)
      if conf.mode == "enforce" then
        return reject(conf, 413, nil)
      end
    end
    request.body = body
    local ok, result = spec:validate_request(request)
    report_problems(entry)
    state.operation = result.operation
    if not ok then
      local unknown = result.status == 404 or result.status == 405
      if unknown and conf.unknown_operations == "allow" then
        return
      end
      kong.log.info(method, " ", request.path, ": ", summary(result.errors))
      if conf.mode == "enforce" then
        local headers
        if result.status == 405 and result.allowed then
          headers = { Allow = table.concat(result.allowed, ", ") }
        end
        return reject(conf, result.status, result.errors, headers)
      end
    end
  else
    state.operation = spec:find_operation(method, request.path)
  end

  if conf.validate_response and state.operation then
    state.check_response = true
    kong.service.request.enable_buffering()
  end
end

function Handler:header_filter(conf)
  local state = kong.ctx.plugin
  if not state.check_response or kong.response.get_source() ~= "service" then
    return
  end
  -- buffering is turned off for upgraded connections (WebSocket)
  local ok, body = pcall(kong.service.response.get_raw_body)
  if not ok then
    kong.log.notice("the response isn't validated: ", body)
    return
  end
  local spec, _, entry = spec_of(conf)
  local valid, result = spec:validate_response({ operation = state.operation, method = state.request.method }, {
    status = kong.service.response.get_status(),
    headers = service_headers(),
    body = body,
  })
  report_problems(entry)
  for _, w in ipairs(result.warnings) do
    kong.log.notice("response: ", w.location, ": ", w.message)
  end
  if valid then
    return
  end
  local request = state.request
  kong.log.warn("the response to ", request.method, " ", request.path, " doesn't match the API description: ",
    summary(result.errors))
  if conf.mode ~= "enforce" then
    return
  end
  local payload = { message = "The upstream's response doesn't match the API description" }
  if conf.include_errors then
    payload.errors = public_errors(result.errors)
  end
  payload = cjson.encode(payload)
  state.replacement = payload
  kong.response.set_status(502)
  kong.response.clear_header("Content-Encoding")
  kong.response.clear_header("ETag")
  kong.response.clear_header("Last-Modified")
  kong.response.set_header("Content-Type", "application/json; charset=utf-8")
  kong.response.set_header("Content-Length", #payload)
end

function Handler:body_filter(conf)
  local replacement = kong.ctx.plugin.replacement
  if replacement then
    kong.response.set_raw_body(replacement)
  end
end

return Handler
