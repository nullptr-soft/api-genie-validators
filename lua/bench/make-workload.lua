-- Builds the benchmark's workloads from OpenAPI and Swagger documents.
--
--   luajit bench/make-workload.lua --out <directory> [--max-operations N] <document> ...
--
-- For each document <name>.<ext> it writes, into the directory:
--   <name>.json            the document as JSON, which every validator reads (some take only JSON)
--   <name>.requests.json   requests, in contract_check's input format with a `scenario`, a
--                          `name` and an `expect` ("valid" or "invalid") per case, and the
--                          `base_path` the requests' paths start with (the first server's)
--   <name>.responses.json  responses, each with its request, in the same format. A workload of
--                          their own, so that a validator's requests are timed among requests
--                          whether or not it validates responses too.
--   <name>.schemas.json    for OpenAPI 3.x documents, the JSON request bodies by schema, in
--                          jv_schema_check's input format with `expect` per instance
-- The requests come from compare/cases.lua: per operation (N at most, 40 by default, spread evenly
-- over the document's operations) a good request, its invalid variants and, for its declared
-- responses, a good response and its invalid variants. An operation whose good request API Genie
-- rejects is left out (the builder's samples don't satisfy every schema), and a case joins its
-- scenario only when API Genie's verdict on it is the expected one, so that every validator times
-- the same work.
--
-- Scenarios:
--   request-valid       a good request per operation
--   request-invalid     a missing or wrong-typed parameter, a wrong-typed, null or missing body
--                       property, an array body, malformed JSON, an unsupported media type
--   request-unrouted    an unknown path, a method the path doesn't have
--   response-valid      a good response per declared response
--   response-invalid    malformed JSON, a wrong-typed property, an array body, an unsupported
--                       media type, a missing or wrong-typed header

local here = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]*$") or "."
package.path = here .. "/../api-genie-openapi/src/?.lua;" .. here .. "/../compare/?.lua;" .. package.path

local common = require("common")
local cases_mod = require("cases")
local loader = require("apigenie.openapi.loader")
local spec_mod = require("apigenie.openapi.spec")
local value = require("apigenie.openapi.value")
local pointer = require("apigenie.openapi.pointer")
local media = require("apigenie.openapi.media")

local cjson = common.cjson
local json_type, array = value.json_type, value.array

