-- Where a validator spends its time on a workload: LuaJIT's sampling profiler (jit.p) over the
-- checks bench.lua times.
--
--   bench/run-lua.sh bench/profile.lua --validator <name> --workload <file> [--scenario S]
--     [--seconds N] [--mode M]
--
--   --scenario  only the cases of one scenario (request-valid, response-invalid, ...); all of the
--               workload's cases otherwise
--   --seconds   how long to sample (2 by default), after a warm-up of half a second
--   --mode      jit.p's: "v" the VM's states (compiled, interpreted, garbage collector, C code),
--               "F" functions with their module, "l" lines; "vF" and "vl" give the functions or
--               lines of each state. "F" by default. The collector's time goes to the code that
--               allocated when it ran.
--
-- It needs LuaJIT's own `jit.p` module: OpenResty has it; with nginx's lua module, add LuaJIT's
-- directory (/usr/share/luajit-2.1.0-beta3/?.lua on Debian and Ubuntu) to LUA_PATH.

local here = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]*$") or "."
package.path = here .. "/../api-genie-openapi/src/?.lua;" .. here .. "/../compare/?.lua;" .. here .. "/?.lua;"
  .. package.path

local common = require("common")

local opts = {}
do
  local i = 1
  while i <= #arg do
    opts[arg[i]:gsub("^%-%-", "")] = arg[i + 1]
    i = i + 2
  end
end
if not (opts.validator and opts.workload) then
  io.stderr:write("usage: profile.lua --validator <name> --workload <file> [--scenario S] [--seconds N] [--mode M]\n")
  os.exit(2)
end
local seconds = tonumber(opts.seconds) or 2

local found, profiler = pcall(require, "jit.p")
if not found then
  io.stderr:write("jit.p isn't on LUA_PATH: add LuaJIT's own directory, the one that holds jit/p.lua\n")
  os.exit(1)
end

local validator = require("validators." .. opts.validator)
local workload = assert(common.read_json(opts.workload))
if validator.kind ~= "requests" or not workload.documents or type(workload.documents[1]) ~= "string" then
  io.stderr:write("profile.lua takes a requests validator and a requests or responses workload\n")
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

run(0.5)
profiler.start((opts.mode or "F") .. "i1", "/dev/stdout")
local checks, took = run(seconds)
profiler.stop()
io.stdout:write(string.format("%d cases, %.2f µs per check while profiled\n", #inputs, took / checks * 1e6))
