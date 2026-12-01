local loader = require("apigenie.openapi.loader")
local spec_mod = require("apigenie.openapi.spec")
local media = require("apigenie.openapi.media")
local router = require("apigenie.openapi.router")
local params = require("apigenie.openapi.params")

local function load(text, options)
  local doc, version = assert(loader.load(text))
  return assert(spec_mod.new(doc, version, options))
end

local function errors_of(result)
  local out = {}
  for i, e in ipairs(result.errors) do
    out[i] = e.location .. " " .. e.code
  end
  return out
end

local PETS = [[
openapi: 3.0.3
servers:
  - url: https://api.example.com/v1
paths:
  /pets:
    get:
      parameters:
        - { name: limit, in: query, required: true, schema: { type: integer, maximum: 10 } }
        - { name: tags, in: query, schema: { type: array, items: { type: string } }, explode: false }
        - { name: ids, in: query, schema: { type: array, items: { type: integer } } }
        - { name: filter, in: query, style: deepObject, schema: { type: object, properties: { age: { type: integer } } } }
        - { name: X-Request-Id, in: header, schema: { type: string, format: uuid } }
        - { name: session, in: cookie, schema: { type: integer } }
    post:
      requestBody:
        required: true
        content:
          application/json:
            schema: { $ref: '#/components/schemas/Pet' }
          application/x-www-form-urlencoded:
            schema: { $ref: '#/components/schemas/Pet' }
          multipart/form-data:
            schema: { $ref: '#/components/schemas/Pet' }
  /pets/{id}:
    parameters:
      - { name: id, in: path, required: true, schema: { type: integer } }
    get: {}
  /pets/mine:
    get: {}
  /reports/{year}-{month}.json:
    get:
      parameters:
        - { name: year, in: path, required: true, schema: { type: integer } }
        - { name: month, in: path, required: true, schema: { type: integer, maximum: 12 } }
  /items/{coords}:
    get:
      parameters:
        - { name: coords, in: path, required: true, style: matrix, explode: true, schema: { type: object, properties: { x: { type: integer } } } }
components:
  schemas:
    Pet:
      type: object
      required: [name]
      properties:
        id: { type: integer, readOnly: true }
        name: { type: string }
        age: { type: integer }
]]

