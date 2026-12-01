-- The operations of an OpenAPI 3.x or Swagger 2.0 document, and the validation of HTTP requests
-- and responses against them.
--
--   local spec = assert(require("apigenie.openapi.spec").new(doc, version, options))
--   local ok, result = spec:validate_request({
--     method = "POST", path = "/v1/pets", query = "dryRun=true",
--     headers = { ["content-type"] = "application/json" }, body = '{"name":"Rex"}',
--   })
--   -- result.errors: { { where = "body", location = "body/name", code = "type", message = ... } }
--
-- A request is matched to an operation by its path below one of the servers' paths (Swagger's
-- `basePath`) or below none, then its path, query, header and cookie parameters are read in their
-- styles and validated, then its body is read by its Content-Type (JSON, form, multipart, text)
-- and validated against the media type's schema. A response is checked against the response its
-- operation declares for the status (the exact code, then a range like 2XX, then default): its
-- headers, Content-Type and body. The rules follow API Genie's mock server and
-- validating proxy, which the comparison in packages/lua/compare checks.
--
-- Swagger 2.0 documents are read as their conversion to OpenAPI 3 reads them: `body` parameters
-- become the request body (one media type per non-form `consumes` entry, application/json
-- without), `formData` parameters an object schema of a form or multipart body, and
-- `collectionFormat` a style.

local value = require("apigenie.openapi.value")
local pointer = require("apigenie.openapi.pointer")
local schema = require("apigenie.openapi.schema")
local loader = require("apigenie.openapi.loader")
local media = require("apigenie.openapi.media")
local params = require("apigenie.openapi.params")
local ids = require("apigenie.openapi.ids")
local router = require("apigenie.openapi.router")

local json_type, array, sorted_keys = value.json_type, value.array, value.sorted_keys
local sub, lower, upper, find, byte, format = string.sub, string.lower, string.upper, string.find, string.byte,
  string.format

local M = {}

local METHODS = { "get", "put", "post", "delete", "options", "head", "patch", "trace" }

-- Swagger 2.0 parameter keywords that move into the parameter's schema
local SCHEMA_KEYWORDS = { "type", "format", "items", "default", "maximum", "exclusiveMaximum", "minimum",
  "exclusiveMinimum", "maxLength", "minLength", "pattern", "maxItems", "minItems", "uniqueItems", "enum",
  "multipleOf", "x-nullable" }

local GENERATED = "x-apigenie-generated"

-- The list of every response without media types, of every one without headers, and of the
-- captures of every operation whose path has no parameter: nothing writes to it.
local NONE = {}

-- References --------------------------------------------------------------------------------

-- Follows a local `$ref` chain of a non-schema object: the object and its pointer, or nil and a
-- message.
local function deref(root, node, ptr)
  local hops = 0
  while json_type(node) == "object" and type(node["$ref"]) == "string" do
    local ref = node["$ref"]
    if sub(ref, 1, 1) ~= "#" then
      return nil, "'" .. ref .. "' is in another document; bundle the document with `apigenie bundle` first"
    end
    hops = hops + 1
    if hops > 32 then
      return nil, "'" .. ref .. "' is a cycle of references"
    end
    ptr = pointer.percent_decode and pointer.percent_decode(sub(ref, 2)) or sub(ref, 2)
    node = pointer.get(root, ptr)
    if node == nil then
      return nil, "'" .. ref .. "' points to nothing"
    end
  end
  return node, ptr
end

local function esc(token)
  return pointer.escape(tostring(token))
end

