-- Compares apigenie.openapi.spec with API Genie's validating proxy (openapi_mock's
-- ContractChecker), request by request and response by response.
--
--   luajit compare/requests.lua --tool <contract_check> --out <directory> [spec directories or files ...]
--
-- For every operation of the OpenAPI and Swagger documents found under the given paths it builds
-- a request from the operation's parameters and body schema, and variants of it: without a
-- required parameter, with a parameter or body property of the wrong type, without a required
-- body property, with malformed JSON, with a media type the operation doesn't take, with an
-- unknown query parameter, a trailing slash, a method the path doesn't have and a path the
-- document doesn't have. For operations with responses, it also builds a response from each
-- declared response's schema, and variants of it. Both validators check each request (and
-- response); the script compares the routing, the verdict, and the errors' locations and codes.
--
-- It writes <out>/requests.json (the tool's input), <out>/contract_check.json (its findings) and
-- <out>/requests-report.md (the disagreements), and prints a summary. Exits 1 when they disagree.

local here = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]*$") or "."
package.path = here .. "/../api-genie-openapi/src/?.lua;" .. here .. "/?.lua;" .. package.path

local common = require("common")
local loader = require("apigenie.openapi.loader")
local value = require("apigenie.openapi.value")
local spec_mod = require("apigenie.openapi.spec")
local media = require("apigenie.openapi.media")
local cases_mod = require("cases")

local cjson = common.cjson
cjson.encode_number_precision(16)
cjson.encode_invalid_numbers(false)
cjson.encode_escape_forward_slash(false)

local json_type, array = value.json_type, value.array
local variants, response_variants, spec_files = cases_mod.variants, cases_mod.response_variants, cases_mod.spec_files

