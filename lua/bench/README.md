# Benchmarks of the Lua OpenAPI validators

Times API Genie's Lua validator (`apigenie.openapi`, `../api-genie-openapi`) against the
open-source OpenAPI and JSON Schema validators for OpenResty and Kong, and against API Genie's
native C++ validator, on the same requests, responses and schemas. Like the rest of
`packages/lua/`, nothing here reaches outside the folder: the documents, the other validators and
the native tools are given on the command line or found on `LUA_PATH`.
A shorter version in Polish is in [README.pl.md](README.pl.md).

## What is compared

Request validators (method, path, parameters, body; responses where they do them):

| Name in the report | What it is | Documents | Responses | Notes |
| --- | --- | --- | --- | --- |
| API Genie (Lua) | `apigenie.openapi`, pure Lua | OpenAPI 3.0, 3.1, Swagger 2.0 | yes | `validators/apigenie.lua` |
| lua-resty-openapi-validator | api7's validator, the engine of Apache APISIX's `oas-validator` plugin; pure Lua on api7's `jsonschema` | OpenAPI 3.0, 3.1 (as draft 7, so no `unevaluatedProperties`) | no | needs OpenResty (`resty.radixtree`, `ngx.re`) |
| lua-oasvalidator | a Lua binding of the C++ library cpp-oasvalidator (RapidJSON), with a Kong plugin | OpenAPI 3.x, JSON files only | no | routes without the servers' path |
| API Genie (C, FFI) | `apigenie.openapi.native`, the C port (`packages/c`, ADR-294) through LuaJIT's FFI, with the Lua library's API | OpenAPI 3.0, 3.1, Swagger 2.0 | yes | `validators/apigenie-native.lua`; its memory is in C, outside the Lua heap the report counts |
| API Genie (native C++) | the validating proxy's `ContractChecker` (`apigenie mock`, `apigenie test`), timed by `contract_check --bench` | OpenAPI 3.0, 3.1, 3.2, Swagger 2.0 | yes | not loadable in Kong; the reference the Lua library is compared with |

Schema validators (one JSON value against one schema, the request bodies):

| Name in the report | What it is | Dialects |
| --- | --- | --- |
| API Genie (Lua) | `apigenie.openapi.compile_schema` | OpenAPI 3.0, 3.1 |
| jsonschema (api7) | api7's JSON Schema validator (Apache APISIX), compiles a schema to Lua code | draft 4, 6, 7 |
| lua-resty-ljsonschema (Kong) | Kong's JSON Schema validator, compiles a schema to Lua code | draft 4, 6, 7 |
| API Genie (C, FFI) | `apigenie.openapi.native`'s `compile_schema` | OpenAPI 3.0, 3.1 |
| API Genie (native C++) | `jv_schema`, timed by `jv_schema_check --bench` | OpenAPI 3.0, 3.1 |

Kong's own OAS Validation plugin is Enterprise only and isn't open source, so it isn't here. The
draft 7 validators get OpenAPI 3.1 documents only: 3.0's `nullable` and boolean
`exclusiveMinimum` mean something else in draft 7.

## Workloads

`make-workload.lua` builds them from any OpenAPI or Swagger documents, with the request builder of
`../compare/cases.lua` (the one `compare/requests.lua` checks the Lua library against the C++ one
with): for each operation (40 at most, spread over the document) a valid request, its invalid
variants and, for each declared response, a valid response and its invalid variants. The
scenarios:

| Scenario | Cases |
| --- | --- |
| `request-valid` | a valid request per operation |
| `request-invalid` | a missing or wrong-typed parameter, a wrong-typed, null or missing body property, an array body, malformed JSON, an unsupported media type |
| `request-unrouted` | an unknown path, a method the path doesn't have |
| `response-valid` | a valid response per declared response (with its request) |
| `response-invalid` | malformed JSON, a wrong-typed property, an array body, an unsupported media type, a missing or wrong-typed header |