local opts = { files = {} }
do
  local i = 1
  while i <= #arg do
    local a = arg[i]
    if a == "--out" or a == "--max-operations" then
      opts[a:sub(3):gsub("-", "_")] = arg[i + 1]
      i = i + 2
    else
      opts.files[#opts.files + 1] = a
      i = i + 1
    end
  end
end
if not opts.out or #opts.files == 0 then
  io.stderr:write("usage: luajit make-workload.lua --out <dir> [--max-operations N] <document> ...\n")
  os.exit(2)
end
local max_operations = tonumber(opts.max_operations) or 40
os.execute('mkdir -p "' .. opts.out .. '"')

local INVALID_REQUEST = {
  "^without ", "^wrong type ", "^body property of the wrong type$", "^body property null$",
  "^body without a required property$", "^body an array$", "^malformed JSON$", "^unsupported media type$",
}
local UNROUTED = { "^unknown path$", "^method " }
local INVALID_RESPONSE = {
  " malformed JSON$", " property of the wrong type$", " body an array$", " unsupported media type$",
  " without header ", " header of the wrong type ",
}

-- the requests whose bodies are the schema workload's instances: the good one's and those its
-- variants change (the others carry the good body)
local BODY_INSTANCE = {
  good = true, ["body property of the wrong type"] = true, ["body property null"] = true,
  ["body without a required property"] = true, ["body an array"] = true,
}

local function matches(name, patterns)
  for _, p in ipairs(patterns) do
    if name:find(p) then
      return true
    end
  end
  return false
end

local function request_scenario(name)
  if name == "good" then
    return "request-valid", "valid"
  elseif matches(name, INVALID_REQUEST) then
    return "request-invalid", "invalid"
  elseif matches(name, UNROUTED) then
    return "request-unrouted", "invalid"
  end
end

local function response_scenario(name)
  if name:find("^response [^ ]+$") then
    return "response-valid", "valid"
  elseif matches(name, INVALID_RESPONSE) then
    return "response-invalid", "invalid"
  end
end

-- name -> list of values, as apigenie.openapi.spec takes headers
local function header_map(list)
  local headers = {}
  for _, h in ipairs(list) do
    local key = h[1]:lower()
    headers[key] = headers[key] or {}
    table.insert(headers[key], h[2])
  end
  return headers
end

local function pairs_array(list)
  local out = array({})
  for i, h in ipairs(list) do
    out[i] = array({ h[1], h[2] })
  end
  return out
end

-- API Genie's verdict: true when the request (and the response) pass
local function passes(spec, req, res)
  local ok, result = spec:validate_request({ method = req.method, path = req.path, query = req.query,
    headers = header_map(req.headers), body = req.body })
  if not ok then
    return false
  end
  if not res then
    return true
  end
  local rok = spec:validate_response(result, { status = res.status, headers = header_map(res.headers), body = res.body })
  return rok
end

-- The pointer of an operation's JSON request body schema, following a `$ref`ed requestBody
local function body_schema_pointer(doc, op)
  local ptr = op.pointer .. "/requestBody"
  local node = pointer.get(doc, ptr)
  for _ = 1, 10 do
    if json_type(node) ~= "object" or type(node["$ref"]) ~= "string" then
      break
    end
    local ref = node["$ref"]
    if ref:sub(1, 1) ~= "#" then
      return nil
    end
    ptr = pointer.percent_decode(ref:sub(2))
    node = pointer.get(doc, ptr)
  end
  if json_type(node) ~= "object" or json_type(node.content) ~= "object" then
    return nil
  end
  for _, entry in ipairs(op.body.content) do
    if entry.media and media.is_json(entry.media) and json_type(node.content[entry.key]) == "object"
      and node.content[entry.key].schema ~= nil then
      return ptr .. "/content/" .. pointer.escape(entry.key) .. "/schema"
    end
  end
end

local summary = {}

for _, file in ipairs(opts.files) do
  local text = assert(common.read(file))
  local doc, version = loader.load(text)
  if not doc then
    io.stderr:write(file .. ": " .. tostring(version) .. "\n")
    os.exit(1)
  end
  local spec = assert(spec_mod.new(doc, version, { keep_document = true }))
  local name = file:match("([^/]+)$"):gsub("%.[^.]*$", "")
  local json_path = opts.out .. "/" .. name .. ".json"
  common.write(json_path, common.encode_sorted(doc))
  local abs_json = json_path:sub(1, 1) == "/" and json_path or (os.getenv("PWD") .. "/" .. json_path)

  local cases, response_cases, dropped, counts = {}, {}, 0, {}
  local skipped_operations = 0
  local schema_cases = {}
  local base = spec.base_paths[1] or ""
  -- at most max_operations, spread over the document
  local step = math.max(1, math.ceil(#spec.operations / max_operations))
  for n = 1, #spec.operations, step do
    local op = spec.operations[n]
    local ok, list = pcall(cases_mod.variants, spec, op, base)
    -- variants of a good request API Genie rejects would be invalid for other reasons than theirs
    if ok and not passes(spec, list[1][2]) then
      skipped_operations = skipped_operations + 1
      ok = false
    end
    if ok then
      local bodies = {}
      for _, v in ipairs(list) do
        local req = v[2]
        local scenario, expect = request_scenario(v[1])
        if scenario and not (req.body_media and media.is_xml(req.body_media)) then
          if passes(spec, req) == (expect == "valid") then
            cases[#cases + 1] = { document = 0, scenario = scenario, expect = expect,
              name = op.method .. " " .. op.path .. " | " .. v[1],
              request = { method = req.method, path = req.path, query = req.query,
                headers = pairs_array(req.headers), body = req.body or "" } }
            counts[scenario] = (counts[scenario] or 0) + 1
            if BODY_INSTANCE[v[1]] and req.body_media and media.is_json(req.body_media) and req.body and req.body ~= "" then
              local decoded = cjson.decode(req.body)
              if decoded ~= nil then
                bodies[#bodies + 1] = { value = decoded, expect = expect }
              end
            end
          else
            dropped = dropped + 1
          end
        end
      end
      local good = list[1][2]
      local rok, rlist = pcall(cases_mod.response_variants, spec, op)
      if rok and not (good.body_media and media.is_xml(good.body_media)) then
        for _, v in ipairs(rlist) do
          local res = v[2]
          local scenario, expect = response_scenario(v[1])
          if scenario and not (res.media and media.is_xml(res.media)) then
            if passes(spec, good, res) == (expect == "valid") then
              response_cases[#response_cases + 1] = { document = 0, scenario = scenario, expect = expect,
                name = op.method .. " " .. op.path .. " | " .. v[1],
                request = { method = good.method, path = good.path, query = good.query,
                  headers = pairs_array(good.headers), body = good.body or "" },
                response = { status = res.status, headers = pairs_array(res.headers), body = res.body } }
              counts[scenario] = (counts[scenario] or 0) + 1
            else
              dropped = dropped + 1
            end
          end
        end
      end
      -- the request body's schema, with the bodies of the good request and of its body variants
      local ptr = version ~= "2.0" and op.body and #bodies > 0 and body_schema_pointer(doc, op)
      if ptr then
        local instances, expects = array({}), array({})
        for i, b in ipairs(bodies) do
          instances[i] = b.value
          expects[i] = b.expect
        end
        schema_cases[#schema_cases + 1] = { document = 0, pointer = ptr, formats = "assert",
          dialect = version == "3.0" and "openapi-3.0" or "openapi-3.1",
          name = op.method .. " " .. op.path, instances = instances, expect = expects }
      end
    end
  end
  common.write(opts.out .. "/" .. name .. ".requests.json", common.encode_sorted({
    spec = name, version = version, base_path = base, documents = array({ abs_json }), cases = array(cases) }))
  if #response_cases > 0 then
    common.write(opts.out .. "/" .. name .. ".responses.json", common.encode_sorted({
      spec = name, version = version, base_path = base, documents = array({ abs_json }),
      cases = array(response_cases) }))
  end
  if #schema_cases > 0 then
    common.write(opts.out .. "/" .. name .. ".schemas.json", common.encode_sorted({
      spec = name, version = version, documents = array({ doc }), cases = array(schema_cases) }))
  end
  local parts = {}
  for _, s in ipairs({ "request-valid", "request-invalid", "request-unrouted", "response-valid", "response-invalid" }) do
    parts[#parts + 1] = s .. " " .. (counts[s] or 0)
  end
  summary[#summary + 1] = string.format("%s (%s): %d of %d operations, %d left out (the request built for them "
    .. "isn't valid); %s; %d schemas; %d cases left out (API Genie's verdict isn't the expected one)",
    name, version, math.ceil(#spec.operations / step) - skipped_operations, #spec.operations, skipped_operations,
    table.concat(parts, ", "), #schema_cases, dropped)
end

print(table.concat(summary, "\n"))