-- The operations of a Path Item: { method name, Operation Object, pointer } for each fixed field,
-- and in OpenAPI 3.2 for `query` and each entry of `additionalOperations` (keyed by the method as
-- sent, such as COPY).
local function take(list, method, op, ptr)
  if json_type(op) == "object" then
    list[#list + 1] = { method, op, ptr }
  end
end

local function path_operations(item, iptr, is_32)
  local list = {}
  for _, method in ipairs(METHODS) do
    take(list, method, item[method], iptr .. "/" .. method)
  end
  if is_32 then
    take(list, "query", item.query, iptr .. "/query")
    local extra = item.additionalOperations
    if json_type(extra) == "object" then
      for _, method in ipairs(sorted_keys(extra)) do
        take(list, method, extra[method], iptr .. "/additionalOperations/" .. esc(method))
      end
    end
  end
  return list
end

-- Building the model ------------------------------------------------------------------------

local Builder = {}
Builder.__index = Builder

-- A schema made for Swagger 2.0: kept under the compile root's GENERATED list, so that its
-- references resolve in the document.
function Builder:generated(s)
  local list = self.root[GENERATED]
  list[#list + 1] = s
  return "/" .. GENERATED .. "/" .. (#list - 1)
end

function Builder:problem(message)
  self.problems[#self.problems + 1] = message
end

-- Registers the schema at `ptr` to be compiled for "request" (the default) or "response";
-- returns the key validations use: a number, which a compiled spec keeps in place of the usage
-- and the pointer (`schema_keys[key]`, "request:/paths/...", 140 bytes each in GitHub's
-- description).
function Builder:schema_at(ptr, usage)
  if ptr == nil then
    return nil
  end
  local name = (usage or "request") .. ":" .. ptr
  local key = self.schemas[name]
  if not key then
    key = #self.schema_keys + 1
    self.schema_keys[key] = name
    self.schemas[name] = key
  end
  return key
end

local function swagger_parameter_schema(p, form_field)
  local s = {}
  for _, kw in ipairs(SCHEMA_KEYWORDS) do
    if p[kw] ~= nil then
      s[kw] = p[kw]
    end
  end
  if form_field and s.type == "file" then
    s.type = "string"
  end
  return s
end

-- Operations that refer to one component share its record: a parameter, a request body, a
-- response's media types and headers, a header are each built once for their place in the
-- document (`self.built`, by pointer). A GitHub operation has four parameters and four responses,
-- and nearly all of them are components.

-- What building a shared record reported, to report it again where the record is used again.
local function problems_since(self, mark)
  local problems = self.problems
  if #problems == mark then
    return nil
  end
  local own = {}
  for i = mark + 1, #problems do
    own[#own + 1] = problems[i]
  end
  return own
end

local function report_again(self, own)
  if own then
    for _, message in ipairs(own) do
      self:problem(message)
    end
  end
end

-- An OpenAPI 3 parameter, or nil and a message.
function Builder:parameter3(p, ptr)
  local built = self.built
  local known = built["parameter:" .. ptr]
  if known == nil then
    local out, err = self:parameter3_at(p, ptr)
    known = { out or false, err }
    built["parameter:" .. ptr] = known
  end
  return known[1] or nil, known[2]
end

function Builder:parameter3_at(p, ptr)
  local loc = p["in"]
  if type(p.name) ~= "string" or (loc ~= "path" and loc ~= "query" and loc ~= "header" and loc ~= "cookie") then
    return nil, "the parameter at " .. ptr .. " has no name or no valid 'in'"
  end
  local style = type(p.style) == "string" and p.style or ((loc == "query" or loc == "cookie") and "form" or "simple")
  local explode = p.explode
  if type(explode) ~= "boolean" then
    explode = style == "form"
  end
  local out = { name = p.name, ["in"] = loc, required = p.required == true or loc == "path", style = style,
    explode = explode, deprecated = p.deprecated == true }
  if p.schema ~= nil then
    out.schema = p.schema
    out.schema_key = self:schema_at(ptr .. "/schema")
  elseif json_type(p.content) == "object" then
    local key = sorted_keys(p.content)[1]
    if key then
      out.content = key
      local m = media.parse(key)
      out.content_json = m ~= nil and media.is_json(m)
      local mt = p.content[key]
      if json_type(mt) == "object" and mt.schema ~= nil then
        out.schema = mt.schema
        out.schema_key = self:schema_at(ptr .. "/content/" .. esc(key) .. "/schema")
      end
    end
  end
  return out
end

-- A Swagger 2.0 path, query or header parameter.
function Builder:parameter2(p)
  local loc = p["in"]
  local out = { name = p.name, ["in"] = loc, required = p.required == true or loc == "path",
    deprecated = p.deprecated == true }
  local s = swagger_parameter_schema(p)
  out.schema = s
  out.schema_key = self:schema_at(self:generated(s))
  if s.type == "array" then
    local cf = type(p.collectionFormat) == "string" and p.collectionFormat or "csv"
    if loc == "query" then
      if cf == "multi" then
        out.style, out.explode = "form", true
      elseif cf == "ssv" then
        out.style, out.explode = "spaceDelimited", false
      elseif cf == "pipes" then
        out.style, out.explode = "pipeDelimited", false
      else
        out.style, out.explode = "form", false
      end
    else
      out.style, out.explode = "simple", false
    end
  else
    out.style = loc == "query" and "form" or "simple"
    out.explode = out.style == "form"
  end
  return out
end

local function media_list(self, content, ptr, usage)
  if json_type(content) ~= "object" or next(content) == nil then
    return NONE
  end
  local list = {}
  for _, key in ipairs(sorted_keys(content)) do
    -- OpenAPI 3.2 lets a Media Type Object be a reference (components/mediaTypes)
    local mtptr = ptr .. "/" .. esc(key)
    local mt, resolved = deref(self.doc, content[key], mtptr)
    local entry = { key = key, media = media.parse(key) }
    if not mt then
      self:problem(mtptr .. ": " .. resolved)
    elseif json_type(mt) == "object" and mt.schema ~= nil then
      entry.schema = mt.schema
      entry.schema_key = self:schema_at(resolved .. "/schema", usage)
    end
    list[#list + 1] = entry
  end
  return list
end

-- The operation's parameters (the path item's, overridden by the operation's by name and
-- location) and request body.
function Builder:operation3(item, item_ptr, op, op_ptr)
  local result = {}
  local own = {}
  local list = {}
  if json_type(op.parameters) == "array" then
    for i, raw in ipairs(op.parameters) do
      local p, pptr = deref(self.doc, raw, op_ptr .. "/parameters/" .. (i - 1))
      if not p then
        self:problem(pptr)
      else
        local parsed, err = self:parameter3(p, pptr)
        if not parsed then
          self:problem(err)
        else
          own[parsed["in"] .. "\0" .. parsed.name] = true
          list[#list + 1] = parsed
        end
      end
    end
  end
  if json_type(item.parameters) == "array" then
    for i, raw in ipairs(item.parameters) do
      local p, pptr = deref(self.doc, raw, item_ptr .. "/parameters/" .. (i - 1))
      if not p then
        self:problem(pptr)
      else
        local parsed, err = self:parameter3(p, pptr)
        if not parsed then
          self:problem(err)
        elseif not own[parsed["in"] .. "\0" .. parsed.name] then
          result[#result + 1] = parsed
        end
      end
    end
  end
  for _, p in ipairs(list) do
    result[#result + 1] = p
  end
  local body
  if op.requestBody ~= nil then
    local rb, rbptr = deref(self.doc, op.requestBody, op_ptr .. "/requestBody")
    if not rb then
      self:problem(rbptr)
    elseif json_type(rb) == "object" then
      local known = self.built["body:" .. rbptr]
      if known then
        report_again(self, known.problems)
      else
        local mark = #self.problems
        known = { body = { required = rb.required == true, content = media_list(self, rb.content, rbptr .. "/content") } }
        known.problems = problems_since(self, mark)
        self.built["body:" .. rbptr] = known
      end
      body = known.body
    end
  end
  return result, body
end

local function string_list(v)
  local out = {}
  if json_type(v) == "array" then
    for _, s in ipairs(v) do
      if type(s) == "string" then
        out[#out + 1] = s
      end
    end
  end
  return out
end

local function is_form_type(key)
  local m = media.parse(key)
  return m ~= nil and (media.is_form(m) or (m.type == "multipart" and m.subtype == "form-data"))
end

-- The Swagger 2.0 parameters `raws` lists, as { parameter, pointer }; a problem of the spec for
-- each that can't be read. A function of the module, not a closure made for each operation:
-- LuaJIT writes a closure it has seen made only once or twice into the machine code that calls
-- it, and that would keep the builder, and the document, after the spec is dropped.
function Builder:parameters2(raws, base)
  local out = {}
  if json_type(raws) ~= "array" then
    return out
  end
  for i, raw in ipairs(raws) do
    local p, pptr = deref(self.doc, raw, base .. "/parameters/" .. (i - 1))
    if not p then
      self:problem(pptr)
    elseif type(p.name) ~= "string" or type(p["in"]) ~= "string" then
      self:problem("the parameter at " .. pptr .. " has no name or no 'in'")
    else
      out[#out + 1] = { p, pptr }
    end
  end
  return out
end

function Builder:operation2(item, item_ptr, op, op_ptr)
  local consumes = self.doc.consumes
  if op.consumes ~= nil then
    consumes = op.consumes
  end
  consumes = string_list(consumes)
  -- the path item's parameters not overridden by the operation's (same name and location), then
  -- the operation's
  local own_list = self:parameters2(op.parameters, op_ptr)
  local own = {}
  for _, c in ipairs(own_list) do
    own[c[1]["in"] .. "\0" .. c[1].name] = true
  end
  local collected = {}
  for _, c in ipairs(self:parameters2(item.parameters, item_ptr)) do
    if not own[c[1]["in"] .. "\0" .. c[1].name] then
      collected[#collected + 1] = c
    end
  end
  for _, c in ipairs(own_list) do
    collected[#collected + 1] = c
  end

  local result, fields = {}, {}
  local body
  for _, c in ipairs(collected) do
    local p, pptr = c[1], c[2]
    local loc = p["in"]
    if loc == "body" then
      local types = {}
      for _, t in ipairs(consumes) do
        if not is_form_type(t) then
          types[#types + 1] = t
        end
      end
      if #types == 0 then
        types[1] = "application/json"
      end
      local content = {}
      for _, t in ipairs(types) do
        local entry = { key = t, media = media.parse(t) }
        if p.schema ~= nil then
          entry.schema = p.schema
          entry.schema_key = self:schema_at(pptr .. "/schema")
        end
        content[#content + 1] = entry
      end
      body = { required = p.required == true, content = content }
    elseif loc == "formData" then
      fields[#fields + 1] = p
    elseif loc == "path" or loc == "query" or loc == "header" then
      result[#result + 1] = self:parameter2(p)
    end
  end
  if #fields > 0 and not body then
    local types = {}
    for _, t in ipairs(consumes) do
      if is_form_type(t) then
        types[#types + 1] = t
      end
    end
    if #types == 0 then
      local files = false
      for _, p in ipairs(fields) do
        files = files or p.type == "file"
      end
      types[1] = files and "multipart/form-data" or "application/x-www-form-urlencoded"
    end
    local properties, required = {}, {}
    for _, p in ipairs(fields) do
      properties[p.name] = swagger_parameter_schema(p, true)
      if p.required == true then
        required[#required + 1] = p.name
      end
    end
    local s = { type = "object", properties = properties }
    if #required > 0 then
      s.required = array(required)
    end
    local key = self:schema_at(self:generated(s))
    local content = {}
    for _, t in ipairs(types) do
      content[#content + 1] = { key = t, media = media.parse(t), schema = s, schema_key = key }
    end
    body = { required = #required > 0, content = content }
  end
  return result, body
end

-- Responses ---------------------------------------------------------------------------------

local function status_number(key)
  if #key == 3 and key:match("^%d%d%d$") then
    local n = tonumber(key)
    if n >= 100 and n <= 599 then
      return n
    end
  end
  return nil
end

local function status_range(key)
  local first = key:match("^([1-5])[xX][xX]$")
  return first and tonumber(first) or nil
end

-- An OpenAPI 3 response header: { name, required, schema, schema_key }.
function Builder:header3(name, raw, ptr)
  local h, hptr = deref(self.doc, raw, ptr)
  if not h then
    self:problem(hptr)
    return nil
  end
  if json_type(h) ~= "object" then
    return nil
  end
  -- a component can be the header of several names
  local built_key = "header:" .. name .. "\0" .. hptr
  local out = self.built[built_key]
  if out then
    return out
  end
  out = { name = name, required = h.required == true, location = "response.header." .. name }
  if h.schema ~= nil then
    out.schema = h.schema
    out.schema_key = self:schema_at(hptr .. "/schema", "response")
  elseif json_type(h.content) == "object" then
    local key = sorted_keys(h.content)[1]
    local mt = key and h.content[key]
    if json_type(mt) == "object" and mt.schema ~= nil then
      out.schema = mt.schema
      out.schema_key = self:schema_at(hptr .. "/content/" .. esc(key) .. "/schema", "response")
    end
  end
  self.built[built_key] = out
  return out
end

-- { { key = "200", status = 200 | nil, range = 2 | nil, content = media list, headers = list } }
function Builder:responses3(op, op_ptr)
  local list = {}
  if json_type(op.responses) ~= "object" then
    return list
  end
  for _, key in ipairs(sorted_keys(op.responses)) do
    local r, rptr = deref(self.doc, op.responses[key], op_ptr .. "/responses/" .. esc(key))
    if not r then
      self:problem(rptr)
    elseif json_type(r) == "object" then
      local known = self.built["response:" .. rptr]
      if known then
        report_again(self, known.problems)
      else
        local mark = #self.problems
        known = { content = media_list(self, r.content, rptr .. "/content", "response"), headers = {} }
        if json_type(r.headers) == "object" then
          for _, name in ipairs(sorted_keys(r.headers)) do
            if lower(name) ~= "content-type" then
              local h = self:header3(name, r.headers[name], rptr .. "/headers/" .. esc(name))
              if h then
                known.headers[#known.headers + 1] = h
              end
            end
          end
        end
        if #known.headers == 0 then
          known.headers = NONE
        end
        known.problems = problems_since(self, mark)
        known.by_key = {}
        self.built["response:" .. rptr] = known
      end
      -- a component that is the 404 of five hundred operations is one entry
      local entry = known.by_key[key]
      if not entry then
        entry = { key = key, status = status_number(key), range = status_range(key), content = known.content,
          headers = known.headers }
        known.by_key[key] = entry
      end
      list[#list + 1] = entry
    end
  end
  return list
end

function Builder:responses2(op, op_ptr)
  local list = {}
  if json_type(op.responses) ~= "object" then
    return list
  end
  local produces = self.doc.produces
  if op.produces ~= nil then
    produces = op.produces
  end
  produces = string_list(produces)
  if #produces == 0 then
    produces[1] = "application/json"
  end
  for _, key in ipairs(sorted_keys(op.responses)) do
    local raw = op.responses[key]
    local rptr = op_ptr .. "/responses/" .. esc(key)
    local schema_ptr
    local r
    -- a reference to a definition (an error some documents make) stands for a response with
    -- that schema
    if json_type(raw) == "object" and type(raw["$ref"]) == "string" and sub(raw["$ref"], 1, 14) == "#/definitions/" then
      r = { schema = raw }
      schema_ptr = rptr
    else
      local err
      r, err = deref(self.doc, raw, rptr)
      if not r then
        self:problem(err)
      else
        rptr = err
        schema_ptr = rptr .. "/schema"
      end
    end
    if json_type(r) == "object" then
      local entry = { key = key, status = status_number(key), range = status_range(key), content = {}, headers = {} }
      if r.schema ~= nil then
        local skey = self:schema_at(schema_ptr, "response")
        for _, t in ipairs(produces) do
          entry.content[#entry.content + 1] = { key = t, media = media.parse(t), schema = r.schema, schema_key = skey }
        end
      end
      if json_type(r.headers) == "object" then
        for _, name in ipairs(sorted_keys(r.headers)) do
          local h = r.headers[name]
          if json_type(h) == "object" and lower(name) ~= "content-type" then
            local hs = swagger_parameter_schema(h)
            entry.headers[#entry.headers + 1] = { name = name, required = false, schema = hs,
              schema_key = self:schema_at(self:generated(hs), "response"), location = "response.header." .. name }
          end
        end
      end
      if #entry.content == 0 then
        entry.content = NONE
      end
      if #entry.headers == 0 then
        entry.headers = NONE
      end
      list[#list + 1] = entry
    end
  end
  return list
end

-- The path of a server URL, its variables replaced by their defaults: "" for the root.
local function server_path(server)
  if json_type(server) ~= "object" or type(server.url) ~= "string" then
    return nil
  end
  local url = server.url
  if json_type(server.variables) == "object" then
    for name, variable in pairs(server.variables) do
      if json_type(variable) == "object" and type(variable.default) == "string" then
        url = url:gsub("{" .. name:gsub("%p", "%%%0") .. "}", (variable.default:gsub("%%", "%%%%")))
      end
    end
  end
  local rest = url:match("^[%a][%w+.-]*://[^/?#]*(.*)$") or url:match("^//[^/?#]*(.*)$") or url
  rest = rest:gsub("[?#].*$", "")
  return rest
end

local function normalize_base_path(path)
  path = path:gsub("/+$", "")
  if path ~= "" and sub(path, 1, 1) ~= "/" then
    path = "/" .. path
  end
  return path
end

-- Results -----------------------------------------------------------------------------------

-- With the option `share_results` (ADR-289) a valid request or response gets no result of its
-- own: each operation has one for its valid requests and each declared response one for its valid
-- responses, made for the first of them and given to every caller. So they are read-only: a new
-- field raises an error. What an assignment can't catch, `table.insert` into the empty list of
-- errors, is noticed before the result is given out again, and the next callers get a new one. A
-- result with errors or warnings is the caller's own, with the option and without.
local SHARED = { __newindex = function()
  error("the result of a valid request or response is shared by every caller: copy it to change it", 2)
end }

local function accepted_request(operation)
  return setmetatable({ operation = operation, errors = setmetatable({}, SHARED) }, SHARED)
end

local function accepted_response(operation, key)
  return setmetatable({ operation = operation, response = key, errors = setmetatable({}, SHARED),
    warnings = setmetatable({}, SHARED) }, SHARED)
end

-- Compiling ---------------------------------------------------------------------------------

local static_paths

-- The validator of the schema an operation uses, by its usage and pointer ("request:/paths/..."),
-- or nil and the compile errors. `compiling` is what `new` keeps for it: the document, the
-- options, and the compiler, so that the components the schemas share compile once.
--
-- This, `compile_on_use` and `first_with` are functions of the module with their state passed in,
-- not closures made for each spec: LuaJIT writes a closure whose code it has seen instantiated
-- only once or twice into the machine code that calls it, and that keeps the closure, and the
-- spec it reaches, on the heap after the spec is dropped.
local function compile_key(compiling, name)
  local usage, ptr = name:match("^(%a+):(.*)$")
  local c = compiling.compiler
  if not c then
    local options = compiling.options
    -- the errors of a request or a response don't say where in the schema a value failed, so
    -- schemas that accept the same values share their function
    -- in OpenAPI 3.1 a reference may name a schema by its `$id` or anchor, wherever it is
    local document = schema.DIALECTS[compiling.dialect].modern and compiling.root or nil
    c = assert(schema.compiler(compiling.root, { dialect = compiling.dialect, formats = options.formats or "assert",
      custom_formats = options.custom_formats, all_errors = options.all_errors == true, schema_paths = false,
      document = document }))
    compiling.compiler = c
  end
  return c:compile(ptr, usage)
end

-- With `lazy`, what `new` keeps to compile from, by the spec's validators. The metatable of those
-- is the same for every spec: LuaJIT writes the metatable of a table it indexes into the machine
-- code that does, so a metatable that held the spec's state would keep the document and the
-- validators on the heap after the spec is dropped.
local COMPILING = setmetatable({}, { __mode = "k" })

-- With `lazy`, the `__index` of a spec's validators: compiles the schema of `key` on its first
-- use. One that can't be compiled is a problem of the spec, and false from then on.
local function compile_on_use(validators, key)
  local compiling = COMPILING[validators]
  local name = compiling.known[key]
  if not name then
    return nil
  end
  local v, err = compile_key(compiling, name)
  if not v then
    compiling.problems[#compiling.problems + 1] = err
    v = false
  end
  rawset(validators, key, v)
  return v
end
local LAZY = { __index = compile_on_use }

-- Whether a body of the declared media type `m` is decoded by its schema: a form and a multipart
-- body are, and a range can stand for either.
local function decoded_by_schema(m)
  return m ~= nil and (m.type == "*" or m.subtype == "*" or media.is_form(m) or m.type == "multipart")
end

-- Makes `ptr`, which is `target` in `root`, the same in `slim`. `partial` has the tables made
-- for that, which hold only the members that were asked for.
local function plant(slim, partial, root, ptr, target)
  local node, source = slim, root
  local pos = 2
  while true do
    local stop = find(ptr, "/", pos, true)
    local key = pointer.unescape(sub(ptr, pos, stop and stop - 1 or #ptr))
    if json_type(source) == "array" then
      key = tonumber(key) + 1
    end
    source = source[key]
    if not stop then
      node[key] = target
      return
    end
    local child = node[key]
    if child == nil then
      child = json_type(source) == "array" and array({}) or {}
      partial[child] = true
      node[key] = child
    elseif not partial[child] then
      -- a schema that is there whole
      return
    end
    node = child
    pos = stop + 1
  end
end

-- A root that answers the local references below `schemas` as `root` does and holds nothing
-- else of the document: the path to each schema a reference names, and that schema. `root`
-- itself when a reference names the whole document.
--
-- No closure here or in `forget_document`, for the reason given at `compile_key`: one made for
-- each spec would keep the document it is there to let go of.
local function root_for(root, schemas)
  local slim = {}
  local partial = { [slim] = true }
  local seen = {}
  local stack, top = schemas, #schemas
  while top > 0 do
    local node = stack[top]
    stack[top] = nil
    top = top - 1
    if type(node) == "table" and not seen[node] then
      seen[node] = true
      local ref = node["$ref"]
      if type(ref) == "string" and sub(ref, 1, 1) == "#" then
        local ptr = pointer.percent_decode(sub(ref, 2))
        if ptr == "" then
          return root
        end
        local target = pointer.get(root, ptr)
        if target ~= nil then
          plant(slim, partial, root, ptr, target)
          top = top + 1
          stack[top] = target
        end
      elseif type(ref) == "string" then
        -- a schema named by its `$id` (OpenAPI 3.1) is found through the index, which the slim
        -- root shares; what it refers to must be kept too
        local target = ids.find(ids.index(root), ref)
        if type(target) == "table" then
          top = top + 1
          stack[top] = target
        end
      end
      for _, v in pairs(node) do
        if type(v) == "table" then
          top = top + 1
          stack[top] = v
        end
      end
    end
  end
  ids.share(root, slim)
  return slim
end

-- Adds to `kept` the schemas of the media types whose bodies are decoded by them, and takes the
-- schema off the others.
local function keep_decoding(list, kept)
  for _, entry in ipairs(list) do
    if decoded_by_schema(entry.media) then
      kept[#kept + 1] = entry.schema
    else
      entry.schema = nil
    end
  end
end

-- Once every schema is compiled, validating reads little of the document: the schemas that
-- parameters, headers and form bodies are decoded by, to tell `1` the number from `1` the text,
-- and what their references reach. The spec keeps those and lets go of the rest: of the 15 MB
-- of GitHub's decoded description, 14.
local function forget_document(spec)
  local kept = {}
  for _, op in ipairs(spec.operations) do
    for _, p in ipairs(op.parameters) do
      kept[#kept + 1] = p.schema
    end
    if op.body then
      keep_decoding(op.body.content, kept)
    end
    for _, r in ipairs(op.responses) do
      keep_decoding(r.content, kept)
      for _, h in ipairs(r.headers) do
        kept[#kept + 1] = h.schema
      end
    end
  end
  spec.root = root_for(spec.root, kept)
  spec.doc = nil
end

-- Options:
--   formats          "assert" (the default) or "annotate": whether `format` is checked
--   custom_formats   as for `apigenie.openapi.schema.compile`
--   base_path        replaces the servers' paths (Swagger's basePath); "/" ignores them
--   strict_base_path without a match below a server's path, don't try the path as it is
--   reject_unknown_query  query parameters the operation doesn't declare are errors
--   all_errors       every failure of a value instead of the first
--   strict           (default true) a schema or parameter that can't be used fails `new`;
--                    with false it is listed in `spec.problems` and left unchecked
--   lazy             compile each schema on its first use instead of in `new`: a large document
--                    loads faster and holds only the validators its traffic needs. A schema
--                    that can't be used is then found on its first use, listed in
--                    `spec.problems` and left unchecked.
--   share_results    a valid request or response gets its operation's one result, read-only,
--                    instead of a result of its own ("Results" above): less garbage per check,
--                    for a caller that doesn't write into results
--   keep_document    keep the document in the spec (`spec.doc`, and each body's `schema` in
--                    `spec.operations`), for a tool that reads them. Without it a spec that
--                    compiled its schemas lets go of what validating doesn't read; with `lazy`
--                    the document stays either way, to compile from.
-- Returns a spec, or nil and a message.
function M.new(doc, version, options)
  options = options or {}
  if version == nil then
    local v, err = loader.version(doc)
    if not v then
      return nil, err
    end
    version = v
  end
  local root = doc
  if version == "2.0" then
    root = {}
    for k, v in pairs(doc) do
      root[k] = v
    end
    root[GENERATED] = array({})
  end
  local b = setmetatable({ doc = doc, root = root, version = version, problems = {}, schemas = {}, schema_keys = {},
    built = {} },
    Builder)
  local spec = { doc = doc, root = root, version = version, dialect = loader.dialect(doc, version),
    options = options, operations = {}, problems = b.problems, router = router.new(),
    reject_unknown_query = options.reject_unknown_query == true, share_results = options.share_results == true }

  -- base paths, longest first, then "" unless strict
  local bases, seen = {}, {}
  local function add_base(p)
    p = normalize_base_path(p)
    if not seen[p] then
      seen[p] = true
      bases[#bases + 1] = p
    end
  end
  if type(options.base_path) == "string" then
    add_base(options.base_path)
  elseif version == "2.0" then
    if type(doc.basePath) == "string" then
      add_base(doc.basePath)
    end
  elseif json_type(doc.servers) == "array" then
    for _, server in ipairs(doc.servers) do
      local p = server_path(server)
      if p then
        add_base(p)
      end
    end
  end
  if not options.strict_base_path or #bases == 0 then
    add_base("")
  end
  table.sort(bases, function(a, c)
    if #a ~= #c then
      return #a > #c
    end
    return a < c
  end)
  spec.base_paths = bases

  local is_32 = version == "3.1" and type(doc.openapi) == "string" and doc.openapi:match("^3%.2") ~= nil
  if json_type(doc.paths) == "object" then
    for _, path in ipairs(sorted_keys(doc.paths)) do
      local item_ptr = "/paths/" .. esc(path)
      local item, iptr = deref(doc, doc.paths[path], item_ptr)
      if not item then
        b:problem(iptr)
      elseif json_type(item) == "object" then
        local t, terr = router.parse(path)
        if not t then
          b:problem("the path '" .. path .. "' can't be routed: " .. terr)
        else
          for _, entry in ipairs(path_operations(item, iptr, is_32)) do
            local method, op, op_ptr = entry[1], entry[2], entry[3]
            local plist, body, responses
            if version == "2.0" then
              plist, body = b:operation2(item, iptr, op, op_ptr)
              responses = b:responses2(op, op_ptr)
            else
              plist, body = b:operation3(item, iptr, op, op_ptr)
              responses = b:responses3(op, op_ptr)
            end
            -- where the template captures each path parameter: capture_of[i] for parameters[i].
            -- Operations with the same answer share the table.
            local capture_of, pairs_of = NONE, nil
            for i, p in ipairs(plist) do
              if p["in"] == "path" then
                for k, name in ipairs(t.names) do
                  if name == p.name then
                    if capture_of == NONE then
                      capture_of, pairs_of = {}, {}
                    end
                    capture_of[i] = k
                    pairs_of[#pairs_of + 1] = i .. "=" .. k
                    break
                  end
                end
              end
            end
            if pairs_of then
              local same = "captures:" .. table.concat(pairs_of, ",")
              capture_of = b.built[same] or capture_of
              b.built[same] = capture_of
            end
            local operation = { method = method:upper(), path = path,
              operation_id = type(op.operationId) == "string" and op.operationId or nil,
              deprecated = op.deprecated == true, parameters = plist, capture_of = capture_of, body = body,
              responses = responses, pointer = op_ptr }
            spec.operations[#spec.operations + 1] = operation
            spec.router:add(t, operation.method, operation)
          end
        end
      end
    end
  end

  spec.static = static_paths(spec)
  spec.router:seal()

  -- compile the schemas the operations use: all of them now, or with `lazy` each on its first use
  local compiled = {}
  local compiling = { root = root, dialect = spec.dialect, options = options, known = b.schema_keys,
    problems = b.problems }
  if options.lazy == true then
    COMPILING[compiled] = compiling
    setmetatable(compiled, LAZY)
  else
    local by_name = {}
    for _, name in ipairs(sorted_keys(b.schemas)) do
      local v, err = compile_key(compiling, name)
      if v then
        by_name[name] = v
      else
        b:problem(err)
      end
    end
    for key, name in ipairs(b.schema_keys) do
      compiled[key] = by_name[name]
    end
    if compiling.compiler then
      compiling.compiler:release()
    end
  end
  spec.validators = compiled
  if options.strict ~= false and #b.problems > 0 then
    return nil, table.concat(b.problems, "\n")
  end
  if options.lazy ~= true and options.keep_document ~= true then
    forget_document(spec)
  end
  return setmetatable(spec, { __index = M })
end

-- Requests ----------------------------------------------------------------------------------

-- Where the part of `path` below `base` starts: at the slash after the base, or past the end
-- when the path is the base. nil when the path isn't below it.
local function below_base(path, base)
  if base == "" then
    return 1
  end
  if find(path, base, 1, true) ~= 1 then
    return nil
  end
  local from = #base + 1
  local c = byte(path, from)
  if c ~= nil and c ~= 47 then
    return nil
  end
  return from
end

-- Routes the path below base path k, then below the next ones: the first one that has the
-- operation wins, then the first one that has the path. It calls itself where a loop would be,
-- because LuaJIT gives up on a loop over one or two base paths, and then on every trace that
-- reaches it (router.lua says more). `method` is in upper case, `caps` takes the raw values of the
-- path's parameters, `missed` is the route of the first base path that has the path without the
-- method.
-- Returns the operation, the number of captures and the route; or nil, "not_found"; or nil,
-- "method_not_allowed" and the route whose methods the path allows.
local function locate(self, method, path, caps, k, missed)
  local from
  do
    local base = self.base_paths[k]
    if base == nil then
      if missed then
        return nil, "method_not_allowed", missed
      end
      return nil, "not_found"
    end
    from = below_base(path, base)
  end
  if from then
    local status, op, n, route = self.router:route(method, path, from, caps)
    if status == "method_not_allowed" and method == "HEAD" then
      status, op, n, route = self.router:route("GET", path, from, caps)
    end
    if status == "found" then
      return op, n, route
    end
    if status == "method_not_allowed" and not missed then
      missed = route
    end
  end
  return locate(self, method, path, caps, k + 1, missed)
end

-- The operation of a method and a whole path in the first base path that has it, as `locate`
-- answers, and its route.
local function first_with(spec, scratch, method, path)
  for _, base in ipairs(spec.base_paths) do
    local from = below_base(path, base)
    if from then
      local rest = from == 1 and path or sub(path, from)
      local status, op, _, route = spec.router:search(method, rest, scratch)
      if status == "method_not_allowed" and method == "HEAD" then
        status, op, _, route = spec.router:search("GET", rest, scratch)
      end
      if status == "found" then
        return op, route
      end
    end
  end
end

-- The operations of the paths without parameters, by a request's whole path and then by its
-- method: { ["/v1/pets"] = { GET = operation, HEAD = operation }, ["/v1/pets/"] = ... }. Each
-- entry is what the whole search below every base path answers for that path and method, worked
-- out once, so a request for such a path is two table lookups.
static_paths = function(spec)
  local found = {}
  local scratch = {}
  for _, route in ipairs(spec.router.routes) do
    local t = route.template
    if #t.names == 0 then
      local texts = {}
      for i, segment in ipairs(t.segments) do
        texts[i] = segment.text
      end
      local below = #texts > 0 and "/" .. table.concat(texts, "/") or ""
      for _, base in ipairs(spec.base_paths) do
        local path = base .. below
        for _, whole in ipairs({ path, path .. "/" }) do
          if found[whole] == nil then
            local by_method = {}
            for _, m in ipairs(route.methods) do
              by_method[m.method] = true
            end
            by_method.HEAD = true
            for method in pairs(by_method) do
              local op, answered = first_with(spec, scratch, method, whole)
              -- an answer with captures (a template with parameters below a longer base path)
              -- is left to `locate`
              by_method[method] = op and #answered.template.names == 0 and op or nil
            end
            found[whole] = by_method
          end
        end
      end
    end
  end
  return found
end

-- The operation of a method and a path: the operation and the raw path parameters, or nil,
-- "not_found" or "method_not_allowed", and the methods the path allows.
function M:find_operation(method, path)
  local caps = {}
  local op, status, route = locate(self, upper(method), path, caps, 1, nil)
  if not op then
    return nil, status, route and route.allowed
  end
  local captures = {}
  for i, name in ipairs(route.template.names) do
    if captures[name] == nil then
      captures[name] = caps[i]
    end
  end
  return op, captures
end

-- A callable name -> list of values over the request's headers, whatever their case. Headers whose
-- names are all in lower case (Kong's, nginx's) are read where they are; others are first gathered
-- by their lower-case names.
local HeaderLookup = {}
HeaderLookup.__index = HeaderLookup

local function gather(src)
  local by_name = {}
  for name, v in pairs(src) do
    local key = lower(name)
    local list = by_name[key] or {}
    if type(v) == "table" then
      for _, item in ipairs(v) do
        list[#list + 1] = tostring(item)
      end
    else
      list[#list + 1] = tostring(v)
    end
    by_name[key] = list
  end
  return by_name
end

-- What the request's own table holds for the lower-case name `key`, or the gathered list when
-- the names aren't all in lower case.
local function raw_values(self, key)
  local by_name = self.by_name
  if by_name then
    return by_name[key]
  end
  local src = self.src
  if self.lower == nil then
    local all_lower = true
    for k in pairs(src) do
      if type(k) ~= "string" or lower(k) ~= k then
        all_lower = false
        break
      end
    end
    self.lower = all_lower
    if not all_lower then
      self.by_name = gather(src)
      return self.by_name[key]
    end
  end
  return src[key]
end

-- The list of values of a header, or nil.
function HeaderLookup.__call(self, name)
  local fn = self.fn
  if fn then
    return fn(name)
  end
  local v = raw_values(self, lower(name))
  if v == nil then
    return nil
  end
  if type(v) == "string" then
    return { v }
  end
  if type(v) == "table" then
    local strings = true
    for i = 1, #v do
      if type(v[i]) ~= "string" then
        strings = false
        break
      end
    end
    if strings then
      return v
    end
    local list = {}
    for i, item in ipairs(v) do
      list[i] = tostring(item)
    end
    return list
  end
  return { tostring(v) }
end

-- The first value of a header, or nil: what most callers want, without a list made for it.
function HeaderLookup.first(self, name)
  local fn = self.fn
  if fn then
    local list = fn(name)
    return list and list[1]
  end
  local v = raw_values(self, lower(name))
  if type(v) == "table" then
    v = v[1]
  end
  if v == nil or type(v) == "string" then
    return v
  end
  return tostring(v)
end

local EMPTY = {}
local function header_lookup(headers)
  if type(headers) == "function" then
    return setmetatable({ fn = headers }, HeaderLookup)
  end
  return setmetatable({ src = headers or EMPTY }, HeaderLookup)
end
M.header_lookup = header_lookup

-- One lookup, one scanned query and one list of the path's captures are kept between validations,
-- so that a request allocates none, and with `share_results` the empty lists for errors and
-- warnings too. A validation takes them out of their slots while it uses them: one that starts
-- inside another (a custom format that validates) finds the slots empty and makes its own, and so
-- does the next one after an error left them out. A list that got an error or a warning goes to
-- the caller with its result, and never back.
local idle_lookup, idle_query, idle_captures, idle_errors, idle_warnings

local function take_lookup(headers)
  local l = idle_lookup
  if not l then
    return header_lookup(headers)
  end
  idle_lookup = nil
  if type(headers) == "function" then
    l.fn, l.src = headers, nil
  else
    l.fn, l.src = nil, headers or EMPTY
  end
  l.by_name, l.lower = nil, nil
  return l
end

local function give_lookup(l)
  l.fn, l.src, l.by_name = nil, nil, nil
  idle_lookup = l
end

local cjson_decoder
local function decode_json(text)
  if not cjson_decoder then
    local ok, cjson = pcall(require, "cjson.safe")
    if not ok then
      error("lua-cjson is not available")
    end
    cjson_decoder = cjson.new()
    cjson_decoder.decode_array_with_array_mt(true)
    cjson_decoder.decode_max_depth(1000)
  end
  local v, err = cjson_decoder.decode(text)
  return v, err
end
M.decode_json = decode_json

local function add(errors, where, location, code, message)
  errors[#errors + 1] = { where = where, location = location, code = code, message = message }
end

-- The validator of the schema `key` that stops at the first failure.
function M:first_error_validator(key)
  return self.validators[key]:first_error()
end

-- Validates `instance` with the compiled schema `key`; each failure becomes an error at
-- `location` with the instance's pointer appended. A schema whose recursion makes it undefined
-- for the instance, and one that couldn't be compiled, pass, as they do in API Genie's mock.
function M:check_value(instance, key, where, location, errors)
  local validator = key and self.validators[key]
  if not validator then
    return true
  end
  local ok, list = validator:validate(instance)
  if ok then
    return true
  end
  if #list == 1 and list[1].keyword == "$ref" and find(list[1].message, "leads back", 1, true) then
    -- going on after a failure may reach the recursion that stopping at the first failure
    -- doesn't: ask the first failure
    if not self.options.all_errors then
      return true
    end
    local first = self:first_error_validator(key)
    ok, list = first:validate(instance)
    if ok or (#list == 1 and list[1].keyword == "$ref" and find(list[1].message, "leads back", 1, true)) then
      return true
    end
  end
  for _, e in ipairs(list) do
    add(errors, where, location .. e.instance_path, e.keyword ~= "" and e.keyword or "schema", e.message)
  end
  if #list == 0 then
    add(errors, where, location, "schema", "does not match the schema")
  end
  return false
end

-- The query of a request: its `query`, or what follows the "?" of its path.
local function query_of(req)
  local query = req.query
  if query == nil then
    local path = req.path
    local at = path and find(path, "?", 1, true)
    query = at and sub(path, at + 1) or ""
  end
  return query
end

-- `caps` holds the raw values the path's template captured, in the template's order (nil for a
-- path without parameters). The query is read from `req` when the first query parameter needs it.
--
-- What a parameter needs is read from `self`, `op` and `p` where it is used, not kept in locals:
-- a local of this function is alive in every function below it, and LuaJIT compiles no branch
-- that has more values alive than it has registers (router.lua says more).
local function validate_parameters(self, op, caps, req, headers, errors)
  local scanned, cpairs
  for i = 1, #op.parameters do
    local p = op.parameters[i]
    local present, value, err
    if p["in"] == "path" then
      local k = op.capture_of[i]
      present, value, err = params.read_path(self.root, p, k and caps and caps[k], decode_json)
    else
      if p["in"] == "query" and not scanned then
        scanned = params.scan_query(query_of(req), idle_query)
        idle_query = nil
      elseif p["in"] == "cookie" and not cpairs then
        cpairs = params.cookie_pairs(headers)
      end
      present, value, err = params.read_parameter(self.root, p, nil, scanned, cpairs, headers, decode_json)
    end
    if not present then
      if p.required then
        local loc = p["in"]
        add(errors, loc, loc .. "." .. p.name, "required", "is required")
      end
    elseif err then
      local loc = p["in"]
      add(errors, loc, loc .. "." .. p.name, "style", err)
    elseif value ~= nil then
      local loc = p["in"]
      local location = p.location
      if not location then
        location = loc .. "." .. p.name
        p.location = location
      end
      self:check_value(value, p.schema_key, loc, location, errors)
    end
  end
  if not self.reject_unknown_query then
    idle_query = scanned or idle_query
    return
  end
  if not scanned then
    scanned = params.scan_query(query_of(req), idle_query)
    idle_query = nil
  end
  for i = 1, scanned.n do
    local name = scanned.names[i]
    local declared = false
    for _, p in ipairs(op.parameters) do
      if p["in"] == "query" then
        declared = declared or name == p.name
          or (#name > #p.name and sub(name, 1, #p.name) == p.name and sub(name, #p.name + 1, #p.name + 1) == "[")
        if not declared and p.schema ~= nil then
          local s = params.resolve(self.root, p.schema)
          declared = json_type(s) == "object" and json_type(s.properties) == "object" and s.properties[name] ~= nil
        end
      end
    end
    if not declared then
      add(errors, "query", "query." .. name, "unknown-parameter", "is not a parameter of the operation")
    end
  end
  idle_query = scanned
end

-- the status a gateway answers with, from the first error that decides it
local function validate_body(self, op, body, headers, errors)
  local declared = op.body
  if not declared then
    return nil
  end
  if body == nil or body == "" then
    if declared.required then
      add(errors, "body", "body", "required", "a body is required")
    end
    return nil
  end
  local header = headers:first("content-type")
  local actual = header and media.parse(header)
  local entry = media.match_declared(declared.content, actual, false)
  if not entry then
    add(errors, "body", "header.Content-Type", "unsupported-media-type",
      format("%s is not one of %s", header or "(none)", media.declared_list(declared.content)))
    return 415
  end
  if not entry.schema_key then
    return nil
  end
  local effective = actual or entry.media
  if not effective then
    return nil
  end
  local instance
  if media.is_json(effective) then
    local v, err = decode_json(body)
    if v == nil then
      add(errors, "body", "body", "malformed-json", tostring(err))
      return 400
    end
    instance = v
  elseif media.is_form(effective) then
    instance = params.decode_form(self.root, body, entry.schema)
  elseif effective.type == "multipart" then
    instance = params.decode_multipart(self.root, body, effective.params.boundary, entry.schema)
    if instance == nil then
      add(errors, "body", "body", "malformed-multipart", "the body is not a multipart body with the Content-Type's boundary")
      return 400
    end
  elseif effective.type == "text" and not media.is_xml(effective) then
    instance = body
  end
  if instance ~= nil then
    self:check_value(instance, entry.schema_key, "body", "body", errors)
  end
  return nil
end

-- The operation a request is for, then the list its path's parameters were captured into (nil
-- for a path without parameters); or nil, then the result of the request the document has no
-- operation for.
--
-- A function of its own, so that what routing needs is gone when the parameters and the body are
-- validated, and nothing else is a local while it routes: LuaJIT keeps every local of every
-- function on the way alive in a register, has fourteen, and runs a branch that needs more in its
-- interpreter (router.lua says more).
local function operation_of(self, req)
  local path = req.path or "/"
  if req.query == nil then
    local at = find(path, "?", 1, true)
    if at then
      path = sub(path, 1, at - 1)
    end
  end
  local method = upper(req.method or "GET")
  -- a path without parameters is one lookup; any other is routed, into a list of captures that
  -- is kept between requests as the header lookup is
  local known = self.static[path]
  local op = known and known[method]
  if op then
    return op
  end
  local caps = idle_captures or {}
  idle_captures = nil
  local status, route
  op, status, route = locate(self, method, path, caps, 1, nil)
  if op then
    return op, caps
  end
  idle_captures = caps
  local errors = {}
  if status == "method_not_allowed" then
    local allowed = route.allowed
    add(errors, "path", "path", "method-not-allowed",
      format("%s %s is not in the document; the path allows %s", method, path, table.concat(allowed, ", ")))
    return nil, { errors = errors, status = 405, allowed = allowed }
  end
  add(errors, "path", "path", "unknown-path", format("%s %s matches no path of the document", method, path))
  return nil, { errors = errors, status = 404 }
end

-- Validates a request: { method, path, query = raw query string (without '?'), headers = a table
-- of name -> value or list of values, or a function name -> list, body = string }.
-- Returns true, result or false, result, where result is { operation = the matched operation or
-- nil, errors = { { where, location, code, message } }, status = the status a gateway answers
-- with: 404 or 405 for no operation, 415 for a media type the operation doesn't take, 400 for a
-- body that can't be read, 422 for the other errors }. With `share_results` the result of a valid
-- request is its operation's, shared and read-only ("Results" above).
function M:validate_request(req)
  local op, caps = operation_of(self, req)
  if not op then
    return false, caps
  end
  local share = self.share_results
  local errors
  if share then
    errors = idle_errors or {}
    idle_errors = nil
  else
    errors = {}
  end
  local headers = take_lookup(req.headers)
  validate_parameters(self, op, caps, req, headers, errors)
  local status = validate_body(self, op, req.body, headers, errors)
  give_lookup(headers)
  if caps then
    idle_captures = caps
  end
  if #errors == 0 then
    if not share then
      return true, { errors = errors, operation = op }
    end
    idle_errors = errors
    local accepted = op.accepted
    if not accepted or accepted.errors[1] ~= nil then
      accepted = accepted_request(op)
      op.accepted = accepted
    end
    return true, accepted
  end
  return false, { errors = errors, operation = op, status = status or 422 }
end

-- Responses ---------------------------------------------------------------------------------

-- The declared response a status falls under: its own, else the first range ("2XX"), else
-- "default".
local function declared_response(op, status)
  local range, fallback
  for _, r in ipairs(op.responses or {}) do
    if r.status == status then
      return r
    end
    if not range and r.range == math.floor(status / 100) then
      range = r
    end
    if not fallback and r.key == "default" then
      fallback = r
    end
  end
  return range or fallback
end

local function declared_statuses(op)
  local keys = {}
  for i, r in ipairs(op.responses or {}) do
    keys[i] = r.key
  end
  return #keys > 0 and table.concat(keys, ", ") or "none"
end

-- Validates an upstream response to a request: `res` is { status, headers, body } as for
-- requests; `request` is the request (its method) or the result of `validate_request` (its
-- operation), or { operation = ..., method = ... }.
-- Returns true, result or false, result, where result is { operation, response = the declared
-- response's key ("200", "2XX", "default") or nil, errors = { ... }, warnings = { ... } }.
-- Errors: a 2xx status the operation doesn't declare, a body that doesn't match the declared
-- media type and schema, a missing body, a required header that is missing or one that doesn't
-- match its schema. Warnings: another status it doesn't declare, a body where the response
-- declares none. With `share_results` a result without errors and warnings is its declared
-- response's, shared and read-only ("Results" above).
function M:validate_response(request, res)
  local op = request.operation
  local method = (request.method or (op and op.method) or "GET"):upper()
  if not op then
    op = self:find_operation(method, request.path or "/")
  end
  if not op then
    return true, { errors = {}, warnings = {} }
  end
  local status = tonumber(res.status) or 200
  local body = res.body or ""
  local declared = declared_response(op, status)
  if not declared then
    local errors, warnings = {}, {}
    local list = (status >= 200 and status < 300) and errors or warnings
    add(list, "response", "response.status", "unknown-status",
      format("%s %s declares no response for status %d; it has %s", op.method, op.path, status, declared_statuses(op)))
    return #errors == 0, { errors = errors, warnings = warnings, operation = op }
  end
  local share = self.share_results
  local errors, warnings
  if share then
    errors, warnings = idle_errors or {}, idle_warnings or {}
    idle_errors, idle_warnings = nil, nil
  else
    errors, warnings = {}, {}
  end
  local headers = take_lookup(res.headers)
  local no_body = status == 204 or status == 304 or method == "HEAD" or (status >= 100 and status < 200)
  if not no_body then
    if #declared.content == 0 then
      if body ~= "" then
        add(warnings, "response", "response.body", "unexpected",
          format("the %s response declares no content, but has a body of %d bytes", declared.key, #body))
      end
    elseif body == "" then
      add(errors, "response", "response.body", "required",
        format("the response has no body; the %s response declares %s", declared.key, media.declared_list(declared.content)))
    else
      local header = headers:first("content-type")
      local actual = header and media.parse(header)
      local entry = media.match_declared(declared.content, actual, false)
      local encoding = headers:first("content-encoding")
      if not entry then
        add(errors, "response", "response.header.Content-Type", "unsupported-media-type",
          format("%s is not one of %s", header or "(none)", media.declared_list(declared.content)))
      elseif entry.schema_key and not (encoding and encoding ~= "" and lower(encoding) ~= "identity") then
        local effective = actual or entry.media
        local instance
        if effective and media.is_json(effective) then
          local v, err = decode_json(body)
          if v == nil then
            add(errors, "response", "response.body", "malformed-json", tostring(err))
          end
          instance = v
        elseif effective and effective.type == "text" and not media.is_xml(effective) then
          instance = body
        elseif effective and media.is_form(effective) then
          instance = params.decode_form(self.root, body, entry.schema)
        end
        if instance ~= nil then
          self:check_value(instance, entry.schema_key, "response", "response.body", errors)
        end
      end
    end
  end
  for _, h in ipairs(declared.headers) do
    local location = h.location
    local first = headers:first(h.name)
    if not first then
      if h.required then
        add(errors, "response", location, "required", "is required")
      end
    elseif h.schema_key then
      self:check_value(params.typed(self.root, first, h.schema), h.schema_key, "response", location, errors)
    end
  end
  give_lookup(headers)
  if share and #errors == 0 and #warnings == 0 then
    idle_errors, idle_warnings = errors, warnings
    -- by the declared response's key on the operation: operations share the entries of the
    -- responses they refer to
    local by_key = op.accepted_responses
    if not by_key then
      by_key = {}
      op.accepted_responses = by_key
    end
    local key = declared.key
    local accepted = by_key[key]
    if not accepted or accepted.errors[1] ~= nil or accepted.warnings[1] ~= nil then
      accepted = accepted_response(op, key)
      by_key[key] = accepted
    end
    return true, accepted
  end
  return #errors == 0, { errors = errors, warnings = warnings, operation = op, response = declared.key }
end

return M