Each document gives three workloads. The requests (`<name>.requests.json`) and the responses
(`<name>.responses.json`, each response with its request) are timed apart: only API Genie and the
native validator check responses, and a response check between two requests pushes the request's
data out of the CPU's caches, so in one round with them the requests of those two cost more than
they do among requests. The schema workload (`<name>.schemas.json`) holds each operation's
JSON request body schema with the bodies of the valid request and of its body variants. An
operation whose valid request API Genie rejects is left out (the builder's samples don't satisfy
every schema), and so is a case on which API Genie's verdict isn't the expected one; the summary at
the top of the report counts both.

The documents used for the report: the Carpet Express fixture in its OpenAPI 3.0, 3.1 and Swagger
2.0 versions (`data/fixtures/openapi/` in API Genie's repository), the RealWorld Conduit API
(`tests/real_world/openapi-real-world.yaml`) and GitHub's REST API description (1,281 operations,
`api.github.com.json` from github/rest-api-description at the commit `fetch-github.sh` pins), for
routing on a large document.

`run.sh --stress` adds the workloads of `make-stress.lua`: synthetic OpenAPI 3.1 documents that each
load one part of a validator, with requests and their bodies' schema, and a table per case in the
report:

| Document | What it loads | Cases |
| --- | --- | --- |
| `stress-small` | little: a body of three properties | valid, a wrong type |
| `stress-large` | the body's size: an array of items of nine properties, 1.8, 18 and 185 KB of JSON | 10, 100 and 1,000 items, valid, the first item invalid, the last invalid |
| `stress-pattern-properties` | `patternProperties`: twelve patterns, with `additionalProperties: false` and `propertyNames` | 20 and 200 keys, valid, the last key unknown, the last key's value of the wrong type |
| `stress-regex` | `pattern`: 24 string properties with a pattern each (from a postcode to a version number), 50 array items with one, a path and two query parameters with one, and twelve `format`s | valid, the first pattern failing, the last, the last array item, the last format, the path parameter, a query parameter |

A late fault is the last thing a validator reads (the last item, the key that sorts last), so one
that stops at the first error still reads the whole body for it; an early one shows whether it stops.

## Keeping it fair

- Every validator gets the same cases, each in the input shape it takes, built before the timing:
  headers as a table of names, the query as a string, or decoded as `ngx.req.get_uri_args()` returns
  it for lua-resty-openapi-validator (nginx decodes it before a plugin runs, so that work isn't
  counted against it; API Genie decodes its query inside the timed check).
- The document is compiled once, outside the timing; compile time is reported apart (the fastest of
  three), from the JSON text in Lua and from the file for lua-oasvalidator and the native validator
  (which read files).
- Each validator runs in a process of its own, warms up for a quarter of the time, then runs every
  case once per round until the rounds took `--seconds`; each case is timed on its own
  (`clock_gettime`), and the report gives the mean and median per scenario. The native tools do the
  same, with `tool_helpers::timeCases`.
