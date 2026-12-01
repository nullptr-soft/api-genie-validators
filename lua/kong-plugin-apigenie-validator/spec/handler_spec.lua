-- The plugin's phases against a stand-in for Kong's PDK: what each phase reads, and what it
-- answers or changes.

local cjson = require("cjson.safe")

package.preload["kong.db.schema.typedefs"] = function()
  return { no_consumer = { type = "foreign", eq = ngx and ngx.null }, protocols_http = { type = "set" } }
end

-- The upstream's headers as Kong gives them with buffered proxying: a table that answers lookups
-- by name, whatever their case, and has nothing for pairs to find.
local function buffered_headers(headers)
  return setmetatable({}, { __index = function(_, name)
    for n, v in pairs(headers or {}) do
      if n:lower() == name:lower():gsub("_", "-") then
        return v
      end
    end
  end })
end

local real_ngx = rawget(_G, "ngx")

-- A request to the plugin, and what the plugin did with it. A body in `req.body_file` is one
-- Nginx wrote to a temporary file, which kong.request.get_raw_body doesn't read.
local function fake_kong(req, upstream)
  local exchange = { logs = {}, response_headers = {}, cleared = {} }
  local function log(level)
    return function(...)
      exchange.logs[#exchange.logs + 1] = level .. ": " .. table.concat({ ... })
    end
  end
  local ctx = {}
  _G.kong = {
    ctx = { plugin = ctx },
    log = { err = log("err"), warn = log("warn"), notice = log("notice"), info = log("info") },
    request = {
      get_method = function()
        return req.method
      end,
      get_path = function()
        return req.path
      end,
      get_raw_query = function()
        return req.query or ""
      end,
      get_headers = function()
        return req.headers or {}
      end,
      get_raw_body = function()
        if req.body_file then
          return nil, "request body did not fit into client body buffer"
        end
        return req.body or ""
      end,
    },
    service = {
      request = {
        enable_buffering = function()
          exchange.buffered = true
        end,
      },
      response = {
        get_raw_body = function()
          if not exchange.buffered then
            error("service body is only available with buffered proxying")
          end
          return upstream.body or ""
        end,
        get_status = function()
          return upstream.status
        end,
        get_headers = function()
          return buffered_headers(upstream.headers)
        end,
      },
    },
    response = {
      exit = function(status, body, headers)
        exchange.exit = { status = status, body = body, headers = headers }
      end,
      get_source = function()
        return exchange.exit and "exit" or "service"
      end,
      set_status = function(status)
        exchange.status = status
      end,
      set_header = function(name, value)
        exchange.response_headers[name] = value
      end,
      clear_header = function(name)
        exchange.cleared[#exchange.cleared + 1] = name
      end,
      set_raw_body = function(body)
        exchange.body = body
      end,
    },
  }
  _G.ngx = setmetatable({ req = { get_body_file = function()
    return req.body_file
  end } }, { __index = real_ngx })
  return exchange
end

local SPEC = [[
openapi: 3.1.0
servers:
  - url: https://api.example.com/v1
paths:
  /pets/{id}:
    parameters:
      - { name: id, in: path, required: true, schema: { type: integer } }
    get:
      responses:
        '200':
          description: A pet.
          content:
            application/json:
              schema: { type: object, required: [name], properties: { name: { type: string } } }
    put:
      requestBody:
        required: true
        content:
          application/json:
            schema: { type: object, required: [name], properties: { name: { type: string } } }
      responses:
        '204': { description: Saved. }
]]

local function config(overrides)
  local conf = { spec = SPEC, validate_request = true, validate_response = false, mode = "enforce",
    unknown_operations = "reject", reject_unknown_query = false, strict_base_path = false, formats = "assert",
    all_errors = false, lazy_compile = false, include_errors = true, max_body_size = 8388608, engine = "lua" }
  for k, v in pairs(overrides or {}) do
    conf[k] = v
  end
  return conf
end

local function run(conf, req, upstream)
  local handler = require("kong.plugins.apigenie-validator.handler")
  local exchange = fake_kong(req, upstream or { status = 200 })
  handler:access(conf)
  if not exchange.exit then
    handler:header_filter(conf)
    handler:body_filter(conf)
  end
  return exchange
end

-- The requests and responses are checked with each engine installed: the C one where
-- apigenie.openapi.native loads (packages/c on LUA_PATH, its library on LUA_CPATH).
local ENGINES = { "lua" }
if pcall(require, "apigenie.openapi.native") then
  ENGINES[2] = "native"
end

for _, engine in ipairs(ENGINES) do
  local function with_engine(overrides)
    local conf = config(overrides)
    conf.engine = engine
    return conf
  end

  describe("apigenie-validator requests, " .. engine .. " engine", function()
    it("lets a valid request through", function()
      local exchange = run(with_engine(), { method = "GET", path = "/v1/pets/1" })
      assert.is_nil(exchange.exit)
      assert.is_nil(exchange.buffered)
    end)

    it("answers an invalid request with the library's status and errors", function()
      local exchange = run(with_engine(), { method = "GET", path = "/v1/pets/x" })
      assert.are.equal(422, exchange.exit.status)
      assert.are.equal("path.id", exchange.exit.body.errors[1].location)
      assert.are.equal("type", exchange.exit.body.errors[1].code)
      exchange = run(with_engine(), { method = "PUT", path = "/v1/pets/1",
        headers = { ["content-type"] = "application/json" }, body = "{" })
      assert.are.equal(400, exchange.exit.status)
      exchange = run(with_engine(), { method = "PUT", path = "/v1/pets/1",
        headers = { ["content-type"] = "text/plain" }, body = "Rex" })
      assert.are.equal(415, exchange.exit.status)
    end)

    it("names the allowed methods of a 405", function()
      local exchange = run(with_engine(), { method = "DELETE", path = "/v1/pets/1" })
      assert.are.equal(405, exchange.exit.status)
      assert.are.equal("GET, PUT", exchange.exit.headers.Allow)
    end)

    it("lets unknown operations through when told to", function()
      local exchange = run(with_engine({ unknown_operations = "allow" }), { method = "GET", path = "/v1/cats" })
      assert.is_nil(exchange.exit)
      exchange = run(with_engine(), { method = "GET", path = "/v1/cats" })
      assert.are.equal(404, exchange.exit.status)
    end)

    it("only logs in report mode, and keeps the errors out of the body when told to", function()
      local exchange = run(with_engine({ mode = "report" }), { method = "GET", path = "/v1/pets/x" })
      assert.is_nil(exchange.exit)
      assert.truthy(exchange.logs[1]:find("path.id", 1, true))
      exchange = run(with_engine({ include_errors = false }), { method = "GET", path = "/v1/pets/x" })
      assert.is_nil(exchange.exit.body.errors)
    end)

    it("reads a body Nginx wrote to a file, up to max_body_size", function()
      local path = os.tmpname()
      local file = assert(io.open(path, "wb"))
      file:write('{"name":1}')
      file:close()
      local req = { method = "PUT", path = "/v1/pets/1", headers = { ["content-type"] = "application/json" },
        body_file = path }
      local exchange = run(with_engine(), req)
      assert.are.equal(422, exchange.exit.status)
      assert.are.equal("body/name", exchange.exit.body.errors[1].location)
      exchange = run(with_engine({ max_body_size = 9 }), req)
      assert.are.equal(413, exchange.exit.status)
      exchange = run(with_engine({ max_body_size = 9, mode = "report" }), req)
      assert.is_nil(exchange.exit)
      os.remove(path)
      exchange = run(with_engine(), req)
      assert.are.equal(413, exchange.exit.status)
    end)
  end)

  describe("apigenie-validator responses, " .. engine .. " engine", function()
    local conf = with_engine({ validate_response = true })

    it("buffers and accepts a valid response", function()
      local exchange = run(conf, { method = "GET", path = "/v1/pets/1" },
        { status = 200, headers = { ["Content-Type"] = "application/json" }, body = '{"name":"Rex"}' })
      assert.is_true(exchange.buffered)
      assert.is_nil(exchange.status)
      assert.is_nil(exchange.body)
    end)

    it("turns an invalid response into a 502", function()
      local exchange = run(conf, { method = "GET", path = "/v1/pets/1" },
        { status = 200, headers = { ["Content-Type"] = "application/json" }, body = '{"name":1}' })
      assert.are.equal(502, exchange.status)
      local body = cjson.decode(exchange.body)
      assert.are.equal("response.body/name", body.errors[1].location)
      assert.are.equal(tostring(#exchange.body), tostring(exchange.response_headers["Content-Length"]))
      assert.are.same({ "Content-Encoding", "ETag", "Last-Modified" }, exchange.cleared)
    end)

    it("only logs an invalid response in report mode", function()
      local exchange = run(with_engine({ validate_response = true, mode = "report" }), { method = "GET", path = "/v1/pets/1" },
        { status = 201 })
      assert.is_nil(exchange.status)
      assert.truthy(exchange.logs[#exchange.logs]:find("unknown", 1, true) or exchange.logs[#exchange.logs]:find("201", 1, true))
    end)

    it("validates responses without validating requests", function()
      local exchange = run(with_engine({ validate_request = false, validate_response = true }), { method = "GET", path = "/v1/pets/x" },
        { status = 200, headers = { ["Content-Type"] = "application/json" }, body = "{}" })
      assert.is_nil(exchange.exit)
      assert.are.equal(502, exchange.status)
    end)
  end)
end

describe("apigenie-validator with lazy_compile", function()
  local json = { ["content-type"] = "application/json" }

  it("gives the answers it gives without", function()
    local conf = config({ lazy_compile = true, validate_response = true })
    assert.is_nil(run(conf, { method = "GET", path = "/v1/pets/1" },
      { status = 200, headers = json, body = '{"name":"Rex"}' }).exit)
    assert.are.equal(422, run(conf, { method = "GET", path = "/v1/pets/x" }).exit.status)
    local exchange = run(conf, { method = "PUT", path = "/v1/pets/1", headers = json, body = '{"name":1}' })
    assert.are.equal(422, exchange.exit.status)
    assert.are.equal("body/name", exchange.exit.body.errors[1].location)
    exchange = run(conf, { method = "GET", path = "/v1/pets/1" }, { status = 200, headers = json, body = '{"name":1}' })
    assert.are.equal(502, exchange.status)
  end)

  it("logs a schema it can't use once, and lets its values through", function()
    local conf = config({ lazy_compile = true, spec = [[
openapi: 3.1.0
paths:
  /broken:
    post:
      requestBody:
        content:
          application/json:
            schema: { $ref: '#/components/schemas/Missing' }
]] })
    local request = { method = "POST", path = "/broken", headers = json, body = "{}" }
    local exchange = run(conf, request)
    assert.is_nil(exchange.exit)
    assert.are.equal(1, #exchange.logs)
    assert.truthy(exchange.logs[1]:find("err: a schema of the API description can't be used", 1, true))
    assert.truthy(exchange.logs[1]:find("Missing", 1, true))
    exchange = run(conf, request)
    assert.is_nil(exchange.exit)
    assert.are.same({}, exchange.logs)
  end)
end)

describe("apigenie-validator configuration", function()
  it("refuses a document the library can't use", function()
    local schema = require("kong.plugins.apigenie-validator.schema")
    local spec_field
    for _, f in ipairs(schema.fields) do
      if f.config then
        for _, g in ipairs(f.config.fields) do
          if g.spec then
            spec_field = g.spec
          end
        end
      end
    end
    assert.is_true(spec_field.custom_validator(SPEC))
    local ok, err = spec_field.custom_validator("openapi: 3.1.0\npaths:\n  /a:\n    get:\n      parameters:\n        - $ref: '#/nope'\n")
    assert.is_nil(ok)
    assert.truthy(err:find("nope", 1, true))
    ok, err = spec_field.custom_validator("swagger: '1.2'")
    assert.is_nil(ok)
    assert.truthy(err)
  end)

  it("compiles the document with the native engine too when it is chosen", function()
    local schema = require("kong.plugins.apigenie-validator.schema")
    local check = schema.fields[3].config.entity_checks[1].custom_entity_check
    assert.are.same({ "spec", "engine" }, check.field_sources)
    assert.is_true(check.fn({ spec = "swagger: '1.2'", engine = "lua" }))
    assert.is_true(check.fn({ spec = SPEC, engine = "native" }))
    if ENGINES[2] then
      local ok, err = check.fn({ spec = "swagger: '1.2'", engine = "native" })
      assert.is_nil(ok)
      assert.truthy(err)
    end
  end)

  it("answers 500 when the chosen engine can't be loaded", function()
    package.loaded["apigenie.openapi.native"] = nil
    local saved = package.preload["apigenie.openapi.native"]
    package.preload["apigenie.openapi.native"] = function()
      error("not installed")
    end
    package.loaded["kong.plugins.apigenie-validator.handler"] = nil
    local exchange = run(config({ engine = "native" }), { method = "GET", path = "/v1/pets/1" })
    package.preload["apigenie.openapi.native"] = saved
    package.loaded["kong.plugins.apigenie-validator.handler"] = nil
    assert.are.equal(500, exchange.exit.status)
    assert.truthy(exchange.logs[1]:find("native engine", 1, true))
  end)
end)
