-- What LuaJIT compiled and what it gave up on while a validator ran a workload, and why: the
-- traces it built, the ones it abandoned by reason, and for the reason that costs most, where.
--
--   bench/run-lua.sh bench/traces.lua --validator <name> --workload <file> [--scenario S]
--     [--seconds N] [--lib <directory>] [--detail yes]
--
--   --scenario  only the cases of one scenario (request-valid, response-invalid, ...); all of the
--               workload's cases otherwise
--   --seconds   how long to run (2 by default)
--   --lib       the `src` directory of another version of api-genie-openapi
--   --detail    for each place below, the values that were alive there, function by function
--
-- "register coalescing too complex" is the reason to look for. A branch that leaves a compiled
-- trace gets a trace of its own once it is taken often, and that one starts with every value that
-- is alive at the branch, in every function on the way there, in a register: LuaJIT has fourteen
-- general ones on x86-64 and sixteen for floats. Where more values are alive, the branch isn't
-- compiled; LuaJIT tries about 250 times and then leaves it to the interpreter for good. Which
-- branches that hits depends on the order the traces were built in, which differs from process to
-- process: the same code then takes 2.9 µs for a request in one process and 3.9 in the next.
--
-- For each such branch the output gives the line it starts at, the values alive there that need a
-- general register and a float one ("17g+1f"), and how often it was tried. The remedy is fewer
-- locals alive across the calls on the way: read a field where it is used instead of keeping it
-- in a local, give a phase a function of its own so its locals end with it, pass less.
--
-- It needs LuaJIT's own `jit.util` and `jit.vmdef` modules, as profile.lua needs `jit.p`.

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
  io.stderr:write("usage: traces.lua --validator <name> --workload <file> [--scenario S] [--seconds N] "
    .. "[--lib <directory>] [--detail yes]\n")
  os.exit(2)
end
package.path = (opts.lib or here .. "/../api-genie-openapi/src") .. "/?.lua;" .. here .. "/../compare/?.lua;" .. here
  .. "/?.lua;" .. package.path

local common = require("common")
local bit = require("bit")
local seconds = tonumber(opts.seconds) or 2

local found, jutil = pcall(require, "jit.util")
local found_names, vmdef = pcall(require, "jit.vmdef")
if not (found and found_names) then
  io.stderr:write("jit.util and jit.vmdef aren't on LUA_PATH: add LuaJIT's own directory, the one that holds "
    .. "jit/util.lua\n")
  os.exit(1)
end

local validator = require("validators." .. opts.validator)
local workload = assert(common.read_json(opts.workload))
if validator.kind ~= "requests" or not workload.documents or type(workload.documents[1]) ~= "string" then
  io.stderr:write("traces.lua takes a requests validator and a requests or responses workload\n")
  os.exit(2)
end
local path = workload.documents[1]
local text = assert(common.read(path))
if validator.document then
  text = validator.document(text)
