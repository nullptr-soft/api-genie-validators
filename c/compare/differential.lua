-- Compares the C validator (apigenie.openapi.native) with the Lua library (apigenie.openapi), spec
-- by spec, request by request and response by response.
--
--   luajit packages/c/compare/differential.lua [--verbose] [--options all_errors,reject_unknown_query,...]
--     [--mutate N] <spec directories or files ...>
--
-- For every OpenAPI and Swagger document found under the given paths it compiles the document with
-- both, and compares the verdict and the message when one refuses it. For each operation it builds
-- the requests and responses of packages/lua/compare/cases.lua (a good request and its variants: a
-- missing required parameter, a wrong type, malformed JSON, an unknown media type, ...) and
-- compares the results whole: validity, status, operation, allowed methods, the declared response,
-- and every error and warning with its location, code and message. The message of malformed JSON
-- is compared by its code only: the two JSON parsers word their errors differently.
--
-- The Lua library checks an object's members in the order of its hash table, the C library in the
-- order of the JSON text, so where a value fails in several places the first failure each reports
-- can differ, and so can the order of all of them. So errors are compared as sorted lists, and
-- without all_errors an error of the C library that isn't the Lua library's must be one of those
-- the Lua library reports with all_errors.
--
-- Two differences are by design and not counted (README.md, "Differences"): JSON that RFC 8259
-- doesn't allow and lua-cjson takes (NaN, Infinity, hex and signed numbers, leading zeros, a
-- trailing '.') is malformed for the C library, and a NUL byte that a
-- message quotes is written "\0".
--
-- With --mutate N, each request is also sent N times changed at random (with a fixed seed): its
-- path, query, headers, Content-Type and body are cut, doubled, re-encoded, retyped and given odd
-- bytes, to reach the corners the variants don't.
--
-- Needs packages/lua next to it, and the native library on package.cpath (LUA_CPATH). Exits 1 when
-- the two disagree.

local here = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]*$") or "."
package.path = here .. "/../../lua/api-genie-openapi/src/?.lua;" .. here .. "/../../lua/compare/?.lua;" .. here
  .. "/../lua/?.lua;" .. package.path

local loader = require("apigenie.openapi.loader")
local value = require("apigenie.openapi.value")
local spec_mod = require("apigenie.openapi.spec")
local media = require("apigenie.openapi.media")
local native = require("apigenie.openapi.native")
local cases_mod = require("cases")

local json_type = value.json_type

