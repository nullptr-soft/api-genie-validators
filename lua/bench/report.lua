-- Writes the benchmark's report, in Markdown, from the results run.sh collected.
--
--   bench/run-lua.sh bench/report.lua <run.sh's --out directory>
--
-- Per workload and scenario, for each validator: the cases it checked, how many of its verdicts
-- are the expected ones, the mean and median time of one check, its mean time with cold caches
-- (bench.lua's --cold-kb), checks per second on one core, the Lua garbage of one check, and the
-- time to compile the document (or the schemas) and the memory the compiled form keeps. Means are
-- over the cases a validator checked, so compare rows with the same number of cases. A document's
-- requests and responses are workloads of their own (<name>.requests.json, <name>.responses.json)
-- and share a section, which ends with the mean over all cases of each: the number to compare two
-- versions of one validator by.

local here = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]*$") or "."
package.path = here .. "/../api-genie-openapi/src/?.lua;" .. here .. "/../compare/?.lua;" .. package.path

local common = require("common")
local cjson = common.cjson
local null = cjson.null

local dir = arg[1]
if not dir then
  io.stderr:write("usage: report.lua <directory>\n")
  os.exit(2)
end

local ORDER = { "apigenie", "apigenie-native", "api7", "oasvalidator", "apigenie-schema", "apigenie-native-schema",
  "jsonschema", "ljsonschema", "native" }
local LABELS = {
  apigenie = "API Genie (Lua)",
  ["apigenie-native"] = "API Genie (C, FFI)",
  api7 = "lua-resty-openapi-validator",
  oasvalidator = "lua-oasvalidator",
  ["apigenie-schema"] = "API Genie (Lua)",
  ["apigenie-native-schema"] = "API Genie (C, FFI)",
  jsonschema = "jsonschema (api7)",
  ljsonschema = "lua-resty-ljsonschema (Kong)",
  native = "API Genie (native C++)",
}
local SCENARIOS = { "request-valid", "request-invalid", "request-unrouted", "response-valid", "response-invalid" }

