rockspec_format = "3.0"
package = "api-genie-openapi"
version = "dev-1"
source = {
  url = "git+https://github.com/mykulyak/api-tools.git",
}
description = {
  summary = "OpenAPI 3.x and Swagger 2.0 request and response validation for Lua, OpenResty and Kong",
  detailed = [[
    Loads OpenAPI 3.0, 3.1 and 3.2 and Swagger 2.0 documents from JSON or YAML, validates values
    against their schemas (JSON Schema draft 4 to 7, 2019-09 and 2020-12, with ECMA-262 patterns
    on PCRE2 and the OpenAPI formats), and validates HTTP requests and responses against the
    operations: routing,
    path, query, header and cookie parameters, content types, JSON, form and multipart bodies,
    status codes and response headers.
  ]],
  homepage = "https://api-genie.dev",
  license = "MIT",
}
-- lua-cjson isn't listed: OpenResty and Kong build it in (it isn't a rock there, so listing it
-- makes luarocks build a second copy); elsewhere install it next to this rock.
dependencies = {
  "lua >= 5.1",
  "lyaml",
}
test_dependencies = {
  "busted",
  "lua-cjson",
  "lrexlib-pcre2",
}
test = {
  type = "busted",
}
build = {
  type = "builtin",
  modules = {
    ["apigenie.openapi"] = "src/apigenie/openapi.lua",
    ["apigenie.openapi.formats"] = "src/apigenie/openapi/formats.lua",
    ["apigenie.openapi.ids"] = "src/apigenie/openapi/ids.lua",
    ["apigenie.openapi.loader"] = "src/apigenie/openapi/loader.lua",
    ["apigenie.openapi.media"] = "src/apigenie/openapi/media.lua",
    ["apigenie.openapi.params"] = "src/apigenie/openapi/params.lua",
    ["apigenie.openapi.pointer"] = "src/apigenie/openapi/pointer.lua",
    ["apigenie.openapi.regex"] = "src/apigenie/openapi/regex.lua",
    ["apigenie.openapi.router"] = "src/apigenie/openapi/router.lua",
    ["apigenie.openapi.schema"] = "src/apigenie/openapi/schema.lua",
    ["apigenie.openapi.schema_code"] = "src/apigenie/openapi/schema_code.lua",
    ["apigenie.openapi.spec"] = "src/apigenie/openapi/spec.lua",
    ["apigenie.openapi.uri"] = "src/apigenie/openapi/uri.lua",
    ["apigenie.openapi.value"] = "src/apigenie/openapi/value.lua",
  },
}
