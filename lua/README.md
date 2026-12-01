# API Genie for Lua

A pure-Lua validator of HTTP requests and responses against OpenAPI 3.x and Swagger 2.0 documents,
for OpenResty and Kong (ADR-284, ADR-285). This folder is
self-contained: nothing in it reaches outside `packages/lua/`, so it can move to a repository of its
own by copying it.

| Folder | What it holds |
| --- | --- |
| `api-genie-openapi/` | The library (`require("apigenie.openapi")`), its rockspec and busted specs |
| `kong-plugin-apigenie-validator/` | The Kong plugin `apigenie-validator`, its rockspec and specs |
| `compare/` | The JSON Schema Test Suite runner and the comparisons with API Genie's `jv_schema` and validating proxy |
| `bench/` | The benchmarks against the other Lua validators and API Genie's native one ([bench/README.md](bench/README.md)) |
| `tools/run-specs.lua` | Runs the busted-style specs where busted isn't installed |

## Validating requests and responses

```lua
local openapi = require("apigenie.openapi")

local doc, version = assert(openapi.load(spec_text))      -- "2.0", "3.0" or "3.1" (3.2 reads as 3.1)
local spec = assert(openapi.compile_spec(doc, version, {
  formats = "assert",            -- or "annotate"
  reject_unknown_query = false,  -- an undeclared query parameter is an error
  strict_base_path = false,      -- paths must start with a server's path (Swagger's basePath)
  all_errors = false,            -- a value's first failure, or every one
  lazy = false,                  -- compile each schema on its first use (see below)
  share_results = false,         -- valid requests get their operation's one result (see below)
  keep_document = false,         -- keep the document in spec.doc (see below)
}))

local ok, result = spec:validate_request({
  method = "POST", path = "/v1/pets", query = "dryRun=true",
  headers = { ["content-type"] = "application/json" },   -- a value or a list of values per name
  body = '{"name":"Rex"}',
})
-- result.status: 400 (malformed), 404, 405 (result.allowed), 415 or 422
-- result.errors: { { where = "body", location = "body/name", code = "type", message = "..." } }

local ok, checked = spec:validate_response(result, {
  status = 200, headers = { ["content-type"] = "application/json" }, body = upstream_body,
})
-- checked.response: the declared response used ("200", "2XX", "default")
-- checked.errors and checked.warnings (an undeclared status other than 2xx only warns)
```

`compile_spec` compiles every schema the operations use and fails, naming each problem, on a
dangling or external `$ref` (bundle the spec with `apigenie bundle` first) or a pattern it can't
use; with `strict = false` they go into `spec.problems` instead.

Each schema is checked by Lua code written for it and loaded with `load()`, as jsonschema and
ljsonschema do (ADR-295). A valid value is checked against its schema 1.6 to 2.1 times faster than
with the closures before; a request or a response, of which the schemas' checks are under a tenth,
takes 0.8 to 1.1 times as long; and a document takes about twice as long to compile. No text
of the document becomes code: strings are escaped, the code runs in an empty environment, and its
size has bounds.

A compiled spec keeps what a check reads (ADR-290): schemas that accept the same values are one
function, operations share the parameters, bodies and responses they refer to, and the document
is let go, so `spec.doc` is nil. GitHub's description (1,281 operations) keeps 7.2 MB and
RealWorld Conduit 0.21 MB. A spec that is dropped is collected, with its code. With
`keep_document = true` `spec.doc` stays, for a caller that reads the document from the spec.