end
local state = validator.compile({ text = text, path = path, version = workload.version })
local inputs = {}
for _, case in ipairs(workload.cases) do
  if not opts.scenario or case.scenario == opts.scenario then
    local input = validator.prepare(state, case, workload)
    if input ~= nil then
      inputs[#inputs + 1] = input
    end
  end
end
if #inputs == 0 then
  io.stderr:write("no case to check\n")
  os.exit(1)
end

-- LuaJIT's types of a value in a trace, by number; the first three need no register
local TYPES = { [0] = "nil", "false", "true", "lightuserdata", "string", "p32", "thread", "proto", "function", "p64",
  "cdata", "table", "userdata", "float", "number", "i8", "u8", "i16", "u16", "int", "u32", "i64", "u64", "softfp" }
local FLOAT, NUMBER = 13, 14

-- the values of a snapshot that aren't constants: reference -> type
local function alive(trace, exit)
  local snap = jutil.tracesnap(trace, exit)
  local refs = {}
  if snap then
    for i = 2, #snap do
      local ref = bit.band(snap[i], 0xffff) - 0x8000
      if ref >= 0 then
        local _, ot = jutil.traceir(trace, ref)
        refs[ref] = bit.band(ot, 31)
      end
    end
  end
  return refs, snap
end

local function count(trace, exit)
  local general, float = 0, 0
  for _, t in pairs((alive(trace, exit))) do
    if t == FLOAT or t == NUMBER then
      float = float + 1
    elseif t > 2 then
      general = general + 1
    end
  end
  return general .. "g+" .. float .. "f"
end

-- every value of a snapshot that isn't a constant, function by function: the slot it is in,
-- counted from the function's first, and its type. A function is named when the trace was built
-- for that one function; one of many closures of the same code isn't.
local function frames(trace, exit)
  local _, snap = alive(trace, exit)
  local first = "      (the function the trace started in):"
  local lines, line, base = {}, first, 0
  local functions = {}
  for i = 2, #snap do
    local entry = snap[i]
    local slot = bit.rshift(entry, 24)
    local ref = bit.band(entry, 0xffff) - 0x8000
    local constant = ref < 0 and jutil.tracek(trace, ref)
    if type(constant) == "function" then
      functions[slot] = constant
    end
    if bit.band(entry, 0x10000) ~= 0 then -- a frame: this slot or the one before holds its function
      if line ~= first then
        lines[#lines + 1] = line
      end
      local fn = functions[slot] or functions[slot - 1]
      line = "      " .. (fn and jutil.funcinfo(fn).loc or "a closure") .. ":"
      base = slot
    elseif ref >= 0 then
      local _, ot = jutil.traceir(trace, ref)
      line = line .. " " .. (slot - base) .. "=" .. TYPES[bit.band(ot, 31)]
    end
  end
  lines[#lines + 1] = line
  return table.concat(lines, "\n")
end

local built, abandoned, flushes = 0, 0, 0
local reasons, places, details = {}, {}, {}
local parent, parent_exit, starts_at
jit.attach(function(what, _, func, pc, from, exit)
  if what == "start" then
    parent, parent_exit = from, exit
    starts_at = jutil.funcinfo(func, pc).loc or "?"
  elseif what == "stop" then
    built = built + 1
  elseif what == "flush" then
    flushes = flushes + 1
  elseif what == "abort" then
    abandoned = abandoned + 1
    -- here `from` is the number of the reason and `exit` what its message names
    local reason = vmdef.traceerr[from] or tostring(from)
    if type(exit) == "number" or type(exit) == "string" then
      reason = reason:gsub("%%[ds]", tostring(exit))
    end
    reasons[reason] = (reasons[reason] or 0) + 1
    if parent and reason:find("coalescing", 1, true) then
      local place = starts_at .. ", " .. count(parent, parent_exit) .. " alive"
      places[place] = (places[place] or 0) + 1
      if opts.detail and not details[place] then
        details[place] = frames(parent, parent_exit)
      end
    end
  end
end, "trace")

-- each check is entered from a C function and the loop interpreted, as in bench.lua
local check = validator.check
local input
local function entered()
  check(state, input)
end
local gsub = string.gsub
local function run(duration)
  local checks, start = 0, os.clock()
  while os.clock() - start < duration do
    for i = 1, #inputs do
      input = inputs[i]
      gsub("x", "x", entered)
    end
    checks = checks + #inputs
  end
  return checks, os.clock() - start
end
jit.off(run)

local checks, took = run(seconds)
io.stdout:write(string.format("%d cases, %.2f µs per check, %d traces built, %d abandoned, all thrown away %d times\n",
  #inputs, took / checks * 1e6, built, abandoned, flushes))
local list = {}
for reason, times in pairs(reasons) do
  list[#list + 1] = { reason, times }
end
table.sort(list, function(a, b)
  return a[2] > b[2] or (a[2] == b[2] and a[1] < b[1])
end)
for _, r in ipairs(list) do
  io.stdout:write(string.format("%6d  %s\n", r[2], r[1]))
end
list = {}
for place, times in pairs(places) do
  list[#list + 1] = { place, times }
end
table.sort(list, function(a, b)
  return a[2] > b[2] or (a[2] == b[2] and a[1] < b[1])
end)
if #list > 0 then
  io.stdout:write("branches left to the interpreter for want of registers (where, values alive, tries):\n")
end
for _, p in ipairs(list) do
  io.stdout:write(string.format("%6d  %s\n", p[2], p[1]))
  if details[p[1]] then
    io.stdout:write(details[p[1]], "\n")
  end
end
