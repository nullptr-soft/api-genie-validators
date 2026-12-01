# API Genie for C

A C port of the Lua library `api-genie-openapi` (`packages/lua`, ADR-284, ADR-285, ADR-293): it
validates HTTP requests and responses, and JSON values, against OpenAPI 3.0, 3.1 and 3.2 and
Swagger 2.0 documents with the same rules, error codes and messages. Gateways load it through
LuaJIT's FFI as `apigenie.openapi.native`, with the Lua library's API, so the Kong plugin
`apigenie-validator` runs on it with `engine = "native"` (ADR-294). Other programs link it.

C11, one dependency: PCRE2 (`libpcre2-8`), for patterns. Like `packages/lua`, this folder is
self-contained: nothing in it reaches outside `packages/c/` but the Lua library, which the FFI
module loads documents with, and the comparison scripts, which run the two side by side.

| Path | What it holds |
| --- | --- |
| `include/apigenie_openapi.h` | The public API |
| `src/` | The library: JSON reader (`json.c`), ECMA-262 patterns on PCRE2 (`regex.c`), formats, the schema compiler and validator (`schema.c`), the `$id` index of a document (`ids.c`), routing (`router.c`), media types, parameters and bodies (`params.c`), specs (`spec.c`) |
| `lua/apigenie/openapi/native.lua` | The LuaJIT FFI module `apigenie.openapi.native` |
| `api-genie-openapi-native-dev-1.rockspec` | The rock: the FFI module and the library as `apigenie.openapi.native_c` |
| `tests/` | Unit tests (`tests.c`) and the JSON Schema Test Suite runner (`test_suite.c`, with its skips) |
| `fuzz/` | libFuzzer targets: JSON, patterns, schemas, requests against a fixed spec, whole specs |
| `compare/` | The comparisons with the Lua library: `differential.lua`, `shadow.lua`, `fixtures.lua` |
| `bench/bench.c` | Times the C library alone on a workload of `packages/lua/bench` |

## In Lua (LuaJIT, OpenResty, Kong)

```lua
local openapi = require("apigenie.openapi.native")   -- instead of require("apigenie.openapi")

local doc, version = assert(openapi.load(spec_text))
local spec = assert(openapi.compile_spec(doc, version, { all_errors = false }))
local ok, result = spec:validate_request({ method = "POST", path = "/v1/pets",
  headers = { ["content-type"] = "application/json" }, body = '{"name":"Rex"}' })
local ok, checked = spec:validate_response(result, { status = 200, headers = upstream_headers, body = body })
```

