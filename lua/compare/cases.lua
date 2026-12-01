-- Builds requests and responses for the operations of an OpenAPI or Swagger document from their
-- parameters and schemas: a good one and its variants (a missing required parameter, a wrong
-- type, malformed JSON, an unsupported media type, ...). requests.lua sends them to API Genie's
-- validating proxy; ../bench times validators on them.

local common = require("common")
local value = require("apigenie.openapi.value")
local params = require("apigenie.openapi.params")
local media = require("apigenie.openapi.media")

local cjson = common.cjson
cjson.encode_number_precision(16)
cjson.encode_invalid_numbers(false)
cjson.encode_escape_forward_slash(false)

local json_type, array, null, sorted_keys = value.json_type, value.array, value.null, value.sorted_keys

-- Samples ------------------------------------------------------------------------------------

local FORMATS = {
  date = "2024-01-02", ["date-time"] = "2024-01-02T03:04:05Z", time = "03:04:05Z", uuid = "123e4567-e89b-12d3-a456-426614174000",
  email = "someone@example.com", uri = "https://example.com/a", ["uri-reference"] = "/a", hostname = "example.com",
  ipv4 = "192.0.2.1", ipv6 = "2001:db8::1", byte = "aGVsbG8=", password = "secret", binary = "data",
}

local function sample(root, s, depth)
  depth = depth or 0
  s = params.resolve(root, s)
  if json_type(s) ~= "object" or depth > 6 then
    return "text"
  end
  if s.example ~= nil and s.example ~= null then
    return s.example
  end
  if json_type(s.examples) == "array" and s.examples[1] ~= nil then
    return s.examples[1]
  end
  if s.const ~= nil then
    return s.const
  end
  if json_type(s.enum) == "array" and s.enum[1] ~= nil then
    return s.enum[1]
  end
  if s.default ~= nil and s.default ~= null then
    return s.default
  end
  if json_type(s.allOf) == "array" and s.allOf[1] ~= nil then
    local merged = {}
    local any = false
    for _, member in ipairs(s.allOf) do
      local part = sample(root, member, depth + 1)
      if json_type(part) == "object" then
        any = true
        for k, v in pairs(part) do
          merged[k] = v
        end
      elseif not any and s.properties == nil then
        return part
      end
    end
    if json_type(s.properties) == "object" then
      for _, k in ipairs(sorted_keys(s.properties)) do
        merged[k] = sample(root, s.properties[k], depth + 1)
      end
    end
    return merged
  end
  for _, kw in ipairs({ "oneOf", "anyOf" }) do
    if json_type(s[kw]) == "array" and s[kw][1] ~= nil then
      return sample(root, s[kw][1], depth + 1)
    end
  end
  local t = s.type
  if json_type(t) == "array" then
    t = t[1] == "null" and t[2] or t[1]
  end
  if t == "object" or (t == nil and json_type(s.properties) == "object") then
    local obj = {}
    if json_type(s.properties) == "object" then
      for _, k in ipairs(sorted_keys(s.properties)) do
        local p = params.resolve(root, s.properties[k])
        if not (json_type(p) == "object" and p.readOnly == true) then
          obj[k] = sample(root, s.properties[k], depth + 1)
        end
      end
    end
    return obj
  elseif t == "array" then
    local items = s.items
    if json_type(items) == "array" then
      items = items[1]
    end
    return array({ sample(root, items, depth + 1) })
  elseif t == "integer" then
    local n = tonumber(s.minimum) or 1
    return math.ceil(n)
  elseif t == "number" then
    return tonumber(s.minimum) or 1.5
  elseif t == "boolean" then
    return true
  elseif t == "string" or t == "file" then
    local f = FORMATS[s.format]
    if f then
      return f
    end
    local min = tonumber(s.minLength) or 0
    return min > 4 and string.rep("x", min) or "text"
  end
  return "text"
end

local function text_of(v)
  local t = json_type(v)
  if t == "number" then
    if value.is_integer(v) then
      return string.format("%d", v)
    end
    return string.format("%.17g", v)
  elseif t == "boolean" then
    return tostring(v)
  elseif t == "null" then
    return "null"
  elseif t == "string" then
    return v
  end
  return cjson.encode(v)
end

local function encode(s)
  return (s:gsub("[^%w%-%._~]", function(c)
    return string.format("%%%02X", c:byte())
  end))
end

-- Requests ------------------------------------------------------------------------------------