local function list(directory, suffix)
  local files = {}
  local p = io.popen('ls -1 "' .. directory .. '" 2>/dev/null')
  for name in p:lines() do
    if name:sub(-#suffix) == suffix then
      files[#files + 1] = name
    end
  end
  p:close()
  table.sort(files)
  return files
end

local function num(v)
  return type(v) == "number" and v or nil
end

local function median(values)
  if #values == 0 then
    return nil
  end
  table.sort(values)
  local m = math.floor((#values + 1) / 2)
  if #values % 2 == 1 then
    return values[m]
  end
  return (values[m] + values[m + 1]) / 2
end

local function us(ns)
  if not ns then
    return "-"
  end
  if ns >= 1e5 then
    return string.format("%.0f", ns / 1e3)
  elseif ns >= 1e4 then
    return string.format("%.1f", ns / 1e3)
  end
  return string.format("%.2f", ns / 1e3)
end

local function int(v)
  if not v then
    return "-"
  end
  local s = string.format("%.0f", v)
  return (s:reverse():gsub("(%d%d%d)", "%1,"):reverse():gsub("^,", ""))
end

local function fixed(v, digits)
  return v and string.format("%." .. digits .. "f", v) or "-"
end

-- the results of a workload: validator -> result
local function results_of(base)
  local found = {}
  for _, name in ipairs(list(dir .. "/results", ".json")) do
    if name:sub(1, #base + 1) == base .. "." then
      local validator = name:sub(#base + 2, -6)
      found[validator] = common.read_json(dir .. "/results/" .. name)
    end
  end
  return found
end

-- one row per validator: { label, n, total, agree, mean, median, cold, garbage, compile, memory, c_memory }
local function stats(entries, total, result)
  local ns, agree, n = {}, 0, 0
  local sum, cold_sum, cold_n = 0, 0, 0
  for _, e in ipairs(entries) do
    if e.ns then
      n = n + 1
      ns[#ns + 1] = e.ns
      sum = sum + e.ns
      if e.cold then
        cold_sum, cold_n = cold_sum + e.cold, cold_n + 1
      end
      if e.valid == e.expect then
        agree = agree + 1
      end
    end
  end
  return { n = n, total = total, agree = agree, mean = n > 0 and sum / n or nil, median = median(ns),
    cold = cold_n > 0 and cold_n == n and cold_sum / cold_n or nil,
    garbage = num(result.garbage_b), compile = num(result.compile_ms), memory = num(result.memory_kb),
    c_memory = num(result.c_memory_kb) }
end

-- the memory cell: the Lua heap's, or for a validator written in C both heaps, "total (C n)"
local function memory_cell(v, s)
  if v == "native" then
    return "-"
  elseif s.c_memory then
    return int((s.memory or 0) + s.c_memory) .. " (C " .. int(s.c_memory) .. ")"
  end
  return int(s.memory)
end

-- A per-case table (for workloads with `per_case`, the stress workloads): a row per case, a
-- column per validator, the mean µs of the case, and with cold caches when there is that timing.
-- `cell(r, i)` gives a validator's mean and cold ns for case i, or nil.
local function per_case_table(put_line, names, results, cell)
  local cols = {}
  for _, v in ipairs(ORDER) do
    local r = results[v]
    if r and not (r.crashed or r.unsupported) then
      cols[#cols + 1] = v
    end
  end
  if #cols == 0 then
    return
  end
  local header, rule = { "| Case" }, { "| ---" }
  for _, v in ipairs(cols) do
    header[#header + 1] = LABELS[v]
    rule[#rule + 1] = "---:"
  end
  put_line(table.concat(header, " | ") .. " |")
  put_line(table.concat(rule, " | ") .. " |")
  for i, name in ipairs(names) do
    local row = { "| " .. name }
    for _, v in ipairs(cols) do
      local mean, cold = cell(results[v], i)
      row[#row + 1] = mean and (us(mean) .. (cold and " / " .. us(cold) or "")) or "-"
    end
    put_line(table.concat(row, " | ") .. " |")
  end
  put_line()
end

local function note_of(result)
  if not result then
    return "not run"
  elseif result.crashed then
    return "crashed (" .. result.crashed .. ")"
  elseif result.unsupported then
    return result.unsupported
  end
end

local out = {}
local function put(line)
  out[#out + 1] = line or ""
end

put("# Lua OpenAPI validators: benchmark results")
put()
put("Produced by `packages/lua/bench/run.sh`. Times are per check of one request (with its response in the")
put("`response-*` scenarios) or one schema instance, on one core; lower is better. \"Checks/s\" is 1 / mean.")
put("A document's requests are timed in rounds of their own, and its responses in others, so a request's")
put("time doesn't depend on whether the validator checks responses too. \"Cold µs\" is the mean when a")
put("buffer is overwritten before each check, outside its timing: a check that starts with cold caches,")
put("as one between a gateway's other work does (the Lua validators only).")
put("\"Expected\" counts the verdicts that match the case's expectation (valid or invalid): a validator that")
put("checks less passes more invalid cases. Garbage is what one check allocates on the Lua heap; memory is")
put("what the compiled document keeps there, and for API Genie's C validator the C heap's share too (\"C n\",")
put("malloc's, where the system tells; PCRE2's JIT code isn't counted). The native C++ validator keeps its")
put("memory outside Lua, uncounted.")
put()
local env = common.read(dir .. "/environment.txt")
if env then
  put("```text")
  put((env:gsub("\n$", "")))
  put("```")
  put()
end
local summary = common.read(dir .. "/workloads/summary.txt")
if summary then
  put("Workloads:")
  put()
  for line in summary:gmatch("[^\n]+") do
    put("- " .. line)
  end
  put()
end

-- Headline: valid requests, per workload
local headline = {}

for _, file in ipairs(list(dir .. "/workloads", ".requests.json")) do
  local base = file:sub(1, -6)
  local workload = common.read_json(dir .. "/workloads/" .. file)
  -- the document's two workloads, each with its results
  local parts = { { workload = workload, results = results_of(base) } }
  local responses_base = base:gsub("%.requests$", ".responses")
  local responses = common.read_json(dir .. "/workloads/" .. responses_base .. ".json")
  if responses then
    parts[2] = { workload = responses, results = results_of(responses_base) }
  end
  put("## " .. workload.spec .. " (" .. (workload.version == "2.0" and "Swagger " or "OpenAPI ") .. workload.version
    .. "): requests" .. (responses and " and responses" or ""))
  put()
  local notes = {}
  for _, scenario in ipairs(SCENARIOS) do
    for _, part in ipairs(parts) do
      local cases, results = part.workload.cases, part.results
      local idx = {}
      for i, case in ipairs(cases) do
        if case.scenario == scenario then
          idx[#idx + 1] = i
        end
      end
      if #idx > 0 then
        put("### " .. scenario .. " (" .. #idx .. " cases)")
        put()
        put("| Validator | Checked | Expected | Mean µs | Median µs | Cold µs | Checks/s | Garbage B | Compile ms | Memory KB |")
        put("| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
        for _, v in ipairs(ORDER) do
          local r = results[v]
          if r then
            local note = note_of(r)
            if note then
              -- what a validator doesn't do at all is said once, under the requests
              if part == parts[1] or not notes[v] then
                notes[v] = note
              end
            else
              local entries = {}
              for _, i in ipairs(idx) do
                local valid = r.valid and r.valid[i]
                entries[#entries + 1] = { ns = r.ns and num(r.ns[i]), cold = r.cold_ns and num(r.cold_ns[i]),
                  valid = valid ~= null and valid ~= nil and (valid and "valid" or "invalid"), expect = cases[i].expect }
              end
              local s = stats(entries, #idx, r)
              if v == "native" and r.documents and r.documents[1] then
                s.compile = num(r.documents[1].load_ms)
              end
              if s.n == 0 then
                put(string.format("| %s | 0 / %d | | | | | | | | |", LABELS[v], #idx))
                if r.skipped then
                  for reason in pairs(r.skipped) do
                    notes[v] = reason
                  end
                end
              else
                put(string.format("| %s | %d / %d | %d | %s | %s | %s | %s | %s | %s | %s |", LABELS[v], s.n, #idx, s.agree,
                  us(s.mean), us(s.median), us(s.cold), int(s.mean and 1e9 / s.mean), v == "native" and "-" or int(s.garbage),
                  fixed(s.compile, 1), memory_cell(v, s)))
                if scenario == "request-valid" then
                  headline[#headline + 1] = { spec = workload.spec, validator = v, mean = s.mean, cold = s.cold, n = s.n,
                    total = #idx }
                end
              end
            end
          end
        end
        put()
      end
    end
  end
  -- the whole round of each workload: what two versions of one validator are compared by, since
  -- time moves between neighbouring cases
  for k, part in ipairs(parts) do
    local cases, results = part.workload.cases, part.results
    local rows = {}
    for _, v in ipairs(ORDER) do
      local r = results[v]
      if r and not note_of(r) then
        local entries = {}
        for i = 1, #cases do
          entries[i] = { ns = r.ns and num(r.ns[i]), cold = r.cold_ns and num(r.cold_ns[i]) }
        end
        local s = stats(entries, #cases, r)
        if s.n > 0 then
          rows[#rows + 1] = string.format("| %s | %d / %d | %s | %s |", LABELS[v], s.n, #cases, us(s.mean), us(s.cold))
        end
      end
    end
    if #rows > 0 then
      put("### all " .. (k == 1 and "requests" or "responses") .. " (" .. #cases .. " cases)")
      put()
      put("| Validator | Checked | Mean µs | Cold µs |")
      put("| --- | ---: | ---: | ---: |")
      for _, row in ipairs(rows) do
        put(row)
      end
      put()
    end
  end
  if workload.per_case then
    put("### per case (mean µs" .. " / with cold caches)")
    put()
    local names = {}
    for i, case in ipairs(workload.cases) do
      names[i] = case.name
    end
    per_case_table(put, names, parts[1].results, function(r, i)
      return r.ns and num(r.ns[i]), r.cold_ns and num(r.cold_ns[i])
    end)
  end
  for _, v in ipairs(ORDER) do
    if notes[v] then
      put("- " .. LABELS[v] .. ": " .. notes[v])
    end
  end
  if next(notes) then
    put()
  end
end

for _, file in ipairs(list(dir .. "/workloads", ".schemas.json")) do
  local base = file:sub(1, -6)
  local workload = common.read_json(dir .. "/workloads/" .. file)
  local results = results_of(base)
  local total = 0
  for _, case in ipairs(workload.cases) do
    total = total + #case.instances
  end
  put("## " .. workload.spec .. " (OpenAPI " .. workload.version .. "): request body schemas")
  put()
  put(string.format("%d schemas, %d instances (the bodies of the valid and invalid requests).", #workload.cases, total))
  put()
  put("| Validator | Checked | Expected | Mean µs | Median µs | Checks/s | Garbage B | Compile ms | Memory KB |")
  put("| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
  local notes = {}
  for _, v in ipairs(ORDER) do
    local r = results[v]
    if r then
      local note = note_of(r)
      if note then
        notes[v] = note
      else
        local entries, compile = {}, 0
        local failed = 0
        for i, case in ipairs(workload.cases) do
          local c = r.cases and r.cases[i]
          if type(c) == "table" and c.ns then
            compile = compile + (num(c.compile_ms) or 0)
            for j = 1, #case.instances do
              local valid = c.valid[j]
              entries[#entries + 1] = { ns = num(c.ns[j]),
                valid = valid ~= null and valid ~= nil and (valid and "valid" or "invalid"), expect = case.expect[j] }
            end
          else
            failed = failed + 1
          end
        end
        local s = stats(entries, total, r)
        if v == "native" then
          s.compile = compile
        end
        if failed > 0 then
          notes[v] = failed .. " of the " .. #workload.cases .. " schemas don't compile"
        end
        put(string.format("| %s | %d / %d | %d | %s | %s | %s | %s | %s | %s |", LABELS[v], s.n, total, s.agree, us(s.mean),
          us(s.median), int(s.mean and 1e9 / s.mean), v == "native" and "-" or int(s.garbage), fixed(s.compile, 1),
          memory_cell(v, s)))
      end
    end
  end
  put()
  if workload.per_case then
    put("Per instance (mean µs):")
    put()
    -- the instances of all schemas in order, as (schema, instance) pairs
    local names, at = {}, {}
    for i, case in ipairs(workload.cases) do
      for j = 1, #case.instances do
        names[#names + 1] = case.instance_names and case.instance_names[j] or (case.name .. " #" .. j)
        at[#at + 1] = { i, j }
      end
    end
    per_case_table(put, names, results, function(r, k)
      local c = r.cases and r.cases[at[k][1]]
      if type(c) == "table" and c.ns then
        return num(c.ns[at[k][2]])
      end
    end)
  end
  for _, v in ipairs(ORDER) do
    if notes[v] then
      put("- " .. LABELS[v] .. ": " .. notes[v])
    end
  end
  if next(notes) then
    put()
  end
end

-- the headline goes first, after the introduction
if #headline > 0 then
  local h = { "## Valid requests at a glance", "", "Mean µs per valid request (cases checked / cases).", "" }
  local specs, seen = {}, {}
  local by = {}
  local present = {}
  for _, e in ipairs(headline) do
    if not seen[e.spec] then
      seen[e.spec] = true
      specs[#specs + 1] = e.spec
    end
    by[e.spec .. "|" .. e.validator] = e
    present[e.validator] = true
  end
  local cols = {}
  for _, v in ipairs(ORDER) do
    if present[v] then
      cols[#cols + 1] = v
    end
  end
  local header, rule = { "| Document" }, { "| ---" }
  for _, v in ipairs(cols) do
    header[#header + 1] = LABELS[v]
    rule[#rule + 1] = "---:"
  end
  h[#h + 1] = table.concat(header, " | ") .. " |"
  h[#h + 1] = table.concat(rule, " | ") .. " |"
  local any_cold = false
  for _, spec in ipairs(specs) do
    local row = { "| " .. spec }
    for _, v in ipairs(cols) do
      local e = by[spec .. "|" .. v]
      row[#row + 1] = e and string.format("%s (%d/%d)", us(e.mean), e.n, e.total) or "-"
      any_cold = any_cold or (e ~= nil and e.cold ~= nil)
    end
    h[#h + 1] = table.concat(row, " | ") .. " |"
  end
  h[#h + 1] = ""
  if any_cold then
    h[#h + 1] = "The same with cold caches (a buffer overwritten before each check, outside its timing):"
    h[#h + 1] = ""
    h[#h + 1] = table.concat(header, " | ") .. " |"
    h[#h + 1] = table.concat(rule, " | ") .. " |"
    for _, spec in ipairs(specs) do
      local row = { "| " .. spec }
      for _, v in ipairs(cols) do
        local e = by[spec .. "|" .. v]
        row[#row + 1] = e and e.cold and us(e.cold) or "-"
      end
      h[#h + 1] = table.concat(row, " | ") .. " |"
    end
    h[#h + 1] = ""
  end
  -- after the workload list: before the first "## " section
  local at = #out + 1
  for i, line in ipairs(out) do
    if line:sub(1, 3) == "## " then
      at = i
      break
    end
  end
  for i = #h, 1, -1 do
    table.insert(out, at, h[i])
  end
end

io.stdout:write(table.concat(out, "\n"), "\n")