local opts = { paths = {} }
do
  local i = 1
  while i <= #arg do
    local a = arg[i]
    if a == "--tool" or a == "--out" or a == "--max-operations" then
      opts[a:sub(3):gsub("-", "_")] = arg[i + 1]
      i = i + 2
    else
      opts.paths[#opts.paths + 1] = a
      i = i + 1
    end
  end
end
if not (opts.tool and opts.out) then
  io.stderr:write("usage: luajit requests.lua --tool <contract_check> --out <dir> [paths...]\n")
  os.exit(2)
end
local max_operations = tonumber(opts.max_operations) or 40
os.execute('mkdir -p "' .. opts.out .. '"')

local function lua_check_response(spec, op, req, res)
  local headers = {}
  for _, h in ipairs(res.headers) do
    local key = h[1]:lower()
    headers[key] = headers[key] or {}
    table.insert(headers[key], h[2])
  end
  local _, result = spec:validate_response({ operation = op, method = req.method },
    { status = res.status, headers = headers, body = res.body })
  local errors = {}
  for _, e in ipairs(result.errors) do
    errors[#errors + 1] = e.location .. " " .. e.code
  end
  return errors
end

-- Lua's verdict in the tool's terms
local function lua_check(spec, req)
  local headers = {}
  for _, h in ipairs(req.headers) do
    local key = h[1]:lower()
    headers[key] = headers[key] or {}
    table.insert(headers[key], h[2])
  end
  local ok, result = spec:validate_request({ method = req.method, path = req.path, query = req.query, headers = headers,
    body = req.body })
  local routing = "found"
  if result.status == 404 and not result.operation then
    routing = "not_found"
  elseif result.status == 405 and not result.operation then
    routing = "method_not_allowed"
  end
  local errors = {}
  if result.operation then
    for _, e in ipairs(result.errors) do
      errors[#errors + 1] = e.location .. " " .. e.code
    end
  end
  return { routing = routing, operation = result.operation and result.operation.path or "", errors = errors }
end

-- Documents -------------------------------------------------------------------------------------


local documents, cases, meta = {}, {}, {}
local stats = { files = 0, loaded = 0, skipped = 0, operations = 0 }
local skipped = {}

for _, path in ipairs(opts.paths) do
  for _, file in ipairs(spec_files(path)) do
    local text = common.read(file)
    if text and (text:find("openapi", 1, true) or text:find("swagger", 1, true)) then
      local doc, version = loader.load(text)
      if doc and json_type(doc.paths) == "object" then
        stats.files = stats.files + 1
        local spec, err = spec_mod.new(doc, version, { all_errors = true, keep_document = true })
        if not spec then
          stats.skipped = stats.skipped + 1
          skipped[#skipped + 1] = file .. ": " .. tostring(err):gsub("\n.*", " ...")
        else
          stats.loaded = stats.loaded + 1
          documents[#documents + 1] = file
          local index = #documents - 1
          local base = spec.base_paths[1] or ""
          for n, op in ipairs(spec.operations) do
            if n > max_operations then
              break
            end
            stats.operations = stats.operations + 1
            local ok, list = pcall(variants, spec, op, base)
            if not ok then
              skipped[#skipped + 1] = file .. " " .. op.method .. " " .. op.path .. ": " .. tostring(list)
            else
              for _, v in ipairs(list) do
                local req = v[2]
                if req.body_media and media.is_xml(req.body_media) then
                  -- Lua reads no XML bodies
                  goto next_variant
                end
                local headers = array({})
                for j, h in ipairs(req.headers) do
                  headers[j] = array({ h[1], h[2] })
                end
                cases[#cases + 1] = { document = index, request = { method = req.method, path = req.path,
                  query = req.query, headers = headers, body = req.body or "" } }
                meta[#cases] = { key = file .. " | " .. op.method .. " " .. op.path .. " | " .. v[1],
                  lua = lua_check(spec, req), request = cases[#cases].request }
                ::next_variant::
              end
              -- responses, to the request built for the operation
              local good = list[1][2]
              if not (good.body_media and media.is_xml(good.body_media)) then
                local rok, rlist = pcall(response_variants, spec, op)
                if not rok then
                  skipped[#skipped + 1] = file .. " " .. op.method .. " " .. op.path .. " responses: " .. tostring(rlist)
                  rlist = {}
                end
                for _, v in ipairs(rlist) do
                  local res = v[2]
                  if not (res.media and media.is_xml(res.media)) then
                    local headers = array({})
                    for j, h in ipairs(good.headers) do
                      headers[j] = array({ h[1], h[2] })
                    end
                    local rheaders = array({})
                    for j, h in ipairs(res.headers) do
                      rheaders[j] = array({ h[1], h[2] })
                    end
                    cases[#cases + 1] = { document = index, request = { method = good.method, path = good.path,
                      query = good.query, headers = headers, body = good.body or "" },
                      response = { status = res.status, headers = rheaders, body = res.body } }
                    meta[#cases] = { key = file .. " | " .. op.method .. " " .. op.path .. " | " .. v[1],
                      response = true, lua_response = lua_check_response(spec, op, good, res),
                      lua = lua_check(spec, good), request = cases[#cases].request, res = cases[#cases].response }
                  end
                end
              end
            end
          end
        end
      end
    end
  end
end

-- Run the C++ checker and compare -----------------------------------------------------------

local cases_path = opts.out .. "/requests.json"
local result_path = opts.out .. "/contract_check.json"
for i, d in ipairs(documents) do
  documents[i] = d:sub(1, 1) == "/" and d or (os.getenv("PWD") .. "/" .. d)
end
common.write(cases_path, common.encode_sorted({ documents = array(documents), cases = array(cases) }))
local status = os.execute('"' .. opts.tool .. '" "' .. cases_path .. '" > "' .. result_path .. '"')
if status ~= 0 and status ~= true then
  io.stderr:write("contract_check failed\n")
  os.exit(2)
end
local results = assert(common.read_json(result_path))

local summary = { compared = 0, agree = 0, routing = 0, verdict = 0, errors = 0, not_comparable = 0, responses = 0 }
local report = {}

local function set_of(list)
  local s, keys = {}, {}
  for _, e in ipairs(list) do
    if not s[e] then
      s[e] = true
      keys[#keys + 1] = e
    end
  end
  table.sort(keys)
  return s, keys
end

for i, m in ipairs(meta) do
  local theirs = results[i]
  local mine = m.lua
  if type(theirs) ~= "table" then
    summary.not_comparable = summary.not_comparable + 1
    report[#report + 1] = { kind = "not comparable", key = m.key, detail = tostring(theirs) }
  else
    summary.compared = summary.compared + 1
    if m.response then
      summary.responses = summary.responses + 1
    end
    local their_errors = {}
    local source = theirs.request or {}
    if m.response then
      source = theirs.response or {}
      mine = { routing = mine.routing, operation = mine.operation, errors = m.lua_response }
    end
    for _, v in ipairs(source) do
      if v.severity == "error" then
        -- jv_schema reports a member that `additionalProperties: false` refuses as a false
        -- schema at the member; Lua names it at the object
        local object = v.code == "false" and v.location:match("^(.*)/[^/]*$")
        if object then
          their_errors[#their_errors + 1] = object .. " additionalProperties"
        else
          their_errors[#their_errors + 1] = v.location .. " " .. v.code
        end
      end
    end
    local their_routing = theirs.routing
    local _, a = set_of(mine.errors)
    local _, b = set_of(their_errors)
    local kind
    if mine.routing ~= their_routing or (mine.routing == "found" and mine.operation ~= theirs.operation) then
      kind = "routing"
    elseif (#a == 0) ~= (#b == 0) then
      kind = "verdict"
    else
      -- the C++ checker reports a value's first failure, Lua (with all_errors) every one
      local mine_set = set_of(mine.errors)
      for _, e in ipairs(b) do
        if not mine_set[e] then
          kind = "errors"
        end
      end
    end
    if kind then
      summary[kind] = summary[kind] + 1
      report[#report + 1] = { kind = kind, key = m.key, request = m.request, res = m.res,
        lua = mine.routing .. " " .. mine.operation .. "\n" .. table.concat(a, "\n"),
        cpp = their_routing .. " " .. tostring(theirs.operation) .. "\n" .. table.concat(b, "\n") }
    else
      summary.agree = summary.agree + 1
    end
  end
end

local out = { "# apigenie.openapi.spec compared with API Genie's validating proxy\n",
  string.format("Documents: %d with paths, %d loaded, %d not loaded; %d operations; %d requests.\n",
    stats.files, stats.loaded, stats.skipped, stats.operations, #cases),
  "| Compared | Agree | Routing differs | Verdict differs | Errors differ | Not comparable |",
  "| ---: | ---: | ---: | ---: | ---: | ---: |",
  string.format("| %d | %d | %d | %d | %d | %d |\n", summary.compared, summary.agree, summary.routing, summary.verdict,
    summary.errors, summary.not_comparable) }
for _, r in ipairs(report) do
  out[#out + 1] = "- **" .. r.kind .. "** `" .. r.key .. "`"
  if r.request then
    out[#out + 1] = "  - request: `" .. r.request.method .. " " .. r.request.path
      .. (r.request.query ~= "" and ("?" .. r.request.query) or "") .. "` " .. (r.request.body ~= "" and ("body `"
      .. r.request.body:sub(1, 120):gsub("\n", " ") .. "`") or "")
    if r.res then
      out[#out + 1] = "  - response: `" .. r.res.status .. "` body `" .. r.res.body:sub(1, 120):gsub("\n", " ") .. "`"
    end
    out[#out + 1] = "  - Lua: " .. r.lua:gsub("\n", "; ")
    out[#out + 1] = "  - C++: " .. r.cpp:gsub("\n", "; ")
  else
    out[#out + 1] = "  - " .. r.detail
  end
end
if #skipped > 0 then
  out[#out + 1] = "\n## Not loaded by Lua\n"
  for _, s in ipairs(skipped) do
    out[#out + 1] = "- " .. s
  end
end
common.write(opts.out .. "/requests-report.md", table.concat(out, "\n") .. "\n")
print(string.format("documents %d (loaded %d, not loaded %d), operations %d, requests %d", stats.files, stats.loaded,
  stats.skipped, stats.operations, #cases))
print(string.format("of which responses %d", summary.responses))
print(string.format("compared %d  agree %d  routing %d  verdict %d  errors %d  not comparable %d", summary.compared,
  summary.agree, summary.routing, summary.verdict, summary.errors, summary.not_comparable))
print("report: " .. opts.out .. "/requests-report.md")
os.exit((summary.routing + summary.verdict + summary.errors) == 0 and 0 or 1)
