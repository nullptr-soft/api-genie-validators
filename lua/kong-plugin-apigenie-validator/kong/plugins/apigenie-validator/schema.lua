-- The configuration of the apigenie-validator plugin (ADR-286).

local typedefs = require("kong.db.schema.typedefs")

-- Refuses a document the library can't use, so the mistake shows when the plugin is configured,
-- not on the first request. Where the library isn't installed (a control plane that only knows
-- the schema), the check is left to the data plane.
local function check_with(module, text)
  local ok, openapi = pcall(require, module)
  if not ok then
    return true
  end
  local doc, version = openapi.load(text)
  if not doc then
    return nil, version
  end
  local spec, err = openapi.compile_spec(doc, version)
  if not spec then
    return nil, err
  end
  return true
end

local function check_spec(text)
  return check_with("apigenie.openapi", text)
end

-- With the native engine the document is compiled by it too, where it is installed.
local function check_engine(config)
  if config.engine ~= "native" or type(config.spec) ~= "string" then
    return true
  end
  return check_with("apigenie.openapi.native", config.spec)
end

return {
  name = "apigenie-validator",
  fields = {
    { consumer = typedefs.no_consumer },
    { protocols = typedefs.protocols_http },
    {
      config = {
        type = "record",
        fields = {
          -- the OpenAPI 3.x or Swagger 2.0 document, JSON or YAML, bundled (no external $ref)
          { spec = { type = "string", required = true, custom_validator = check_spec } },
          { validate_request = { type = "boolean", required = true, default = true } },
          -- buffers the upstream's response to read it whole
          { validate_response = { type = "boolean", required = true, default = false } },
          -- "enforce" answers an invalid request with 4xx and an invalid response with 502;
          -- "report" only logs
          { mode = { type = "string", required = true, default = "enforce", one_of = { "enforce", "report" } } },
          -- what to do with a request the document has no operation for (404 or 405)
          { unknown_operations = { type = "string", required = true, default = "reject",
            one_of = { "reject", "allow" } } },
          { reject_unknown_query = { type = "boolean", required = true, default = false } },
          -- paths must start with a server's path (Swagger's basePath)
          { strict_base_path = { type = "boolean", required = true, default = false } },
          { formats = { type = "string", required = true, default = "assert", one_of = { "assert", "annotate" } } },
          -- every failure of a value, not only the first
          { all_errors = { type = "boolean", required = true, default = false } },
          -- compiles each schema when a request first needs it, not when a worker first uses the
          -- configuration: a faster start for a large document, which keeps more memory
          { lazy_compile = { type = "boolean", required = true, default = false } },
          -- lists the errors in the body of a rejection, not only in the log
          { include_errors = { type = "boolean", required = true, default = true } },
          -- "lua" validates with api-genie-openapi; "native" with its C port,
          -- api-genie-openapi-native (ADR-294), which must be installed on the data planes
          { engine = { type = "string", required = true, default = "lua", one_of = { "lua", "native" } } },
          -- the largest request body read from Nginx's temporary file, in bytes
          { max_body_size = { type = "integer", required = true, default = 8388608, between = { 0, 1073741824 } } },
        },
        entity_checks = {
          { custom_entity_check = { field_sources = { "spec", "engine" }, fn = check_engine } },
        },
      },
    },
  },
}
