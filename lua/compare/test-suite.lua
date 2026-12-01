-- Runs the JSON Schema Test Suite against apigenie.openapi.schema.
--
--   luajit compare/test-suite.lua <suite dir> <jv_schema resources dir> [--verbose] [--json out.json]
--     [--shared]
--
-- With --shared, schemas are compiled with `schema_paths = false`, so that those that accept the
-- same values share their function, as the schemas of a spec do: the verdicts must be the same.
--
-- Runs drafts 4, 6, 7, 2019-09 and 2020-12 (and their `optional` directories): draft 4 and 7 are
-- what OpenAPI 3.0 and Swagger 2.0 build on, 2020-12 is OpenAPI 3.1's, and 3.1's
-- `jsonSchemaDialect` may name any of them. Every case it skips is listed with its reason in test-suite-skips.lua; a skip that
-- no longer matches anything is reported, so the list can't go stale. Exits 1 on any failure.

local here = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]*$") or "."
package.path = here .. "/../api-genie-openapi/src/?.lua;" .. here .. "/?.lua;" .. package.path

local common = require("common")
local schema = require("apigenie.openapi.schema")
local skips = require("test-suite-skips")

local suite_dir, meta_dir = arg[1], arg[2]
local verbose, json_out, shared = false, nil, false
for i = 3, #arg do
  if arg[i] == "--verbose" then
    verbose = true
  elseif arg[i] == "--json" then
    json_out = arg[i + 1]
  elseif arg[i] == "--shared" then
    shared = true
  end
end
if not suite_dir or not meta_dir then
  io.stderr:write("usage: luajit test-suite.lua <suite dir> <jv_schema resources dir> [--verbose] [--json out.json] "
    .. "[--shared]\n")
  os.exit(2)
end

local resolve = common.resolver(suite_dir, meta_dir)

local RUNS = {
  { dir = "draft4", dialect = "draft4" },
  { dir = "draft4/optional", dialect = "draft4" },
  { dir = "draft4/optional/format", dialect = "draft4", formats = "assert" },
  { dir = "draft6", dialect = "draft6" },
  { dir = "draft6/optional", dialect = "draft6" },
  { dir = "draft6/optional/format", dialect = "draft6", formats = "assert" },
  { dir = "draft7", dialect = "draft7" },
  { dir = "draft7/optional", dialect = "draft7" },
  { dir = "draft7/optional/format", dialect = "draft7", formats = "assert" },
  { dir = "draft2019-09", dialect = "2019-09" },
  { dir = "draft2019-09/optional", dialect = "2019-09" },
  { dir = "draft2019-09/optional/format", dialect = "2019-09", formats = "assert" },
  { dir = "draft2020-12", dialect = "2020-12" },
  { dir = "draft2020-12/optional", dialect = "2020-12" },
  { dir = "draft2020-12/optional/format", dialect = "2020-12", formats = "assert" },
}

local used_skips = {}
local function skip_reason(key)
  for pattern, reason in pairs(skips) do
    if key == pattern or (pattern:sub(-1) == "*" and key:sub(1, #pattern - 1) == pattern:sub(1, -2)) then
      used_skips[pattern] = true
      return reason
    end
  end
  return nil
end

local totals = { passed = 0, failed = 0, skipped = 0 }
local failures = {}
local cases = {}

for _, run in ipairs(RUNS) do
  local dir = suite_dir .. "/tests/" .. run.dir
  local passed, failed, skipped = 0, 0, 0
  for _, file in ipairs(common.json_files(dir)) do
    local groups = assert(common.read_json(dir .. "/" .. file))
    for _, group in ipairs(groups) do
      local group_key = run.dir .. "/" .. file .. " | " .. group.description
      local group_skip = skip_reason(group_key)
      local validator, compile_err
      if not group_skip then
        local options = { dialect = run.dialect, resolve = resolve, formats = run.formats }
        if shared then
          options.schema_paths = false
        end
        validator, compile_err = schema.compile(group.schema, options)
      end
      for _, test in ipairs(group.tests) do
        local key = group_key .. " | " .. test.description
        local reason = group_skip or skip_reason(key)
        if reason then
          skipped = skipped + 1
        else
          local ok, got
          if not validator then
            ok, got = false, "compile error: " .. tostring(compile_err)
          else
            local pcall_ok, valid = pcall(validator.validate, validator, test.data)
            if not pcall_ok then
              ok, got = false, "error: " .. tostring(valid)
            else
              ok, got = valid == test.valid, valid
            end
          end
          cases[#cases + 1] = { key = key, expected = test.valid, got = got }
          if ok then
            passed = passed + 1
          else
            failed = failed + 1
            failures[#failures + 1] = key .. "\n    expected " .. tostring(test.valid) .. ", got " .. tostring(got)
          end
        end
      end
    end
  end
  print(string.format("%-32s %5d passed %4d failed %4d skipped", run.dir, passed, failed, skipped))
  totals.passed = totals.passed + passed
  totals.failed = totals.failed + failed
  totals.skipped = totals.skipped + skipped
end

print(string.format("%-32s %5d passed %4d failed %4d skipped", "total", totals.passed, totals.failed, totals.skipped))

local stale = {}
for pattern in pairs(skips) do
  if not used_skips[pattern] then
    stale[#stale + 1] = pattern
  end
end
table.sort(stale)
for _, pattern in ipairs(stale) do
  print("stale skip: " .. pattern)
end

if #failures > 0 then
  print("")
  for i, f in ipairs(failures) do
    if verbose or i <= 40 then
      print(f)
    end
  end
  if not verbose and #failures > 40 then
    print(string.format("... and %d more (--verbose)", #failures - 40))
  end
end

if json_out then
  common.write(json_out, common.cjson.encode(cases))
end

os.exit((#failures == 0 and #stale == 0) and 0 or 1)
