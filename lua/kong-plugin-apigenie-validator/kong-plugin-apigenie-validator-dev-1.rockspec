rockspec_format = "3.0"
package = "kong-plugin-apigenie-validator"
version = "dev-1"
source = {
  url = "git+https://github.com/mykulyak/api-tools.git",
}
description = {
  summary = "Kong plugin that validates requests and responses against OpenAPI 3.x and Swagger 2.0",
  detailed = [[
    apigenie-validator checks each request a Kong route receives, and optionally the upstream's
    response, against an OpenAPI 3.0, 3.1 or 3.2 or Swagger 2.0 document: routing, parameters,
    content types, bodies, status codes and response headers. It rejects what doesn't match, or
    only logs it, with the api-genie-openapi library. Pure Lua, for Kong Gateway 3.x and Konnect
    data planes.
  ]],
  homepage = "https://api-genie.dev",
  license = "MIT",
}
dependencies = {
  "lua >= 5.1",
  "api-genie-openapi",
}
test_dependencies = {
  "busted",
}
test = {
  type = "busted",
}
build = {
  type = "builtin",
  modules = {
    ["kong.plugins.apigenie-validator.handler"] = "kong/plugins/apigenie-validator/handler.lua",
    ["kong.plugins.apigenie-validator.schema"] = "kong/plugins/apigenie-validator/schema.lua",
  },
}
