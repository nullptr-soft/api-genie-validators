-- apigenie.openapi.native: the C validator (packages/c, ADR-294) through LuaJIT's FFI, with the API
-- of apigenie.openapi.
--
--   local openapi = require("apigenie.openapi.native")
--   local doc, version = assert(openapi.load(spec_text))
--   local spec = assert(openapi.compile_spec(doc, version))
--   local ok, result = spec:validate_request({ method = "GET", path = "/v1/pets", query = "limit=3" })
--   local ok, checked = spec:validate_response(result, { status = 200, headers = ..., body = ... })
--
-- Documents are loaded by the Lua library's loader (JSON or YAML), then handed to the C library as
-- JSON. Requests, responses and results are the Lua library's tables, and the verdicts, error
-- codes, locations and messages are the same; the differences are listed in packages/c/README.md.
-- Each validation copies its result into Lua tables before it returns, so one C context per Lua
-- state serves every call: a call never yields inside the library.

local ffi = require("ffi")
local loader = require("apigenie.openapi.loader")
local value = require("apigenie.openapi.value")

local json_type, null = value.json_type, value.null
local char, format, find, gsub, sub, concat, sort =
  string.char, string.format, string.find, string.gsub, string.sub, table.concat, table.sort
local floor, huge = math.floor, math.huge

ffi.cdef([[
typedef struct apg_limits {
  size_t scratch_bytes; uint32_t max_json_depth; uint32_t max_ref_depth; uint32_t max_errors;
  uint32_t regex_match_limit; uint32_t regex_depth_limit; uint32_t regex_heap_limit_kib; size_t regex_jit_stack;
  uint32_t max_steps_per_value;
} apg_limits;
typedef struct apg_context apg_context;
void apg_limits_init(apg_limits* limits);
apg_context* apg_context_new(const apg_limits* limits);
void apg_context_free(apg_context* ctx);
typedef struct apg_error {
  const char* where; const char* location; const char* code; const char* message; const char* schema_path;
} apg_error;
typedef struct apg_result {
  int valid; int status; int operation; const char* response; const char* allowed;
  size_t error_count; const apg_error* errors; size_t warning_count; const apg_error* warnings;
} apg_result;
void apg_free(void* p);
typedef struct apg_spec_options {
  int formats; int reject_unknown_query; int strict_base_path; int all_errors; int strict; const char* base_path;
} apg_spec_options;
void apg_spec_options_init(apg_spec_options* options);
typedef struct apg_spec apg_spec;
apg_spec* apg_spec_compile(const char* json, size_t len, const apg_spec_options* options, char** error);
void apg_spec_free(apg_spec* spec);
const char* apg_spec_version(const apg_spec* spec);
const char* apg_spec_problems(const apg_spec* spec);
typedef struct apg_operation_info {
  const char* method; const char* path; const char* operation_id; int deprecated; const char* pointer;
  const char* const* request_headers; size_t request_header_count;
  const char* const* response_headers; size_t response_header_count;
} apg_operation_info;
size_t apg_spec_operation_count(const apg_spec* spec);
int apg_spec_operation(const apg_spec* spec, size_t index, apg_operation_info* out);
typedef struct apg_header { const char* name; size_t name_len; const char* value; size_t value_len; } apg_header;
typedef struct apg_request {
  const char* method; size_t method_len; const char* path; size_t path_len; const char* query; size_t query_len;
  int has_query; const apg_header* headers; size_t header_count; const char* body; size_t body_len; int has_body;
} apg_request;
int apg_validate_request(const apg_spec* spec, apg_context* ctx, const apg_request* request, apg_result* result);
typedef struct apg_response {
  int status; const apg_header* headers; size_t header_count; const char* body; size_t body_len;
} apg_response;
int apg_validate_response(const apg_spec* spec, apg_context* ctx, int operation, const char* method,
  size_t method_len, const char* path, size_t path_len, const apg_response* response, apg_result* result);
int apg_find_operation(const apg_spec* spec, apg_context* ctx, const char* method, size_t method_len,
  const char* path, size_t path_len, apg_result* result);
typedef struct apg_resource { const char* uri; const char* json; size_t len; } apg_resource;
typedef struct apg_schema_options {
  const char* dialect; const char* pointer; const char* base_uri; int formats; int usage; int all_errors;
  int schema_paths; const apg_resource* resources; size_t resource_count;
} apg_schema_options;
void apg_schema_options_init(apg_schema_options* options);
typedef struct apg_schema apg_schema;
apg_schema* apg_schema_compile(const char* json, size_t len, const apg_schema_options* options, char** error);
void apg_schema_free(apg_schema* schema);
int apg_schema_validate(const apg_schema* schema, apg_context* ctx, const char* json, size_t len, apg_result* result);
]])