`compile_spec`, `find_operation`, `validate_request`, `validate_response`, `compile_schema` and
`validate` take and return what the Lua library's do. Headers may be a table of name to value or
list of values, a table that only answers lookups by name (Kong's buffered response headers), or a
function from a name to a list. Each Lua state has one context, the scratch memory of its
validations.

```sh
luarocks install api-genie-openapi-dev-1.rockspec          # from packages/lua/api-genie-openapi
luarocks install api-genie-openapi-native-dev-1.rockspec   # from packages/c; needs PCRE2's headers
```

## In C

```c
#include "apigenie_openapi.h"

char* err = NULL;
apg_spec* spec = apg_spec_compile(json, json_len, NULL, &err);   /* NULL and a message on failure */
apg_context* ctx = apg_context_new(NULL);                          /* one per thread */
apg_request req = { .method = "GET", .method_len = 3, .path = "/v1/pets/1", .path_len = 10 };
apg_result result;
if (!apg_validate_request(spec, ctx, &req, &result))
    for (size_t i = 0; i < result.error_count; i++)
        printf("%d %s %s: %s\n", result.status, result.errors[i].location, result.errors[i].code,
            result.errors[i].message);
apg_context_free(ctx);
apg_spec_free(spec);
apg_free(err);
```

A compiled spec or schema is immutable and shared by threads; each thread validates with its own
context, and what a validation returns stays valid until the next call with that context. The
header has the whole API, with `apg_find_operation`, `apg_validate_response`, `apg_spec_operation`
(an operation's method, path, id and the headers it reads), `apg_document_version` and
`apg_schema_compile` / `apg_schema_validate`.

## Limits

Every validation is bounded, whatever the document and the message (`apg_limits`, given to
`apg_context_new`):

| Limit | Default | When it is reached |
| --- | --- | --- |
| `scratch_bytes` | 64 MiB | The memory of one validation: the decoded body, errors, annotations. The validation stops and answers 413 `too-large`. |
| `max_json_depth` | 1000 (at most 2,000) | Arrays and objects nested in a body: malformed JSON, 400. |
| `max_ref_depth` | 256 (at most 1,000) | References nested in one evaluation: the schema's error. A reference that comes back to its own evaluation of the same value stops the validation (`$ref`). |
| `max_steps_per_value` | 32 | The work one validation may do, in steps. Evaluating a subschema costs one step plus the value's own size: a step per item of an array, per member of an object and per 64 bytes of its keys, per 64 bytes of a string. A pattern pays for the work it does: before each item that may read much (every atom and assertion, `^` included, but a literal within 16 bytes of the last one metered; the end of a lookaround), PCRE2 calls a meter, which counts the item and the bytes the position moved (what a repeat, a lookaround or a back reference read), all priced at the pattern's costliest class (one with a long list of characters past U+00FF, which PCRE2 tests one by one, costs more), and charges up front what the item may read and then fail without moving (up to 4 bytes per character of a repeat's minimum, a back reference's group as many times as it repeats); every search pays a step and a unit per 16 bytes of the string before it starts, for the call and what PCRE2 does outside the meter, and isn't started when what is left can't pay for that; the meter stops the match when it reaches what is left of the budget, and a step is 8 items or 128 bytes. The budget is about a million steps, then this many more, and two more for each time nested `allOf`, `anyOf` and `oneOf` evaluate a value (their widths multiplied, up to 128, or the width of the document's widest one), per unit of the instance's size, counted the same way; 0 for no limit. A schema whose `oneOf` or `anyOf` branches each walk the same subtree costs time exponential in the value's depth, and a pattern such as `[a-z]{2,}[0-9]`, `[a-z]{60000}` or `(a+)\1[0-9]` time quadratic or cubic in the string's length; past the budget the value fails with `too-costly`. In the comparisons below, no value larger than 50 units needed more than 21 steps per unit, 10,000 items of a 60-kind `oneOf` pass, and so do 6,000 items of a 10-kind `oneOf` whose values are each one of 10 kinds. The worst bodies found, a tree of `oneOf` nodes and strings against patterns like these, take about 0.07 s per MB on one core, after the floor's million steps, which cost up to about 0.15 s when patterns spend them (15 ms in schemas); bodies of many short strings or keys, each searched by a costly pattern or by many `patternProperties`, up to about 0.3 to 0.45 s per MB; size this and the gateway's body limit together. |
| `max_errors` | 1000 | Errors kept per value with `all_errors`. |
| `regex_match_limit`, `regex_depth_limit`, `regex_heap_limit_kib`, `regex_jit_stack` | 1,000,000 steps, 10,000, 20,000 KiB, 256 KiB | The most one search may get. A pattern that would backtrack longer fails with "string is too costly to match against pattern". |

The library keeps no global state but the random key of its hash function, made once; it
allocates from arenas it frees whole, and never reads past a length it was given: strings need no
terminating NUL. Compiling bounds a document the same way
(JSON nesting, references), and a schema with `x-apigenie-max-depth` bounds the values it takes.

## Differences from the Lua library

- **JSON is RFC 8259.** Bodies with `NaN`, `Infinity`, hexadecimal or signed numbers, leading
  zeros or a trailing `.`, which lua-cjson reads, are malformed (400). Bytes that aren't UTF-8
  are read, as lua-cjson reads them; a pattern can't match them.
- **Without `all_errors`, the first error can be another one.** The Lua library checks an
  object's members in the order of its hash table, the C library in the order of the JSON text,
  so of several failures each may report a different first. With `all_errors` both report the
  same set.
- `custom_formats` aren't supported: `compile_spec` and `compile_schema` refuse them.
- `lazy`, `share_results` and `keep_document` are accepted and change nothing: a spec is compiled
  whole, results are always fresh tables, and `spec.doc` is nil.
- A schema's errors from `Validator:validate` have no `causes`.
- A message that quotes a NUL byte writes it as `\0`, since results are C strings.
- A validation that runs out of steps (`max_steps_per_value`), in its schemas or in a pattern,
  fails with `too-costly`, where the Lua library, which has no such limit, keeps going.
- A pattern whose compiled code passes PCRE2's limit with the meter's callouts is refused (as
  "not supported"): about 2,500 alternatives of 7 characters, or a group repeated more than about
  3,000 times, about half of what compiles without them.
- The compiled document's memory is C memory, outside the Lua heap and `collectgarbage("count")`.

## Testing

```sh
cmake -S packages/c -B <build dir> -DCMAKE_BUILD_TYPE=Release \
  -DAPG_TEST_SUITE_DIR=<JSON Schema Test Suite checkout> -DAPG_META_SCHEMA_DIR=src/spec/jv_schema/resources
cmake --build <build dir> && ctest --test-dir <build dir>
# -DAPG_SANITIZE=ON for AddressSanitizer and UndefinedBehaviorSanitizer

# The libFuzzer targets (Clang), each on a corpus folder
CC=clang cmake -S packages/c -B <fuzz build dir> -DAPG_FUZZ=ON -DAPG_SANITIZE=ON -DAPG_TESTS=OFF
cmake --build <fuzz build dir> && <fuzz build dir>/fuzz_spec -max_total_time=600 <corpus>

# Against the Lua library, with the library built as <dir>/apigenie/openapi/native_c.so
export LUA_CPATH="<dir>/?.so;;"
luajit packages/c/compare/differential.lua --options all_errors,reject_unknown_query --mutate 5 \
  data tests/real_world tests/conformance
luajit packages/c/compare/fixtures.lua
luajit -e 'package.path="packages/c/compare/?.lua;"..package.path' -lshadow packages/lua/tools/run-specs.lua \
  packages/lua/api-genie-openapi/spec/*_spec.lua packages/lua/kong-plugin-apigenie-validator/spec/*_spec.lua
```

`differential.lua` builds the requests and responses of `packages/lua/compare/cases.lua` for every
operation of the documents found (and, with `--mutate N`, N random mutations of each) and compares
the two libraries' answers whole. `shadow.lua` runs the C library next to the Lua library in the
Lua specs, on every document and message they use. `fixtures.lua` runs the Lua library's
engine-neutral OpenAPI 3.1 and `x-apigenie-max-depth` fixtures. `tests/test-suite-skips.txt` lists
the Test Suite cases skipped, with the reason, the same as the Lua library's.

The benchmarks are those of `packages/lua/bench`, with `--validator apigenie-native`
(`LUA_PATH` with `packages/c/lua/?.lua`); `bench/bench.c` times the C library alone on the same
workloads.

## License

MIT, see `LICENSE`.