With `lazy = true` (ADR-288) it compiles no schema: each compiles when a request or a response
first needs it. A large document then loads faster (GitHub's description: 105 ms instead of 330),
at the price of a first check of a few milliseconds per operation and of memory: the document
stays, to compile from (19.7 MB instead of 7.2). A schema that can't be compiled is then found on
its first use, listed in `spec.problems`, and its values pass unchecked, so check the document
where it is deployed from, with `compile_spec` without `lazy`.

With `share_results = true` (ADR-289) a valid request makes no result: it gets its operation's,
and a valid response its declared response's, one table that every such check returns, with the
fields above and empty lists. That is 1.1 to 1.3 times faster on requests, for a caller that only
reads results: a shared result is read-only, and setting a field on it raises an error. A result
with errors or warnings is the caller's own either way. The Kong plugin turns the option on.

What is checked: routing (servers' paths, the most specific template, 404 and 405, and OpenAPI 3.2's
`query` and `additionalOperations` methods such as QUERY and COPY), path, query,
header and cookie parameters in every style, the Content-Type, JSON, urlencoded, multipart and text
bodies, status codes, response headers and bodies. Swagger 2.0's `body` and `formData`
parameters, `collectionFormat`, `consumes` and `produces` are read as `apigenie convert` reads
them.

Validating a value against one schema:

```lua
local pet = assert(openapi.compile_schema(doc, version, "/components/schemas/Pet", {
  usage = "request",       -- readOnly properties aren't required ("response": writeOnly)
  all_errors = false,      -- the first failure, or every one
}))
local ok, errors = pet:validate(value)
-- errors: { { instance_path = "/tags/0", schema_path = "#/components/schemas/Pet/...",
--             keyword = "type", message = "expected type string, found number" }, ... }
```

`apigenie.openapi.schema.compile(schema, options)` validates plain JSON Schemas too: draft 4, 6, 7,
2019-09, 2020-12, and OpenAPI's `oas30`, `oas31` and `swagger20` dialects. Values are what `cjson.decode`
returns with `decode_array_with_array_mt(true)` (arrays carry `cjson.array_mt`, null is
`cjson.null`). With the option `schema_paths = false` the errors carry no `schema_path`, and
schemas that accept the same values compile to one function (ADR-290): a schema with many equal
subschemas keeps less.

In an OpenAPI 3.1 document the schemas are JSON Schema 2020-12 in full (ADR-293): `$dynamicRef` and
`$dynamicAnchor`, `unevaluatedProperties` and `unevaluatedItems`, `prefixItems`, `dependentSchemas`
and `dependentRequired`, `const`, type arrays with `"null"`, and `$schema` in a schema changing the
dialect below it. `jsonSchemaDialect` may name 2020-12, the OpenAPI 3.1 dialect, 2019-09 or draft 4
to 7. A `$ref` may name a schema by the `$id` or `$anchor` it has anywhere in the document
(`https://example.com/schemas/pet`, `.../pet#tag`), not only by its place. `contentEncoding`,
`contentMediaType` and `contentSchema` are annotations, as 2020-12 makes them. A `$schema` that
names a custom meta-schema is read for its `$vocabulary` when the `resolve` option serves it:
without the validation or applicator vocabulary their keywords are ignored, and with
format-assertion `format` asserts.

API Genie's schema extension `x-apigenie-max-depth` works as it does in API Genie's other
validators: a schema with `x-apigenie-max-depth: N` fails a value whose arrays and objects nest more
than N levels (`[]` and `1` nest none, `[1]` and `{"a": {}}` one), with one error whose keyword (and
code) is `x-apigenie-max-depth`, and its other keywords don't check that value. Each schema counts
from the value it applies to, so in a recursive schema the check goes no deeper than N levels. It is
read in every dialect, but next to `$ref` OpenAPI 3.0, Swagger 2.0 and draft 7 and earlier ignore
it, as they ignore every sibling of `$ref`. A value other than a non-negative integer is a compile
error. There is no limit without it.

Not planned: the internationalized formats (`idn-*`, `iri*`, IDNA 2008 rules for A-labels in
`hostname`), external `$ref`s at run time, and security checks (Kong's authentication plugins do
them).

### Differences from API Genie's validating proxy

- Lua doesn't validate XML bodies, sequential media types (`application/jsonl`,
  `application/json-seq`, OpenAPI 3.2's `itemSchema`) or Server-Sent Events.
- Swagger 2.0's `discriminator` isn't turned into a `oneOf`.
- Two templates equally specific for a path are tried in sorted order, not document order.
- A Swagger 2.0 response referenced from an operation with its own `produces` takes the
  operation's media types, as the Swagger specification says; the proxy uses the document's.

## The Kong plugin

`apigenie-validator` (rock `kong-plugin-apigenie-validator`, ADR-286) validates each request of
the routes or services it is enabled on, and optionally the upstream's responses, with the
library above. It runs on Kong Gateway 3.4 to 3.13 (ADR-287); on 3.4 and 3.5, whose PCRE has no
UTF support, a pattern with `\p{...}`, a class range beyond ASCII, or `\S`, `\D` or `\W` inside a
class is refused when the plugin is configured.

```sh
luarocks install api-genie-openapi-dev-1.rockspec          # from api-genie-openapi/
luarocks install kong-plugin-apigenie-validator-dev-1.rockspec
luarocks install api-genie-openapi-native-dev-1.rockspec   # optional, from ../c/: engine = native
export KONG_PLUGINS=bundled,apigenie-validator
```

```yaml
# decK
plugins:
  - name: apigenie-validator
    route: pets
    config:
      spec: |                     # the document itself, bundled (no external $ref)
        openapi: 3.1.0
        ...
      validate_request: true
      validate_response: false    # true buffers the upstream's response
      mode: enforce               # or report: log only
      unknown_operations: reject  # or allow: pass requests the document has no operation for
      include_errors: true        # list the errors in the body of a rejection
```

| Option | Default | What it does |
| --- | --- | --- |
| `spec` | (required) | The OpenAPI 3.x or Swagger 2.0 document, JSON or YAML. A document the library can't use is refused when the plugin is configured. |
| `validate_request` | `true` | Validates the request in the `access` phase. |
| `validate_response` | `false` | Validates the upstream's response; turns on buffered proxying, so responses are no longer streamed. |
| `mode` | `enforce` | `enforce` answers an invalid request with 400, 404, 405 (with `Allow`), 413, 415 or 422 and an invalid response with 502; `report` only logs. |
| `unknown_operations` | `reject` | `allow` lets requests the document has no operation for (404, 405) through. |
| `reject_unknown_query` | `false` | An undeclared query parameter is an error. |
| `strict_base_path` | `false` | Paths must start with a server's path (Swagger's `basePath`); otherwise they may also start at the root. |
| `formats` | `assert` | `annotate` doesn't check `format`. |
| `all_errors` | `false` | Reports every failure of a value, not only the first. |
| `lazy_compile` | `false` | Compiles each schema when a request first needs it, not when a worker first uses the configuration: a faster start for a large document, which then keeps more memory, since the document stays to compile from (ADR-288, ADR-290). The document is still checked whole when the plugin is configured. |
| `include_errors` | `true` | Lists the errors (`location`, `code`, `message`) in the JSON body of a rejection. |
| `engine` | `lua` | `native` validates with `api-genie-openapi-native`, the C port of the library (`packages/c`, ADR-294) through LuaJIT's FFI: the same answers, responses two to three times faster, and the compiled document's memory outside the Lua heap. Its rock must be installed on the data planes; where it isn't, a configuration that asks for it answers 500 in `enforce` mode and logs why. |
| `max_body_size` | `8388608` | The largest request body read from the temporary file Nginx writes a body larger than `client_body_buffer_size` to; a larger one is refused with 413 in `enforce` mode. |