local verbose = false
local mutations = 0
local options = {}
local paths = {}
do
  local i = 1
  while i <= #arg do
    if arg[i] == "--verbose" then
      verbose = true
    elseif arg[i] == "--mutate" then
      mutations = tonumber(arg[i + 1]) or 0
      i = i + 1
    elseif arg[i] == "--options" then
      for name in arg[i + 1]:gmatch("[^,]+") do
        options[name] = true
      end
      i = i + 1
    else
      paths[#paths + 1] = arg[i]
    end
    i = i + 1
  end
end

local function error_lines(list)
  local out = {}
  for i, e in ipairs(list or {}) do
    local message = e.code == "malformed-json" and "(message)" or e.message
    -- a NUL byte is "\0" in the C library's messages, which are C strings
    out[i] = ((e.where or "") .. " | " .. tostring(e.location) .. " | " .. tostring(e.code) .. " | "
      .. tostring(message)):gsub("%z", "\\0")
  end
  table.sort(out)
  return out
end

local function show_errors(list)
  return table.concat(error_lines(list), "\n      ")
end

local function summary(ok, r)
  local parts = {
    "valid=" .. tostring(ok),
    "status=" .. tostring(r.status),
    "operation=" .. tostring(r.operation and (r.operation.method .. " " .. r.operation.path) or nil),
    "allowed=" .. (r.allowed and table.concat(r.allowed, ",") or "nil"),
    "response=" .. tostring(r.response),
    "errors:\n      " .. show_errors(r.errors),
    "warnings:\n      " .. show_errors(r.warnings),
  }
  return table.concat(parts, "\n    ")
end

-- Strict JSON (RFC 8259, UTF-8), to tell the bodies only lua-cjson takes.
local strict_json
do
  local pos, text
  local function ws()
    pos = text:find("[^ \t\r\n]", pos) or #text + 1
  end
  local value
  local function str()
    pos = pos + 1
    while true do
      local c = text:sub(pos, pos)
      if c == "" or c:byte() < 32 then
        return false
      elseif c == '"' then
        pos = pos + 1
        return true
      elseif c == "\\" then
        local e = text:sub(pos + 1, pos + 1)
        if e == "u" then
          if not text:sub(pos + 2, pos + 5):match("^%x%x%x%x$") then
            return false
          end
          pos = pos + 6
        elseif e:match('^["\\/bfnrt]$') then
          pos = pos + 2
        else
          return false
        end
      else
        pos = pos + 1
      end
    end
  end
  value = function(depth)
    if depth > 1000 then
      return false
    end
    ws()
    local c = text:sub(pos, pos)
    if c == "{" then
      pos = pos + 1
      ws()
      if text:sub(pos, pos) == "}" then
        pos = pos + 1
        return true
      end
      while true do
        ws()
        if text:sub(pos, pos) ~= '"' or not str() then
          return false
        end
        ws()
        if text:sub(pos, pos) ~= ":" then
          return false
        end
        pos = pos + 1
        if not value(depth + 1) then
          return false
        end
        ws()
        c = text:sub(pos, pos)
        pos = pos + 1
        if c == "}" then
          return true
        elseif c ~= "," then
          return false
        end
      end
    elseif c == "[" then
      pos = pos + 1
      ws()
      if text:sub(pos, pos) == "]" then
        pos = pos + 1
        return true
      end
      while true do
        if not value(depth + 1) then
          return false
        end
        ws()
        c = text:sub(pos, pos)
        pos = pos + 1
        if c == "]" then
          return true
        elseif c ~= "," then
          return false
        end
      end
    elseif c == '"' then
      return str()
    end
    for _, lit in ipairs({ "true", "false", "null" }) do
      if text:sub(pos, pos + #lit - 1) == lit then
        pos = pos + #lit
        return true
      end
    end
    local num = text:match("^-?%d+%.?%d*[eE]?[-+]?%d*", pos)
    if not num or not num:match("^-?0[%.eE]") and num:match("^-?0%d") or num:match("%.$") or num:match("%.[eE]")
      or num:match("[eE][-+]?$") or num:match("^-?[%d]+[eE][-+]?$") then
      return false
    end
    local n = tonumber(num)
    if not n or n == math.huge or n == -math.huge then
      return false
    end
    pos = pos + #num
    return true
  end
  local function utf8_ok(s)
    local i, n = 1, #s
    while i <= n do
      local b = s:byte(i)
      local len = b < 0x80 and 1 or (b >= 0xC2 and b < 0xE0) and 2 or (b >= 0xE0 and b < 0xF0) and 3
        or (b >= 0xF0 and b < 0xF5) and 4 or nil
      if not len then
        return false
      end
      for k = i + 1, i + len - 1 do
        local c = s:byte(k)
        if not c or c < 0x80 or c > 0xBF then
          return false
        end
      end
      i = i + len
    end
    return true
  end
  strict_json = function(s)
    text, pos = s, 1
    if not utf8_ok(s) or s:find("\\u[dD][89abAB]", 1) then
      return false
    end
    local ok = value(0)
    ws()
    return ok and pos == #s + 1
  end
end

-- Whether the native result refuses a body as malformed JSON that only lua-cjson takes.
local function lax_json(nres, body)
  for _, e in ipairs(nres.errors) do
    if e.code == "malformed-json" then
      return body ~= nil and not strict_json(body)
    end
  end
  return false
end

local stats = { lax = 0, documents = 0, compiled = 0, compile_disagree = 0, requests = 0, responses = 0, disagree = 0 }
local shown = 0

local function report(key, a, b)
  stats.disagree = stats.disagree + 1
  if verbose or shown < 30 then
    shown = shown + 1
    print("DIFFERENT " .. key .. "\n  lua:\n    " .. a .. "\n  native:\n    " .. b)
  end
end

local function headers_table(list)
  local headers = {}
  for _, h in ipairs(list) do
    local key = h[1]:lower()
    headers[key] = headers[key] or {}
    table.insert(headers[key], h[2])
  end
  return headers
end

-- Whether the two results differ only in which of several failures they report first: the same
-- number of errors, each of the native one's among those the Lua library reports with all_errors.
local function one_of_all(lres, nres, all)
  if #lres.errors ~= #nres.errors or (lres.status ~= nres.status) or #(lres.warnings or {}) ~= #(nres.warnings or {})
    or not all or not all.errors then
    return false
  end
  local known = {}
  for _, line in ipairs(error_lines(all.errors)) do
    known[line] = true
  end
  for _, line in ipairs(error_lines(nres.errors)) do
    if not known[line] then
      return false
    end
  end
  return true
end

-- The operation of the all_errors spec that is `op` of the other.
local function lall_op(spec, op)
  for _, o in ipairs(spec.operations) do
    if o.pointer == op.pointer then
      return o
    end
  end
end

-- Mutations -------------------------------------------------------------------------------------

local random = math.random
math.randomseed(20261130)

local ODD = { "", "%", "%2", "%zz", "%2F", "%20", "+", "/", "//", ".", "..", "~", "{", "}", "[", "]", "[x]", "=", "&",
  ";", ",", "|", " ", "\t", "\0", "\255", "é", "-1", "0", "1.5", "1e3", "true", "null", "NaN", "9007199254740993",
  "\"", "'", "\\", "a", "abc", "{}", "[]", "?", "#" }

local function odd()
  return ODD[random(#ODD)]
end

local function mutate_text(s)
  s = s or ""
  local n = #s
  local kind = random(7)
  if kind == 1 or n == 0 then
    local at = random(0, n)
    return s:sub(1, at) .. odd() .. s:sub(at + 1)
  elseif kind == 2 then
    return s:sub(1, random(0, n))
  elseif kind == 3 then
    return s .. s
  elseif kind == 4 then
    local at = random(n)
    return s:sub(1, at - 1) .. string.char(random(0, 255)) .. s:sub(at + 1)
  elseif kind == 5 then
    return s:upper()
  elseif kind == 6 then
    return odd()
  end
  local at = random(n)
  return s:sub(1, at - 1) .. s:sub(at + 1)
end

local CONTENT_TYPES = { "application/json", "application/json; charset=utf-8", "APPLICATION/JSON",
  "application/x-www-form-urlencoded", "multipart/form-data; boundary=xyz", 'multipart/form-data; boundary="x\\yz"',
  "text/plain", "application/xml", "application/problem+json", "*/*", "application/*", "nonsense", "", "a/b/c",
  " application / json ; a = b " }

local function mutate_request(r)
  local m = { method = r.method, path = r.path, query = r.query, body = r.body, headers = {} }
  for k, v in pairs(r.headers) do
    local list = {}
    for i, x in ipairs(v) do
      list[i] = x
    end
    m.headers[k] = list
  end
  for _ = 1, random(3) do
    local what = random(8)
    if what == 1 then
      m.path = mutate_text(m.path)
    elseif what == 2 then
      m.query = mutate_text(m.query)
    elseif what == 3 then
      m.body = mutate_text(m.body)
    elseif what == 4 then
      m.headers["content-type"] = { CONTENT_TYPES[random(#CONTENT_TYPES)] }
    elseif what == 5 then
      local names = {}
      for k in pairs(m.headers) do
        names[#names + 1] = k
      end
      table.sort(names)
      if #names > 0 then
        local k = names[random(#names)]
        if random(2) == 1 then
          m.headers[k] = nil
        else
          table.insert(m.headers[k], mutate_text(m.headers[k][1]))
        end
      end
    elseif what == 6 then
      m.method = ({ "GET", "head", "Post", "PUT", "DELETE", "PATCH", "OPTIONS", "TRACE", "QUERY", "COPY" })[random(10)]
    elseif what == 7 then
      m.query = (m.query or "") .. "&" .. mutate_text(m.query)
    else
      m.headers.cookie = { mutate_text(m.headers.cookie and m.headers.cookie[1] or "session=1") }
    end
  end
  return m
end

local opts = { all_errors = options.all_errors, reject_unknown_query = options.reject_unknown_query,
  strict_base_path = options.strict_base_path, formats = options.annotate and "annotate" or nil }

for _, path in ipairs(paths) do
  for _, file in ipairs(cases_mod.spec_files(path)) do
    local f = io.open(file, "rb")
    local text = f and f:read("*a")
    if f then
      f:close()
    end
    if text and (text:find("openapi", 1, true) or text:find("swagger", 1, true)) then
      local doc, version = loader.load(text)
      if doc and json_type(doc.paths) == "object" then
        stats.documents = stats.documents + 1
        local lopts = { keep_document = true }
        for k, v in pairs(opts) do
          lopts[k] = v
        end
        local lspec, lerr = spec_mod.new(doc, version, lopts)
        local all_opts = {}
        for k, v in pairs(lopts) do
          all_opts[k] = v
        end
        all_opts.all_errors = true
        local lall = not opts.all_errors and spec_mod.new(doc, version, all_opts) or nil
        local nspec, nerr = native.compile_spec(doc, version, opts)
        if (lspec == nil) ~= (nspec == nil) or lerr ~= nerr then
          stats.compile_disagree = stats.compile_disagree + 1
          report(file .. " | compile", tostring(lspec ~= nil) .. " " .. tostring(lerr),
            tostring(nspec ~= nil) .. " " .. tostring(nerr))
        end
        if lspec and nspec then
          stats.compiled = stats.compiled + 1
          local base = lspec.base_paths[1] or ""
          for _, op in ipairs(lspec.operations) do
            local ok_v, list = pcall(cases_mod.variants, lspec, op, base)
            if ok_v then
              for _, v in ipairs(list) do
                local req = v[2]
                local r = { method = req.method, path = req.path, query = req.query, headers = headers_table(req.headers),
                  body = req.body }
                local lok, lres = lspec:validate_request(r)
                local nok, nres = nspec:validate_request(r)
                stats.requests = stats.requests + 1
                local a, b = summary(lok, lres), summary(nok, nres)
                if a ~= b and lall and one_of_all(lres, nres, lall:validate_request(r) and {} or
                  select(2, lall:validate_request(r))) then
                  b = a
                end
                if a ~= b then
                  report(file .. " | " .. op.method .. " " .. op.path .. " | " .. v[1], a, b)
                end
                for k = 1, mutations do
                  local m = mutate_request(r)
                  local mlok, mlres = lspec:validate_request(m)
                  local mnok, mnres = nspec:validate_request(m)
                  stats.requests = stats.requests + 1
                  local ma, mb = summary(mlok, mlres), summary(mnok, mnres)
                  if ma ~= mb and lax_json(mnres, m.body) then
                    stats.lax = stats.lax + 1
                    mb = ma
                  end
                  if ma ~= mb and lall then
                    local aok, ares = lall:validate_request(m)
                    if one_of_all(mlres, mnres, aok and {} or ares) then
                      mb = ma
                    end
                  end
                  if ma ~= mb then
                    report(file .. " | " .. op.method .. " " .. op.path .. " | " .. v[1] .. " | mutation " .. k
                      .. ": " .. string.format("%q %q %q", m.method, m.path, tostring(m.query)), ma, mb)
                  end
                end
              end
              local good = list[1] and list[1][2]
              local rok, rlist = pcall(cases_mod.response_variants, lspec, op)
              if good and rok then
                local nop = lall_op(nspec, op)
                for _, v in ipairs(rlist) do
                  local res = v[2]
                  local rr = { status = res.status, headers = headers_table(res.headers), body = res.body }
                  local lok, lres = lspec:validate_response({ operation = op, method = good.method }, rr)
                  local nok, nres = nspec:validate_response({ operation = nop, method = good.method,
                    path = good.path }, rr)
                  stats.responses = stats.responses + 1
                  local a, b = summary(lok, lres), summary(nok, nres)
                  if a ~= b and lall then
                    local _, all = lall:validate_response({ operation = lall_op(lall, op), method = good.method }, rr)
                    if one_of_all(lres, nres, all) then
                      b = a
                    end
                  end
                  if a ~= b then
                    report(file .. " | " .. op.method .. " " .. op.path .. " | response " .. v[1], a, b)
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

print(string.format("%d documents, %d compiled by both, %d compile disagreements; %d requests and %d responses "
  .. "compared, %d disagreements (%d bodies only lua-cjson reads)", stats.documents, stats.compiled,
  stats.compile_disagree, stats.requests, stats.responses, stats.disagree, stats.lax))
os.exit(stats.disagree == 0 and 0 or 1)
