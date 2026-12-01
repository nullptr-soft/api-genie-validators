-- Times one validator on one workload of make-workload.lua and prints the result as JSON.
--
--   bench/run-lua.sh bench/bench.lua --validator <name> --workload <file> [--seconds S] [--cold-kb N]
--     [--lib <directory>]
--
-- <name> is a module of bench/validators/. A requests or responses workload (<spec>.requests.json,
-- <spec>.responses.json) takes a requests validator, a schemas workload (<spec>.schemas.json) a
-- schemas one. Run each validator in a process of its own (run.sh does), so that one's garbage and
-- JIT traces don't slow another. --lib names the `src` directory of another version of
-- api-genie-openapi, to time it with this benchmark.
--
-- The loop that calls the validator runs in LuaJIT's interpreter, and each check is entered from a
-- C function (`string.gsub` calls it for its one match), as nginx enters a request's handler: the
-- validator is compiled, and its traces end where the check returns. Called by the interpreted
-- loop itself they can't end there (LuaJIT doesn't compile a return into a function it may not
-- compile), and the branches that would stay in the interpreter: API Genie, whose answers return
-- through such branches, took 1.04 to 2 times as long that way, and lua-resty-openapi-validator
-- 0.9 to 1.2 times (README.md, "Keeping it fair"). Compiled into one trace with the validator, as a
-- benchmark's loop otherwise is, the loop's own values take registers in every branch of the
-- validator, and which branches then get none differs from process to process (traces.lua): the
-- same code took half as long in one process as in the next.
--
-- What it measures:
--   compile_ms   the fastest of three compilations of the document (requests: from its JSON text,
--                or its file for a validator that reads files) or of each schema
--   memory_kb    what the compiled document or schemas keep on the Lua heap after a full
--                collection (a validator written in C or C++ keeps its memory outside)
--   c_memory_kb  for a validator written in C and loaded through the FFI (`c_heap` in its
--                adapter), what the compiled document or schemas keep on the C heap (malloc's);
--                absent where the system's malloc doesn't tell
--   ns           per case, the mean time of one check, over rounds that run every case once until
--                they took S seconds together (1 by default), after a warm-up of S/4 seconds
--   cold_ns      with --cold-kb N, per case, the mean time of one check that starts with cold
--                caches: N kilobytes are overwritten before each check, outside its timing, as
--                the work of a gateway between two validations does. Rounds as for `ns`, for half
--                the time.
--   garbage_b    the Lua heap allocated by one round with the collector stopped, per check
--   valid        per case, the validator's verdict (null for a case it can't check)
-- The output has the shape of contract_check's and jv_schema_check's --bench output, which
-- report.lua reads alongside.

local here = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]*$") or "."

local opts = {}
do
  local i = 1
  while i <= #arg do
    opts[arg[i]:gsub("^%-%-", "")] = arg[i + 1]
    i = i + 2
  end
end
if not (opts.validator and opts.workload) then
  io.stderr:write("usage: bench.lua --validator <name> --workload <file> [--seconds S] [--cold-kb N] [--lib <directory>]\n")
  os.exit(2)
end
package.path = (opts.lib or here .. "/../api-genie-openapi/src") .. "/?.lua;" .. here .. "/../compare/?.lua;" .. here
  .. "/?.lua;" .. package.path

local ffi = require("ffi")
local common = require("common")
local cjson = common.cjson

ffi.cdef([[
  typedef struct { long tv_sec; long tv_nsec; } apigenie_bench_timespec;
  int clock_gettime(int clock_id, apigenie_bench_timespec *tp);
]])
local CLOCK_MONOTONIC = ffi.os == "OSX" and 6 or 1
local ts = ffi.new("apigenie_bench_timespec")
local function now_ns()
  ffi.C.clock_gettime(CLOCK_MONOTONIC, ts)
  return tonumber(ts.tv_sec) * 1e9 + tonumber(ts.tv_nsec)
end