-- The library is built by the rock as the module apigenie.openapi.native_c, found on package.cpath.
local lib
do
  local path = package.searchpath("apigenie.openapi.native_c", package.cpath)
  if not path then
    error("apigenie.openapi.native: the C library (apigenie.openapi.native_c) is not on package.cpath")
  end
  lib = ffi.load(path)
end

local M = {
  _VERSION = "0.1.0",
  null = null,
}

-- JSON ----------------------------------------------------------------------------------------

local ESCAPES = { ['"'] = '\\"', ["\\"] = "\\\\", ["\b"] = "\\b", ["\f"] = "\\f", ["\n"] = "\\n", ["\r"] = "\\r",
  ["\t"] = "\\t" }
for i = 0, 31 do
  local c = char(i)
  if not ESCAPES[c] then
    ESCAPES[c] = format("\\u%04x", i)
  end
end
ESCAPES[char(127)] = "\\u007f"

-- The encoder writes into `out`, `n` pieces so far: one buffer for the module, as a document is
-- encoded once, when a spec compiles.
local out, n = {}, 0

local function encode_string(s)
  out[n + 1] = '"'
  if find(s, '[%c"\\]') then
    out[n + 2] = (gsub(s, '[%c"\\]', ESCAPES))
  else
    out[n + 2] = s
  end
  out[n + 3] = '"'
  n = n + 3
end

local function encode_number(v)
  if v ~= v or v == huge or v == -huge then
    error("a number of the document can't be written as JSON: " .. tostring(v), 0)
  end
  n = n + 1
  if v == floor(v) and v < 1e15 and v > -1e15 then
    out[n] = format("%d", v)
  else
    out[n] = format("%.17g", v)
  end
end

-- Writes a value of the library's model as JSON, object members in key order.
local function encode(v, depth)
  if depth > 1000 then
    error("the document nests deeper than 1000 levels", 0)
  end
  local t = json_type(v)
  if t == "string" then
    encode_string(v)
  elseif t == "number" then
    encode_number(v)
  elseif t == "boolean" then
    n = n + 1
    out[n] = v and "true" or "false"
  elseif t == "null" then
    n = n + 1
    out[n] = "null"
  elseif t == "array" then
    n = n + 1
    out[n] = "["
    for i = 1, #v do
      if i > 1 then
        n = n + 1
        out[n] = ","
      end
      encode(v[i], depth + 1)
    end
    n = n + 1
    out[n] = "]"
  elseif t == "object" then
    local keys, count = {}, 0
    for k in pairs(v) do
      count = count + 1
      keys[count] = type(k) == "string" and k or tostring(k)
    end
    sort(keys)
    n = n + 1
    out[n] = "{"
    for i = 1, count do
      local k = keys[i]
      if i > 1 then
        n = n + 1
        out[n] = ","
      end
      encode_string(k)
      n = n + 1
      out[n] = ":"
      local member = v[k]
      if member == nil then
        member = v[tonumber(k)]
      end
      encode(member, depth + 1)
    end
    n = n + 1
    out[n] = "}"
  else
    error("a value of type " .. type(v) .. " can't be written as JSON", 0)
  end