-- A request for the operation built from its parameters and body.
local function build_request(spec, op, base)
  local root = spec.root
  local path = op.path
  local query, headers = {}, {}
  local cookies = {}
  for _, p in ipairs(op.parameters) do
    local v = sample(root, p.schema)
    local shape = params.shape(root, p.schema)
    if p.content then
      v = cjson.encode(v)
      shape = "primitive"
    end
    local loc = p["in"]
    if loc == "path" then
      local text
      if shape == "array" and json_type(v) == "array" then
        local parts = {}
        for i, item in ipairs(v) do
          parts[i] = encode(text_of(item))
        end
        text = table.concat(parts, ",")
      elseif shape == "object" and json_type(v) == "object" then
        local parts = {}
        for _, k in ipairs(sorted_keys(v)) do
          parts[#parts + 1] = encode(k) .. (p.explode and "=" or ",") .. encode(text_of(v[k]))
        end
        text = table.concat(parts, ",")
      else
        text = encode(text_of(v))
      end
      if p.style == "label" then
        text = "." .. text
      elseif p.style == "matrix" then
        text = ";" .. p.name .. "=" .. text
      end
      path = path:gsub("{" .. p.name:gsub("%p", "%%%0") .. "}", (text:gsub("%%", "%%%%")))
    elseif loc == "query" and p.required then
      if p.style == "deepObject" and json_type(v) == "object" then
        for _, k in ipairs(sorted_keys(v)) do
          query[#query + 1] = encode(p.name) .. "[" .. encode(k) .. "]=" .. encode(text_of(v[k]))
        end
      elseif shape == "array" and json_type(v) == "array" then
        if p.explode and p.style == "form" then
          for _, item in ipairs(v) do
            query[#query + 1] = encode(p.name) .. "=" .. encode(text_of(item))
          end
        else
          local sep = p.style == "spaceDelimited" and "%20" or (p.style == "pipeDelimited" and "%7C" or ",")
          local parts = {}
          for i, item in ipairs(v) do
            parts[i] = encode(text_of(item))
          end
          query[#query + 1] = encode(p.name) .. "=" .. table.concat(parts, sep)
        end
      elseif shape == "object" and json_type(v) == "object" and p.explode then
        for _, k in ipairs(sorted_keys(v)) do
          query[#query + 1] = encode(k) .. "=" .. encode(text_of(v[k]))
        end
      else
        query[#query + 1] = encode(p.name) .. "=" .. encode(text_of(v))
      end
    elseif loc == "header" and p.required then
      local text = text_of(v)
      if json_type(v) == "array" then
        local parts = {}
        for i, item in ipairs(v) do
          parts[i] = text_of(item)
        end
        text = table.concat(parts, ",")
      end
      headers[#headers + 1] = { p.name, text }
    elseif loc == "cookie" and p.required then
      cookies[#cookies + 1] = p.name .. "=" .. encode(text_of(v))
    end
  end
  if #cookies > 0 then
    headers[#headers + 1] = { "Cookie", table.concat(cookies, "; ") }
  end
  local req = { method = op.method, path = base .. path, query = table.concat(query, "&"), headers = headers }
  if op.body and op.body.content[1] then
    local entry
    for _, e in ipairs(op.body.content) do
      if e.media and media.is_json(e.media) then
        entry = e
        break
      end
    end
    for _, e in ipairs(op.body.content) do
      if not entry and e.media and media.is_form(e.media) then
        entry = e
      end
    end
    entry = entry or op.body.content[1]
    local key = entry.key
    if key:find("*", 1, true) then
      key = "application/json"
    end
    local v = sample(root, entry.schema)
    local m = media.parse(key)
    if m and media.is_form(m) and json_type(v) == "object" then
      local parts = {}
      for _, k in ipairs(sorted_keys(v)) do
        parts[#parts + 1] = encode(k) .. "=" .. encode(text_of(v[k]))
      end
      req.body = table.concat(parts, "&")
    elseif m and m.type == "multipart" then
      local parts = {}
      if json_type(v) == "object" then
        for _, k in ipairs(sorted_keys(v)) do
          parts[#parts + 1] = "--b0undary\r\nContent-Disposition: form-data; name=\"" .. k .. "\"\r\n\r\n" .. text_of(v[k]) .. "\r\n"
        end
      end
      req.body = table.concat(parts) .. "--b0undary--\r\n"
      key = key .. "; boundary=b0undary"
    elseif m and media.is_json(m) then
      req.body = cjson.encode(v)
    else
      req.body = text_of(v)
    end
    req.headers[#req.headers + 1] = { "Content-Type", key }
    req.body_value = v
    req.body_media = m
  end
  return req
end

local function copy_request(r)
  local c = { method = r.method, path = r.path, query = r.query, body = r.body, headers = {}, body_media = r.body_media,
    body_value = r.body_value }
  for i, h in ipairs(r.headers) do
    c.headers[i] = { h[1], h[2] }
  end
  return c
end

local function variants(spec, op, base)
  local good = build_request(spec, op, base)
  local list = { { "good", good } }
  local function add(name, r)
    list[#list + 1] = { name, r }
  end
  -- a missing required query or header parameter
  for _, p in ipairs(op.parameters) do
    if p.required and (p["in"] == "query" or p["in"] == "header") then
      local r = copy_request(good)
      if p["in"] == "query" then
        local kept = {}
        for item in (r.query .. "&"):gmatch("([^&]*)&") do
          local name = params.decode(item:match("^([^=]*)") or "", true)
          if item ~= "" and name ~= p.name and not name:find("^" .. p.name:gsub("%p", "%%%0") .. "%[") then
            kept[#kept + 1] = item
          end
        end
        r.query = table.concat(kept, "&")
      else
        local kept = {}
        for _, h in ipairs(r.headers) do
          if h[1] ~= p.name then
            kept[#kept + 1] = h
          end
        end
        r.headers = kept
      end
      add("without " .. p["in"] .. " " .. p.name, r)
      break
    end
  end
  -- a typed parameter with text that isn't of its type
  for _, p in ipairs(op.parameters) do
    if params.shape(spec.root, p.schema) == "primitive" and (params.has_type(spec.root, p.schema, "integer")
      or params.has_type(spec.root, p.schema, "number") or params.has_type(spec.root, p.schema, "boolean")) then
      local r = build_request(spec, op, base)
      if p["in"] == "path" then
        r.path = base .. op.path:gsub("{" .. p.name:gsub("%p", "%%%0") .. "}", "abc")
        for _, q in ipairs(op.parameters) do
          if q["in"] == "path" and q ~= p then
            r.path = r.path:gsub("{" .. q.name:gsub("%p", "%%%0") .. "}", "1")
          end
        end
      elseif p["in"] == "query" then
        r.query = (r.query ~= "" and r.query .. "&" or "") .. p.name .. "=abc"
      elseif p["in"] == "header" then
        r.headers[#r.headers + 1] = { p.name, "abc" }
      else
        goto continue
      end
      add("wrong type " .. p["in"] .. " " .. p.name, r)
      break
    end
    ::continue::
  end
  add("unknown query parameter", (function()
    local r = copy_request(good)
    r.query = (r.query ~= "" and r.query .. "&" or "") .. "zz_unknown=1"
    return r
  end)())
  add("trailing slash", (function()
    local r = copy_request(good)
    r.path = r.path .. "/"
    return r
  end)())
  add("unknown path", (function()
    local r = copy_request(good)
    r.path = r.path .. "/zz-unknown/zz"
    return r
  end)())
  for _, m in ipairs({ "PATCH", "DELETE", "PUT", "POST", "GET" }) do
    local found = spec:find_operation(m, op.path:gsub("{[^}]*}", "1"))
    if found == nil then
      local r = copy_request(good)
      r.method = m
      add("method " .. m, r)
      break
    end
  end
  if good.body then
    local v, m = good.body_value, good.body_media
    if m and media.is_json(m) then
      add("malformed JSON", (function()
        local r = copy_request(good)
        r.body = "{"
        return r
      end)())
      if json_type(v) == "object" then
        local keys = sorted_keys(v)
        if keys[1] then
          local wrong = {}
          for k, x in pairs(v) do
            wrong[k] = x
          end
          wrong[keys[1]] = type(v[keys[1]]) == "string" and 42 or "42"
          local r = copy_request(good)
          r.body = cjson.encode(wrong)
          add("body property of the wrong type", r)
          local nulled = {}
          for k, x in pairs(v) do
            nulled[k] = x
          end
          nulled[keys[#keys]] = null
          r = copy_request(good)
          r.body = cjson.encode(nulled)
          add("body property null", r)
        end
      end
      local s = params.resolve(spec.root, op.body.content[1].schema)
      if json_type(s) == "object" and json_type(s.required) == "array" and s.required[1] and json_type(v) == "object" then
        local without = {}
        for k, x in pairs(v) do
          without[k] = x
        end
        without[s.required[1]] = nil
        local r = copy_request(good)
        r.body = cjson.encode(without)
        add("body without a required property", r)
      end
      local r = copy_request(good)
      r.body = "[]"
      add("body an array", r)
    end
    add("unsupported media type", (function()
      local r = copy_request(good)
      for _, h in ipairs(r.headers) do
        if h[1] == "Content-Type" then
          h[2] = "application/x-zz-unknown"
        end
      end
      return r
    end)())
    add("no body", (function()
      local r = copy_request(good)
      r.body = ""
      return r
    end)())
  end
  return list
end

-- Responses ------------------------------------------------------------------------------------

local function status_of(spec_response, op)
  if spec_response.status then
    return spec_response.status
  elseif spec_response.range then
    return spec_response.range * 100 + 99
  end
  -- default: a status no other response of the operation declares
  for _, candidate in ipairs({ 418, 499, 599 }) do
    local taken = false
    for _, r in ipairs(op.responses) do
      taken = taken or r.status == candidate or r.range == math.floor(candidate / 100)
    end
    if not taken then
      return candidate
    end
  end
  return 418
end

local function build_response(spec, op, r)
  local res = { status = status_of(r, op), headers = {}, body = "" }
  for _, h in ipairs(r.headers) do
    if h.required then
      local v = sample(spec.root, h.schema)
      res.headers[#res.headers + 1] = { h.name, json_type(v) == "array" and text_of(v[1]) or text_of(v) }
    end
  end
  local entry
  for _, e in ipairs(r.content) do
    if not entry and e.media and media.is_json(e.media) then
      entry = e
    end
  end
  entry = entry or r.content[1]
  if entry then
    local key = entry.key:find("*", 1, true) and "application/json" or entry.key
    local m = media.parse(key)
    local v = sample(spec.root, entry.schema)
    res.media = m
    res.value = v
    if m and media.is_json(m) then
      res.body = cjson.encode(v)
    else
      res.body = text_of(v)
    end
    res.headers[#res.headers + 1] = { "Content-Type", key }
  end
  return res
end

local function copy_response(r)
  local c = { status = r.status, body = r.body, headers = {}, media = r.media, value = r.value }
  for i, h in ipairs(r.headers) do
    c.headers[i] = { h[1], h[2] }
  end
  return c
end

local function response_variants(spec, op)
  local list = {}
  for n, r in ipairs(op.responses) do
    if n > 3 then
      break
    end
    local good = build_response(spec, op, r)
    local label = "response " .. r.key
    list[#list + 1] = { label, good }
    if good.media and media.is_json(good.media) then
      local c = copy_response(good)
      c.body = "{"
      list[#list + 1] = { label .. " malformed JSON", c }
      if json_type(good.value) == "object" then
        local keys = sorted_keys(good.value)
        if keys[1] then
          local wrong = {}
          for k, x in pairs(good.value) do
            wrong[k] = x
          end
          wrong[keys[1]] = type(good.value[keys[1]]) == "string" and 42 or "42"
          c = copy_response(good)
          c.body = cjson.encode(wrong)
          list[#list + 1] = { label .. " property of the wrong type", c }
        end
      end
      c = copy_response(good)
      c.body = "[]"
      list[#list + 1] = { label .. " body an array", c }
    end
    if good.media then
      local c = copy_response(good)
      for _, h in ipairs(c.headers) do
        if h[1] == "Content-Type" then
          h[2] = "application/x-zz-unknown"
        end
      end
      list[#list + 1] = { label .. " unsupported media type", c }
      c = copy_response(good)
      c.body = ""
      list[#list + 1] = { label .. " no body", c }
    else
      local c = copy_response(good)
      c.body = "unexpected"
      list[#list + 1] = { label .. " unexpected body", c }
    end
    for _, h in ipairs(r.headers) do
      if h.required then
        local c = copy_response(good)
        local kept = {}
        for _, x in ipairs(c.headers) do
          if x[1] ~= h.name then
            kept[#kept + 1] = x
          end
        end
        c.headers = kept
        list[#list + 1] = { label .. " without header " .. h.name, c }
        break
      end
    end
    for _, h in ipairs(r.headers) do
      if params.has_type(spec.root, h.schema, "integer") then
        local c = copy_response(good)
        c.headers[#c.headers + 1] = { h.name, "abc" }
        list[#list + 1] = { label .. " header of the wrong type " .. h.name, c }
        break
      end
    end
  end
  for _, status in ipairs({ 299, 498 }) do
    if not (function()
      for _, r in ipairs(op.responses) do
        if r.status == status or r.range == math.floor(status / 100) or r.key == "default" then
          return true
        end
      end
    end)() then
      list[#list + 1] = { "undeclared status " .. status, { status = status, headers = {}, body = "" } }
    end
  end
  return list
end

-- Documents -------------------------------------------------------------------------------------

-- The YAML and JSON files under `path`, sorted.
local function spec_files(path)
  local files = {}
  local p = io.popen('find "' .. path .. '" -type f \\( -name "*.yaml" -o -name "*.yml" -o -name "*.json" \\) 2>/dev/null | sort')
  for f in p:lines() do
    files[#files + 1] = f
  end
  p:close()
  return files
end

return {
  variants = variants,
  response_variants = response_variants,
  spec_files = spec_files,
}
