-- Builds the stress workloads: synthetic OpenAPI 3.1 documents, each with requests and request
-- body schemas that load one part of a validator, in the formats of make-workload.lua.
--
--   luajit bench/make-stress.lua --out <directory>
--
-- The documents (written as <name>.json next to their workloads, like make-workload.lua's):
--   stress-small               a body of three properties: the cost of a request with little to check
--   stress-large               an array of items of nine properties, with 10, 100 and 1,000 items
--                              (2 KB to 185 KB of JSON)
--   stress-pattern-properties  objects whose keys are matched against twelve `patternProperties`,
--                              with `additionalProperties: false` and `propertyNames`, with 20 and
--                              200 keys
--   stress-regex               a `pattern` on each of 24 string properties, on 50 items of an array
--                              and on the path and query parameters, and twelve `format`s
-- Each has valid requests and invalid ones whose fault is the last thing checked (the last item,
-- the key that sorts last) as well as early faults, so a validator that stops at the first error
-- still reads the whole body for the late ones. The cases' names say what each holds, and the
-- workloads ask report.lua for a table per case (`per_case`). As in make-workload.lua, a case
-- joins its workload only when API Genie's verdict on it is the expected one.

local here = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]*$") or "."
package.path = here .. "/../api-genie-openapi/src/?.lua;" .. here .. "/../compare/?.lua;" .. package.path

local common = require("common")
local value = require("apigenie.openapi.value")
local spec_mod = require("apigenie.openapi.spec")

local cjson = common.cjson
local array = value.array

local out_dir
do
  local i = 1
  while i <= #arg do
    if arg[i] == "--out" then
      out_dir = arg[i + 1]
      i = i + 2
    else
      i = i + 1
    end
  end
end
if not out_dir then
  io.stderr:write("usage: luajit make-stress.lua --out <directory>\n")
  os.exit(2)
end
os.execute('mkdir -p "' .. out_dir .. '"')

local BASE = "/v1"

local function document(title, paths, schemas)
  return {
    openapi = "3.1.0",
    info = { title = title, version = "1.0.0" },
    servers = array({ { url = "https://api.example.com" .. BASE } }),
    paths = paths,
    components = { schemas = schemas },
  }
end

-- a POST operation taking a JSON body of the given schema
local function post(schema, parameters)
  return {
    post = {
      operationId = "op",
      parameters = parameters and array(parameters) or nil,
      requestBody = { required = true, content = { ["application/json"] = { schema = schema } } },
      responses = { ["204"] = { description = "done" } },
    },
  }
end

local function ref(name)
  return { ["$ref"] = "#/components/schemas/" .. name }
end

-- small ----------------------------------------------------------------------------------------

local function small()
  local doc = document("stress-small", {
    ["/notes"] = post(ref("Note")),
  }, {
    Note = {
      type = "object",
      required = array({ "title", "priority" }),
      additionalProperties = false,
      properties = {
        title = { type = "string", minLength = 1, maxLength = 100 },
        done = { type = "boolean" },
        priority = { type = "integer", minimum = 1, maximum = 5 },
      },
    },
  })
  local good = { title = "Water the plants", done = false, priority = 2 }
  local bad = { title = "Water the plants", done = false, priority = "high" }
  return doc, {
    { "small body", "valid", "/notes", good },
    { "small body, wrong type", "invalid", "/notes", bad },
  }, "/components/schemas/Note"
end

-- large ----------------------------------------------------------------------------------------

local function item(i)
  return {
    id = i,
    sku = string.format("SKU-%06d", i),
    name = "Item number " .. i .. " with a longer name",
    qty = i % 17,
    price = (i % 997) + 0.25,
    active = i % 3 ~= 0,
    tags = array({ "red", "large", "t" .. (i % 7) }),
    dims = { w = 10.5, h = 2 + i % 5, d = 3 },
    note = i % 4 == 0 and cjson.null or "fragile",
  }
end

local function items(n, bad_at)
  local list = array({})
  for i = 1, n do
    list[i] = item(i)
  end
  if bad_at then
    list[bad_at].qty = -1
  end
  return { batch = "B-1", items = list }
end

