-- Writes API Genie's whole answer to every case of the benchmark's workloads, one line per case
-- and mode, to compare two versions of the library: a change made to be faster leaves the file
-- as it was.
--
--   bench/run-lua.sh bench/answers.lua [--lib <directory>] [--lazy] [--share] <workloads directory> > answers.txt
--
--   --lib    the `src` directory of another version of api-genie-openapi, instead of this checkout's
--   --lazy   compile schemas on first use; the answers are those without it
--   --share  compile with `share_results`; the answers are those without it
--
-- <workloads directory> is the `workloads` folder of a run of run.sh (or of make-workload.lua).
-- Each case is answered twice:
--   all     with all_errors and reject_unknown_query: the verdict, the status, the operation and
--           every error and warning (where, location, code, message), sorted
--   first   with the default options: the verdict, the status, the operation, how many errors,
--           and whether the `all` answer lists each of them. Which of a value's failures comes
--           first depends on the order `pairs` gives an object's properties in, which changes
--           from one run to the next, so the errors themselves aren't written.
-- Every request is validated twice, and `again` says whether the second answer was the first.
-- Compare two files with `diff`.

local here = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]*$") or "."
local lib, lazy, share, dir
do
  local i = 1
  while i <= #arg do
    if arg[i] == "--lib" then
      lib = arg[i + 1]
      i = i + 2
    elseif arg[i] == "--lazy" then
      lazy = true
      i = i + 1
    elseif arg[i] == "--share" then
      share = true
      i = i + 1
    else
      dir = arg[i]
      i = i + 1
    end
  end
end
if not dir then
  io.stderr:write("usage: answers.lua [--lib <directory>] [--lazy] [--share] <workloads directory>\n")
  os.exit(2)
end
package.path = (lib or here .. "/../api-genie-openapi/src") .. "/?.lua;" .. here .. "/../compare/?.lua;" .. here .. "/?.lua;"
  .. package.path

local common = require("common")
local loader = require("apigenie.openapi.loader")
local spec_mod = require("apigenie.openapi.spec")
local adapter = require("validators.apigenie")

local function escaped(text)
  return (tostring(text):gsub("[%c\\|;]", function(c)
    return string.format("\\x%02x", c:byte())
  end))
end

-- "where|location|code|message" of each error
local function texts(list)
  local out = {}
  for i, e in ipairs(list or {}) do
    out[i] = escaped(e.where) .. "|" .. escaped(e.location) .. "|" .. escaped(e.code) .. "|" .. escaped(e.message)
  end
  table.sort(out)
  return out
end

-- one side's answer: { ok, status, operation, errors = sorted texts, warnings = sorted texts }
local function answer(spec, input)
  local ok, result = spec:validate_request(input.request)
  local a = { tostring(ok), tostring(result.status), result.operation and result.operation.pointer or "-" }
  local errors = texts(result.errors)
  local warnings = {}
  if input.response and result.operation then
    local response_ok, checked = spec:validate_response(result, input.response)
    a[#a + 1] = "response " .. tostring(response_ok) .. " " .. tostring(checked.response)
    for _, t in ipairs(texts(checked.errors)) do
      errors[#errors + 1] = t
    end
    warnings = texts(checked.warnings)
  end
  return table.concat(a, " "), errors, warnings
end

local function files(suffix)
  local found = {}
  local p = io.popen('ls -1 "' .. dir .. '" 2>/dev/null')
  for name in p:lines() do
    if name:sub(-#suffix) == suffix then
      found[#found + 1] = name
    end
  end
  p:close()
  table.sort(found)
  return found
end

local names = files(".requests.json")
for _, name in ipairs(files(".responses.json")) do
  names[#names + 1] = name
end
if #names == 0 then
  io.stderr:write("no workloads in " .. dir .. "\n")
  os.exit(1)
end

for _, name in ipairs(names) do
  local workload = assert(common.read_json(dir .. "/" .. name))
  local doc, version = loader.load(assert(common.read(workload.documents[1])), "json")
  if not doc then
    error(version)
  end
  local all = assert(spec_mod.new(doc, version, { lazy = lazy, share_results = share, all_errors = true,
    reject_unknown_query = true }))
  local first = assert(spec_mod.new(doc, version, { lazy = lazy, share_results = share }))
  for i, case in ipairs(workload.cases) do
    local input = adapter.prepare(nil, case)
    local head = name:gsub("%.json$", "") .. "\t" .. i .. "\t" .. case.scenario .. "\t"
    local verdict, errors, warnings = answer(all, input)
    local again, again_errors = answer(all, input)
    io.stdout:write(head, "all\t", verdict, "\terrors: ", table.concat(errors, " ;; "), "\twarnings: ",
      table.concat(warnings, " ;; "), "\tagain: ",
      tostring(again == verdict and table.concat(again_errors, " ;; ") == table.concat(errors, " ;; ")), "\n")
    local listed = {}
    for _, t in ipairs(errors) do
      listed[t] = true
    end
    local first_verdict, first_errors = answer(first, input)
    local unlisted = {}
    for _, t in ipairs(first_errors) do
      if not listed[t] then
        unlisted[#unlisted + 1] = t
      end
    end
    local first_again, first_again_errors = answer(first, input)
    io.stdout:write(head, "first\t", first_verdict, "\terrors: ", #first_errors, "\tnot in all: ",
      table.concat(unlisted, " ;; "), "\tagain: ", tostring(first_again == first_verdict
        and #first_again_errors == #first_errors), "\n")
  end
  assert(#all.problems == 0 and #first.problems == 0, "a schema of " .. name .. " can't be used")
end
