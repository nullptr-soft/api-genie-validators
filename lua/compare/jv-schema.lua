-- Compares apigenie.openapi.schema with API Genie's C++ validator, jv_schema, verdict by verdict.
--
--   luajit compare/jv-schema.lua --tool <jv_schema_check> --suite <Test Suite dir> \
--     --meta <jv_schema resources dir> --out <directory> [spec directories or files ...]
--
-- Two corpora go through both validators:
--   * the JSON Schema Test Suite (draft 4 and 2020-12, with `optional/` and the formats), every
--     test's instance, whatever the expected verdict, so both are compared on the same footing;
--   * the component schemas of the OpenAPI documents found under the given paths, each against
--     its examples and generated instances (plain values, an object built from its properties,
--     the same object without a required property, with an unknown property, with each property
--     of the wrong type), once with formats as annotations and once asserted.
-- OpenAPI schemas go to jv_schema the way the mocks and contract checks use it: as a standalone
-- copy (jv_schema/standalone.hpp).
--
-- It writes <out>/cases.json (the tool's input), <out>/jv_schema.json (its verdicts) and
-- <out>/report.md (the disagreements), and prints a summary. Exits 1 when they disagree.

local here = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]*$") or "."
package.path = here .. "/../api-genie-openapi/src/?.lua;" .. here .. "/?.lua;" .. package.path

local common = require("common")
local schema = require("apigenie.openapi.schema")
local loader = require("apigenie.openapi.loader")
local value = require("apigenie.openapi.value")

local cjson = common.cjson
cjson.encode_number_precision(16)
cjson.encode_invalid_numbers(false)
cjson.encode_escape_forward_slash(false)

local json_type, array = value.json_type, value.array

