# API Genie Validators

Standalone OpenAPI and JSON Schema validators originally developed as part of the [API Genie](https://api-genie.dev) project.

Validate HTTP requests and responses against OpenAPI 3.0, 3.1, and 3.2 or Swagger 2.0 documents. You can also validate JSON values directly against a schema without an HTTP request.

## Choose an implementation

| Implementation | When to use it |
| --- | --- |
| [Lua validator](lua/README.md) | Use `apigenie.openapi` in Lua or OpenResty to validate HTTP messages and JSON values. |
| [C validator](c/README.md) | Link the native library from C or use it from LuaJIT through `apigenie.openapi.native`. |
| [Kong Gateway plugin](lua/README.md#the-kong-plugin) | Validate requests and optionally upstream responses at the gateway. The plugin uses Lua by default and can use the native engine. |

## Get started

### Lua

From the repository root, install the Lua library with LuaRocks:

```sh
cd lua/api-genie-openapi
luarocks make api-genie-openapi-dev-1.rockspec
```

Outside OpenResty and Kong, install `lua-cjson` separately. See the [Lua guide](lua/README.md) for request, response, and schema validation examples.

### C

With a C11 compiler, CMake, `pkg-config`, and PCRE2 installed, build and run the unit tests from the repository root:

```sh
cmake -S c -B build/c -DCMAKE_BUILD_TYPE=Release
cmake --build build/c
ctest --test-dir build/c --output-on-failure
```

See the [C guide](c/README.md) and [public header](c/include/apigenie_openapi.h) for API usage.

## License

MIT: [C library](c/LICENSE), [Lua library](lua/api-genie-openapi/LICENSE), and [Kong plugin](lua/kong-plugin-apigenie-validator/LICENSE).