describe("requests", function()
  local spec = load(PETS)

  it("accepts a valid request below a server's path or below none", function()
    local ok = spec:validate_request({ method = "GET", path = "/v1/pets", query = "limit=3&tags=a,b&ids=1&ids=2" })
    assert.is_true(ok)
    ok = spec:validate_request({ method = "get", path = "/pets?limit=3" })
    assert.is_true(ok)
  end)

  it("reports parameters by location", function()
    local ok, result = spec:validate_request({ method = "GET", path = "/pets",
      query = "ids=1&ids=x&filter[age]=old",
      headers = { ["X-Request-Id"] = "nope", Cookie = "a=1; session=abc" } })
    assert.is_false(ok)
    assert.are.equal(422, result.status)
    assert.are.same({ "query.limit required", "query.ids/1 type", "query.filter/age type",
      "header.X-Request-Id format", "cookie.session type" }, errors_of(result))
  end)

  it("reads headers whatever the case of their names and however they are given", function()
    local id = "9b2c1f8e-0c4d-4f6a-8d3e-2a1b0c9d8e7f"
    local function check_headers(headers)
      local ok, result = spec:validate_request({ method = "GET", path = "/pets", query = "limit=1", headers = headers })
      return ok, ok or errors_of(result)
    end
    -- lower case, as nginx and Kong give them: read where they are
    assert.is_true((check_headers({ ["x-request-id"] = "  " .. id .. "\t", cookie = "session=1" })))
    assert.are.same({ false, { "header.X-Request-Id format", "cookie.session type" } },
      { check_headers({ ["x-request-id"] = "nope", cookie = "session=abc" }) })
    -- a header given twice is one comma-separated value
    assert.are.same({ false, { "header.X-Request-Id format" } }, { check_headers({ ["x-request-id"] = { id, id } }) })
    -- a table that only answers lookups by name
    local lookup_only = setmetatable({}, { __index = function(_, name)
      return name == "x-request-id" and "nope" or nil
    end })
    assert.are.same({ false, { "header.X-Request-Id format" } }, { check_headers(lookup_only) })
    -- names in any case, and a function
    assert.is_true((check_headers({ ["X-REQUEST-ID"] = id, Cookie = "session=1" })))
    assert.are.same({ false, { "header.X-Request-Id format" } }, { check_headers(function(name)
      return name:lower() == "x-request-id" and { "nope" } or nil
    end) })
  end)

  it("reads the first value of a query parameter given twice, unless it's an exploded array", function()
    assert.is_true((spec:validate_request({ method = "GET", path = "/pets", query = "limit=3&limit=30" })))
    local _, result = spec:validate_request({ method = "GET", path = "/pets", query = "limit=30&limit=3&ids=1&ids=x" })
    assert.are.same({ "query.limit maximum", "query.ids/1 type" }, errors_of(result))
  end)

  it("keeps nothing of a request for the next one", function()
    local strict = load(PETS, { reject_unknown_query = true })
    local function get(query, headers)
      local ok, result = strict:validate_request({ method = "GET", path = "/pets", query = query, headers = headers })
      return ok or errors_of(result)
    end
    assert.are.same({ "query.a unknown-parameter", "query.b unknown-parameter", "query.c unknown-parameter" },
      get("limit=1&a=1&b=2&c=3"))
    -- a shorter query after a longer one, and none after that
    assert.is_true(get("limit=1"))
    assert.are.same({ "query.limit required" }, get(""))
    assert.are.same({ "query.limit required", "query.z unknown-parameter" }, get("z=1"))
    -- the headers of one request, then none, then a function, then a table again
    assert.are.same({ "header.X-Request-Id format" }, get("limit=1", { ["x-request-id"] = "nope" }))
    assert.is_true(get("limit=1"))
    assert.are.same({ "cookie.session type" }, get("limit=1", function(name)
      return name == "cookie" and { "session=abc" } or nil
    end))
    assert.is_true(get("limit=1", { Cookie = "session=1" }))
    assert.are.same({ "cookie.session type" }, get("limit=1", { cookie = "session=abc" }))
    -- an invalid body, then the same request valid
    local function post(body)
      local ok, result = strict:validate_request({ method = "POST", path = "/pets",
        headers = { ["content-type"] = "application/json" }, body = body })
      return ok or errors_of(result)
    end
    assert.are.same({ "body/name type" }, post('{"name":1}'))
    assert.is_true(post('{"name":"Rex"}'))
    assert.are.same({ "body/name type" }, post('{"name":1}'))
  end)

  it("gives every request a result of its own", function()
    local ok, first = spec:validate_request({ method = "GET", path = "/v1/pets/1" })
    local _, second = spec:validate_request({ method = "GET", path = "/v1/pets/1" })
    assert.is_true(ok)
    assert.is_false(first == second)
    assert.is_false(first.errors == second.errors)
    first.note = "the caller's"
    table.insert(first.errors, { code = "mine" })
    assert.are.same({}, second.errors)
    assert.are.same({}, select(2, spec:validate_request({ method = "GET", path = "/v1/pets/1" })).errors)
  end)

  it("with share_results gives the valid requests of an operation one result, which can't be changed", function()
    local sharing = load(PETS, { share_results = true })
    local function get(path)
      return sharing:validate_request({ method = "GET", path = path })
    end
    local ok, first = get("/v1/pets/1")
    local _, second = get("/pets/2")
    assert.is_true(ok)
    assert.are.equal(first, second)
    assert.are.equal("/pets/{id}", first.operation.path)
    assert.are.same({}, first.errors)
    assert.is_nil(first.status)
    local written, why = pcall(function()
      first.status = 200
    end)
    assert.is_false(written)
    assert.truthy(why:find("shared by every caller", 1, true))
    assert.is_false((pcall(function()
      first.errors[1] = { code = "mine" }
    end)))
    -- another operation has its own, and so has every request with errors
    assert.is_false(first == select(2, get("/v1/pets/mine")))
    local _, bad = get("/v1/pets/x")
    local _, worse = get("/v1/pets/y")
    assert.is_false(bad == worse)
    assert.are.equal("/pets/{id}", bad.operation.path)
    bad.note = "the caller's"
    get("/v1/pets/1")
    get("/v1/pets/z")
    assert.are.same({ "path.id type" }, errors_of(bad))
    assert.are.same({ "path.id type" }, errors_of(worse))
    -- what an assignment can't refuse doesn't reach the next request
    table.insert(first.errors, { code = "mine" })
    local again, third = get("/v1/pets/3")
    assert.is_true(again)
    assert.are.same({}, third.errors)
    assert.is_false(first == third)
    assert.are.equal(third, select(2, get("/v1/pets/4")))
  end)

  it("validates a request inside the validation of another", function()
    local nested
    nested = load([[
openapi: 3.0.3
paths:
  /outer:
    get:
      parameters:
        - { name: q, in: query, schema: { type: string, format: inner-n } }
        - { name: after, in: query, required: true, schema: { type: integer } }
        - { name: X-After, in: header, required: true, schema: { type: integer } }
  /inner:
    get:
      parameters:
        - { name: n, in: query, required: true, schema: { type: integer } }
        - { name: X-Inner, in: header, required: true, schema: { type: integer } }
]], { custom_formats = { ["inner-n"] = { type = "string", check = function(text)
      return (nested:validate_request({ method = "GET", path = "/inner", query = "n=" .. text .. "&more=1&still=2",
        headers = { ["x-inner"] = "1" } }))
    end } } })
    local function outer(query, headers)
      local ok, result = nested:validate_request({ method = "GET", path = "/outer", query = query, headers = headers })
      return ok or errors_of(result)
    end
    -- the outer request reads its own query and headers after the inner one read its own
    assert.is_true(outer("q=5&after=7", { ["x-after"] = "3" }))
    assert.are.same({ "query.q format" }, outer("q=x&after=7", { ["x-after"] = "3" }))
    assert.are.same({ "query.after type", "header.X-After type" }, outer("q=5&after=x", { ["x-after"] = "y" }))
    assert.are.same({ "query.after required", "header.X-After required" }, outer("q=5", {}))
  end)

  it("reads a path's parameters after a request validated inside it read its own", function()
    local nested
    nested = load([[
openapi: 3.0.3
paths:
  /outer/{first}/{second}:
    get:
      parameters:
        - { name: first, in: path, required: true, schema: { type: string, format: inner-id } }
        - { name: second, in: path, required: true, schema: { type: integer } }
  /inner/{a}/{b}/{c}:
    get:
      parameters:
        - { name: a, in: path, required: true, schema: { type: integer } }
        - { name: b, in: path, required: true, schema: { type: integer } }
        - { name: c, in: path, required: true, schema: { type: integer } }
]], { custom_formats = { ["inner-id"] = { type = "string", check = function(text)
      return (nested:validate_request({ method = "GET", path = "/inner/" .. text .. "/8/9" }))
    end } } })
    local function outer(path)
      local ok, result = nested:validate_request({ method = "GET", path = path })
      return ok or errors_of(result)
    end
    assert.is_true(outer("/outer/5/7"))
    assert.are.same({ "path.first format" }, outer("/outer/x/7"))
    -- the inner request's second parameter, 8, isn't the outer one's
    assert.are.same({ "path.second type" }, outer("/outer/5/y"))
    assert.is_true(outer("/outer/5/7"))
  end)

  it("answers a path without parameters from a table, as the search below every base path does", function()
    assert.are.equal("/pets/mine", spec.static["/v1/pets/mine"].GET.path)
    -- below no base path, with a trailing slash, and HEAD where the path has GET
    assert.are.equal("/pets/mine", spec.static["/pets/mine/"].HEAD.path)
    assert.is_nil(spec.static["/v1/pets/1"])
    assert.are.equal("/pets/mine", select(2, spec:validate_request({ method = "HEAD", path = "/v1/pets/mine/" })).operation.path)
    assert.are.equal(405, select(2, spec:validate_request({ method = "PUT", path = "/v1/pets/mine" })).status)

    -- a method the literal template doesn't have is the template's with a parameter
    local two = load([[
openapi: 3.0.3
paths:
  /pets/mine:
    get: {}
  /pets/{id}:
    delete:
      parameters:
        - { name: id, in: path, required: true, schema: { type: integer } }
]])
    local _, result = two:validate_request({ method = "DELETE", path = "/pets/mine" })
    assert.are.equal("/pets/{id}", result.operation.path)
    assert.are.same({ "path.id type" }, errors_of(result))
    assert.are.equal("/pets/mine", select(2, two:validate_request({ method = "GET", path = "/pets/mine" })).operation.path)
    assert.are.same({ "GET" }, select(2, two:validate_request({ method = "PUT", path = "/pets/mine" })).allowed)

    -- below the longer base path a template with a parameter has the path: it wins over the
    -- literal template below the shorter one, and its parameter is read
    local based_text = [[
openapi: 3.0.3
servers:
  - url: /api
paths:
  /{count}:
    get:
      parameters:
        - { name: count, in: path, required: true, schema: { type: integer } }
  /api/pets:
    get: {}
]]
    local based = load(based_text)
    _, result = based:validate_request({ method = "GET", path = "/api/pets" })
    assert.are.equal("/{count}", result.operation.path)
    assert.are.same({ "path.count type" }, errors_of(result))
    assert.is_true((based:validate_request({ method = "GET", path = "/api/12" })))
    assert.are.equal("/api/pets", select(2, based:validate_request({ method = "GET", path = "/api/api/pets" })).operation.path)
    -- the path that is a base path itself has nothing below it, and is `/{count}` from the root
    for _, path in ipairs({ "/api", "/api/" }) do
      _, result = based:validate_request({ method = "GET", path = path })
      assert.are.equal("/{count}", result.operation.path)
      assert.are.same({ "path.count type" }, errors_of(result))
    end
    assert.are.equal(404, select(2, based:validate_request({ method = "GET", path = "/apix/12" })).status)
    assert.are.equal(404, select(2, load(based_text, { strict_base_path = true }):validate_request({ method = "GET", path = "/api" })).status)
  end)

  it("gives the path's parameters by name", function()
    local op, captures = spec:find_operation("get", "/v1/pets/12/")
    assert.are.equal("/pets/{id}", op.path)
    assert.are.same({ id = "12" }, captures)
    op, captures = spec:find_operation("GET", "/reports/2024-11.json")
    assert.are.same({ year = "2024", month = "11" }, captures)
    local status, allowed
    op, status, allowed = spec:find_operation("DELETE", "/v1/pets/12")
    assert.is_nil(op)
    assert.are.equal("method_not_allowed", status)
    assert.are.same({ "GET" }, allowed)
    assert.are.same({ nil, "not_found" }, { spec:find_operation("GET", "/v1/cats") })
  end)

  it("reads the path's parameters", function()
    assert.is_true((spec:validate_request({ method = "GET", path = "/pets/12" })))
    local _, result = spec:validate_request({ method = "GET", path = "/pets/x" })
    assert.are.same({ "path.id type" }, errors_of(result))
    assert.is_true((spec:validate_request({ method = "GET", path = "/reports/2024-11.json" })))
    _, result = spec:validate_request({ method = "GET", path = "/reports/2024-13.json" })
    assert.are.same({ "path.month maximum" }, errors_of(result))
    assert.is_true((spec:validate_request({ method = "GET", path = "/items/;x=1" })))
    _, result = spec:validate_request({ method = "GET", path = "/items/;x=a" })
    assert.are.same({ "path.coords/x type" }, errors_of(result))
  end)

  it("prefers literal segments and reports 404 and 405", function()
    local op = spec:find_operation("GET", "/pets/mine")
    assert.are.equal("/pets/mine", op.path)
    local _, result = spec:validate_request({ method = "DELETE", path = "/pets/1" })
    assert.are.equal(405, result.status)
    assert.are.same({ "GET" }, result.allowed)
    _, result = spec:validate_request({ method = "GET", path = "/cats" })
    assert.are.equal(404, result.status)
    assert.is_nil(result.operation)
  end)

  it("validates bodies by their media type", function()
    local json = { ["Content-Type"] = "application/json; charset=utf-8" }
    assert.is_true((spec:validate_request({ method = "POST", path = "/pets", headers = json, body = '{"name":"Rex"}' })))
    -- readOnly properties aren't required in requests, but are checked when present
    local _, result = spec:validate_request({ method = "POST", path = "/pets", headers = json, body = '{"age":"x"}' })
    assert.are.same({ "body required" }, errors_of(result))
    _, result = spec:validate_request({ method = "POST", path = "/pets", headers = json, body = "{" })
    assert.are.equal(400, result.status)
    assert.are.same({ "body malformed-json" }, errors_of(result))
    _, result = spec:validate_request({ method = "POST", path = "/pets" })
    assert.are.same({ "body required" }, errors_of(result))
    _, result = spec:validate_request({ method = "POST", path = "/pets", headers = { ["content-type"] = "text/csv" },
      body = "a,b" })
    assert.are.equal(415, result.status)
    assert.are.same({ "header.Content-Type unsupported-media-type" }, errors_of(result))
  end)

  it("reads form and multipart bodies typed by the schema", function()
    local form = { ["Content-Type"] = "application/x-www-form-urlencoded" }
    assert.is_true((spec:validate_request({ method = "POST", path = "/pets", headers = form, body = "name=Rex&age=3" })))
    local _, result = spec:validate_request({ method = "POST", path = "/pets", headers = form, body = "name=Rex&age=old" })
    assert.are.same({ "body/age type" }, errors_of(result))
    local body = '--xyz\r\nContent-Disposition: form-data; name="name"\r\n\r\nRex\r\n'
      .. '--xyz\r\nContent-Disposition: form-data; name="age"\r\n\r\nold\r\n--xyz--\r\n'
    _, result = spec:validate_request({ method = "POST", path = "/pets",
      headers = { ["Content-Type"] = 'multipart/form-data; boundary="xyz"' }, body = body })
    assert.are.same({ "body/age type" }, errors_of(result))
    _, result = spec:validate_request({ method = "POST", path = "/pets",
      headers = { ["Content-Type"] = "multipart/form-data; boundary=other" }, body = body })
    assert.are.same({ "body malformed-multipart" }, errors_of(result))
  end)

  it("reports every failure only when asked", function()
    local all = load(PETS, { all_errors = true })
    local _, result = all:validate_request({ method = "POST", path = "/pets",
      headers = { ["Content-Type"] = "application/json" }, body = '{"age":"x"}' })
    assert.are.same({ "body required", "body/age type" }, errors_of(result))
  end)

  it("rejects unknown query parameters when asked", function()
    local strict = load(PETS, { reject_unknown_query = true })
    local _, result = strict:validate_request({ method = "GET", path = "/pets", query = "limit=1&filter[age]=2&x=1" })
    assert.are.same({ "query.x unknown-parameter" }, errors_of(result))
  end)

  it("refuses a document it can't use, unless told not to be strict", function()
    local doc, version = assert(loader.load([[
openapi: 3.1.0
paths:
  /a:
    get:
      parameters:
        - $ref: 'other.yaml#/components/parameters/A'
]]))
    local spec2, err = spec_mod.new(doc, version)
    assert.is_nil(spec2)
    assert.truthy(err:find("apigenie bundle", 1, true))
    spec2 = assert(spec_mod.new(doc, version, { strict = false }))
    assert.are.equal(1, #spec2.problems)
  end)
end)

describe("OpenAPI 3.2 operations", function()
  local SEARCH = [[
openapi: VERSION
paths:
  /presets/{id}:
    parameters:
      - { name: id, in: path, required: true, schema: { type: string, pattern: '^[a-z]+$' } }
    get:
      responses: { '200': { description: The preset. } }
    query:
      requestBody:
        required: true
        content:
          application/json:
            schema: { type: object, required: [filter] }
      responses: { '200': { description: Matches. } }
    additionalOperations:
      COPY:
        parameters:
          - { name: Destination, in: header, required: true, schema: { type: string } }
        responses: { '201': { description: Copied. } }
]]

  it("routes QUERY and the methods of additionalOperations", function()
    local spec = load((SEARCH:gsub("VERSION", "3.2.0")))
    local json = { ["content-type"] = "application/json" }
    assert.is_true((spec:validate_request({ method = "QUERY", path = "/presets/eu", headers = json, body = '{"filter":1}' })))
    local _, result = spec:validate_request({ method = "QUERY", path = "/presets/eu", headers = json, body = "{}" })
    assert.are.same({ "body required" }, errors_of(result))
    assert.is_true((spec:validate_request({ method = "COPY", path = "/presets/eu", headers = { Destination = "/presets/us" } })))
    _, result = spec:validate_request({ method = "COPY", path = "/presets/EU" })
    assert.are.same({ "path.id pattern", "header.Destination required" }, errors_of(result))
    _, result = spec:validate_request({ method = "DELETE", path = "/presets/eu" })
    assert.are.equal(405, result.status)
    assert.are.same({ "GET", "QUERY", "COPY" }, result.allowed)
    assert.are.equal("/paths/~1presets~1{id}/additionalOperations/COPY", spec:find_operation("COPY", "/presets/eu").pointer)
  end)

  it("are no operations before 3.2", function()
    local spec = load((SEARCH:gsub("VERSION", "3.1.0")))
    local _, result = spec:validate_request({ method = "QUERY", path = "/presets/eu" })
    assert.are.equal(405, result.status)
    assert.are.same({ "GET" }, result.allowed)
  end)
end)

describe("Swagger 2.0 requests", function()
  local spec = load([[
swagger: "2.0"
basePath: /api
consumes: [application/json]
paths:
  /pets:
    post:
      parameters:
        - { name: body, in: body, required: true, schema: { $ref: '#/definitions/Pet' } }
        - { name: tags, in: query, type: array, items: { type: string }, collectionFormat: pipes, maxItems: 2 }
        - { name: ids, in: query, type: array, items: { type: integer }, collectionFormat: multi }
  /pets/{id}/photo:
    put:
      consumes: [multipart/form-data]
      parameters:
        - { name: id, in: path, required: true, type: integer }
        - { name: file, in: formData, type: file, required: true }
        - { name: note, in: formData, type: string, maxLength: 3 }
definitions:
  Pet:
    type: object
    required: [name]
    properties:
      name: { type: string }
      nick: { type: string, x-nullable: true }
      weight: { type: number, minimum: 0, exclusiveMinimum: true }
]])

  it("reads body parameters as the request body", function()
    local json = { ["content-type"] = "application/json" }
    assert.is_true((spec:validate_request({ method = "POST", path = "/api/pets", headers = json,
      body = '{"name":"Rex","nick":null}' })))
    local _, result = spec:validate_request({ method = "POST", path = "/api/pets", headers = json,
      body = '{"name":"Rex","weight":0}' })
    assert.are.same({ "body/weight exclusiveMinimum" }, errors_of(result))
  end)

  it("reads collectionFormat as a style", function()
    local json = { ["content-type"] = "application/json" }
    local _, result = spec:validate_request({ method = "POST", path = "/api/pets", query = "tags=a|b|c&ids=1&ids=x",
      headers = json, body = '{"name":"Rex"}' })
    assert.are.same({ "query.tags maxItems", "query.ids/1 type" }, errors_of(result))
  end)

  it("reads formData parameters as a form body", function()
    local body = '--b\r\nContent-Disposition: form-data; name="file"; filename="a.png"\r\n\r\nPNG\r\n'
      .. '--b\r\nContent-Disposition: form-data; name="note"\r\n\r\ntoo long\r\n--b--\r\n'
    local _, result = spec:validate_request({ method = "PUT", path = "/api/pets/1/photo",
      headers = { ["Content-Type"] = "multipart/form-data; boundary=b" }, body = body })
    assert.are.same({ "body/note maxLength" }, errors_of(result))
  end)
end)

describe("media types", function()
  it("parses and matches", function()
    local m = media.parse(' Application/JSON ; charset="utf-8"')
    assert.are.equal("application", m.type)
    assert.are.equal("json", m.subtype)
    assert.are.equal("utf-8", m.params.charset)
    assert.is_nil(media.parse("json"))
    local declared = { { key = "text/*", media = media.parse("text/*") }, { key = "*/*", media = media.parse("*/*") },
      { key = "application/json", media = media.parse("application/json") } }
    assert.are.equal("application/json", media.match_declared(declared, media.parse("application/json")).key)
    assert.are.equal("text/*", media.match_declared(declared, media.parse("text/plain")).key)
    assert.are.equal("*/*", media.match_declared(declared, media.parse("image/png")).key)
    assert.is_true(media.is_json(media.parse("application/problem+json")))
  end)
end)

describe("path templates", function()
  it("rank literal segments before parameters", function()
    local a, b = assert(router.parse("/pets/mine")), assert(router.parse("/pets/{id}"))
    assert.is_true(router.compare(a, b) < 0)
    assert.is_nil(router.parse("/pets/{id"))
    assert.is_nil(router.match(b, "/pets/"))
    assert.are.same({ id = "a%20b" }, router.match(b, "/pets/a%20b/"))
  end)

  it("route a path to the most specific template that matches it", function()
    local r = router.new()
    local function add(text, method)
      r:add(assert(router.parse(text)), method or "GET", text)
    end
    for _, text in ipairs({ "/{x}/b", "/a/{x}", "/files/{name}.json", "/files/{name}", "/files/{year}-{month}.json",
      "/{a}{b}", "/", "/a/b/{c}" }) do
      add(text)
    end
    add("/a/{x}", "PUT")
    add("/{x}/b", "DELETE")
    local function route(method, path)
      local status, handle, captures, allowed = r:match(method, path)
      return { status, handle, captures, allowed }
    end
    -- a literal segment first is more specific
    assert.are.same({ "found", "/a/{x}", { x = "b" }, { "GET", "PUT" } }, route("GET", "/a/b"))
    assert.are.same({ "found", "/a/{x}", { x = "b" }, { "GET", "PUT" } }, route("GET", "/a/b/"))
    assert.are.same({ "found", "/{x}/b", { x = "c" }, { "GET", "DELETE" } }, route("GET", "/c/b"))
    -- the most specific template with the method, or 405 with the methods of the most specific one
    assert.are.same({ "found", "/{x}/b", { x = "a" }, { "GET", "DELETE" } }, route("DELETE", "/a/b"))
    assert.are.same({ "method_not_allowed", nil, nil, { "GET", "PUT" } }, route("POST", "/a/b"))
    -- fewer parameters are more specific, then the document's order
    assert.are.same({ "found", "/files/{name}.json", { name = "2024-11" }, { "GET" } }, route("GET", "/files/2024-11.json"))
    assert.are.same({ "found", "/files/{name}.json", { name = "report" }, { "GET" } }, route("GET", "/files/report.json"))
    assert.are.same({ "found", "/files/{name}", { name = "report.csv" }, { "GET" } }, route("GET", "/files/report.csv"))
    assert.are.same({ "found", "/a/b/{c}", { c = "1" }, { "GET" } }, route("GET", "/a/b/1"))
    assert.are.same({ "not_found" }, route("GET", "/a/b/1/2"))
    assert.are.same({ "not_found" }, route("GET", "/x"))
    assert.are.same({ "found", "/{a}{b}", { a = "x", b = "y" }, { "GET" } }, route("GET", "/xy"))
    -- "" and "/" are the root, and one match leaves no captures behind for the next
    assert.are.same({ "found", "/", {}, { "GET" } }, route("GET", "/"))
    assert.are.same({ "found", "/", {}, { "GET" } }, route("GET", ""))
  end)

  it("route without the whole search where one way through the templates is the answer", function()
    local r = router.new()
    local function add(text, ...)
      for _, method in ipairs({ ... }) do
        r:add(assert(router.parse(text)), method, text .. " " .. method)
      end
    end
    add("/", "GET")
    add("/a", "GET")
    add("/a/", "POST")                      -- the segments of "/a": two templates end there
    add("/a/b", "GET")
    add("/a/{x}", "GET", "PUT")             -- a literal and a parameter take "b"
    add("/{x}/b", "DELETE")
    add("/files/{name}.json", "GET")        -- parameters that are part of a segment
    add("/files/{year}-{month}.json", "GET")
    add("/files/{name}", "GET", "DELETE")
    add("/c/{x}/d/{y}", "GET")              -- one way only
    add("/c/{x}/e", "PUT")
    local words = { "a", "b", "c", "d", "e", "files", "r.json", "1-2.json", "" }
    local paths = { "", "/", "//", "a", "a/b" }
    for _, one in ipairs(words) do
      paths[#paths + 1] = "/" .. one
      for _, two in ipairs(words) do
        paths[#paths + 1] = "/" .. one .. "/" .. two
        for _, three in ipairs(words) do
          paths[#paths + 1] = "/" .. one .. "/" .. two .. "/" .. three
          paths[#paths + 1] = "/" .. one .. "/" .. two .. "/" .. three .. "/d/9"
        end
      end
    end
    local checked = 0
    for _, path in ipairs(paths) do
      for _, with_slash in ipairs({ path, path .. "/" }) do
        for _, method in ipairs({ "GET", "PUT", "POST", "DELETE" }) do
          local direct, searched, below = {}, {}, {}
          local want = { r:search(method, with_slash, searched) }
          local got = { r:route(method, with_slash, 1, direct) }
          -- and as the part of a longer path below a base path
          local rest = with_slash:sub(1, 1) == "/" and with_slash or "/" .. with_slash
          local got_below = { r:route(method, "/base" .. rest, 6, below) }
          local want_below = with_slash:sub(1, 1) == "/" and want or { r:search(method, rest, searched) }
          for i = 1, 4 do
            assert.are.equal(want[i], got[i], method .. " " .. with_slash)
            assert.are.equal(want_below[i], got_below[i], method .. " /base" .. rest)
          end
          for i = 1, want[3] or 0 do
            assert.are.equal(searched[i], direct[i], method .. " " .. with_slash)
          end
          checked = checked + 1
        end
      end
    end
    assert.is_true(checked > 6000)
    -- what the direct way decides itself
    local caps = {}
    local status, handle, n = r:route("GET", "/base/c/1/d/2/", 6, caps)
    assert.are.same({ "found", "/c/{x}/d/{y} GET", 2, "1", "2" }, { status, handle, n, caps[1], caps[2] })
    assert.are.equal("not_found", (r:route("GET", "/c/1/x", 1, caps)))
    assert.are.equal("method_not_allowed", (r:route("GET", "/c/1/e", 1, caps)))
    -- an empty first segment is still one where the search decides
    local parts = router.new()
    parts:add(assert(router.parse("/{id}.json")), "GET", "json")
    parts:add(assert(router.parse("/{id}")), "GET", "plain")
    assert.are.equal("not_found", (parts:route("GET", "//x.json", 1, caps)))
    assert.are.equal("not_found", (parts:route("GET", "/base//x", 6, caps)))
    status, handle, n = parts:route("GET", "/base/x.json", 6, caps)
    assert.are.same({ "found", "json", 1, "x" }, { status, handle, n, caps[1] })
    status, handle, n = parts:route("GET", "x/", 1, caps)
    assert.are.same({ "found", "plain", 1, "x" }, { status, handle, n, caps[1] })
  end)

  it("route as before once sealed, and take no more routes", function()
    local function build()
      local r = router.new()
      for _, text in ipairs({ "/", "/a", "/a/b", "/a/{x}", "/{x}/b", "/files/{name}.json", "/files/{name}",
        "/c/{x}/d/{y}" }) do
        r:add(assert(router.parse(text)), "GET", text)
      end
      r:add(assert(router.parse("/a/{x}")), "PUT", "/a/{x} PUT")
      return r
    end
    local open, sealed = build(), build()
    sealed:seal()
    local words = { "a", "b", "c", "d", "files", "r.json", "" }
    local checked = 0
    for _, one in ipairs(words) do
      for _, two in ipairs(words) do
        for _, rest in ipairs({ "", "/d/9", "/" }) do
          local path = "/" .. one .. "/" .. two .. rest
          for _, method in ipairs({ "GET", "PUT", "POST" }) do
            local want, got = {}, {}
            local a = { open:route(method, path, 1, want) }
            local b = { sealed:route(method, path, 1, got) }
            for i = 1, 3 do
              assert.are.equal(a[i], b[i], method .. " " .. path)
            end
            assert.are.equal(a[4] and a[4].template.text, b[4] and b[4].template.text, method .. " " .. path)
            for i = 1, a[3] or 0 do
              assert.are.equal(want[i], got[i], method .. " " .. path)
            end
            local found, matched = { open:match(method, path) }, { sealed:match(method, path) }
            for i = 1, 4 do
              assert.are.same(found[i], matched[i], method .. " " .. path)
            end
            checked = checked + 1
          end
        end
      end
    end
    assert.is_true(checked > 400)
    -- sealing twice is sealing once
    sealed:seal()
    local status, handle, captures, allowed = sealed:match("PUT", "/a/1")
    assert.are.same({ "found", "/a/{x} PUT", { x = "1" }, { "GET", "PUT" } }, { status, handle, captures, allowed })
    local added, why = pcall(sealed.add, sealed, assert(router.parse("/new")), "GET", "new")
    assert.is_false(added)
    assert.is_not_nil(tostring(why):find("sealed", 1, true))
    -- a spec's router is sealed
    assert.is_false((pcall(function()
      local spec = load(PETS)
      spec.router:add(assert(router.parse("/new")), "GET", {})
    end)))
  end)
end)

describe("parameter text", function()
  it("scans a query string as it splits one, into lists it can use again", function()
    local function scanned(query, into)
      local q = params.scan_query(query, into)
      local list = {}
      for i = 1, q.n do
        list[i] = { q.names[i], q.values[i] }
      end
      return list, q
    end
    for _, query in ipairs({ "", "&", "&&a&&", "a", "a=", "=b", "a=b=c", "a+b=c+d", "b%20c=x%20y", "%zz=%zz", "a=1&a=2&d&e=&=f" }) do
      assert.are.same(params.split_query(query), (scanned(query)))
    end
    assert.are.same({}, (scanned(nil)))
    -- the same lists serve the next query, and lose what a longer one left
    local list, q = scanned("a=1&b=2&c=3")
    assert.are.same({ { "a", "1" }, { "b", "2" }, { "c", "3" } }, list)
    local again, q2 = scanned("x=9", q)
    assert.are.equal(q, q2)
    assert.are.same({ { "x", "9" } }, again)
    assert.are.same({ "x" }, q.names)
    assert.are.same({ "9" }, q.values)
    assert.are.same({}, (scanned("", q)))
    assert.are.same({}, q.names)
  end)

  it("reads a parameter that is one value as it reads any other", function()
    local root = { components = { schemas = { Count = { type = "integer" } } } }
    local schemas = { { type = "integer" }, { type = "number" }, { type = "boolean" }, { type = "string" },
      { type = { "integer", "null" } }, { ["$ref"] = "#/components/schemas/Count" },
      { anyOf = { { type = "integer" }, { type = "boolean" } } }, {} }
    local texts = { "12", "-3", "+4", "1.5", "1e3", "true", "false", "null", "", "a%20b", "a+b", "%zz", "007",
      "9007199254740993" }
    local places = { { "path", "simple" }, { "query", "form" }, { "query", "pipeDelimited" }, { "header", "simple" },
      { "cookie", "form" } }
    local function parameter(place, schema, plain)
      return { name = place[1] == "header" and "x-v" or "v", ["in"] = place[1], style = place[2],
        explode = place[2] == "form", schema = schema, plain = plain }
    end
    local function read(p, text)
      local function headers(name)
        if name == "x-v" then
          return { " " .. text .. " " }
        end
        return name == "cookie" and { "a=1; v=" .. text } or nil
      end
      return { params.read_parameter(root, p, { v = text }, params.scan_query("a=1&v=" .. text .. "&v=other"),
        params.cookie_pairs(headers), headers, nil) }
    end
    for _, schema in ipairs(schemas) do
      for _, place in ipairs(places) do
        for _, text in ipairs(texts) do
          -- `plain = false` is what the first read notes on a parameter that isn't one value
          local quick, general = parameter(place, schema), parameter(place, schema, false)
          assert.are.same(read(general, text), read(quick, text))
          assert.truthy(quick.plain)
        end
      end
    end
    -- a missing one, and the parameters that aren't one value as it is
    assert.are.same({ false }, { params.read_parameter(root, parameter(places[2], schemas[1]), {},
      params.scan_query("a=1"), nil, nil, nil) })
    for _, p in ipairs({ parameter({ "query", "form" }, { type = "array", items = { type = "integer" } }),
      parameter({ "path", "label" }, { type = "integer" }), parameter({ "path", "matrix" }, { type = "integer" }),
      parameter({ "query", "deepObject" }, { type = "integer" }) }) do
      params.read_parameter(root, p, { v = ".1" }, params.scan_query("v=1"), nil, nil, nil)
      assert.is_false(p.plain)
    end
  end)

  it("reads a text as a number, a boolean or null only where the schema allows it", function()
    local root = {}
    local function typed(text, schema)
      return params.typed(root, text, schema)
    end
    local integer = { type = "integer" }
    assert.are.equal(42, typed("42", integer))
    assert.are.equal(-7, typed("-7", integer))
    assert.are.equal(7, typed("+7", integer))
    assert.are.equal(7, typed("007", integer))
    -- not integers: they stay text, for the schema to refuse
    for _, text in ipairs({ "", "+", "-", "1.0", "1e3", "0x10", " 1", "1 ", "1_000", "1\0", "inf", "nan", "true",
      "9223372036854775808", "-9223372036854775808" }) do
      assert.are.equal(text, typed(text, integer))
    end
    local number = { type = "number" }
    assert.are.equal(42, typed("42", number))
    assert.are.equal(1.5, typed("1.5", number))
    assert.are.equal(1000, typed("1e3", number))
    assert.are.equal(2 ^ 63, typed("9223372036854775808", number))
    for _, text in ipairs({ "", "0x10", " 1", "inf", "nan", "1_000" }) do
      assert.are.equal(text, typed(text, number))
    end
    assert.is_true(typed("true", { type = "boolean" }))
    assert.is_false(typed("false", { type = "boolean" }))
    assert.are.equal("TRUE", typed("TRUE", { type = "boolean" }))
    assert.are.equal("1", typed("1", { type = "boolean" }))
    local null = require("apigenie.openapi.value").null
    assert.are.equal(null, typed("null", { type = "null" }))
    assert.are.equal(null, typed("", { type = "null" }))
    -- a schema that allows no such type, or none at all, keeps the text
    for _, schema in ipairs({ { type = "string" }, {} }) do
      for _, text in ipairs({ "42", "1.5", "true", "null", "" }) do
        assert.are.equal(text, typed(text, schema))
      end
    end
    assert.are.equal("42", typed("42", nil))
    -- several types, by a list or by oneOf
    assert.are.equal(42, typed("42", { type = { "integer", "string" } }))
    assert.are.equal("4x", typed("4x", { type = { "integer", "string" } }))
    local either = { oneOf = { { type = "integer" }, { type = "boolean" } } }
    assert.are.equal(42, typed("42", either))
    assert.is_true(typed("true", either))
    -- and the same answer the second time, from the schema's remembered facts
    assert.are.equal(42, typed("42", either))
    assert.are.equal("x", typed("x", either))
  end)

  it("decodes percent escapes and keeps malformed ones", function()
    assert.are.equal("a b+c", params.decode("a%20b+c", false))
    assert.are.equal("a b c", params.decode("a%20b+c", true))
    assert.are.equal("100%", params.decode("100%", false))
    assert.are.equal("%zz", params.decode("%zz", false))
  end)
end)

local SHOP = [[
openapi: 3.2.0
paths:
  /orders/{id}:
    parameters:
      - { name: id, in: path, required: true, schema: { type: integer } }
    get:
      responses:
        '200':
          description: The order.
          headers:
            X-Rate-Limit: { required: true, schema: { type: integer } }
            Retry-After: { $ref: '#/components/headers/RetryAfter' }
          content:
            application/json:
              schema: { $ref: '#/components/schemas/Order' }
        4XX:
          $ref: '#/components/responses/Problem'
        default:
          description: Anything else.
    delete:
      responses:
        '204': { description: Deleted. }
components:
  headers:
    RetryAfter:
      schema:
        oneOf:
          - { type: integer, minimum: 0 }
          - { type: string, format: http-date }
  mediaTypes:
    Problem:
      schema: { type: object, required: [title], properties: { title: { type: string } } }
  responses:
    Problem:
      description: A problem.
      content:
        application/problem+json:
          $ref: '#/components/mediaTypes/Problem'
  schemas:
    Order:
      type: object
      required: [id, total]
      properties:
        id: { type: integer }
        total: { type: number, minimum: 0 }
        note: { type: string, writeOnly: true }
]]

describe("responses", function()
  local spec = load(SHOP)
  local get = { method = "GET", path = "/orders/1" }
  local json = { ["content-type"] = { "application/json" }, ["x-rate-limit"] = { "10" } }

  it("is reachable from the package's module", function()
    local openapi = require("apigenie.openapi")
    local doc, version = assert(openapi.load(SHOP))
    local built = assert(openapi.compile_spec(doc, version))
    assert.is_true((built:validate_response(get, { status = 200, headers = json, body = '{"id":1,"total":0}' })))
  end)

  it("accepts a declared response", function()
    local ok, result = spec:validate_response(get, { status = 200, headers = json, body = '{"id":1,"total":2.5}' })
    assert.is_true(ok)
    assert.are.equal("200", result.response)
    assert.are.same({}, result.warnings)
  end)

  it("gives every response a result of its own", function()
    local good = { status = 200, headers = json, body = '{"id":1,"total":2.5}' }
    local ok, first = spec:validate_response(get, good)
    local _, second = spec:validate_response(get, good)
    assert.is_true(ok)
    assert.is_false(first == second)
    first.note = "the caller's"
    table.insert(first.warnings, { code = "mine" })
    assert.are.same({}, second.warnings)
    assert.are.same({}, select(2, spec:validate_response(get, good)).warnings)
  end)

  it("with share_results gives the valid responses of a declared response one result, which can't be changed", function()
    local spec = load(SHOP, { share_results = true })
    local good = { status = 200, headers = json, body = '{"id":1,"total":2.5}' }
    local ok, first = spec:validate_response(get, good)
    local _, second = spec:validate_response(get, good)
    assert.is_true(ok)
    assert.are.equal(first, second)
    assert.are.equal("/orders/{id}", first.operation.path)
    assert.are.same({}, first.errors)
    assert.is_false((pcall(function()
      first.note = "mine"
    end)))
    assert.is_false((pcall(function()
      first.warnings[1] = { code = "mine" }
    end)))
    -- the result of the request stands for the request
    local _, request = spec:validate_request({ method = "GET", path = "/orders/1" })
    assert.are.equal(first, select(2, spec:validate_response(request, good)))
    -- another declared response has its own, and so has a response with an error or a warning
    local _, other = spec:validate_response(get, { status = 503 })
    assert.are.equal("default", other.response)
    assert.is_false(first == other)
    local _, bad = spec:validate_response(get, { status = 200, headers = json, body = '{"id":1,"total":-1}' })
    local fine, warned = spec:validate_response(get, { status = 503, body = "x" })
    assert.is_true(fine)
    assert.are.equal("default", warned.response)
    assert.is_false(warned == other)
    bad.note = "the caller's"
    spec:validate_response(get, good)
    spec:validate_response(get, { status = 200, headers = json, body = "{" })
    assert.are.same({ "response.body/total minimum" }, errors_of(bad))
    assert.are.equal(1, #warned.warnings)
    assert.are.same({}, warned.errors)
    -- what an assignment can't refuse doesn't reach the next response
    table.insert(first.warnings, { code = "mine" })
    local again, third = spec:validate_response(get, good)
    assert.is_true(again)
    assert.are.same({}, third.warnings)
    assert.is_false(first == third)
  end)

  it("keeps the results of operations that refer to one response apart", function()
    local text = [[
openapi: 3.1.0
paths:
  /a:
    get:
      responses:
        '200': { description: Fine. }
        '404': { $ref: '#/components/responses/Missing' }
        default: { $ref: '#/components/responses/Missing' }
  /b:
    get:
      responses:
        '404': { $ref: '#/components/responses/Missing' }
components:
  responses:
    Missing:
      description: Not there.
      headers:
        X-Trace: { required: true, schema: { type: integer } }
      content:
        application/json:
          schema: { type: object, required: [title] }
]]
    local missing = { status = 404, headers = { ["content-type"] = "application/json", ["x-trace"] = "7" },
      body = '{"title":"gone"}' }
    for _, options in ipairs({ {}, { share_results = true }, { lazy = true, share_results = true } }) do
      local spec = load(text, options)
      local a, b = { method = "GET", path = "/a" }, { method = "GET", path = "/b" }
      local ok_a, of_a = spec:validate_response(a, missing)
      local ok_b, of_b = spec:validate_response(b, missing)
      assert.is_true(ok_a)
      assert.is_true(ok_b)
      assert.are.equal("/a", of_a.operation.path)
      assert.are.equal("/b", of_b.operation.path)
      assert.are.equal("404", of_a.response)
      assert.is_false(of_a == of_b)
      -- the same response under another status of the operation is another declared response
      local ok, other = spec:validate_response(a, { status = 500, headers = missing.headers, body = missing.body })
      assert.is_true(ok)
      assert.are.equal("default", other.response)
      assert.are.equal("/a", other.operation.path)
      if options.share_results then
        assert.are.equal(of_a, select(2, spec:validate_response(a, missing)))
        assert.are.equal(of_b, select(2, spec:validate_response(b, missing)))
        assert.are.equal(other, select(2, spec:validate_response(a, { status = 500, headers = missing.headers,
          body = missing.body })))
      end
      -- and each still checks what the response declares
      local _, bad = spec:validate_response(b, { status = 404, headers = { ["content-type"] = "application/json" },
        body = "{}" })
      assert.are.same({ "response.body required", "response.header.X-Trace required" }, errors_of(bad))
      assert.are.equal("/b", bad.operation.path)
    end
  end)

  it("validates the body against the response's schema", function()
    local _, result = spec:validate_response(get, { status = 200, headers = json, body = '{"id":1,"total":-1}' })
    assert.are.same({ "response.body/total minimum" }, errors_of(result))
    _, result = spec:validate_response(get, { status = 200, headers = json, body = "{" })
    assert.are.same({ "response.body malformed-json" }, errors_of(result))
    _, result = spec:validate_response(get, { status = 200, headers = json, body = "" })
    assert.are.same({ "response.body required" }, errors_of(result))
    _, result = spec:validate_response(get, { status = 200,
      headers = { ["content-type"] = { "text/plain" }, ["x-rate-limit"] = { "1" } }, body = "x" })
    assert.are.same({ "response.header.Content-Type unsupported-media-type" }, errors_of(result))
  end)

  it("validates headers typed by their schema", function()
    local _, result = spec:validate_response(get, { status = 200, headers = { ["content-type"] = { "application/json" } },
      body = '{"id":1,"total":1}' })
    assert.are.same({ "response.header.X-Rate-Limit required" }, errors_of(result))
    local headers = { ["content-type"] = { "application/json" }, ["x-rate-limit"] = { "1" },
      ["retry-after"] = { "Sun, 06 Nov 1994 08:49:37 GMT" } }
    assert.is_true((spec:validate_response(get, { status = 200, headers = headers, body = '{"id":1,"total":1}' })))
    headers["retry-after"] = { "soon" }
    _, result = spec:validate_response(get, { status = 200, headers = headers, body = '{"id":1,"total":1}' })
    assert.are.same({ "response.header.Retry-After oneOf" }, errors_of(result))
  end)

  it("picks the exact status, then the range, then default", function()
    local _, result = spec:validate_response(get, { status = 404,
      headers = { ["content-type"] = { "application/problem+json" } }, body = '{"title":"Not found"}' })
    assert.are.equal("4XX", result.response)
    assert.are.same({}, result.errors)
    -- the Media Type Object is a reference (OpenAPI 3.2)
    _, result = spec:validate_response(get, { status = 404,
      headers = { ["content-type"] = { "application/problem+json" } }, body = "{}" })
    assert.are.same({ "response.body required" }, errors_of(result))
    _, result = spec:validate_response(get, { status = 503 })
    assert.are.equal("default", result.response)
  end)

  it("reports an undeclared status, as an error only for 2xx", function()
    local ok, result = spec:validate_response({ method = "DELETE", path = "/orders/1" }, { status = 200 })
    assert.is_false(ok)
    assert.are.same({ "response.status unknown-status" }, errors_of(result))
    ok, result = spec:validate_response({ method = "DELETE", path = "/orders/1" }, { status = 500 })
    assert.is_true(ok)
    assert.are.equal(1, #result.warnings)
  end)

  it("reads no body for 204 and HEAD, and none that is encoded", function()
    assert.is_true((spec:validate_response({ method = "DELETE", path = "/orders/1" }, { status = 204, body = "x" })))
    assert.is_true((spec:validate_response({ method = "HEAD", path = "/orders/1" },
      { status = 200, headers = { ["x-rate-limit"] = { "1" } } })))
    assert.is_true((spec:validate_response(get, { status = 200,
      headers = { ["content-type"] = { "application/json" }, ["content-encoding"] = { "gzip" }, ["x-rate-limit"] = { "1" } },
      body = "\31\139" })))
  end)
end)

describe("formats", function()
  it("reads the three forms of an HTTP date", function()
    local formats = require("apigenie.openapi.formats")
    local check = formats.checker("http-date")
    assert.is_true(check("Sun, 06 Nov 1994 08:49:37 GMT", "string"))
    assert.is_true(check("Sunday, 06-Nov-94 08:49:37 GMT", "string"))
    assert.is_true(check("Sun Nov  6 08:49:37 1994", "string"))
    assert.is_false(check("Sun, 31 Feb 1994 08:49:37 GMT", "string"))
    assert.is_false(check("sun, 06 Nov 1994 08:49:37 GMT", "string"))
    assert.is_false(check("Sun, 06 Nov 1994 08:49:37 UTC", "string"))
  end)

  it("checks the characters and percent escapes of a URI", function()
    local formats = require("apigenie.openapi.formats")
    local uri = formats.checker("uri")
    assert.is_true(uri("https://user:p%41ss@api.example.com:8443/a/b;c=d,e?q=1&r=%7E/x?#frag/?", "string"))
    assert.is_true(uri("urn:example:a%2Fb", "string"))
    assert.is_false(uri("https://example.com/a b", "string"))
    assert.is_false(uri("https://example.com/%zz", "string"))
    assert.is_false(uri("https://example.com/100%", "string"))
    assert.is_false(uri("https://example.com/a%4", "string"))
    assert.is_false(uri("https://example.com/?q=<", "string"))
    assert.is_false(uri("https://example.com/#a#b", "string"))
    assert.is_false(uri("https://us@er@example.com/", "string"))
    assert.is_true(uri(42, "number"))
  end)

  it("gives a plain URI and one that needs the whole grammar the same answers", function()
    local formats = require("apigenie.openapi.formats")
    local uri, reference = formats.checker("uri"), formats.checker("uri-reference")
    -- scheme://host[:port][/path][?query][#fragment] with a plain host: read in one pass
    for _, text in ipairs({ "https://api.example.com", "https://api.example.com/", "http://a:80/b?c=d#e", "s://", "s:///p",
      "https://example.com:/x", "https://example.com/a%20b?x=%7E#f%2F", "https://example.com/?a?b",
      "https://example.com/#a?b", "HTTPS://EXAMPLE.COM", "a+b.c-d://h" }) do
      assert.is_true(uri(text, "string"), text)
      assert.is_true(reference(text, "string"), text)
    end
    -- the rest of the grammar: user information, an IP literal, an escape in the host, no authority
    for _, text in ipairs({ "https://[::1]:8080/x", "https://u@example.com/", "https://ex%20ample.com/", "mailto:a@b.c",
      "urn:isbn:1" }) do
      assert.is_true(uri(text, "string"), text)
      assert.is_true(reference(text, "string"), text)
    end
    for _, text in ipairs({ "https://example.com:80a/", "https://h:1:2/", "https://example.com/a b", "https://exa mple.com/",
      "https://example.com/#a#b", "https://example.com/?a#b#c", "1https://x", "https://example.com/%4" }) do
      assert.is_false(uri(text, "string"), text)
      assert.is_false(reference(text, "string"), text)
    end
    -- references that aren't URIs
    for _, text in ipairs({ "//example.com/x", "/just/a/path", "a/b:c", "" }) do
      assert.is_false(uri(text, "string"), text)
      assert.is_true(reference(text, "string"), text)
    end
  end)
end)

describe("schemas compiled on first use", function()
  local function compiled(spec)
    local n = 0
    for _ in next, spec.validators do
      n = n + 1
    end
    return n
  end

  it("compiles a schema when a request first needs it, with the answers of a spec compiled at once", function()
    local eager, lazy = load(PETS), load(PETS, { lazy = true })
    assert.is_true(compiled(eager) > 0)
    assert.are.equal(0, compiled(lazy))
    local requests = {
      { method = "GET", path = "/pets", query = "limit=3" },
      { method = "GET", path = "/pets", query = "limit=30&ids=1&ids=x", headers = { ["x-request-id"] = "nope" } },
      { method = "POST", path = "/pets", headers = { ["content-type"] = "application/json" }, body = '{"name":1}' },
      { method = "POST", path = "/pets", headers = { ["content-type"] = "application/json" }, body = '{"name":"Rex"}' },
      { method = "GET", path = "/pets/x" },
      { method = "GET", path = "/nowhere" },
    }
    for round = 1, 2 do
      for i, request in ipairs(requests) do
        local ok, result = eager:validate_request(request)
        local lazy_ok, lazy_result = lazy:validate_request(request)
        assert.are.equal(ok, lazy_ok, "request " .. i .. ", round " .. round)
        assert.are.same(result.errors, lazy_result.errors)
        assert.are.equal(result.status, lazy_result.status)
      end
    end
    assert.is_true(compiled(lazy) > 0)
    assert.is_true(compiled(lazy) <= compiled(eager))
    assert.are.same({}, lazy.problems)
  end)

  it("compiles response schemas on first use too", function()
    local lazy = load(SHOP, { lazy = true })
    local get = { method = "GET", path = "/orders/1" }
    local headers = { ["content-type"] = "application/json", ["x-rate-limit"] = "10" }
    assert.is_true((lazy:validate_response(get, { status = 200, headers = headers, body = '{"id":1,"total":2.5}' })))
    local _, result = lazy:validate_response(get, { status = 200, headers = headers, body = '{"id":1,"total":-1}' })
    assert.are.same({ "response.body/total minimum" }, errors_of(result))
  end)

  it("lists a schema it can't use on its first use, and leaves that value unchecked", function()
    local doc, version = assert(loader.load([[
openapi: 3.0.3
paths:
  /ok:
    post:
      requestBody:
        content:
          application/json:
            schema: { type: object, required: [a] }
  /broken:
    post:
      requestBody:
        content:
          application/json:
            schema: { $ref: '#/components/schemas/Missing' }
]]))
    local eager, err = spec_mod.new(doc, version)
    assert.is_nil(eager)
    assert.truthy(err:find("Missing", 1, true))
    local lazy = assert(spec_mod.new(doc, version, { lazy = true }))
    local function post(path, body)
      local ok, result = lazy:validate_request({ method = "POST", path = path,
        headers = { ["content-type"] = "application/json" }, body = body })
      return ok or errors_of(result)
    end
    assert.are.same({ "body required" }, post("/ok", "{}"))
    assert.are.same({}, lazy.problems)
    assert.is_true(post("/broken", "{}"))
    assert.are.equal(1, #lazy.problems)
    assert.truthy(lazy.problems[1]:find("Missing", 1, true))
    -- found once, and the other operations go on being checked
    assert.is_true(post("/broken", "[]"))
    assert.are.equal(1, #lazy.problems)
    assert.are.same({ "body required" }, post("/ok", "{}"))
    assert.is_true(post("/ok", '{"a":1}'))
  end)

  it("still refuses in new what isn't a schema's problem", function()
    local doc, version = assert(loader.load([[
openapi: 3.1.0
paths:
  /a:
    get:
      parameters:
        - $ref: 'other.yaml#/components/parameters/A'
]]))
    local spec, err = spec_mod.new(doc, version, { lazy = true })
    assert.is_nil(spec)
    assert.truthy(err:find("apigenie bundle", 1, true))
  end)
end)

describe("a spec that is dropped", function()
  -- enough operations for LuaJIT to compile the loops of `new` while they run: what it compiles
  -- must hold neither the spec nor the document, nor the code written for its schemas
  local paths = {}
  for i = 1, 120 do
    paths[i] = string.format([[
  /things%d:
    post:
      parameters:
        - { name: limit, in: query, schema: { $ref: '#/components/schemas/Limit%d' } }
      requestBody:
        content:
          application/json:
            schema: { type: object, required: [n%d], properties: { n%d: { type: integer } } }
      responses:
        '200': { description: ok }
]], i, i, i, i)
  end
  local limits = {}
  for i = 1, 120 do
    limits[i] = string.format("    Limit%d: { type: integer, maximum: %d }\n", i, i)
  end
  local text = "openapi: 3.0.3\npaths:\n" .. table.concat(paths) .. "components:\n  schemas:\n" .. table.concat(limits)

  -- The library loaded again, and kept loaded while `run` runs: LuaJIT holds on to a closure only
  -- while it has seen its code instantiated once or twice, and the specs above did that many
  -- times with the copy they use.
  local function fresh(run)
    local loaded = {}
    for name, module in pairs(package.loaded) do
      if name:find("^apigenie%.openapi") then
        loaded[name] = module
      end
    end
    for name in pairs(loaded) do
      package.loaded[name] = nil
    end
    local ok, err = pcall(run, require("apigenie.openapi.loader"), require("apigenie.openapi.spec"))
    for name in pairs(package.loaded) do
      if name:find("^apigenie%.openapi") then
        package.loaded[name] = nil
      end
    end
    for name, module in pairs(loaded) do
      package.loaded[name] = module
    end
    assert(ok, err)
  end

  -- in a function of its own, so that no slot of the caller's frame keeps the spec
  local function use(fresh_loader, fresh_spec, options, alive)
    -- the code written for the schemas: its plans, its functions and their constants
    local code_writer = require("apigenie.openapi.schema_code")
    local new_code = code_writer.new
    code_writer.new = function(...)
      local code = new_code(...)
      alive[code] = true
      alive[code.F] = true
      return code
    end
    local doc, version = assert(fresh_loader.load(text))
    local spec = assert(fresh_spec.new(doc, version, options))
    alive[spec] = true
    alive[doc] = true
    for _ = 1, 3 do
      for i = 1, 120 do
        assert.is_true((spec:validate_request({ method = "POST", path = "/things" .. i, query = "limit=" .. i,
          headers = { ["content-type"] = "application/json" }, body = '{"n' .. i .. '":1}' })))
        assert.is_false((spec:validate_request({ method = "POST", path = "/things" .. i, query = "limit=" .. i + 1,
          headers = { ["content-type"] = "application/json" }, body = '{"n' .. i .. '":1}' })))
      end
    end
    -- with `lazy`, the schemas compile while they validate
    code_writer.new = new_code
    for _, validator in pairs(spec.validators) do
      if validator then
        alive[validator.fn] = true
      end
    end
  end

  for _, options in ipairs({ {}, { lazy = true } }) do
    it("is collected" .. (options.lazy and ", with lazy" or ""), function()
      fresh(function(fresh_loader, fresh_spec)
        local alive = setmetatable({}, { __mode = "k" })
        use(fresh_loader, fresh_spec, options, alive)
        collectgarbage()
        collectgarbage()
        assert.is_nil(next(alive))
      end)
    end)
  end
end)

describe("the document of a spec", function()
  local text = [[
openapi: 3.0.3
paths:
  /orders:
    get:
      parameters:
        - { name: page, in: query, schema: { $ref: '#/components/schemas/Page' } }
        - { name: ids, in: query, schema: { type: array, items: { $ref: '#/components/schemas/Id' } } }
      responses:
        '200':
          description: ok
          headers:
            X-Total: { schema: { $ref: '#/components/schemas/Page' } }
          content:
            application/json:
              schema: { $ref: '#/components/schemas/Order' }
    post:
      requestBody:
        content:
          application/x-www-form-urlencoded:
            schema: { $ref: '#/components/schemas/Order' }
          application/json:
            schema: { $ref: '#/components/schemas/Order' }
      responses:
        '201': { description: created }
components:
  schemas:
    Page: { type: integer, minimum: 1 }
    Id: { $ref: '#/components/schemas/Page' }
    Order:
      type: object
      required: [id]
      properties:
        id: { $ref: '#/components/schemas/Id' }
        paid: { type: boolean }
        note: { type: string, description: a long text nobody validates by }
    Unused: { type: object, properties: { a: { type: string } } }
]]

  -- in a function of its own, so that no slot of the caller's frame keeps the document
  local function compiled(options, alive)
    local doc, version = assert(loader.load(text))
    alive[doc] = true
    alive[doc.components.schemas.Unused] = true
    return assert(spec_mod.new(doc, version, options))
  end

  local function checks(spec)
    local get = { method = "GET", path = "/orders", query = "page=2&ids=3&ids=4" }
    local ok, result = spec:validate_request(get)
    assert.is_true(ok)
    local _, bad = spec:validate_request({ method = "GET", path = "/orders", query = "page=0&ids=3&ids=x" })
    assert.are.same({ "query.page minimum", "query.ids/1 type" }, errors_of(bad))
    local form = { ["content-type"] = "application/x-www-form-urlencoded" }
    assert.is_true((spec:validate_request({ method = "POST", path = "/orders", headers = form, body = "id=7&paid=true" })))
    -- one mistake a body: which of two properties is checked first differs from run to run
    _, bad = spec:validate_request({ method = "POST", path = "/orders", headers = form, body = "id=0&paid=true" })
    assert.are.same({ "body/id minimum" }, errors_of(bad))
    _, bad = spec:validate_request({ method = "POST", path = "/orders", headers = form, body = "id=7&paid=maybe" })
    assert.are.same({ "body/paid type" }, errors_of(bad))
    local json = { ["content-type"] = "application/json", ["x-total"] = "12" }
    assert.is_true((spec:validate_response(result, { status = 200, headers = json, body = '{"id":7}' })))
    json["x-total"] = "many"
    local _, checked = spec:validate_response(result, { status = 200, headers = json, body = '{"id":"7"}' })
    assert.are.same({ "response.body/id type", "response.header.X-Total type" }, errors_of(checked))
  end

  it("is let go once its schemas are compiled, and values are read as before", function()
    local alive = setmetatable({}, { __mode = "k" })
    local spec = compiled(nil, alive)
    collectgarbage()
    collectgarbage()
    assert.is_nil(next(alive))
    assert.is_nil(spec.doc)
    checks(spec)
  end)

  it("stays with keep_document and with lazy", function()
    for _, options in ipairs({ { keep_document = true }, { lazy = true } }) do
      local alive = setmetatable({}, { __mode = "k" })
      local spec = compiled(options, alive)
      collectgarbage()
      collectgarbage()
      assert.is_not_nil(spec.doc)
      assert.is_true(alive[spec.doc])
      assert.is_true(alive[spec.doc.components.schemas.Unused])
      assert.is_not_nil(spec.operations[1].responses[1].content[1].schema)
      checks(spec)
    end
  end)

  it("answers with every error for a schema whose recursion stops the search for them", function()
    local doc, version = assert(loader.load([[
openapi: 3.0.3
paths:
  /pets:
    post:
      requestBody:
        content:
          application/json:
            schema: { $ref: '#/components/schemas/Pet' }
      responses:
        '200': { description: ok }
components:
  schemas:
    Pet:
      type: object
      required: [name]
      properties: { name: { type: string } }
      oneOf: [{ $ref: '#/components/schemas/Cat' }]
    Cat:
      allOf: [{ $ref: '#/components/schemas/Pet' }]
]]))
    local spec = assert(spec_mod.new(doc, version, { all_errors = true }))
    local headers = { ["content-type"] = "application/json" }
    local ok, result = spec:validate_request({ method = "POST", path = "/pets", headers = headers, body = "{}" })
    assert.is_false(ok)
    assert.are.same({ "body required" }, errors_of(result))
    -- a value with nothing wrong before the recursion passes, as the comment of check_value says
    assert.is_true((spec:validate_request({ method = "POST", path = "/pets", headers = headers, body = '{"name":"x"}' })))
  end)
end)
