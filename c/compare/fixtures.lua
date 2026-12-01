-- Runs the Lua library's engine-neutral fixtures against the C validator: the OpenAPI 3.1 documents
-- of spec/fixtures/oas31.lua (`$id`s and anchors that references name across the document,
-- `$dynamicRef`, `jsonSchemaDialect`, `$schema` in a schema) and the `x-apigenie-max-depth` cases
-- of spec/fixtures/max_depth.lua. The documents' answers are those of the fixtures with the first
-- error, and the Lua library's with all_errors (the fixtures list the first error's set).
--
--   LUA_CPATH=<dir of the native library>/?.so luajit packages/c/compare/fixtures.lua
--
-- Prints each failure and a count, and exits 1 when one failed.

local here = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]*$") or "."
local lua_dir = here .. "/../../lua/api-genie-openapi"
package.path = lua_dir .. "/src/?.lua;" .. here .. "/../lua/?.lua;" .. package.path

local ffi = require("ffi")
local native = require("apigenie.openapi.native")
local openapi = require("apigenie.openapi")
local lib = ffi.load(assert(package.searchpath("apigenie.openapi.native_c", package.cpath)))

local passed, failed = 0, 0

local function check(label, ok, detail)
  if ok then
    passed = passed + 1
  else
    failed = failed + 1
    print("FAIL " .. label .. (detail and ("\n    " .. detail) or ""))
  end
end

local function errors_of(result)
  local out = {}
  for i, e in ipairs(result.errors) do
    out[i] = e.location .. " " .. e.code
  end
  table.sort(out)
  return table.concat(out, ", ")
end

-- OpenAPI 3.1 ------------------------------------------------------------------------------------

-- whether `got` is `want`, or without all_errors one of the errors in `want`
local function same(got, want, count, all_errors)
  return got == want or (not all_errors and count == 1 and (", " .. want .. ", "):find(", " .. got .. ", ", 1, true) ~= nil)
end

for _, entry in ipairs(dofile(lua_dir .. "/spec/fixtures/oas31.lua")) do
  for _, all_errors in ipairs({ false, true }) do
    local label = entry.name .. (all_errors and " (all_errors)" or "")
    local doc, version = native.load(entry.document)
    local spec, err = doc and native.compile_spec(doc, version, { all_errors = all_errors })
    check(label .. ": compiles", spec and #spec.problems == 0, err or (spec and table.concat(spec.problems, "; ")))
    local lua_spec = all_errors and assert(openapi.compile_spec(doc, version, { all_errors = true }))
    if spec then
      for _, case in ipairs(entry.cases) do
        local ok, result = spec:validate_request(case.request)
        local want, want_ok = table.concat(case.errors, ", "), #case.errors == 0
        local lua_result
        if lua_spec then
          want_ok, lua_result = lua_spec:validate_request(case.request)
          want = errors_of(lua_result)
        end
        local got = errors_of(result)
        check(label .. ": " .. case.it, same(got, want, #result.errors, all_errors) and ok == want_ok,
          "expected " .. want .. "; got " .. got)
        if case.response then
          local rok, checked = spec:validate_response(result, case.response)
          want, want_ok = table.concat(case.response_errors, ", "), #case.response_errors == 0
          if lua_spec then
            local lua_checked
            want_ok, lua_checked = lua_spec:validate_response(lua_result, case.response)
            want = errors_of(lua_checked)
          end
          got = errors_of(checked)
          check(label .. ": " .. case.it .. " (response)", same(got, want, #checked.errors, all_errors)
            and rok == want_ok, "expected " .. want .. "; got " .. got)
        end
      end
    end
  end
end

-- x-apigenie-max-depth ----------------------------------------------------------------------------

local result = ffi.new("apg_result")
local errptr = ffi.new("char*[1]")

local function compile(text, dialect, all_errors, schema_paths)
  local o = ffi.new("apg_schema_options")
  lib.apg_schema_options_init(o)
  o.dialect = dialect
  o.all_errors = all_errors and 1 or 0
  o.schema_paths = schema_paths and 1 or 0
  local s = lib.apg_schema_compile(text, #text, o, errptr)
  if s == nil then
    local message = ffi.string(errptr[0])
    lib.apg_free(errptr[0])
    return nil, message
  end
  return ffi.gc(s, lib.apg_schema_free)
end

local ctx = ffi.gc(lib.apg_context_new(nil), lib.apg_context_free)

for _, group in ipairs(dofile(lua_dir .. "/spec/fixtures/max_depth.lua")) do
  if group.tests then
    for _, mode in ipairs({ { true, true }, { false, true }, { false, false } }) do
      local label = ("%s (all_errors=%s, schema_paths=%s)"):format(group.description, tostring(mode[1]),
        tostring(mode[2]))
      local s, err = compile(group.schema, group.dialect, mode[1], mode[2])
      check(label .. ": compiles", s, err)
      if s then
        for _, case in ipairs(group.tests) do
          local valid = lib.apg_schema_validate(s, ctx, case.data, #case.data, result) ~= 0
          check(label .. ": " .. case.data, valid == case.valid)
        end
      end
    end
  else
    local s, err = compile(group.schema, nil, false, true)
    check("refuses " .. group.description, s == nil
      and err == "#/x-apigenie-max-depth: 'x-apigenie-max-depth' must be a non-negative integer", err)
  end
end

do
  local s = assert(compile([[{"properties": {"tree": {"x-apigenie-max-depth": 2,
    "properties": {"next": {"$ref": "#/properties/tree"}}}}}]], nil, true, true))
  local data = '{"tree": {"next": {"next": {"next": 1}}}}'
  local valid = lib.apg_schema_validate(s, ctx, data, #data, result) ~= 0
  local e = result.errors[0]
  check("max depth: one error, at the value, naming the keyword", not valid and result.error_count == 1
    and ffi.string(e.location) == "/tree" and ffi.string(e.schema_path) == "#/properties/tree/x-apigenie-max-depth"
    and ffi.string(e.code) == "x-apigenie-max-depth"
    and ffi.string(e.message) == "value nests deeper than x-apigenie-max-depth allows (2 levels)")
end

print(("%d passed, %d failed"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