local function large()
  local doc = document("stress-large", {
    ["/batches"] = post(ref("Batch")),
  }, {
    Batch = {
      type = "object",
      required = array({ "batch", "items" }),
      properties = {
        batch = { type = "string" },
        items = { type = "array", maxItems = 10000, items = ref("Item") },
      },
    },
    Item = {
      type = "object",
      required = array({ "id", "sku", "qty", "price" }),
      additionalProperties = false,
      properties = {
        id = { type = "integer", minimum = 1 },
        sku = { type = "string", minLength = 4, maxLength = 20 },
        name = { type = "string", maxLength = 200 },
        qty = { type = "integer", minimum = 0 },
        price = { type = "number", exclusiveMinimum = 0 },
        active = { type = "boolean" },
        tags = { type = "array", maxItems = 10, uniqueItems = true, items = { type = "string", maxLength = 20 } },
        dims = {
          type = "object",
          required = array({ "w", "h", "d" }),
          properties = { w = { type = "number" }, h = { type = "number" }, d = { type = "number" } },
        },
        note = { type = array({ "string", "null" }) },
      },
    },
  })
  local cases = {}
  for _, n in ipairs({ 10, 100, 1000 }) do
    cases[#cases + 1] = { n .. " items", "valid", "/batches", items(n) }
    cases[#cases + 1] = { n .. " items, first invalid", "invalid", "/batches", items(n, 1) }
    cases[#cases + 1] = { n .. " items, last invalid", "invalid", "/batches", items(n, n) }
  end
  return doc, cases, "/components/schemas/Batch"
end

-- patternProperties ----------------------------------------------------------------------------

local function pattern_properties()
  local labels = {
    type = "object",
    propertyNames = { maxLength = 40 },
    additionalProperties = false,
    patternProperties = {
      ["^x-[a-z0-9-]+$"] = { type = "string", maxLength = 64 },
      ["^[a-z]+_count$"] = { type = "integer", minimum = 0 },
      ["^[a-z]+_at$"] = { type = "string", format = "date-time" },
      ["^(en|de|fr|pl|es|it|pt|nl)_[A-Z]{2}$"] = { type = "string", minLength = 1 },
      ["^sku-[0-9]{4,8}$"] = { type = "object", required = array({ "qty" }), properties = { qty = { type = "integer" } } },
      ["^flag\\.[a-z]+(\\.[a-z]+)*$"] = { type = "boolean" },
      ["^metric:[a-z_]+:(p50|p90|p99|max)$"] = { type = "number" },
      ["^[0-9a-f]{8}$"] = { type = "string" },
      ["^tag[0-9]+$"] = { type = "string", maxLength = 30 },
      ["^env_[A-Z_]+$"] = { type = "string" },
      ["^ref-[a-z]{2,5}-[0-9]+$"] = { type = "integer" },
      ["^ip_(v4|v6)_[0-9]+$"] = { type = "string" },
    },
  }
  local doc = document("stress-pattern-properties", {
    ["/labels"] = post(ref("Labels")),
  }, { Labels = labels })
  local makers = {
    function(i) return "x-header-" .. i, "value " .. i end,
    function(i) return "item" .. string.char(97 + i % 26) .. "_count", i end,
    function(i) return "made" .. string.char(97 + i % 26) .. "_at", "2024-01-02T03:04:05Z" end,
    function(i) return ({ "en", "de", "fr", "pl" })[i % 4 + 1] .. "_" .. string.char(65 + i % 26) .. "X", "text" end,
    function(i) return "sku-" .. (1000 + i), { qty = i } end,
    function(i) return "flag.feature.f" .. string.char(97 + i % 26), true end,
    function(i) return "metric:latency_" .. string.char(97 + i % 26) .. ":p99", i + 0.5 end,
    function(i) return string.format("%08x", i * 2654435761 % 4294967296), "hex" end,
    function(i) return "tag" .. i, "t" end,
    function(i) return "env_VAR_" .. string.char(65 + i % 26), "on" end,
    function(i) return "ref-abc-" .. i, i end,
    function(i) return "ip_v4_" .. i, "192.0.2.1" end,
  }
  local function body(n, fault)
    local b = {}
    for i = 1, n do
      local k, v = makers[(i - 1) % #makers + 1](i)
      b[k] = v
    end
    -- the faulty key sorts after the others, so it comes last in the JSON text
    if fault == "unknown key" then
      b["zz_unknown"] = 1
    elseif fault == "wrong value" then
      b["x-zzz"] = 42
    end
    return b
  end
  local cases = {}
  for _, n in ipairs({ 20, 200 }) do
    cases[#cases + 1] = { n .. " keys", "valid", "/labels", body(n) }
    cases[#cases + 1] = { n .. " keys, last unknown", "invalid", "/labels", body(n, "unknown key") }
    cases[#cases + 1] = { n .. " keys, last of the wrong type", "invalid", "/labels", body(n, "wrong value") }
  end
  return doc, cases, "/components/schemas/Labels"
end

-- regex ----------------------------------------------------------------------------------------

local PATTERNS = {
  { "^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$", "someone.else+tag@mail.example.com" },
  { "^\\+?[0-9 ()-]{7,20}$", "+48 (22) 123-45-67" },
  { "^[A-Z]{2}[0-9]{2}[A-Z0-9]{11,30}$", "PL61109010140000071219812874" },
  { "^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$", "123e4567-e89b-42d3-a456-426614174000" },
  { "^(0|[1-9]\\d*)\\.(0|[1-9]\\d*)\\.(0|[1-9]\\d*)(?:-((?:0|[1-9]\\d*|\\d*[a-zA-Z-][0-9a-zA-Z-]*)(?:\\.(?:0|[1-9]\\d*|\\d*[a-zA-Z-][0-9a-zA-Z-]*))*))?(?:\\+([0-9a-zA-Z-]+(?:\\.[0-9a-zA-Z-]+)*))?$",
    "1.20.300-rc.1+build.5" },
  { "^((25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)\\.){3}(25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)$", "192.168.100.254" },
  { "^https?://[^\\s/$.?#].[^\\s]*$", "https://www.example.com/a/b/c?x=1&y=2#frag" },
  { "^#(?:[0-9a-fA-F]{3}){1,2}$", "#1a2B3c" },
  { "^\\d{2}-\\d{3}$", "00-950" },
  { "^[A-Z]{1,2}\\d[A-Z\\d]? ?\\d[A-Z]{2}$", "SW1A 1AA" },
  { "^[a-z0-9]+(?:-[a-z0-9]+)*$", "a-reasonably-long-slug-for-an-article-about-validation-2024" },
  { "^\\d{4}-(0[1-9]|1[0-2])-(0[1-9]|[12]\\d|3[01])$", "2024-02-29" },
  { "^([01]\\d|2[0-3]):[0-5]\\d(:[0-5]\\d)?$", "23:59:58" },
  { "^[A-Z][a-z]+(?: [A-Z][a-z]+)*$", "Jan Maria Rokita" },
  { "^(?:\\d{3}-){2}\\d{4}$", "555-123-4567" },
  { "^[^@\\s]{1,64}$", "no-spaces-or-at-signs" },
  { "^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$", "aGVsbG8gd29ybGQgYmFzZTY0IHRleHQ=" },
  { "^[\\p{L} .'-]+$", "Zoë Łucja O'Brien-Ångström" },
  { "^(?!.*\\.\\.)[a-z0-9.]{3,30}$", "first.last.name" },
  { "^[a-z]{2}(-[A-Z]{2})?$", "pl-PL" },
  { "^.{0,10}abc.{0,10}$", "0123456789abc0123456789" },
  { "^(a|b|c|d|e|f|g|h|i|j|k|l|m|n|o|p)+$", "abcdefghijklmnopabcdefghijklmnopabcdefghijklmnop" },
  { "^[0-9]+(\\.[0-9]{1,2})?$", "12345.67" },
  { "^(?:[a-z0-9!#$%&'*+/=?^_`{|}~-]+(?:\\.[a-z0-9!#$%&'*+/=?^_`{|}~-]+)*)$", "user.name!tag" },
}

local FORMATS = {
  { "email", "someone@example.com" }, { "uuid", "123e4567-e89b-12d3-a456-426614174000" },
  { "date-time", "2024-01-02T03:04:05.123+01:00" }, { "date", "2024-02-29" }, { "time", "03:04:05Z" },
  { "ipv4", "192.0.2.1" }, { "ipv6", "2001:db8::8a2e:370:7334" }, { "uri", "https://example.com/a?b=c#d" },
  { "hostname", "api.example.com" }, { "uri-reference", "../a/b?c" }, { "duration", "P3DT4H" },
  { "json-pointer", "/a/b~1c/0" },
}

local function regex()
  local props, good = {}, {}
  for i, p in ipairs(PATTERNS) do
    local name = string.format("p%02d", i)
    props[name] = { type = "string", pattern = p[1] }
    good[name] = p[2]
  end
  for i, f in ipairs(FORMATS) do
    local name = string.format("f%02d", i)
    props[name] = { type = "string", format = f[1] }
    good[name] = f[2]
  end
  props.emails = { type = "array", items = { type = "string", pattern = PATTERNS[1][1] } }
  good.emails = array({})
  for i = 1, 50 do
    good.emails[i] = "user" .. i .. ".name@example" .. i .. ".com"
  end
  local required = array({})
  for name in pairs(props) do
    required[#required + 1] = name
  end
  table.sort(required)
  local doc = document("stress-regex", {
    ["/contacts/{code}"] = post(ref("Contact"), {
      { name = "code", ["in"] = "path", required = true, schema = { type = "string", pattern = "^[A-Z]{3}-[0-9]{6}$" } },
      { name = "ref", ["in"] = "query", required = true, schema = { type = "string", pattern = "^[a-f0-9]{32}$" } },
      { name = "lang", ["in"] = "query", schema = { type = "string", pattern = "^[a-z]{2}(-[A-Z]{2})?$" } },
    }),
  }, {
    Contact = { type = "object", required = required, properties = props },
  })
  local function copy(t)
    local c = {}
    for k, v in pairs(t) do
      c[k] = v
    end
    return c
  end
  local path = "/contacts/ABC-123456"
  local query = "ref=0123456789abcdef0123456789abcdef&lang=pl-PL"
  local last_pattern = copy(good)
  last_pattern[string.format("p%02d", #PATTERNS)] = "user name with spaces"
  local first_pattern = copy(good)
  first_pattern.p01 = "not an email"
  local last_email = copy(good)
  last_email.emails = array({})
  for i, e in ipairs(good.emails) do
    last_email.emails[i] = e
  end
  last_email.emails[50] = "user50@nodot"
  local last_format = copy(good)
  last_format[string.format("f%02d", #FORMATS)] = "no-leading-slash"
  return doc, {
    { "patterns and formats", "valid", path, good, query },
    { "first pattern fails", "invalid", path, first_pattern, query },
    { "last pattern fails", "invalid", path, last_pattern, query },
    { "last array item fails", "invalid", path, last_email, query },
    { "last format fails", "invalid", path, last_format, query },
    { "path parameter fails", "invalid", "/contacts/abc-123456", good, query },
    { "query parameter fails", "invalid", path, good, "ref=0123456789ABCDEF0123456789abcdef&lang=pl-PL" },
  }, "/components/schemas/Contact"
end

-- writing --------------------------------------------------------------------------------------

-- the document's one path
local function path_of(doc)
  return (next(doc.paths))
end

local summary = {}
for _, make in ipairs({ small, large, pattern_properties, regex }) do
  local doc, list, schema_ptr = make()
  local name = doc.info.title
  local json_path = out_dir .. "/" .. name .. ".json"
  common.write(json_path, common.encode_sorted(doc))
  local abs_json = json_path:sub(1, 1) == "/" and json_path or (os.getenv("PWD") .. "/" .. json_path)
  -- the document as the validators read it: from its JSON text
  local loaded = assert(common.read_json(json_path))
  local spec = assert(spec_mod.new(loaded, "3.1"))
  local cases, bodies, dropped, bytes = array({}), {}, 0, {}
  for _, c in ipairs(list) do
    local case_name, expect, path, body, query = c[1], c[2], c[3], c[4], c[5]
    local text = common.encode_sorted(body)
    local req = { method = "post", path = BASE .. path, query = query or "",
      headers = { ["content-type"] = { "application/json" } }, body = text }
    local ok = spec:validate_request(req)
    if (ok and true or false) == (expect == "valid") then
      cases[#cases + 1] = { document = 0, scenario = expect == "valid" and "request-valid" or "request-invalid",
        expect = expect, name = case_name,
        request = { method = "post", path = req.path, query = req.query,
          headers = array({ array({ "content-type", "application/json" }) }), body = text } }
      bytes[#bytes + 1] = case_name .. " " .. #text .. " B"
      -- the body alone, for the schema workload, when the fault is in the body
      if not (case_name:find("parameter")) then
        bodies[#bodies + 1] = { name = case_name, value = cjson.decode(text), expect = expect }
      end
    else
      dropped = dropped + 1
      io.stderr:write(name .. ": " .. case_name .. ": API Genie's verdict isn't the expected one\n")
    end
  end
  common.write(out_dir .. "/" .. name .. ".requests.json", common.encode_sorted({
    spec = name, version = "3.1", base_path = BASE, per_case = true, documents = array({ abs_json }), cases = cases }))
  -- the body's schema with the bodies, each named for the report's table per case
  local instances, expects, names = array({}), array({}), array({})
  for i, b in ipairs(bodies) do
    instances[i], expects[i], names[i] = b.value, b.expect, b.name
  end
  common.write(out_dir .. "/" .. name .. ".schemas.json", common.encode_sorted({
    spec = name, version = "3.1", per_case = true, documents = array({ loaded }),
    cases = array({ { document = 0, pointer = schema_ptr, formats = "assert", dialect = "openapi-3.1",
      name = "post " .. path_of(doc), instances = instances, expect = expects, instance_names = names } }) }))
  summary[#summary + 1] = string.format("%s (3.1, stress): %d requests (%s); %d cases left out (API Genie's verdict "
    .. "isn't the expected one)", name, #cases, table.concat(bytes, ", "), dropped)
end

print(table.concat(summary, "\n"))