end

-- The value as JSON text, or nil and a message.
function M.encode_json(v)
  n = 0
  local ok, err = pcall(encode, v, 0)
  local text = ok and concat(out, "", 1, n) or nil
  out, n = {}, 0
  if not ok then
    return nil, err
  end
  return text
end
local encode_json = M.encode_json

-- Contexts and results --------------------------------------------------------------------------

local ctx = ffi.gc(lib.apg_context_new(nil), lib.apg_context_free)
if ctx == nil then
  error("apigenie.openapi.native: out of memory")
end
local result = ffi.new("apg_result")
local errptr = ffi.new("char*[1]")

local function str(p)
  if p == nil then
    return nil
  end
  return ffi.string(p)
end

local function copy_errors(list, count)
  local out = {}
  for i = 0, tonumber(count) - 1 do
    local e = list[i]
    out[i + 1] = { where = str(e.where), location = str(e.location), code = str(e.code), message = str(e.message) }
  end
  return out
end

local function split_allowed(s)
  local list = {}
  if s then
    for m in s:gmatch("[^,%s]+") do
      list[#list + 1] = m
    end
  end
  return list
end

local function take_message()
  local p = errptr[0]
  if p == nil then
    return "out of memory"
  end
  local s = ffi.string(p)
  lib.apg_free(p)
  errptr[0] = nil
  return s
end

-- Headers ---------------------------------------------------------------------------------------

-- The headers of a message as a C array, from a table of name -> value or list of values, or from
-- a function name -> list asked for `names`. Strings made on the way are held until the call returns.
local header_room = 64
local header_array = ffi.new("apg_header[?]", header_room)

local function header_slot(n)
  if n > header_room then
    local bigger = ffi.new("apg_header[?]", n * 2)
    ffi.copy(bigger, header_array, ffi.sizeof("apg_header") * header_room)
    header_array, header_room = bigger, n * 2
  end
  return header_array[n - 1]
end

-- Strings a call's C structures point to stay referenced here until the call returns: every
-- header value (a function that lists headers may build fresh strings nothing else keeps) and a
-- query that wasn't a string.
local anchor, anchored = {}, 0

local function hold(s)
  anchored = anchored + 1
  anchor[anchored] = s
  return s
end

local function release()
  for i = 1, anchored do
    anchor[i] = nil
  end
  anchored = 0
end

local function put_header(n, name, v)
  local text = hold(type(v) == "string" and v or tostring(v))
  local h = header_slot(n)
  h.name, h.name_len, h.value, h.value_len = name, #name, text, #text
end

-- A table that only answers lookups by name (Kong's buffered response headers: pairs finds
-- nothing) is asked for `names`, as a function is.
local function fill_headers(headers, names)
  local n = 0
  if type(headers) == "table" then
    for name, v in pairs(headers) do
      if type(name) == "string" then
        if type(v) == "table" then
          for _, item in ipairs(v) do
            n = n + 1
            put_header(n, name, item)
          end
        else
          n = n + 1
          put_header(n, name, v)
        end
      end
    end
    if n > 0 or next(headers) ~= nil then
      return header_array, n
    end
  end
  if headers ~= nil and names then
    local is_function = type(headers) == "function"
    for _, name in ipairs(names) do
      local list
      if is_function then
        list = headers(name)
      else
        list = headers[name]
      end
      if type(list) == "table" then
        for _, v in ipairs(list) do
          n = n + 1
          put_header(n, name, v)
        end
      elseif list ~= nil then
        n = n + 1
        put_header(n, name, list)
      end
    end
  end
  return header_array, n
end

-- Specs -----------------------------------------------------------------------------------------

local Spec = {}
Spec.__index = Spec

M.load = loader.load

local FORMATS = { assert = 1, annotate = 2 }

-- Builds the operations of a loaded document and compiles every schema they use. `options` are
-- those of apigenie.openapi.compile_spec: formats, base_path, strict_base_path,
-- reject_unknown_query, all_errors, strict. `lazy`, `share_results` and `keep_document` are
-- accepted and change nothing; `custom_formats` is refused. Returns the spec, or nil and a
-- message naming every problem found.
function M.compile_spec(doc, version, options)
  options = options or {}
  if options.custom_formats then
    return nil, "custom_formats are not supported by the native engine"
  end
  local json, err = encode_json(doc)
  if not json then
    return nil, err
  end
  local o = ffi.new("apg_spec_options")
  lib.apg_spec_options_init(o)
  o.formats = FORMATS[options.formats] or 0
  o.reject_unknown_query = options.reject_unknown_query == true and 1 or 0
  o.strict_base_path = options.strict_base_path == true and 1 or 0
  o.all_errors = options.all_errors == true and 1 or 0
  o.strict = options.strict == false and 0 or 1
  local base_path = type(options.base_path) == "string" and options.base_path or nil
  o.base_path = base_path
  local ptr = lib.apg_spec_compile(json, #json, o, errptr)
  if ptr == nil then
    return nil, take_message()
  end
  ptr = ffi.gc(ptr, lib.apg_spec_free)
  local spec = setmetatable({ ptr = ptr, version = ffi.string(lib.apg_spec_version(ptr)), operations = {},
    problems = {} }, Spec)
  local problems = str(lib.apg_spec_problems(ptr))
  if problems then
    for line in (problems .. "\n"):gmatch("([^\n]*)\n") do
      spec.problems[#spec.problems + 1] = line
    end
  end
  local info = ffi.new("apg_operation_info")
  for i = 0, tonumber(lib.apg_spec_operation_count(ptr)) - 1 do
    lib.apg_spec_operation(ptr, i, info)
    local request_headers, response_headers = {}, {}
    for k = 0, tonumber(info.request_header_count) - 1 do
      request_headers[k + 1] = ffi.string(info.request_headers[k])
    end
    for k = 0, tonumber(info.response_header_count) - 1 do
      response_headers[k + 1] = ffi.string(info.response_headers[k])
    end
    spec.operations[i + 1] = { method = ffi.string(info.method), path = ffi.string(info.path),
      operation_id = str(info.operation_id), deprecated = info.deprecated ~= 0, pointer = ffi.string(info.pointer),
      index = i, request_headers = request_headers, response_headers = response_headers }
  end
  return spec
end

-- The operation of a method and a path: the operation, or nil, "not_found" or
-- "method_not_allowed", and the methods the path allows.
function Spec:find_operation(method, path)
  method = method or "GET"
  path = path or "/"
  local index = lib.apg_find_operation(self.ptr, ctx, method, #method, path, #path, result)
  if index >= 0 then
    return self.operations[index + 1]
  end
  if result.status == 405 then
    return nil, "method_not_allowed", split_allowed(str(result.allowed))
  end
  return nil, "not_found"
end

local request = ffi.new("apg_request")

-- Validates a request: { method, path, query, headers, body }, as apigenie.openapi's spec does.
function Spec:validate_request(req)
  local method = req.method or "GET"
  local path = req.path or "/"
  local headers, n = nil, 0
  if req.headers ~= nil then
    headers, n = fill_headers(req.headers, nil)
    if n == 0 and (type(req.headers) == "function" or next(req.headers) == nil) then
      -- a function, or a table that only answers lookups: the operation tells which headers to
      -- ask for
      local route_path = path
      if req.query == nil then
        local at = find(path, "?", 1, true)
        if at then
          route_path = sub(path, 1, at - 1)
        end
      end
      local op = self:find_operation(method, route_path)
      if op then
        headers, n = fill_headers(req.headers, op.request_headers)
      end
    end
  end
  request.method, request.method_len = method, #method
  request.path, request.path_len = path, #path
  local query = req.query
  if query ~= nil then
    if type(query) ~= "string" then
      query = hold(tostring(query))
    end
    request.query, request.query_len, request.has_query = query, #query, 1
  else
    request.query, request.query_len, request.has_query = nil, 0, 0
  end
  request.headers, request.header_count = headers, n
  local body = req.body
  if body ~= nil then
    request.body, request.body_len, request.has_body = body, #body, 1
  else
    request.body, request.body_len, request.has_body = nil, 0, 0
  end
  local ok = lib.apg_validate_request(self.ptr, ctx, request, result) ~= 0
  -- the strings stay referenced until here
  request.method, request.path, request.query, request.body, request.headers = nil, nil, nil, nil, nil
  release()
  local op = result.operation >= 0 and self.operations[result.operation + 1] or nil
  local out = { operation = op, errors = copy_errors(result.errors, result.error_count) }
  if not ok then
    out.status = result.status
    if result.status == 405 then
      out.allowed = split_allowed(str(result.allowed))
    end
  end
  return ok, out
end

local response = ffi.new("apg_response")

-- Validates an upstream response: `request` is the request (its method and path) or the result of
-- `validate_request` (its operation), or { operation = ..., method = ... }.
function Spec:validate_response(req, res)
  local op = req.operation
  local method = req.method or (op and op.method) or "GET"
  local path = req.path or "/"
  if not op then
    op = self:find_operation(method, path)
  end
  if not op then
    return true, { errors = {}, warnings = {} }
  end
  local headers, n = fill_headers(res.headers, op.response_headers)
  response.status = tonumber(res.status) or 200
  response.headers, response.header_count = headers, n
  local body = res.body or ""
  response.body, response.body_len = body, #body
  local ok = lib.apg_validate_response(self.ptr, ctx, op.index, method, #method, path, #path, response, result) ~= 0
  response.headers, response.body = nil, nil
  release()
  return ok, { operation = op, response = str(result.response), errors = copy_errors(result.errors, result.error_count),
    warnings = copy_errors(result.warnings, result.warning_count) }
end

-- Schemas ---------------------------------------------------------------------------------------

local Validator = {}
Validator.__index = Validator

local USAGES = { request = 1, response = 2 }

-- Compiles the schema at `pointer` of a loaded document, as apigenie.openapi.compile_schema does:
-- options formats, usage, all_errors, schema_paths. Returns a validator with `validate(value)`,
-- or nil and a message.
function M.compile_schema(doc, version, pointer, options)
  options = options or {}
  if options.custom_formats then
    return nil, "custom_formats are not supported by the native engine"
  end
  local json, err = encode_json(doc)
  if not json then
    return nil, err
  end
  local o = ffi.new("apg_schema_options")
  lib.apg_schema_options_init(o)
  local dialect = loader.dialect(doc, version)
  o.dialect = dialect
  o.pointer = pointer
  o.base_uri = options.base_uri
  o.formats = FORMATS[options.formats] or 0
  o.usage = USAGES[options.usage] or 0
  o.all_errors = options.all_errors and 1 or 0
  o.schema_paths = options.schema_paths == false and 0 or 1
  local ptr = lib.apg_schema_compile(json, #json, o, errptr)
  if ptr == nil then
    return nil, take_message()
  end
  return setmetatable({ ptr = ffi.gc(ptr, lib.apg_schema_free) }, Validator)
end

-- Validates a value of the library's model: true, or false and a list of errors
-- { instance_path, schema_path, keyword, message }.
function Validator:validate(instance)
  local json, err = encode_json(instance)
  if not json then
    error(err, 2)
  end
  if lib.apg_schema_validate(self.ptr, ctx, json, #json, result) ~= 0 then
    return true
  end
  local list = {}
  for i = 0, tonumber(result.error_count) - 1 do
    local e = result.errors[i]
    list[i + 1] = { instance_path = ffi.string(e.location), schema_path = str(e.schema_path),
      keyword = ffi.string(e.code), message = ffi.string(e.message) }
  end
  return false, list
end

return M
