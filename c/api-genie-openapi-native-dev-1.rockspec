rockspec_format = "3.0"
package = "api-genie-openapi-native"
version = "dev-1"
source = {
  url = "git+https://github.com/mykulyak/api-tools.git",
}
description = {
  summary = "OpenAPI 3.x and Swagger 2.0 request and response validation in C, for LuaJIT, OpenResty and Kong",
  detailed = [[
    The C port of api-genie-openapi (ADR-294), loaded through LuaJIT's FFI as
    apigenie.openapi.native: the same rules, error codes and messages, with the same API
    (compile_spec, validate_request, validate_response, find_operation, compile_schema). Strict
    RFC 8259 JSON bodies, bounded memory and recursion, and pattern matching with PCRE2's limits.
    The Kong plugin apigenie-validator uses it with `engine = "native"`.
  ]],
  homepage = "https://api-genie.dev",
  license = "MIT",
}
dependencies = {
  "lua >= 5.1",
  -- the loader (JSON and YAML) and the dialect of a document come from the Lua library
  "api-genie-openapi",
}
external_dependencies = {
  PCRE2 = { header = "pcre2.h", library = "pcre2-8" },
}
build = {
  type = "builtin",
  modules = {
    ["apigenie.openapi.native"] = "lua/apigenie/openapi/native.lua",
    -- a plain shared library that native.lua loads with ffi.load, not a Lua C module
    ["apigenie.openapi.native_c"] = {
      sources = {
        "src/api.c",
        "src/formats.c",
        "src/ids.c",
        "src/json.c",
        "src/media.c",
        "src/params.c",
        "src/regex.c",
        "src/router.c",
        "src/schema.c",
        "src/spec.c",
        "src/uri.c",
        "src/util.c",
      },
      defines = { "APG_BUILDING", "_DEFAULT_SOURCE", "_GNU_SOURCE" },
      incdirs = { "include", "src", "$(PCRE2_INCDIR)" },
      libdirs = { "$(PCRE2_LIBDIR)" },
      libraries = { "pcre2-8", "m" },
    },
  },
}