The path validated is the one the client sent (`kong.request.get_path()`), before a route's
`strip_path`, so the document describes the API as clients see it. Errors and warnings go to
Kong's log. A rejection's body is `{ "message": "...", "errors": [ ... ] }`.

## Requirements

LuaJIT 2.1 (or Lua 5.1+), `lua-cjson`, `lyaml` for YAML, and PCRE2 for patterns: `ngx.re` in
OpenResty and Kong, `lrexlib-pcre2` elsewhere. The rock doesn't list `lua-cjson`, which OpenResty
and Kong build in: outside them, install it as well. Where `ngx.re`'s PCRE has no UTF support (Kong
3.4 and 3.5), patterns run in byte mode with the same verdicts, and the few that can't are refused
(ADR-287).

## Testing

```sh
cd packages/lua
luajit tools/run-specs.lua api-genie-openapi/spec/*_spec.lua kong-plugin-apigenie-validator/spec/*_spec.lua
# or busted, in api-genie-openapi/ and kong-plugin-apigenie-validator/

# The JSON Schema Test Suite (tag Test-JSON-Schema-Acceptance-1.041): drafts 4, 6, 7, 2019-09 and
# 2020-12 with their optional tests, meta-schemas from jv_schema
luajit compare/test-suite.lua <suite checkout> ../../src/spec/jv_schema/resources

# Verdict by verdict against jv_schema; build jv_schema_check with -DWITH_TOOLS=ON first
luajit compare/jv-schema.lua --tool <build>/src/spec/jv_schema/tools/jv_schema_check \
  --suite <suite checkout> --meta ../../src/spec/jv_schema/resources \
  --out <build>/lua-compare ../../data ../../tests/cli

# Requests and responses against the validating proxy; build contract_check with -DWITH_TOOLS=ON
luajit compare/requests.lua --tool <build>/src/contract/openapi_mock/tools/contract_check \
  --out <build>/lua-compare-requests ../../data ../../tests/cli
```

`compare/test-suite-skips.lua` lists every Test Suite case that is skipped and why; a skip that
stops matching fails the run. `compare/jv-schema.lua` writes `report.md` and `compare/requests.lua`
`requests-report.md`, with each disagreement.

## License

MIT, see `api-genie-openapi/LICENSE`.