- The loop that calls a validator runs in LuaJIT's interpreter, and each check is entered from a C
  function (`string.gsub` calls it for its one match), as nginx enters a request's handler. The
  validator is compiled, and so are the two readings of the clock around it, the benchmark's only
  cost in the times: 0.03 to 0.04 µs per check, and 0.1 to 0.2 with cold caches (measured with a
  validator that does nothing). Earlier versions of this benchmark called a validator in two other
  ways, and both distort. Called by the interpreted loop itself, a validator's traces can't end
  where the check returns (LuaJIT doesn't compile a return into a function it may not compile), and
  the branches that would end so stay in the interpreter. What that costs depends on the
  validator: the same version of API Genie, whose answers return through such branches, took
  1.04 to 1.4 times as long for a valid request, 1.2 to 1.5 times for an invalid one and 1.3 to 2
  times for an unrouted one, and left 85 to 120 B more garbage per check;
  lua-resty-openapi-validator took 0.9 to 1.2 times as long. Compiled into one trace with the
  validator, as a benchmark's loop otherwise is, the loop's own values take registers in every
  branch of the validator ("Checking a change made to be faster" below says what that costs): the
  same code then took twice as long in one process as in the next, above all with cold caches.
- Such a loop keeps a validator's data in the CPU's caches, which a gateway doesn't: between two
  validations it proxies requests. So the Lua validators are timed a second time with cold caches
  ("Cold µs" in the report): 2 MB (`--cold-kb`) are overwritten before each check, outside its
  timing. A validator that touches less memory per request loses less there. The warm number is
  the least a check costs, the cold one is nearer to what it costs in a gateway under load. The
  native tools have no such timing.
- The Lua validators run in OpenResty's LuaJIT with the `ngx` API, as in Kong (`run-lua.sh`).
- API Genie's document is compiled as its Kong plugin compiles it, with `share_results`: a valid
  request gets its operation's one result. Without the option, a caller's default, each valid
  check makes a result of its own (176 bytes for a request). lua-resty-openapi-validator answers a
  valid request with `true`.
- "Expected" in the report counts the verdicts that match the case: a validator that skips a check
  (responses, a header, a schema keyword) is faster for it, and this column shows it. "Checked"
  counts the cases a validator can take at all.
- Where a validator misreads a document in a way a user would work around, the adapter does the
  same, before the timing, and says so: lua-resty-openapi-validator takes a server URL without a
  path (`https://api.github.com`) for a path prefix, so it gets the `/` the URL implies;
  lua-oasvalidator routes the document's paths without the servers' path, so the requests lose it.
- Garbage (bytes allocated on the Lua heap per check, with the collector stopped for one round) and
  memory (what the compiled document keeps on the Lua heap) count Lua: lua-oasvalidator and the
  native validator keep theirs in C++, uncounted. For API Genie's C validator the memory adds what
  the compile left on the C heap (malloc's, glibc's `mallinfo2` or the macOS zones' statistics),
  shown as "C n"; PCRE2's JIT code, which PCRE2 maps for itself, isn't in it.
- Memory is what the heap grew by with the third compile of the document, the first two dropped
  and collected before it. A validator that keeps a dropped document alive shows less than it
  holds: API Genie did until ADR-290 (34 MB reported for GitHub's description, 41 MB held), so
  compare a number with the heap of a process that compiled once when in doubt.

## Running it

What it needs:

- OpenResty (`resty` on the `PATH`), or nginx with the lua module: on Debian and Ubuntu,
  `apt-get install nginx-core libnginx-mod-http-lua lua-resty-core luajit2 luarocks`; on macOS,
  `brew install openresty/brew/openresty luarocks`.
- The rocks, in a tree of their own outside the checkout (the commands here run from `packages/lua/`):

  ```sh
  tree="$(pwd)/../../../api-tools-build/lua-bench/rocks"
  for rock in lua-cjson lyaml lua-resty-openapi-validator jsonschema lua-resty-ljsonschema oasvalidator; do
    luarocks --lua-version 5.1 --tree "$tree" install "$rock"
  done
  export ROCKS_TREE="$tree"
  export LUA_PATH="$tree/share/lua/5.1/?.lua;$tree/share/lua/5.1/?/init.lua"
  export LUA_CPATH="$tree/lib/lua/5.1/?.so"
  ```

  (`lyaml` reads YAML documents, `jsonschema` and `oasvalidator` need `libpcre3-dev` or `pcre`,
  `lyaml` needs `libyaml-dev` or `libyaml`.)
  On macOS with OpenResty from Homebrew, give each `luarocks` call
  `--lua-dir="$(brew --prefix openresty)/luajit"`, and build `oasvalidator` with
  `CMAKE_POLICY_VERSION_MINIMUM=3.5` in the environment (its CMake files predate CMake 4).
- For the native validators, a build with `WITH_TOOLS` (the `macos-release` and
  `codespaces-release` presets): `cmake --build --preset macos-release --target contract_check jv_schema_check`.
- For API Genie's C validator (`packages/c`), its library built as `apigenie/openapi/native_c.so`
  under a folder on `LUA_CPATH`, and `packages/c/lua` on `LUA_PATH`; without them the report says
  it isn't installed:

  ```sh
  cmake -S ../c -B ../../../api-tools-build/c-release -DCMAKE_BUILD_TYPE=Release -DAPG_TESTS=OFF
  cmake --build ../../../api-tools-build/c-release
  mkdir -p ../../../api-tools-build/c-lua/apigenie/openapi
  ln -sf "$(cd ../../../api-tools-build && pwd)/c-release/libapigenie_openapi.so" \
    ../../../api-tools-build/c-lua/apigenie/openapi/native_c.so   # libapigenie_openapi.dylib on macOS
  export LUA_PATH="$LUA_PATH;$(cd ../c/lua && pwd)/?.lua"
  export LUA_CPATH="$LUA_CPATH;$(cd ../../../api-tools-build/c-lua && pwd)/?.so"
  ```

Then, from `packages/lua/`:

```sh
bench/fetch-github.sh ../../../api-tools-build/lua-bench/specs
bench/run.sh --out ../../../api-tools-build/lua-bench/run --seconds 1 \
  --tools ../../../api-tools-build/release \
  ../../data/fixtures/openapi/carpet-express.openapi-30.yaml \
  ../../data/fixtures/openapi/carpet-express.openapi-31.yaml \
  ../../data/fixtures/openapi/carpet-express.swagger-20.yaml \
  ../../tests/real_world/openapi-real-world.yaml \
  ../../../api-tools-build/lua-bench/specs/api.github.com.json
```

`--tools` is the build directory; the run finds both tools under it. `--cold-kb 0` leaves the
cold-cache timing out, and `--stress` adds the stress workloads (the documents are then optional).
The run writes, under `--out`: `workloads/` (the documents as JSON and the cases),
`results/<workload>.<validator>.json` (verdicts and times per case), `environment.txt` (machine,
runtime, rock versions) and `report.md`. Single runs differ by a tenth on the same machine, and a
scenario of a few cases by more: LuaJIT compiles other traces from one process to the next. Compare
medians of three runs or more, and two versions of the library with `bench.lua --lib` over six
runs or so, run in turns ("Checking a change made to be faster" below). Time moves between
neighbouring cases (the collector's work is paid by the check whose allocation crosses its
threshold), so one scenario's row can gain what another loses: the "all requests" and "all
responses" rows don't have that. Its pieces run alone too:

| Script | Does |
| --- | --- |
| `fetch-github.sh` | downloads GitHub's description at a pinned commit |
| `make-workload.lua` | builds the workloads (`run-lua.sh make-workload.lua --out <dir> <document> ...`) |
| `make-stress.lua` | builds the stress workloads (`run-lua.sh make-stress.lua --out <dir>`) |
| `bench.lua` | times one validator on one workload (`run-lua.sh bench.lua --validator <name> --workload <file>`) |
| `report.lua` | writes the report from a run's directory |
| `answers.lua` | writes API Genie's whole answer to every case, to compare two versions of the library |
| `profile.lua` | samples where a validator's time goes on a workload (`jit.p`) |
| `traces.lua` | counts the traces LuaJIT built and abandoned on a workload, by reason, and names the branches left to the interpreter for want of registers |
| `run-lua.sh` | runs a Lua script under `resty`, or nginx with the lua module |
| `validators/*.lua` | one adapter per validator: `compile`, `prepare` (untimed) and `check` |

A validator that isn't installed, refuses a document or crashes is reported as such, with the
reason, and the run goes on. Adding a validator is adding an adapter to `validators/` and its name
to `run.sh` and `report.lua`.

### Step by step, on a Mac

The same, as commands to paste, with everything built or written under `~/Developer/api-tools-build`
(a checkout at `~/Developer/api-tools`). On Linux, install `nginx-core libnginx-mod-http-lua
lua-resty-core libpcre3-dev libyaml-dev luarocks` instead of the Homebrew packages, and leave out
`--lua-dir`, `YAML_DIR` and `PCRE_DIR`.

Once, the runtime, the other validators and GitHub's description:

```sh
brew install openresty/brew/openresty luarocks libyaml pcre
cd ~/Developer/api-tools/packages/lua
B=~/Developer/api-tools-build/lua-bench
tree=$B/rocks
LUADIR="$(brew --prefix openresty)/luajit"
for rock in lua-cjson lyaml lua-resty-openapi-validator jsonschema lua-resty-ljsonschema oasvalidator; do
  CMAKE_POLICY_VERSION_MINIMUM=3.5 luarocks --lua-version 5.1 --lua-dir="$LUADIR" --tree "$tree" install "$rock" \
    YAML_DIR="$(brew --prefix libyaml)" PCRE_DIR="$(brew --prefix pcre)"
done
bench/fetch-github.sh $B/specs
```

`YAML_DIR` and `PCRE_DIR` tell luarocks where Homebrew keeps the libraries, which it doesn't find on
its own on Apple Silicon; a rock that still fails names the variable it wants in its log.

To time the native validator too, build its tools (leave `--tools` out of the runs below
otherwise):

```sh
cd ~/Developer/api-tools
cmake --preset macos-release
cmake --build --preset macos-release --target contract_check jv_schema_check
cd packages/lua
```

Each time, three runs, from `packages/lua/`:

```sh
B=~/Developer/api-tools-build/lua-bench
tree=$B/rocks
export ROCKS_TREE="$tree"
export LUA_PATH="$tree/share/lua/5.1/?.lua;$tree/share/lua/5.1/?/init.lua"
export LUA_CPATH="$tree/lib/lua/5.1/?.so"
for r in 1 2 3; do
  bench/run.sh --out $B/run$r --seconds 2 --tools ~/Developer/api-tools-build/release \
    ../../data/fixtures/openapi/carpet-express.openapi-30.yaml \
    ../../data/fixtures/openapi/carpet-express.openapi-31.yaml \
    ../../data/fixtures/openapi/carpet-express.swagger-20.yaml \
    ../../tests/real_world/openapi-real-world.yaml \
    $B/specs/api.github.com.json
done
```

Each run writes `$B/run<N>/report.md`; compare the medians of the three. To compare this version
with another, check the other out next to the build folder and follow the next section with
`--lib` pointing at it, in the same shell:

```sh
git -C ~/Developer/api-tools worktree add ~/Developer/api-tools-build/before <commit>
OLD=~/Developer/api-tools-build/before/packages/lua/api-genie-openapi/src
run=$B/run1
bench/run-lua.sh bench/answers.lua --lib $OLD $run/workloads > $B/answers-before.txt
bench/run-lua.sh bench/answers.lua $run/workloads > $B/answers-after.txt
diff $B/answers-before.txt $B/answers-after.txt && echo "same answers"
mkdir -p $B/turns
for i in 1 2 3 4 5 6; do
  for w in $run/workloads/*.requests.json $run/workloads/*.responses.json; do
    bench/run-lua.sh bench/bench.lua --validator apigenie --workload "$w" --lib $OLD > "$B/turns/before-$i.$(basename "$w")"
    bench/run-lua.sh bench/bench.lua --validator apigenie --workload "$w" > "$B/turns/after-$i.$(basename "$w")"
  done
done
```

Each file under `turns/` holds a run's time per case (`ns`); compare the medians of their means.

## Checking a change made to be faster

A change to the library that is meant to be faster must leave every answer as it was. After the
specs and the JSON Schema Test Suite (`../README.md`), `answers.lua` writes the library's whole
answer to each case of a run's workloads (the verdict, the status, the operation, every error and
warning), for this checkout or for another version's `src` directory, with schemas compiled on
first use (`--lazy`) and with shared results (`--share`):

```sh
run=../../../api-tools-build/lua-bench/run
bench/run-lua.sh bench/answers.lua --lib <other checkout>/packages/lua/api-genie-openapi/src "$run/workloads" > "$run/answers-before.txt"
bench/run-lua.sh bench/answers.lua "$run/workloads" > "$run/answers-after.txt"
bench/run-lua.sh bench/answers.lua --lazy --share "$run/workloads" > "$run/answers-lazy.txt"
diff "$run/answers-before.txt" "$run/answers-after.txt" && diff "$run/answers-after.txt" "$run/answers-lazy.txt"
```

Each request is validated twice, and the file says whether the second answer was the first
(`again: true`), which finds state one validation leaves for the next.

Then time both versions with the same benchmark, in turns, and compare the medians of the "all
requests" and "all responses" numbers:

```sh
for i in 1 2 3 4 5 6; do
  for w in "$run"/workloads/*.requests.json "$run"/workloads/*.responses.json; do
    bench/run-lua.sh bench/bench.lua --validator apigenie --workload "$w" \
      --lib <other checkout>/packages/lua/api-genie-openapi/src > "$run/before-$i.$(basename "$w")"
    bench/run-lua.sh bench/bench.lua --validator apigenie --workload "$w" > "$run/after-$i.$(basename "$w")"
  done
done
```

What LuaJIT does with a change shows in `profile.lua --mode v` (the share of the time in compiled
code, in the interpreter and in the collector) and in `traces.lua` (the traces it built and the
ones it abandoned, by reason). Three things cost more than they look:

- **A loop that mostly runs once or twice.** LuaJIT can't compile it, gives up on it, and then on
  every trace that reaches it, so the request path has table lookups and tail calls where such
  loops would be.
- **Garbage.** The collector takes a quarter of a valid request's time.
- **More values alive than the CPU has registers.** A branch that leaves a compiled trace gets a
  trace of its own once it is taken often, and that one starts with every value alive at the
  branch in a register: the locals the function still needs, and every local the trace has set
  in each function that called it within the trace (there LuaJIT doesn't tell which are still
  needed). x86-64 has fourteen general registers. With fifteen values alive the branch isn't
  compiled ("register coalescing too complex"); LuaJIT tries about 250 times and then leaves it
  to the interpreter for good. Which branches meet this depends on the order the traces were
  built in, which differs from process to process, so it shows as runs of the same code that are
  20 to 40% apart. The remedy is fewer locals alive across the calls of the request path: read a
  field where it is used in place of a local kept from the top of the function, close a local's
  block before the call (`do ... end`), give a phase a function of its own so that its locals end
  with it, pass fewer arguments. Routing and the reading of parameters (`router.lua`,
  `params.lua`, `spec.lua`) are written that way. The checks of a schema are not yet: a branch
  inside the check of an object's property has fifteen to twenty-two values alive, from the six
  to nine functions between the request and that check.

`traces.lua` runs a workload for two seconds and prints what LuaJIT did:

```sh
bench/run-lua.sh bench/traces.lua --validator apigenie --workload "$run/workloads/api.github.com.requests.json"
```

```text
199 cases, 2.76 µs per check, 284 traces built, 714 abandoned, all thrown away 0 times
   492  NYI: register coalescing too complex
    97  leaving loop in root trace
    ...
branches left to the interpreter for want of registers (where, values alive, tries):
   246  schema.lua:511, 17g+0f alive
   246  schema.lua:82, 17g+0f alive
```

The last lines are the ones to act on: the line a branch starts at, the values alive there that
need a general and a float register, and how often LuaJIT tried (about 250 tries is a branch it
gave up on; a handful is one it compiled another way). `--detail yes` lists those values function
by function, by the slot each is in, and `--scenario` and `--lib` are as for `profile.lua`. Run
it several times: a process that built its traces in another order shows other branches. The
other reasons are mostly harmless (a loop left early is retried from elsewhere); a reason with
thousands of tries is worth a look, and so is "all thrown away" above 0: the table of traces or
the memory for machine code was full (`maxtrace`, `maxmcode`), and LuaJIT started over.

`profile.lua` shows where the time of the checks `bench.lua` times goes, by function, by line or by
state of the VM (compiled, interpreted, garbage collector, C code):

```sh
bench/run-lua.sh bench/profile.lua --validator apigenie --workload "$run/workloads/api.github.com.requests.json" \
  --scenario request-valid --mode vF
```

It needs LuaJIT's `jit.p`, and `traces.lua` its `jit.util` and `jit.vmdef`, which OpenResty has;
with nginx's lua module add LuaJIT's own directory to `LUA_PATH`
(`/usr/share/luajit-2.1.0-beta3/?.lua` on Debian and Ubuntu).
