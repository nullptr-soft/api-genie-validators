-- OpenAPI 3.1 documents and the answers to requests and responses against them, as data that any
-- engine with the API of `apigenie.openapi` can run (`oas31_spec.lua` runs it). Each case has a
-- request and the errors expected for it ("<location> <code>", sorted; none for a valid one), and
-- may have a response to the request with its errors.

local JSON = { ["content-type"] = "application/json" }

local function post(path, body)
  return { method = "POST", path = path, headers = JSON, body = body }
end

local function dialect_document(dialect, schema)
  return [[
openapi: 3.1.0
info: { title: T, version: '1' }
]] .. (dialect and ("jsonSchemaDialect: " .. dialect .. "\n") or "") .. [[
paths:
  /things:
    post:
      requestBody:
        content:
          application/json:
            schema: ]] .. schema .. [[

      responses:
        '201': { description: Created. }
]]
end

local STORE = [[
openapi: 3.1.0
info: { title: Store, version: '1' }
paths:
  /pets:
    get:
      parameters:
        - { name: limit, in: query, schema: { $ref: 'https://example.com/schemas/limit' } }
      responses:
        '200': { description: Pets. }
    post:
      requestBody:
        required: true
        content:
          application/json:
            schema: { $ref: 'https://example.com/schemas/pet' }
      responses:
        '201': { description: Created. }
  /tags:
    post:
      requestBody:
        content:
          application/json:
            schema: { $ref: 'https://example.com/schemas/pet#tag' }
      responses:
        '201': { description: Created. }
  /tree:
    post:
      requestBody:
        content:
          application/json:
            schema: { $ref: '#/components/schemas/StrictTree' }
      responses:
        '201': { description: Created. }
  /shapes:
    post:
      requestBody:
        content:
          application/json:
            schema: { $ref: '#/components/schemas/Shape' }
      responses:
        '201': { description: Created. }
  /points:
    post:
      requestBody:
        content:
          application/json:
            schema: { $ref: '#/components/schemas/Point' }
      responses:
        '201': { description: Created. }
  /files:
    post:
      requestBody:
        content:
          application/octet-stream: {}
          text/plain:
            schema: { type: string, contentEncoding: base64, contentMediaType: image/png }
      responses:
        '201': { description: Created. }
  /orders/{id}:
    $ref: '#/components/pathItems/Order'
webhooks:
  newPet:
    post:
      requestBody:
        content:
          application/json:
            schema: { $ref: 'https://example.com/schemas/pet' }
      responses:
        '200': { description: Received. }
components:
  pathItems:
    Order:
      parameters:
        - $ref: '#/components/parameters/OrderId'
          description: The order's id, overriding the component's description.
      get:
        responses:
          '200':
            description: An order.
            content:
              application/json:
                schema:
                  type: object
                  required: [id, note]
                  properties:
                    id: { type: integer }
                    note: { type: [string, 'null'] }
  parameters:
    OrderId: { name: id, in: path, required: true, description: An id., schema: { type: integer, minimum: 1 } }
  schemas:
    Limit: { $id: 'https://example.com/schemas/limit', type: integer, maximum: 50 }
    Pet:
      $id: https://example.com/schemas/pet
      type: object
      required: [name]
      properties:
        name: { type: string, minLength: 1 }
        tags: { type: array, items: { $ref: '#tag' } }
        kind: { const: pet }
      unevaluatedProperties: false
      $defs:
        Tag:
          $anchor: tag
          type: string
          maxLength: 8
    Tree:
      $id: https://example.com/schemas/tree
      $dynamicAnchor: node
      type: object
      properties:
        data: true
        children: { type: array, items: { $dynamicRef: '#node' } }
    StrictTree:
      $id: https://example.com/schemas/strict-tree
      $dynamicAnchor: node
      $ref: tree
      unevaluatedProperties: false
    Shape:
      type: object
      required: [kind]
      properties:
        kind: { type: string }
      dependentRequired:
        radius: [kind]
      dependentSchemas:
        width:
          required: [height]
      if: { properties: { kind: { const: circle } } }
      then: { required: [radius] }
      else: { not: { required: [radius] } }
    Point:
      type: array
      prefixItems: [{ type: number }, { type: number }]
      items: false
      minItems: 2
]]