local opts = { paths = {} }
do
  local i = 1
  while i <= #arg do
    local a = arg[i]
    if a == "--tool" or a == "--suite" or a == "--meta" or a == "--out" or a == "--max-schemas" then
      opts[a:sub(3):gsub("-", "_")] = arg[i + 1]
      i = i + 2
    else
      opts.paths[#opts.paths + 1] = a
      i = i + 1
    end
  end
end
if not (opts.tool and opts.suite and opts.meta and opts.out) then
  io.stderr:write("usage: luajit jv-schema.lua --tool <jv_schema_check> --suite <dir> --meta <dir> --out <dir> [paths...]\n")
  os.exit(2)
end
local max_schemas = tonumber(opts.max_schemas) or 60
os.execute('mkdir -p "' .. opts.out .. '"')

local JV_NAMES = { draft4 = "draft-04", ["2020-12"] = "2020-12", oas30 = "openapi-3.0", oas31 = "openapi-3.1" }

local cases = {} -- what goes to the tool
local meta = {} -- per case: key, Lua verdicts and errors
local documents = {}
local resolve = common.resolver(opts.suite, opts.meta)

local function lua_verdicts(validator, compile_err, instances)
  local verdicts, errors = {}, {}
  for i, inst in ipairs(instances) do
    if not validator then
      verdicts[i] = "compile error: " .. tostring(compile_err)
    else
      local ok, valid, errs = pcall(validator.validate, validator, inst)
      if not ok then
        verdicts[i] = "error: " .. tostring(valid)
      elseif not valid and errs[1] and errs[1].message:find("leads back to its own evaluation", 1, true) then
        verdicts[i] = "error: " .. errs[1].message
      else
        verdicts[i] = valid
        errors[i] = errs
      end
    end
  end
  return verdicts, errors
end

-- The Test Suite ---------------------------------------------------------------------------

local SUITE_RUNS = {
  { dir = "draft4", dialect = "draft4" },
  { dir = "draft4/optional", dialect = "draft4" },
  { dir = "draft4/optional/format", dialect = "draft4", formats = "assert" },
  { dir = "draft2020-12", dialect = "2020-12" },
  { dir = "draft2020-12/optional", dialect = "2020-12" },
  { dir = "draft2020-12/optional/format", dialect = "2020-12", formats = "assert" },
}

for _, run in ipairs(SUITE_RUNS) do
  local dir = opts.suite .. "/tests/" .. run.dir
  for _, file in ipairs(common.json_files(dir)) do
    for _, group in ipairs(assert(common.read_json(dir .. "/" .. file))) do
      local instances, descriptions = array({}), {}
      for i, test in ipairs(group.tests) do
        instances[i] = test.data
        descriptions[i] = test.description
      end
      local validator, err = schema.compile(group.schema, { dialect = run.dialect, resolve = resolve, formats = run.formats })
      local verdicts, errors = lua_verdicts(validator, err, instances)
      cases[#cases + 1] = { dialect = JV_NAMES[run.dialect], formats = run.formats or "default", schema = group.schema,
        instances = instances }
      meta[#cases] = { corpus = "suite", key = run.dir .. "/" .. file .. " | " .. group.description,
        descriptions = descriptions, verdicts = verdicts, errors = errors, instances = instances }
    end
  end
end

-- OpenAPI documents ------------------------------------------------------------------------

local SIMPLE = {
  string = "text", integer = 1, number = 1.5, boolean = true,
}

local function sample(s, depth)
  if json_type(s) ~= "object" then
    return "text"
  end
  if s.example ~= nil then
    return s.example
  end
  if json_type(s.enum) == "array" and s.enum[1] ~= nil then
    return s.enum[1]
  end
  local t = s.type
  if json_type(t) == "array" then
    t = t[1]
  end
  if t == "object" or (t == nil and json_type(s.properties) == "object") then
    local obj = {}
    if depth < 2 and json_type(s.properties) == "object" then
      for k, p in pairs(s.properties) do
        obj[k] = sample(p, depth + 1)
      end
    end
    return obj
  elseif t == "array" then
    return array({ depth < 2 and sample(s.items, depth + 1) or nil })
  end
  return SIMPLE[t] or "text"
end

local function copy(t)
  if json_type(t) == "array" then
    local out = array({})
    for i, v in ipairs(t) do
      out[i] = v
    end
    return out
  end
  local out = {}
  for k, v in pairs(t) do
    out[k] = v
  end
  return out
end

-- Instances for one schema: plain values, its examples, an object built from it and mutants.
local function instances_for(s)
  local list = array({ value.null, true, 0, -1, 1.5, "", "text", "2024-01-01", {}, array({}) })
  if json_type(s) ~= "object" then
    return list
  end
  if s.example ~= nil then
    list[#list + 1] = s.example
  end
  if json_type(s.examples) == "array" then
    for _, e in ipairs(s.examples) do
      list[#list + 1] = e
    end
  end
  local built = sample(s, 0)
  list[#list + 1] = built
  if json_type(built) == "object" then
    if json_type(s.required) == "array" and s.required[1] then
      local without = copy(built)
      without[s.required[1]] = nil
      list[#list + 1] = without
    end
    local extra = copy(built)
    extra.unexpected_property_x = 1
    list[#list + 1] = extra
    local n = 0
    for _, k in ipairs(value.sorted_keys(built)) do
      if n >= 6 then
        break
      end
      local flipped = copy(built)
      local v = built[k]
      flipped[k] = type(v) == "string" and 42 or "42"
      list[#list + 1] = flipped
      local nulled = copy(built)
      nulled[k] = value.null
      list[#list + 1] = nulled
      n = n + 1
    end
  elseif json_type(built) == "array" and built[1] ~= nil then
    local wrong = array({ built[1], type(built[1]) == "string" and 42 or "42" })
    list[#list + 1] = wrong
  end
  return list
end

local function spec_files(path)
  local files = {}
  local p = io.popen('find "' .. path .. '" -type f \\( -name "*.yaml" -o -name "*.yml" -o -name "*.json" \\) 2>/dev/null | sort')
  for f in p:lines() do
    files[#files + 1] = f
  end
  p:close()
  return files
end

local doc_stats = { files = 0, openapi = 0, skipped = 0, schemas = 0 }
for _, path in ipairs(opts.paths) do
  for _, file in ipairs(spec_files(path)) do
    local text = common.read(file)
    if text and (text:find("openapi", 1, true)) then
      doc_stats.files = doc_stats.files + 1
      local doc, version = loader.load(text)
      local encoded = doc and cjson.encode(doc)
      local schemas = doc and json_type(doc.components) == "object" and doc.components.schemas
      if not doc or not encoded or json_type(schemas) ~= "object" then
        doc_stats.skipped = doc_stats.skipped + 1
      else
        doc_stats.openapi = doc_stats.openapi + 1
        documents[#documents + 1] = doc
        local doc_index = #documents - 1
        local dialect = loader.dialect(doc, version)
        local names = value.sorted_keys(schemas)
        for n, name in ipairs(names) do
          if n > max_schemas then
            break
          end
          local ptr = "/components/schemas/" .. name:gsub("~", "~0"):gsub("/", "~1")
          local instances = instances_for(schemas[name])
          for _, formats in ipairs({ "annotate", "assert" }) do
            local validator, err = schema.compile(doc, { dialect = dialect, pointer = ptr, formats = formats })
            local verdicts, errors = lua_verdicts(validator, err, instances)
            cases[#cases + 1] = { dialect = JV_NAMES[dialect], formats = formats, document = doc_index, pointer = ptr,
              instances = instances }
            meta[#cases] = { corpus = "openapi", key = file .. " | " .. ptr .. " | formats " .. formats,
              verdicts = verdicts, errors = errors, instances = instances }
            doc_stats.schemas = doc_stats.schemas + 1
          end
        end
      end
    end
  end
end

-- Run jv_schema and compare ----------------------------------------------------------------

local cases_path = opts.out .. "/cases.json"
local result_path = opts.out .. "/jv_schema.json"
common.write(cases_path, common.encode_sorted({ remotes = opts.suite .. "/remotes", documents = array(documents),
  cases = array(cases) }))
local status = os.execute('"' .. opts.tool .. '" "' .. cases_path .. '" > "' .. result_path .. '"')
if status ~= 0 and status ~= true then
  io.stderr:write("jv_schema_check failed\n")
  os.exit(2)
end
local results = assert(common.read_json(result_path))

local summary = {
  suite = { compared = 0, agree = 0, lua_only_valid = 0, jv_only_valid = 0, not_comparable = 0 },
  openapi = { compared = 0, agree = 0, lua_only_valid = 0, jv_only_valid = 0, not_comparable = 0 },
}
local report = {}
local function encode(v)
  local s = cjson.encode(v) or tostring(v)
  if #s > 200 then
    s = s:sub(1, 200) .. "..."
  end
  return s
end

for i, m in ipairs(meta) do
  local s = summary[m.corpus]
  local theirs = results[i]
  for j, mine in ipairs(m.verdicts) do
    local other = theirs
    if type(theirs) == "table" then
      other = theirs[j]
    end
    if type(mine) ~= "boolean" or type(other) ~= "boolean" then
      s.not_comparable = s.not_comparable + 1
      if type(mine) ~= type(other) or mine ~= other then
        report[#report + 1] = { corpus = m.corpus, kind = "not comparable", key = m.key,
          test = m.descriptions and m.descriptions[j], instance = encode(m.instances[j]),
          lua = tostring(mine), jv = tostring(other) }
      end
    else
      s.compared = s.compared + 1
      if mine == other then
        s.agree = s.agree + 1
      else
        local kind = mine and "Lua accepts, jv_schema rejects" or "jv_schema accepts, Lua rejects"
        if mine then
          s.lua_only_valid = s.lua_only_valid + 1
        else
          s.jv_only_valid = s.jv_only_valid + 1
        end
        local errs = m.errors[j]
        report[#report + 1] = { corpus = m.corpus, kind = kind, key = m.key,
          test = m.descriptions and m.descriptions[j], instance = encode(m.instances[j]),
          lua = tostring(mine) .. (errs and errs[1] and (" (" .. errs[1].keyword .. " at '" .. errs[1].instance_path .. "': " .. errs[1].message .. ")") or ""),
          jv = tostring(other) }
      end
    end
  end
end

local lines = { "# apigenie.openapi.schema compared with jv_schema", "" }
lines[#lines + 1] = string.format("OpenAPI documents: %d read, %d with component schemas, %d schema runs.",
  doc_stats.files, doc_stats.openapi, doc_stats.schemas)
lines[#lines + 1] = ""
lines[#lines + 1] = "| Corpus | Compared | Agree | Lua accepts, jv_schema rejects | jv_schema accepts, Lua rejects | Not comparable |"
lines[#lines + 1] = "| --- | ---: | ---: | ---: | ---: | ---: |"
for _, corpus in ipairs({ "suite", "openapi" }) do
  local s = summary[corpus]
  lines[#lines + 1] = string.format("| %s | %d | %d | %d | %d | %d |", corpus, s.compared, s.agree, s.lua_only_valid,
    s.jv_only_valid, s.not_comparable)
  print(string.format("%-8s compared %6d  agree %6d  lua-only-valid %4d  jv-only-valid %4d  not comparable %4d", corpus,
    s.compared, s.agree, s.lua_only_valid, s.jv_only_valid, s.not_comparable))
end
lines[#lines + 1] = ""
for _, r in ipairs(report) do
  lines[#lines + 1] = string.format("- **%s** `%s`%s\n  - instance: `%s`\n  - Lua: %s\n  - jv_schema: %s", r.kind, r.key,
    r.test and (" | " .. r.test) or "", r.instance, r.lua, r.jv)
end
common.write(opts.out .. "/report.md", table.concat(lines, "\n") .. "\n")
print("report: " .. opts.out .. "/report.md (" .. #report .. " entries)")

local disagreements = summary.suite.lua_only_valid + summary.suite.jv_only_valid + summary.openapi.lua_only_valid
  + summary.openapi.jv_only_valid
os.exit(disagreements == 0 and 0 or 1)