-- The C heap in use, in bytes, for a validator written in C (`c_heap` in its adapter), whose
-- compiled document isn't on the Lua heap: glibc's mallinfo2, or the malloc zones' statistics on
-- macOS. LuaJIT's own heap isn't malloc's on 64-bit systems, so it isn't counted twice. Memory the
-- C library maps for itself (PCRE2's JIT code) isn't malloc's either, and isn't counted. Nil where
-- neither is there (glibc before 2.33, other systems).
local c_heap
if ffi.os == "Linux" then
  local ok = pcall(ffi.cdef, [[
    struct apigenie_bench_mallinfo2 { size_t arena, ordblks, smblks, hblks, hblkhd, usmblks, fsmblks,
      uordblks, fordblks, keepcost; };
    struct apigenie_bench_mallinfo2 mallinfo2(void);
  ]])
  if ok and pcall(function() return ffi.C.mallinfo2 end) then
    c_heap = function()
      local m = ffi.C.mallinfo2()
      return tonumber(m.uordblks + m.hblkhd)
    end
  end
elseif ffi.os == "OSX" then
  ffi.cdef([[
    struct apigenie_bench_malloc_statistics { unsigned blocks_in_use; size_t size_in_use, max_size_in_use,
      size_allocated; };
    void malloc_zone_statistics(void *zone, struct apigenie_bench_malloc_statistics *stats);
  ]])
  local stats = ffi.new("struct apigenie_bench_malloc_statistics")
  c_heap = function()
    ffi.C.malloc_zone_statistics(nil, stats)
    return tonumber(stats.size_in_use)
  end
end

local seconds = tonumber(opts.seconds) or 1
local cold_bytes = (tonumber(opts["cold-kb"]) or 0) * 1024

local workload = assert(common.read_json(opts.workload))
local kind = workload.cases[1] and workload.cases[1].pointer and "schemas" or "requests"
local out = { validator = opts.validator, workload = opts.workload:match("([^/]+)$"), spec = workload.spec,
  version = workload.version, kind = kind }

local function emit()
  io.stdout:write(cjson.encode(out), "\n")
end

local loaded, validator = pcall(require, "validators." .. opts.validator)
if not loaded then
  out.unsupported = "not installed: " .. tostring(validator):gsub("\n.*", "")
  emit()
  return
end
out.label = validator.label
if validator.kind ~= kind then
  out.unsupported = "a " .. validator.kind .. " validator"
  emit()
  return
end
if not validator.versions[workload.version] then
  out.unsupported = "no " .. (workload.version == "2.0" and "Swagger " or "OpenAPI ") .. workload.version
  emit()
  return
end
if kind == "requests" and workload.cases[1].response and not validator.responses then
  out.unsupported = "validates no responses"
  emit()
  return
end

local function collect()
  collectgarbage("collect")
  collectgarbage("collect")
end

-- the fastest of three runs of `fn` in milliseconds, its last result, what that result keeps on
-- the Lua heap in kilobytes, and for a validator written in C what it keeps on the C heap (nil
-- otherwise)
local measure_c = validator.c_heap and c_heap
local function compile(fn)
  local best, result, memory, c_memory = math.huge, nil, 0, nil
  for _ = 1, 3 do
    result = nil
    collect()
    local before = collectgarbage("count")
    local c_before = measure_c and measure_c()
    local start = now_ns()
    result = fn()
    best = math.min(best, (now_ns() - start) / 1e6)
    collect()
    memory = collectgarbage("count") - before
    if c_before then
      c_memory = (measure_c() - c_before) / 1024
    end
  end
  return result, best, memory, c_memory
end

-- units: { { state, input } ... } checked with validator.check(state, input). With `cold`, also
-- the mean time of each check when `cold_bytes` were overwritten just before it.
local function time_units(units, cold)
  local n = #units
  local check = validator.check
  local valid, totals = {}, {}
  for i = 1, n do
    totals[i] = 0
  end
  -- one check, entered from a C function (string.gsub calls it for its one match) as a request's
  -- handler is entered from nginx, and compiled with the validator (the header says why)
  local unit, took, verdict = nil, 0, nil
  local function entered()
    local u = unit
    local start = now_ns()
    local ok = check(u[1], u[2])
    took = now_ns() - start
    verdict = ok
  end
  local gsub = string.gsub
  -- one round: every unit once. `chill` is the buffer to overwrite before each check. Interpreted.
  local fill = 0
  local function round(timed, chill)
    local spent = 0
    for i = 1, n do
      unit = units[i]
      if chill then
        fill = (fill + 1) % 251
        ffi.fill(chill, cold_bytes, fill)
      end
      gsub("x", "x", entered)
      valid[i] = verdict and true or false
      if timed then
        totals[i] = totals[i] + took
      end
      spent = spent + took
    end
    return spent
  end
  jit.off(round)
  local warm = 0
  while n > 0 and warm < seconds * 0.25e9 do
    warm = warm + round(false)
  end
  collect()
  local rounds, spent = 0, 0
  while n > 0 and (rounds == 0 or spent < seconds * 1e9) do
    spent = spent + round(true)
    rounds = rounds + 1
  end
  local ns = {}
  for i = 1, n do
    ns[i] = totals[i] / rounds
  end
  -- garbage: one round with the collector stopped
  collect()
  collectgarbage("stop")
  local before = collectgarbage("count")
  round(false)
  local garbage = (collectgarbage("count") - before) * 1024
  collectgarbage("restart")
  -- cold caches: the same rounds, a buffer overwritten before each check; at least three rounds,
  -- and for half the time, counting the overwriting
  local cold_ns
  if cold and cold_bytes > 0 and n > 0 then
    local chill = ffi.new("uint8_t[?]", cold_bytes)
    for i = 1, n do
      totals[i] = 0
    end
    local cold_rounds, start = 0, now_ns()
    while cold_rounds < 3 or now_ns() - start < seconds * 0.5e9 do
      round(true, chill)
      cold_rounds = cold_rounds + 1
    end
    cold_ns = {}
    for i = 1, n do
      cold_ns[i] = totals[i] / cold_rounds
    end
  end
  return valid, ns, rounds, spent / 1e9, n > 0 and garbage / n or 0, cold_ns
end

if kind == "requests" then
  local path = workload.documents[1]
  local text = assert(common.read(path))
  -- a validator's workaround for a document it misreads, before the timing
  if validator.document then
    text = validator.document(text)
  end
  local ok, state, compile_ms, memory_kb, c_memory_kb = pcall(compile, function()
    return validator.compile({ text = text, path = path, version = workload.version })
  end)
  if not ok then
    out.unsupported = "the document doesn't compile: " .. tostring(state):gsub("\n.*", ""):gsub("^[^:]*:%d+: ", "")
    emit()
    return
  end
  out.compile_ms, out.memory_kb, out.c_memory_kb = compile_ms, memory_kb, c_memory_kb
  local units, slots, reasons = {}, {}, {}
  for i, case in ipairs(workload.cases) do
    local input, reason = validator.prepare(state, case, workload)
    if input ~= nil then
      units[#units + 1] = { state, input }
      slots[i] = #units
    else
      reasons[reason] = (reasons[reason] or 0) + 1
    end
  end
  local valid, ns, rounds, spent, garbage, cold_ns = time_units(units, true)
  out.rounds, out.seconds, out.garbage_b = rounds, spent, garbage
  out.valid, out.ns = setmetatable({}, cjson.array_mt), setmetatable({}, cjson.array_mt)
  if cold_ns then
    out.cold_kb, out.cold_ns = cold_bytes / 1024, setmetatable({}, cjson.array_mt)
  end
  for i = 1, #workload.cases do
    local slot = slots[i]
    if slot then
      out.valid[i], out.ns[i] = valid[slot], ns[slot]
    else
      out.valid[i], out.ns[i] = cjson.null, cjson.null
    end
    if cold_ns then
      out.cold_ns[i] = slot and cold_ns[slot] or cjson.null
    end
  end
  out.skipped = reasons
else
  local doc = workload.documents[1]
  local units, cases = {}, {}
  local compile_total, memory_total, c_memory_total = 0, 0, nil
  for i, case in ipairs(workload.cases) do
    local ref_root = {}
    for k, v in pairs(doc) do
      ref_root[k] = v
    end
    ref_root["$ref"] = "#" .. case.pointer
    local ok, state, compile_ms, memory_kb, c_memory_kb = pcall(compile, function()
      return validator.compile({ doc = doc, version = workload.version, pointer = case.pointer, ref_root = ref_root })
    end)
    if ok then
      compile_total, memory_total = compile_total + compile_ms, memory_total + memory_kb
      if c_memory_kb then
        c_memory_total = (c_memory_total or 0) + c_memory_kb
      end
      local entry = { compile_ms = compile_ms, first = #units + 1 }
      for _, instance in ipairs(case.instances) do
        units[#units + 1] = { state, instance }
      end
      entry.last = #units
      cases[i] = entry
    else
      cases[i] = { error = (tostring(state):gsub("\n.*", ""):gsub("^[^:]*:%d+: ", "")) }
    end
  end
  local valid, ns, rounds, spent, garbage = time_units(units)
  out.rounds, out.seconds, out.garbage_b = rounds, spent, garbage
  out.compile_ms, out.memory_kb, out.c_memory_kb = compile_total, memory_total, c_memory_total
  out.cases = setmetatable({}, cjson.array_mt)
  for i, entry in ipairs(cases) do
    if entry.error then
      out.cases[i] = { error = entry.error }
    else
      local v, t = setmetatable({}, cjson.array_mt), setmetatable({}, cjson.array_mt)
      for u = entry.first, entry.last do
        v[#v + 1] = valid[u]
        t[#t + 1] = ns[u]
      end
      out.cases[i] = { compile_ms = entry.compile_ms, valid = v, ns = t }
    end
  end
end

emit()