local documents = {
  {
    name = "references to $id and $anchor, $dynamicRef, Path Item references and webhooks",
    document = STORE,
    cases = {
      { it = "names a schema by its $id", request = post("/pets", '{"name":"Rex","tags":["a"],"kind":"pet"}'),
        errors = {} },
      { it = "checks unevaluatedProperties of a schema named by its $id", request = post("/pets", '{"name":"Rex","age":3}'),
        errors = { "body unevaluatedProperties" } },
      { it = "names a schema by its $anchor inside a resource",
        request = post("/pets", '{"name":"Rex","tags":["much too long"]}'), errors = { "body/tags/0 maxLength" } },
      { it = "names a schema by the $anchor of another resource", request = post("/tags", '"far too long"'),
        errors = { "body maxLength" } },
      { it = "reads a parameter whose schema is named by its $id",
        request = { method = "GET", path = "/pets", query = "limit=5" }, errors = {} },
      { it = "checks a parameter whose schema is named by its $id",
        request = { method = "GET", path = "/pets", query = "limit=500" }, errors = { "query.limit maximum" } },
      { it = "follows $dynamicRef", request = post("/tree", '{"data":1,"children":[{"data":2,"children":[]}]}'),
        errors = {} },
      { it = "follows $dynamicRef into the outermost resource, however deep",
        request = post("/tree", '{"children":[{"children":[{"extra":1}]}]}'),
        errors = { "body/children/0/children/0 unevaluatedProperties" } },
      { it = "takes the then branch", request = post("/shapes", '{"kind":"circle","radius":1}'), errors = {} },
      { it = "checks dependentSchemas", request = post("/shapes", '{"kind":"box","width":1,"height":2}'),
        errors = {} },
      { it = "fails the then branch", request = post("/shapes", '{"kind":"circle"}'), errors = { "body required" } },
      { it = "fails dependentSchemas", request = post("/shapes", '{"kind":"box","width":1}'),
        errors = { "body required" } },
      { it = "fails the else branch", request = post("/shapes", '{"kind":"box","radius":1}'),
        errors = { "body not" } },
      { it = "checks prefixItems", request = post("/points", "[1, 2.5]"), errors = {} },
      { it = "checks items: false after prefixItems", request = post("/points", "[1, 2, 3]"),
        errors = { "body/2 false" } },
      { it = "fails prefixItems", request = post("/points", '[1, "2"]'), errors = { "body/1 type" } },
      { it = "reads a Path Item reference and a Reference Object with a description",
        request = { method = "GET", path = "/orders/0" }, errors = { "path.id minimum" } },
      { it = "accepts null for a type array with null", request = { method = "GET", path = "/orders/7" }, errors = {},
        response = { status = 200, headers = JSON, body = '{"id":7,"note":null}' }, response_errors = {} },
      { it = "checks a type array with null", request = { method = "GET", path = "/orders/7" }, errors = {},
        response = { status = 200, headers = JSON, body = '{"id":7,"note":1}' },
        response_errors = { "response.body/note type" } },
      { it = "leaves contentEncoding and contentMediaType as annotations",
        request = { method = "POST", path = "/files", headers = { ["content-type"] = "text/plain" },
          body = "not base64!" }, errors = {} },
      { it = "takes any body without a schema",
        request = { method = "POST", path = "/files", headers = { ["content-type"] = "application/octet-stream" },
          body = "\0\1\2" }, errors = {} },
    },
  },
  {
    name = "jsonSchemaDialect naming draft 2019-09",
    document = dialect_document("https://json-schema.org/draft/2019-09/schema",
      "{ type: array, items: [{ type: string }], additionalItems: false }"),
    cases = {
      { it = "checks items by position", request = post("/things", '["a"]'), errors = {} },
      { it = "fails an item by position", request = post("/things", "[1]"), errors = { "body/0 type" } },
      { it = "checks additionalItems", request = post("/things", '["a", "b"]'), errors = { "body/1 false" } },
    },
  },
  {
    name = "a schema's $schema naming draft 4",
    document = dialect_document(nil, "{ $schema: 'http://json-schema.org/draft-04/schema#', type: object, "
      .. "properties: { n: { type: number, minimum: 1, exclusiveMinimum: true } } }"),
    cases = {
      { it = "reads exclusiveMinimum as draft 4 does", request = post("/things", '{"n":2}'), errors = {} },
      { it = "fails exclusiveMinimum as draft 4 does", request = post("/things", '{"n":1}'),
        errors = { "body/n exclusiveMinimum" } },
    },
  },
}

documents[#documents + 1] = {
  name = "x-apigenie-max-depth on a request body",
  document = dialect_document(nil, "{ $ref: '#/components/schemas/Node', x-apigenie-max-depth: 2 }") .. [[
components:
  schemas:
    Node:
      type: object
      properties:
        children: { type: array, items: { $ref: '#/components/schemas/Node' } }
]],
  cases = {
    { it = "accepts a value within the limit", request = post("/things", '{"children":[{}]}'), errors = {} },
    { it = "rejects a value nested deeper than the limit", request = post("/things", '{"children":[{"children":[]}]}'),
      errors = { "body x-apigenie-max-depth" } },
  },
}

-- the OpenAPI 3.1 dialect's own URIs, and 2020-12's
for _, uri in ipairs({ "https://spec.openapis.org/oas/3.1/dialect/base",
  "https://spec.openapis.org/oas/3.1/dialect/2024-11-10", "https://json-schema.org/draft/2020-12/schema" }) do
  documents[#documents + 1] = {
    name = "jsonSchemaDialect " .. uri,
    document = dialect_document(uri, "{ type: [integer, 'null'], exclusiveMinimum: 0 }"),
    cases = {
      { it = "accepts null", request = post("/things", "null"), errors = {} },
      { it = "accepts an integer", request = post("/things", "1"), errors = {} },
      { it = "checks a numeric exclusiveMinimum", request = post("/things", "0"), errors = { "body exclusiveMinimum" } },
    },
  }
end

return documents
