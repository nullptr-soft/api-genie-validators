# Results, 2026-11-30

Medians of three runs of `bench/run.sh` on a cloud machine (Linux x86_64, 4 virtual CPUs of an
Intel Xeon at 2.1 GHz, nginx 1.24 with the lua module, LuaJIT 2.1.0-beta3), 2 seconds per validator
and workload. Rock versions: lua-resty-openapi-validator 1.0.6, lua-oasvalidator 1.1.0, jsonschema
0.9.13, lua-resty-ljsonschema 1.2.0. Rerun `run.sh` for a full `report.md` (per scenario: checked,
expected, mean, median, cold mean, checks/s, garbage, compile time, memory). Single runs differ by
about a tenth, once in a while by more, so small differences between two cells mean nothing.

Each cell is the mean µs per check, warm / with cold caches (2 MB overwritten before each check,
outside its timing; [README.md](README.md), "Keeping it fair"). Each check is entered from a C
function, as nginx enters a request's handler. API Genie is compiled with `share_results`, as its
Kong plugin compiles it (ADR-289), and is the version of ADR-295, which checks schemas with Lua
code written for them.

The other validators' cells are within a tenth of those of the last results (2026-11-25), so API
Genie's compare with them too. Since then came ADR-290 (what a compiled document keeps), ADR-293
(OpenAPI 3.1's schemas in full) and ADR-295: a valid request takes 0.6 to 0.7 of the time it took
then, warm, on every document but RealWorld (0.87), and 0.6 to 0.8 with cold caches; invalid and
unrouted requests 0.75 to 0.96, responses 0.7 to 0.9 warm and 0.65 to 0.96 cold. ADR-295's own share
is in "Code written for schemas": 0.8 to 1.1 times the time of requests and responses. Results from
before 2026-11-25 don't compare with these: their loop called the validator from interpreted code,
which cost API Genie 1.04 to 2 times and lua-resty-openapi-validator 1.2 times at most ("How a
validator is called" in the findings), and the cloud machine was restarted since.

**Status: a potential release candidate.** API Genie's Lua validator is faster than
lua-resty-openapi-validator on valid, invalid and unrouted requests on every document both read,
warm and with cold caches, in each of the three runs, and it is the only validator here with every
verdict right. A compiled document keeps under half of what lua-resty-openapi-validator's keeps on
GitHub's description (7.3 against 15.8 MB) and 2.5 to 2.9 times as much on the small documents, and
compiling one takes 2 to 8 times as long. ADR-295 made both larger (see the findings).

## Valid requests

| Document | API Genie (Lua) | lua-resty-openapi-validator | lua-oasvalidator |
| --- | ---: | ---: | ---: |
| GitHub REST API (1,281 operations) | 2.12 / 8.60 | 34.6 / 82.2 | refuses the document |
| Carpet Express, OpenAPI 3.0 | 0.96 / 6.63 | 3.77 / 13.2 | crashes |
| Carpet Express, OpenAPI 3.1 | 0.91 / 7.06 | refuses the document | crashes |
| Carpet Express, Swagger 2.0 | 1.05 / 6.62 | no 2.0 | no 2.0 |
| RealWorld Conduit | 0.86 / 4.64 | 2.37 / 11.3 | 2.87 / 11.0 |

## Invalid and unrouted requests

| Document | Scenario | API Genie (Lua) | lua-resty-openapi-validator | lua-oasvalidator |
| --- | --- | ---: | ---: | ---: |
| GitHub REST API | invalid | 2.96 / 11.4 | 17.7 / 62.9 | - |
| GitHub REST API | unrouted | 1.11 / 4.34 | 31.9 / 82.1 | - |
| Carpet Express, OpenAPI 3.0 | invalid | 2.09 / 8.85 | 4.44 / 14.8 | - |
| Carpet Express, OpenAPI 3.0 | unrouted | 0.55 / 2.81 | 4.00 / 15.4 | - |
| Carpet Express, OpenAPI 3.1 | invalid | 1.89 / 9.90 | - | - |
| Carpet Express, OpenAPI 3.1 | unrouted | 0.54 / 3.15 | - | - |
| Carpet Express, Swagger 2.0 | invalid | 1.94 / 9.44 | - | - |
| Carpet Express, Swagger 2.0 | unrouted | 0.55 / 2.63 | - | - |
| RealWorld Conduit | invalid | 1.61 / 7.83 | 2.91 / 11.8 | 2.51 / 10.2 |
| RealWorld Conduit | unrouted | 0.48 / 2.76 | 0.82 / 3.94 | 3.85 / 10.8 |

## Responses

A request with its response; only API Genie validates responses.

| Document | Valid | Invalid |
| --- | ---: | ---: |
| GitHub REST API | 15.1 / 30.9 | 6.95 / 18.3 |
| Carpet Express, OpenAPI 3.0 | 5.12 / 16.5 | 5.26 / 15.5 |
| Carpet Express, OpenAPI 3.1 | 4.55 / 17.5 | 6.14 / 17.9 |
| Carpet Express, Swagger 2.0 | 4.09 / 17.9 | 3.33 / 13.6 |
| RealWorld Conduit | 2.40 / 10.9 | 2.32 / 10.3 |

## Compiling a document, and what it keeps

Compile time from the JSON text, memory kept on the Lua heap, and the garbage of one check of the
requests workload (all three scenarios), the medians of the three runs.

| Document | Validator | Compile ms | Memory | Garbage per check |
| --- | --- | ---: | ---: | ---: |
| GitHub REST API | API Genie (Lua) | 341 | 7.3 MB | 500 B |
| GitHub REST API | lua-resty-openapi-validator | 174 | 15.8 MB | 1,180 B |
| Carpet Express, OpenAPI 3.0 | API Genie (Lua) | 29.8 | 0.98 MB | 406 B |
| Carpet Express, OpenAPI 3.0 | lua-resty-openapi-validator | 3.7 | 0.34 MB | 966 B |
| Carpet Express, OpenAPI 3.1 | API Genie (Lua) | 34.3 | 1.17 MB | 403 B |
| Carpet Express, Swagger 2.0 | API Genie (Lua) | 24.1 | 0.83 MB | 468 B |
| RealWorld Conduit | API Genie (Lua) | 5.8 | 0.25 MB | 460 B |
| RealWorld Conduit | lua-resty-openapi-validator | 1.1 | 0.10 MB | 931 B |
| RealWorld Conduit | lua-oasvalidator | 0.3 | in C++ | 143 B (Lua's side) |

Memory here is what the heap grew by with the third compile of a document. That includes the
machine code LuaJIT made during that compile: a third of the number on GitHub's description, two
fifths to two thirds on the small documents. By this number the version before ADR-290 kept 34.3
MB of GitHub's description, and it left out the first two documents a process compiled, which that
version never freed; the version before ADR-295 kept 5.55 MB ("Code written for schemas"). The heap
after one compile, with the JIT off, and after the workloads' requests and responses:

| Document | API Genie (Lua) | lua-resty-openapi-validator |
| --- | ---: | ---: |
| GitHub REST API | 4.82 MB, 4.82 after 514 checks | 17.1 MB, 17.6 after 199 checks |
| Carpet Express, OpenAPI 3.0 | 0.59 MB, 0.62 after 250 checks | 0.33 MB, 0.42 after 97 checks |
| RealWorld Conduit | 0.09 MB, 0.17 after 294 checks | 0.08 MB, 0.16 after 96 checks |

lua-resty-openapi-validator runs fewer checks: it validates no responses. Measured the same way,
the version before ADR-295 keeps 3.61, 0.43 and 0.07 MB: the written code keeps a third more than
the closures it replaced.

## Against the earlier versions

Four versions of the library timed by this benchmark (`bench.lua --lib`), six runs in turns, 1
second each: after #1341 (3 to 19 times faster than the first version), after #1342 (schemas
compiled on first use, less garbage), after #1343 (routing LuaJIT can compile, shared results) and
after #1344 (routing and parameters LuaJIT keeps compiled). A cell is the mean µs of all checks of
a workload, warm / with cold caches, then the garbage of one check.

| Workload | After #1341 | After #1342 | After #1343 | After #1344 |
| --- | ---: | ---: | ---: | ---: |
| GitHub REST API, requests | 5.60 / 17.0, 1,187 B | 4.07 / 16.0, 741 B | 2.93 / 11.8, 510 B | 2.77 / 10.2, 510 B |
| GitHub REST API, valid requests alone | 7.24 / 21.4 | 5.52 / 19.7 | 3.66 / 14.6 | 3.52 / 13.3 |
| GitHub REST API, responses | 17.0 / 41.0, 2,431 B | 12.3 / 34.0, 1,542 B | 10.6 / 30.6, 1,054 B | 10.6 / 30.0, 1,056 B |
| Carpet Express 3.0, requests | 2.56 / 9.82, 882 B | 2.15 / 12.2, 625 B | 1.70 / 9.58, 406 B | 1.30 / 9.63, 404 B |
| Carpet Express 3.0, valid requests alone | 2.92 / 12.0 | 2.23 / 16.8 | 1.81 / 12.2 | 1.25 / 10.8 |
| Carpet Express 3.0, responses | 9.20 / 23.3, 2,204 B | 7.83 / 20.9, 1,356 B | 6.12 / 17.8, 911 B | 6.32 / 19.6, 900 B |
| RealWorld Conduit, requests | 2.17 / 9.30, 961 B | 1.64 / 7.80, 656 B | 1.15 / 5.29, 450 B | 1.12 / 5.54, 444 B |
| RealWorld Conduit, valid requests alone | 2.25 / 9.89 | 1.51 / 8.53 | 1.24 / 6.49 | 0.94 / 5.68 |
| RealWorld Conduit, responses | 4.60 / 14.5, 1,783 B | 3.73 / 14.3, 1,127 B | 2.97 / 12.7, 670 B | 2.93 / 12.2, 664 B |

The version after this table's last column (ADR-290, memory) against that column, six runs in
turns, the mean µs of all checks of a workload, warm / with cold caches:

| Workload | This table's last column | After ADR-290 |
| --- | ---: | ---: |
| GitHub REST API, requests | 2.61 / 11.1 | 2.15 / 9.5 |
| GitHub REST API, valid requests alone | 3.32 / 14.6 | 2.11 / 11.7 |
| GitHub REST API, responses | 10.4 / 30.6 | 9.78 / 23.7 |
| Carpet Express 3.0, requests | 1.31 / 6.6 | 1.10 / 5.4 |
| Carpet Express 3.0, valid requests alone | 1.31 / 8.5 | 1.05 / 6.8 |
| Carpet Express 3.0, responses | 6.22 / 19.0 | 5.06 / 16.3 |
| RealWorld Conduit, requests | 1.05 / 5.5 | 1.00 / 5.1 |
| RealWorld Conduit, valid requests alone | 0.90 / 5.7 | 0.86 / 5.2 |
| RealWorld Conduit, responses | 2.88 / 12.4 | 2.60 / 10.7 |

A compiled document that keeps a sixth of the heap is also faster to check: the collector walks
less, and fewer functions stand between a request and the check of a property. Invalid responses
on GitHub's description are level (7.31 and 7.50 µs warm).

A valid request took 0.4 to 0.5 of what it took three versions ago in the first table, warm, and
0.6 to 0.9 of it with cold caches. Against the version after #1343, over twelve runs of each in
turns, the valid request of #1344 is 1.15 times faster on GitHub's description, 1.2 to 1.4 times
on Carpet Express and 1.2 times on RealWorld, and an unrouted request 1.1 to 1.3 times; invalid
requests (0.99 to 1.12) and responses (0.95 to 1.06) are level, and so is everything with cold
caches. What changed is in the findings ("Registers").

## Code written for schemas (ADR-295)

ADR-295 against the version before it, five runs in turns (`bench.lua --lib`, 1 second each),
medians of the runs. A cell is the mean µs of all checks of a workload, warm / with cold caches:

| Workload | Before | ADR-295 |
| --- | ---: | ---: |
| GitHub REST API, requests | 2.28 / 8.57 | 2.48 / 9.11 |
| GitHub REST API, valid requests alone | 2.41 / 10.0 | 2.41 / 10.4 |
| GitHub REST API, responses | 9.70 / 22.0 | 8.81 / 22.6 |
| GitHub REST API, valid responses alone | 17.2 / 31.6 | 14.7 / 32.9 |
| Carpet Express 3.0, requests | 1.07 / 4.98 | 1.05 / 5.68 |
| Carpet Express 3.0, responses | 4.54 / 15.6 | 4.94 / 15.6 |
| Carpet Express 3.1, requests | 1.05 / 5.82 | 1.05 / 5.29 |
| Carpet Express 3.1, responses | 4.83 / 14.4 | 5.37 / 15.4 |
| Carpet Express 2.0, requests | 1.31 / 7.01 | 1.11 / 7.00 |
| Carpet Express 2.0, responses | 4.02 / 13.4 | 3.21 / 13.0 |
| RealWorld Conduit, requests | 1.01 / 4.98 | 0.94 / 5.34 |
| RealWorld Conduit, responses | 2.89 / 10.9 | 2.43 / 9.93 |

| Document | Before | ADR-295 |
| --- | ---: | ---: |
| GitHub REST API, compile and memory | 183 ms, 5.55 MB | 330 ms, 7.25 MB |
| Carpet Express 3.0 | 11.6 ms, 0.53 MB | 28.9 ms, 0.89 MB |
| Carpet Express 3.1 | 12.8 ms, 0.54 MB | 28.6 ms, 0.96 MB |
| Carpet Express 2.0 | 9.4 ms, 0.43 MB | 19.6 ms, 0.69 MB |
| RealWorld Conduit | 3.1 ms, 0.13 MB | 5.0 ms, 0.21 MB |

A valid value against its schema alone is checked 1.6 to 2.1 times faster (the schema workloads'
geometric means), an invalid one 1.2 to 1.5 times faster on GitHub's description and RealWorld and
1.1 to 1.25 times slower on Carpet Express. Requests and responses move little because the checks
of a schema are under a tenth of their time in LuaJIT's profiler (`profile.lua`, the benchmark's
own loop left out): on GitHub's description decoding the JSON takes 15% of a request, routing 14%
and rendering errors 13%, and decoding the JSON half of a response. The garbage per check is the
same. Every answer of the 1,520 cases is the same, compiled at once, on first use and with shared
results (`answers.lua`).

## Findings

- API Genie is the fastest of the Lua validators on every row of requests. Against
  lua-resty-openapi-validator (api7, the engine of APISIX's `oas-validator`) a valid request is 2.8
  to 3.9 times faster on the small documents and 16 times on GitHub's description, an invalid one
  1.8 to 2.1 and 6 times, an unrouted one 1.7 times on RealWorld, 7.3 on Carpet Express and 29 on
  GitHub's: from RealWorld to GitHub a valid request's time grows 15 times with api7 and 2.5 times
  with API Genie.
- With cold caches API Genie takes 3.9 to 7.8 times its warm time on requests and the others 2.4
  to 4.8, and the order stays: 8.60 against 82.2 µs for a valid request on GitHub's description,
  4.64 against 11.3 and 11.0 µs on RealWorld. lua-oasvalidator comes nearest on invalid RealWorld
  requests, 10.2 against 7.83 µs, and within 1% in one run of three. That is the number nearer to a
  gateway under load, where other work runs between two validations. It depends on the machine
  more than the warm one: after each of two restarts of the cloud machine the same code's cold
  column was 1.4 to 1.9 times higher for every validator, with the order unchanged. Compare cold
  cells of one run only.
- It is the only Lua validator that got every expected verdict, and the only one that checks
  responses. lua-resty-openapi-validator accepted 3 of the 88 invalid GitHub requests (an array
  where the body is an object; in two runs of three also a query parameter of the wrong type),
  refused one of the 23 valid Carpet Express 3.0 requests and refuses the 3.1 document (it names
  `unevaluatedProperties` or `minContains`, whichever it meets first).
  lua-oasvalidator accepted 6 of the 39 invalid RealWorld requests (a media type the operation
  doesn't declare), segfaults on Carpet Express's recursive schemas (`HandlingUnit`,
  `SearchFilter`, `StorageLocation`) and refuses GitHub's description ("Invalid type of
  parameter").
- Memory: 7.3 against 15.8 MB on GitHub's description, 2.5 to 2.9 times api7's on the small
  documents, 1.1 to 1.8 times once LuaJIT's machine code is left out (0.59 against 0.33 MB, 0.09
  against 0.08). API Genie was behind before ADR-290 (35 against 16 MB on GitHub's description);
  since then schemas that accept the same values are one function, operations share what they
  refer to, the document is let go, and the functions capture less. ADR-295's code keeps a third
  more than the closures it replaced. Compiling takes 2 times api7's time on GitHub's description
  and 5 to 8 times on the small documents, 1.6 to 2.5 times what it took before ADR-295.
- `lazy = true` (ADR-288) trades the other way: GitHub's description loads in 110 to 130 ms instead
  of 270 to 340, and keeps 19.4 MB instead of 7, because the document stays to compile from.
- A request leaves 400 to 500 B of garbage (all three scenarios), 0.4 to 0.5 of api7's. Without
  `share_results` a valid one leaves 130 to 145 B more, its result, and the requests of a workload
  take 1.1 to 1.3 times as long (measured for ADR-289).
- Schemas alone (Carpet Express 3.1 request bodies, mean µs per instance, valid / invalid): API
  Genie (Lua) 1.00 / 0.87, jsonschema (api7) 0.18 / 0.08, lua-resty-ljsonschema (Kong) 0.52 / 0.22.
  On the last results, before ADR-295, API Genie took 1.43 / 0.78. Its valid cell went from 0.82
  to 1.14 µs between the three runs; three runs in turns of `bench.lua --lib` gave it 0.67 / 0.69
  after ADR-295 against 1.07 / 0.78 before, jsonschema 0.17 / 0.08 and ljsonschema 0.45 / 0.15.
  The draft 7 validators write Lua code for each schema, as API Genie does since ADR-295. What is
  left is what they don't do: they know nothing of `$dynamicRef` or `unevaluated*`, and a failure
  is a message, where API Genie records each error with its place and keyword. In a whole request
  the schema is one part among routing, parameters and reading the body's JSON, which is why the
  requests above come out the other way.
- How a validator is called. The loop of the last two pages called each check from interpreted
  code, to keep the loop out of the validator's traces. But LuaJIT doesn't compile a return into
  a function it may not compile, so every branch of a validator that ends by returning to its
  caller stayed in the interpreter. Entered from a C function, as a handler is, the same version
  of API Genie (after #1343) takes 0.7 to 0.95 of the time for a valid request, 0.65 to 0.8 for
  an invalid one and 0.5 to 0.75 for an unrouted one, and leaves 85 to 120 B less garbage per
  check (four runs of each loop in turns, three documents). api7's times are 0.85 to 1.1 of
  what they were, and its garbage is the same. The last two pages understated API Genie by that
  much.
- Registers. A branch that leaves a compiled trace is compiled once it is taken often, unless
  more than fourteen values are alive at it, counting every function on the way there; then it
  runs in the interpreter for good ("register coalescing too complex"). Which branches that hits
  depends on the order LuaJIT built its traces in, so the same code ran 20 to 40% apart from one
  process to the next. `traces.lua` names those branches. Routing and the reading of parameters
  kept 15 to 21 values alive and now keep fewer: LuaJIT gave up on none of their branches in 88
  processes, and that was the gain of #1344. The checks of a schema still lost branches then, in
  18 of 48 processes, with 15 to 22 values alive. The code ADR-295 writes for them loses none: in
  48 processes (twelve each of GitHub's requests and responses and of the responses of Carpet
  Express 3.0 and RealWorld) LuaJIT gave up on a branch in two, both in the matching of a
  response's media type on Carpet Express, with 15 values alive.
- API Genie's native validator isn't in these runs: the machine had no C++ build. In the first
  results of this benchmark, on an Apple M1, a valid request took it 16.0 µs on GitHub's
  description and 1.5 to 2.2 µs on the other documents.

## What the numbers point to next

Done since the last results: a compiled document that keeps a sixth of the memory (ADR-290),
OpenAPI 3.1's schemas in full (ADR-293) and Lua code written for schemas (ADR-295). What is left,
by what it would gain:

1. Decoding the JSON of a body: half of a response's time on GitHub's description, a seventh of a
   request's. cjson does the decoding itself, so the gain is in decoding less.
2. The cost of the written code: of the 230 ms GitHub's decoded description takes to compile, 130
   write and load it (64 are LuaJIT's parser), and it keeps 1.3 times the memory. A fifth of its
   text is the functions that only report why a leaf schema failed, which could be one shared
   function reading the schema's plan. A `$ref` still enters its resource and guards against a
   loop where the document has no dynamic reference and the target can't come back to the same
   value.
3. The rest of the flat plan, one record per operation in place of the objects a request walks:
   fewer cache lines per request, which the cold column measures (4 to 8 times the warm time
   now).
4. Compile time of a small document, 5 to 8 times api7's since ADR-295, and the memory of a
   document compiled with `lazy`, which could compile from a copy of the schemas without their
   annotations.
5. Error messages built when they are rendered, for the invalid requests (1.4 to 2.2 times a
   valid one; rendering errors is 13% of a request's time on GitHub's description).
6. The native validator's numbers on the same machine as the Lua ones.

## API Genie's C validator against the Lua one (ADR-294)

The same machine and benchmark, run again later on 2026-11-30 with `run.sh --stress`: main at
149c395f, with the C validator (`packages/c`, built `Release`, through `apigenie.openapi.native`,
as the Kong plugin's `native` engine runs it). Medians of three runs of 2 seconds. Cells are the mean
µs per check, warm / with cold caches. "C alone" is `packages/c/bench/bench.c` on the same
workload, one run, without LuaJIT and the FFI: what the module around the library costs.

### Requests and responses

| Document | Scenario | Lua | C (FFI) | C alone | C / Lua, warm | C / Lua, cold |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| GitHub REST API | valid | 1.53 / 6.41 | 0.80 / 4.75 | 0.42 | 0.52 | 0.74 |
| GitHub REST API | invalid | 2.25 / 8.54 | 0.85 / 4.46 | 0.54 | 0.38 | 0.52 |
| GitHub REST API | unrouted | 0.75 / 3.15 | 1.26 / 5.35 | 0.24 | 1.69 | 1.70 |
| GitHub REST API | responses | 7.33 / 10.1 | 2.63 / 5.52 | 2.04 | 0.36 | 0.55 |
| Carpet Express 3.0 | valid | 0.71 / 4.62 | 0.50 / 2.59 | 0.28 | 0.71 | 0.56 |
| Carpet Express 3.0 | invalid | 1.41 / 6.70 | 0.68 / 3.07 | 0.43 | 0.48 | 0.46 |
| Carpet Express 3.0 | unrouted | 0.39 / 2.27 | 1.11 / 3.72 | 0.22 | 2.85 | 1.64 |
| Carpet Express 3.0 | responses | 3.58 / 10.7 | 1.06 / 3.32 | 0.72 | 0.30 | 0.31 |
| Carpet Express 3.1 | valid | 0.71 / 4.88 | 0.47 / 2.92 | | 0.67 | 0.60 |
| Carpet Express 3.1 | invalid | 1.39 / 6.42 | 0.65 / 3.56 | | 0.47 | 0.55 |
| Carpet Express 3.1 | unrouted | 0.36 / 2.03 | 1.05 / 4.10 | | 2.93 | 2.02 |
| Carpet Express 3.1 | responses | 3.13 / 10.9 | 1.04 / 3.90 | | 0.33 | 0.36 |
| Carpet Express 2.0 | valid | 0.78 / 4.87 | 0.49 / 2.25 | | 0.63 | 0.46 |
| Carpet Express 2.0 | invalid | 1.53 / 6.84 | 0.65 / 2.40 | | 0.42 | 0.35 |
| Carpet Express 2.0 | unrouted | 0.38 / 2.01 | 1.07 / 3.19 | | 2.86 | 1.59 |
| Carpet Express 2.0 | responses | 2.34 / 8.40 | 0.87 / 3.40 | | 0.37 | 0.40 |
| RealWorld Conduit | valid | 0.60 / 2.57 | 0.45 / 2.06 | 0.28 | 0.75 | 0.80 |
| RealWorld Conduit | invalid | 1.19 / 4.37 | 0.54 / 2.55 | 0.37 | 0.45 | 0.58 |
| RealWorld Conduit | unrouted | 0.34 / 1.28 | 1.00 / 3.52 | 0.23 | 2.94 | 2.74 |
| RealWorld Conduit | responses | 1.77 / 4.79 | 0.83 / 3.63 | 0.56 | 0.47 | 0.76 |

### The stress workloads (requests, warm)

| Case | Body | Lua | C (FFI) | C / Lua |
| --- | ---: | ---: | ---: | ---: |
| small body, valid | 54 B | 1.03 | 0.52 | 0.50 |
| small body, wrong type | 59 B | 1.38 | 0.65 | 0.47 |
| 10 items, valid | 1.8 KB | 33.2 | 9.88 | 0.30 |
| 100 items, valid | 18 KB | 210 | 73.5 | 0.35 |
| 1,000 items, valid | 185 KB | 2,240 | 725 | 0.32 |
| 1,000 items, first invalid | 185 KB | 1,697 | 394 | 0.23 |
| 1,000 items, last invalid | 185 KB | 2,203 | 727 | 0.33 |
| patternProperties, 20 keys, valid | 425 B | 22.1 | 13.9 | 0.63 |
| patternProperties, 200 keys, valid | 3.7 KB | 164 | 107 | 0.65 |
| patternProperties, 200 keys, last unknown | 3.7 KB | 122 | 107 | 0.88 |
| patternProperties, 200 keys, last of the wrong type | 3.7 KB | 123 | 107 | 0.87 |
| 24 patterns, 50 patterned items, 12 formats, valid | 2.4 KB | 23.8 | 20.9 | 0.88 |
| the same, first pattern fails | 2.4 KB | 23.0 | 14.0 | 0.61 |
| the same, last pattern fails | 2.4 KB | 24.7 | 21.1 | 0.86 |
| the same, last format fails | 2.4 KB | 22.9 | 13.9 | 0.61 |
| the same, path parameter fails | 2.4 KB | 24.5 | 21.2 | 0.87 |

Garbage per check: the Lua validator's is its decoded body (318 KB for the 1,000 items, 6.5 KB for
200 keys, 0.4 to 0.5 KB for the documents' requests); the C validator's is the result table the
module builds (0.2 to 0.4 KB), whatever the body.

### Compiling a document, and what it keeps

| Document | Lua: compile, memory | C (FFI): compile, memory (Lua + C heap) | C alone: compile |
| --- | --- | --- | ---: |
| GitHub REST API | 264 ms, 7.3 MB | 244 ms, 2.4 + 16.3 MB | 45 ms |
| Carpet Express 3.0 | 22.3 ms, 985 KB | 4.7 ms, 37 + 970 KB | 1.7 ms |
| Carpet Express 3.1 | 27.3 ms, 1,112 KB | 4.7 ms, 39 + 968 KB | |
| Carpet Express 2.0 | 19.7 ms, 879 KB | 4.0 ms, 39 + 455 KB | |
| RealWorld Conduit | 4.9 ms, 222 KB | 0.8 ms, 23 + 192 KB | 0.17 ms |

The C heap is malloc's (glibc's `mallinfo2`); PCRE2's JIT code isn't in it.

### Schemas alone (`compile_schema`)

Through the FFI, the C validator's `Validator:validate` writes the Lua value as JSON in Lua before
the library reads it, and `compile_schema` writes the whole document for each schema. That decides
its times: 2.7 µs per Carpet Express 3.1 body against 0.58 for Lua, 4.7 ms against 0.30 for the
1,000 items, 49 against 13 µs on the stress-regex body, 104 against 70 on the patternProperties
ones; and 1.7 seconds to compile GitHub's 40 body schemas against 5 ms. The Kong plugin doesn't use
this API (it validates the request's body text), so these numbers say nothing about the plugin.

### Where each wins

- **C** on everything that reads a body or a response: valid requests take 0.5 to 0.75 of the Lua
  validator's time warm and 0.45 to 0.8 cold, invalid ones 0.4 to 0.5, responses 0.3 to 0.5, large
  bodies 0.3 (and a quarter when the first item is wrong: it stops there, Lua decodes the whole body
  first), with next to no Lua garbage. It compiles a document 4 to 6 times as fast, except GitHub's,
  where both take about 250 ms.
- **Lua** on unrouted requests, 1.7 to 2.9 times as fast. The library routes them in 0.22 to
  0.24 µs, faster than Lua, but the module then copies each error's four C strings into a table
  (`copy_errors`), about 0.8 µs; valid requests, without errors, pay about 0.2 µs for the module.
  And in memory on GitHub's description: 7.3 MB against 18.7.
- **About even** on patterns: both run PCRE2 with its JIT, and the regex body takes 0.6 to 0.9 of
  Lua's time in C. On `patternProperties` C is ahead on valid bodies (0.65) and nearly even on
  invalid ones, where Lua meets the faulty key early in the decoded table's order and C reads to it
  in the text's.

What the numbers point to for the C module: build a failed result's errors lazily, or with fewer
strings, for unrouted and invalid requests; hand `compile_spec` the document's text instead of
writing the decoded document back to JSON in Lua (the library alone compiles GitHub's in 45 ms of
the 244); and, for `compile_schema`, write the document once per document rather than per schema.
