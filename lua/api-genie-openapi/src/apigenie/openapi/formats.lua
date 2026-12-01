-- The formats `format` checks when it asserts: JSON Schema's and OpenAPI's. Each checker takes the
-- instance and returns whether it conforms; a format applies only to the JSON type it names, and
-- other instances pass. Unknown formats pass.

local regex = require("apigenie.openapi.regex")
local value = require("apigenie.openapi.value")

local match, sub, find, tonumber, lower = string.match, string.sub, string.find, tonumber, string.lower
local byte = string.byte
local is_integer = value.is_integer

local M = {}

local function leap(y)
  return (y % 4 == 0 and y % 100 ~= 0) or y % 400 == 0
end

local DAYS = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }

-- The two digits at i as a number, or nil
local function two_digits(s, i)
  local a, b = byte(s, i, i + 1)
  if not b or a < 48 or a > 57 or b < 48 or b > 57 then
    return nil
  end
  return (a - 48) * 10 + b - 48
end

-- Whether s holds an RFC 3339 full-date at i (YYYY-MM-DD), read by bytes: LuaJIT compiles that,
-- and not a pattern match with captures.
local function date_at(s, i)
  local hi, lo, m, d = two_digits(s, i), two_digits(s, i + 2), two_digits(s, i + 5), two_digits(s, i + 8)
  if not (hi and lo and m and d) or byte(s, i + 4) ~= 45 or byte(s, i + 7) ~= 45 then
    return false
  end
  if m < 1 or m > 12 or d < 1 then
    return false
  end
  local max = DAYS[m]
  if m == 2 and leap(hi * 100 + lo) then
    max = 29
  end
  return d <= max
end

local function date(s)
  return #s == 10 and date_at(s, 1)
end

-- RFC 3339 full-time from i to the end of s; a leap second must fall at 23:59:60 UTC.
local function time_at(s, i)
  local n = #s
  local h, mi, sec = two_digits(s, i), two_digits(s, i + 3), two_digits(s, i + 6)
  if not (h and mi and sec) or byte(s, i + 2) ~= 58 or byte(s, i + 5) ~= 58 then
    return false
  end
  local j = i + 8
  -- a fraction: a dot and at least one digit
  if byte(s, j) == 46 then
    local k = j + 1
    local b = byte(s, k)
    while b and b >= 48 and b <= 57 do
      k = k + 1
      b = byte(s, k)
    end
    if k == j + 1 then
      return false
    end
    j = k
  end
  local oh, om = 0, 0
  local b = byte(s, j)
  if b == 90 or b == 122 then
    if j ~= n then
      return false
    end
  elseif (b == 43 or b == 45) and n == j + 5 and byte(s, j + 3) == 58 then
    local a, c = two_digits(s, j + 1), two_digits(s, j + 4)
    if not (a and c) or a > 23 or c > 59 then
      return false
    end
    if b == 43 then
      oh, om = -a, -c
    else
      oh, om = a, c
    end
  else
    return false
  end
  if h > 23 or mi > 59 or sec > 60 then
    return false
  end
  if sec == 60 then
    local minutes = (h * 60 + mi + oh * 60 + om) % 1440
    return minutes == 23 * 60 + 59
  end
  return true
end

local function time(s)
  return time_at(s, 1)
end

local function date_time(s)
  local t = byte(s, 11)
  return (t == 84 or t == 116) and date_at(s, 1) and time_at(s, 12)
end

-- RFC 3339, appendix A: "P" then a week, or date components in the order Y M D with none skipped
-- in between, then optionally "T" and time components H M S, likewise.
local DATE_UNITS = { Y = 1, M = 2, D = 3 }
local TIME_UNITS = { H = 1, M = 2, S = 3 }

local function components(part, units)
  if part == "" then
    return 0
  end
  local last, count, pos = 0, 0, 1
  while pos <= #part do
    local digits, unit, nextpos = match(part, "^(%d+)(%a)()", pos)
    local rank = unit and units[unit]
    if not digits or not rank then
      return nil
    end
    if count > 0 and rank ~= last + 1 then
      return nil
    end
    last, count, pos = rank, count + 1, nextpos
  end
  return count
end

local function duration(s)
  local body = match(s, "^P(.+)$")
  if not body then
    return false
  end
  if match(body, "^%d+W$") then
    return true
  end
  local dpart, tpart = match(body, "^([^T]*)T(.*)$")
  if not dpart then
    dpart = body
  end
  local dcount = components(dpart, DATE_UNITS)
  if not dcount then
    return false
  end
  if tpart then
    local tcount = components(tpart, TIME_UNITS)
    return tcount ~= nil and tcount > 0
  end
  return dcount > 0
end

-- One part of a dotted IPv4 address, from i to j: at most three digits, no leading zero, 255 at most
local function ipv4_part(s, i, j)
  local n = j - i + 1
  if n < 1 or n > 3 or (n > 1 and byte(s, i) == 48) then
    return false
  end
  local v = 0
  for k = i, j do
    local b = byte(s, k)
    if b < 48 or b > 57 then
      return false
    end
    v = v * 10 + b - 48
  end
  return v <= 255
end

-- A dotted IPv4 address from i to j, read by bytes
local function ipv4_at(s, i, j)
  local start = i
  for part = 1, 4 do
    local dot = part < 4 and find(s, ".", start, true) or j + 1
    if not dot or dot > j + 1 or (part < 4 and dot > j) then
      return false
    end
    if not ipv4_part(s, start, dot - 1) then
      return false
    end
    start = dot + 1
  end
  return true
end

local function ipv4(s)
  return ipv4_at(s, 1, #s)
end

-- The 16-bit groups of the colon-separated part of an IPv6 address from i to j (0 for none), the
-- last piece an IPv4 address, two groups, where `last_part` allows it; nil when it isn't valid.
local function ipv6_groups(s, i, j, last_part)
  if i > j then
    return 0
  end
  local groups = 0
  while true do
    local colon = find(s, ":", i, true)
    local e = (colon and colon <= j) and colon - 1 or j
    local dot = find(s, ".", i, true)
    if dot and dot <= e then
      -- a dotted piece: only the last one of the last part
      if not (last_part and e == j and ipv4_at(s, i, j)) then
        return nil
      end
      return groups + 2
    end
    local n = e - i + 1
    if n < 1 or n > 4 then
      return nil
    end
    groups = groups + 1
    if e == j then
      return groups
    end
    i = e + 2
    if i > j then
      -- the part ends with a colon
      return nil
    end
  end
end

local function ipv6(s)
  if find(s, "[^%x:%.]") then
    return false
  end
  local n = #s
  local dc = find(s, "::", 1, true)
  if dc then
    if find(s, "::", dc + 1, true) then
      return false
    end
    local head, tail = ipv6_groups(s, 1, dc - 1, false), ipv6_groups(s, dc + 2, n, true)
    return head ~= nil and tail ~= nil and head + tail <= 7
  end
  return ipv6_groups(s, 1, n, true) == 8
end

-- The bytes of a hostname's labels: ASCII letters, digits and "-"
local LABEL = {}
for b = 0, 255 do
  local c = string.char(b)
  LABEL[b] = c == "-" or find(c, "^%w$") ~= nil
end

local function hostname(s)
  local n = #s
  if n == 0 or n > 253 then
    return false
  end
  local start = 1
  for i = 1, n + 1 do
    local b = byte(s, i)
    if i > n or b == 46 then
      -- a label from start to i - 1: 1 to 63 bytes, not starting or ending with "-"
      local len = i - start
      if len == 0 or len > 63 or byte(s, start) == 45 or byte(s, i - 1) == 45 then
        return false
      end
      start = i + 1
    elseif not LABEL[b] then
      return false
    end
  end
  return true
end

local function email(s)
  local at = s:match("^.*()@")
  if not at then
    return false
  end
  local localpart, domain = sub(s, 1, at - 1), sub(s, at + 1)
  if localpart == "" or #localpart > 64 then
    return false
  end
  if match(localpart, '^".*"$') then
    -- a quoted string of printable ASCII, where a backslash quotes the next character
    local inner = sub(localpart, 2, -2)
    local i = 1
    while i <= #inner do
      local b = inner:byte(i)
      if b < 0x20 or b > 0x7E or b == 0x22 then
        return false
      end
      if b == 0x5C then
        local q = inner:byte(i + 1)
        if not q or q < 0x20 or q > 0x7E then
          return false
        end
        i = i + 1
      end
      i = i + 1
    end
  else
    if not match(localpart, "^[%w!#%$%%&'%*%+/=%?%^_`{|}~%-%.]+$") or sub(localpart, 1, 1) == "."
      or sub(localpart, -1) == "." or find(localpart, "..", 1, true) then
      return false
    end
  end
  local literal = match(domain, "^%[(.*)%]$")
  if literal then
    local tag, v6 = match(literal, "^(%a%a%a%d):(.*)$")
    if tag and lower(tag) == "ipv6" then
      return ipv6(v6)
    end
    return ipv4(literal)
  end
  return hostname(domain)
end

-- RFC 3986's grammar, checked part by part.
local UNRESERVED_SUB = "%w%-%._~!%$&'%(%)%*%+,;="

-- Whether `s` holds only the characters of the class `extra` adds to unreserved and sub-delims,
-- and well-formed percent-encodings.
-- The bytes each set of characters allows, built once by the pattern they stand for. A scan of
-- bytes is compiled by LuaJIT and allocates nothing, unlike gsub and a pattern built per call.
local allowed_by_extra = {}
local HEX = {}
for b = 0, 255 do
  HEX[b] = string.char(b):match("^%x$") ~= nil
end

local function allowed_bytes(extra)
  local t = allowed_by_extra[extra]
  if not t then
    t = {}
    local class = "^[" .. UNRESERVED_SUB .. extra .. "]$"
    for b = 0, 255 do
      t[b] = b ~= 37 and string.char(b):match(class) ~= nil
    end
    allowed_by_extra[extra] = t
  end
  return t
end

-- Whether `s` holds only the unreserved and sub-delims characters, `extra` and %XX escapes.
local function chars(s, extra)
  local t = allowed_bytes(extra or "")
  local i, n = 1, #s
  while i <= n do
    local b = byte(s, i)
    if b == 37 then
      if not (HEX[byte(s, i + 1) or 0] and HEX[byte(s, i + 2) or 0]) then
        return false
      end
      i = i + 3
    elseif t[b] then
      i = i + 1
    else
      return false
    end
  end
  return true
end

local function authority_ok(a)
  local userinfo, hostport = match(a, "^(.*)@(.*)$")
  if userinfo then
    if find(userinfo, "@", 1, true) or not chars(userinfo, ":") then
      return false
    end
  else
    hostport = a
  end
  local host, port
  if sub(hostport, 1, 1) == "[" then
    local literal, rest = match(hostport, "^%[(.-)%](.*)$")
    if not literal then
      return false
    end
    if not (ipv6(literal) or match(literal, "^[vV]%x+%.[" .. UNRESERVED_SUB .. ":]+$")) then
      return false
    end
    host, port = nil, rest
    if port ~= "" then
      port = match(port, "^:(.*)$")
      if not port then
        return false
      end
    end
  else
    host, port = match(hostport, "^([^:]*):(.*)$")
    if not host then
      host, port = hostport, ""
    end
    if not chars(host) then
      return false
    end
  end
  return match(port, "^%d*$") ~= nil
end

local function path_query_fragment_ok(rest)
  local path, query, fragment = rest, nil, nil
  local hash = find(path, "#", 1, true)
  if hash then
    fragment, path = sub(path, hash + 1), sub(path, 1, hash - 1)
  end
  local q = find(path, "?", 1, true)
  if q then
    query, path = sub(path, q + 1), sub(path, 1, q - 1)
  end
  if not chars(path, ":@/") then
    return false, path
  end
  if query and not chars(query, ":@/%?") then
    return false
  end
  if fragment and not chars(fragment, ":@/%?") then
    return false
  end
  return true, path
end

local function hier_ok(rest, relative)
  local authority, after = match(rest, "^//([^/%?#]*)(.*)$")
  if authority then
    if not authority_ok(authority) then
      return false
    end
    local ok, path = path_query_fragment_ok(after)
    return ok and (path == "" or sub(path, 1, 1) == "/")
  end
  local ok, path = path_query_fragment_ok(rest)
  if not ok then
    return false
  end
  -- a relative path's first segment can't hold a colon: it would read as a scheme
  if relative and sub(path, 1, 1) ~= "/" and find(match(path, "^[^/]*"), ":", 1, true) then
    return false
  end
  return true
end

-- The common shape, `scheme://host[:port][/path][?query][#fragment]` with a plain host, checked in
-- one pass over the bytes and without a substring. Anything else (user information, an IP
-- literal, an escape in the host, no authority) answers false and goes through the grammar above,
-- so this never decides that a string is not a URI.
local HOST_BYTES, PATH_BYTES, QUERY_BYTES = allowed_bytes(""), allowed_bytes(":@/"), allowed_bytes(":@/%?")

local function plain_uri(s)
  local n = #s
  local b = byte(s, 1)
  if not b or not ((b >= 65 and b <= 90) or (b >= 97 and b <= 122)) then
    return false
  end
  local i = 2
  while true do
    b = byte(s, i)
    if b == 58 then
      break
    end
    if not b or not ((b >= 65 and b <= 90) or (b >= 97 and b <= 122) or (b >= 48 and b <= 57) or b == 43
        or b == 45 or b == 46) then
      return false
    end
    i = i + 1
  end
  if byte(s, i + 1) ~= 47 or byte(s, i + 2) ~= 47 then
    return false
  end
  i = i + 3
  -- host
  while i <= n do
    b = byte(s, i)
    if b == 58 or b == 47 or b == 63 or b == 35 then
      break
    end
    if not HOST_BYTES[b] then
      return false
    end
    i = i + 1
  end
  if i <= n and b == 58 then
    i = i + 1
    while i <= n do
      b = byte(s, i)
      if b == 47 or b == 63 or b == 35 then
        break
      end
      if b < 48 or b > 57 then
        return false
      end
      i = i + 1
    end
  end
  -- path, then query, then fragment
  local allowed, part = PATH_BYTES, 1
  while i <= n do
    b = byte(s, i)
    if b == 37 then
      if not (HEX[byte(s, i + 1) or 0] and HEX[byte(s, i + 2) or 0]) then
        return false
      end
      i = i + 3
    elseif b == 35 and part < 3 then
      allowed, part = QUERY_BYTES, 3
      i = i + 1
    elseif b == 63 and part == 1 then
      allowed, part = QUERY_BYTES, 2
      i = i + 1
    elseif allowed[b] then
      i = i + 1
    else
      return false
    end
  end
  return true
end

local function uri(s)
  if plain_uri(s) then
    return true
  end
  local rest = match(s, "^[%a][%w+.-]*:(.*)$")
  return rest ~= nil and hier_ok(rest, false)
end

local function uri_reference(s)
  if plain_uri(s) then
    return true
  end
  local rest = match(s, "^[%a][%w+.-]*:(.*)$")
  if rest then
    return hier_ok(rest, false)
  end
  return hier_ok(s, true)
end

local function uuid(s)
  return match(s, "^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$") ~= nil
end

local function json_pointer(s)
  if s ~= "" and sub(s, 1, 1) ~= "/" then
    return false
  end
  return not find(s, "~[^01]") and sub(s, -1) ~= "~"
end

local function relative_json_pointer(s)
  local n, rest = match(s, "^(%d+)(.*)$")
  if not n or (#n > 1 and sub(n, 1, 1) == "0") then
    return false
  end
  return rest == "#" or json_pointer(rest)
end

-- RFC 6570, level 4.
local function varspec_ok(v)
  local name, modifier = match(v, "^([^:%*]*)(.*)$")
  if name == "" or not chars(name, "") then
    return false
  end
  local plain = name:gsub("%%%x%x", "a")
  if not match(plain, "^[%w_]+[%w_%.]*$") or find(plain, "..", 1, true) or sub(plain, -1) == "." then
    return false
  end
  if modifier == "" or modifier == "*" then
    return true
  end
  local length = match(modifier, "^:([1-9]%d?%d?%d?)$")
  return length ~= nil
end

local function uri_template(s)
  local pos = 1
  while pos <= #s do
    local open = find(s, "{", pos, true)
    local literal = sub(s, pos, (open or #s + 1) - 1)
    if find(literal, "}", 1, true) or find(literal, "[%c \"<>\\%^`|]") then
      return false
    end
    local without = literal:gsub("%%%x%x", "")
    if find(without, "%", 1, true) then
      return false
    end
    if not open then
      return true
    end
    local close = find(s, "}", open + 1, true)
    if not close then
      return false
    end
    local expr = sub(s, open + 1, close - 1)
    local op = sub(expr, 1, 1)
    if op:match("^[%+#%./;%?&]$") then
      expr = sub(expr, 2)
    elseif op:match("^[=,!@|]$") then
      return false
    end
    if expr == "" then
      return false
    end
    for v in (expr .. ","):gmatch("([^,]*),") do
      if not varspec_ok(v) then
        return false
      end
    end
    pos = close + 1
  end
  return true
end

-- RFC 9110 HTTP-date: IMF-fixdate, rfc850-date or asctime-date, names case-sensitive, as
-- foundation's parseHttpDate reads them. The day name isn't checked against the date.
local MONTHS = { Jan = 1, Feb = 2, Mar = 3, Apr = 4, May = 5, Jun = 6, Jul = 7, Aug = 8, Sep = 9, Oct = 10,
  Nov = 11, Dec = 12 }
local DAY_NAMES = { Mon = true, Tue = true, Wed = true, Thu = true, Fri = true, Sat = true, Sun = true }
local LONG_DAY_NAMES = { Monday = true, Tuesday = true, Wednesday = true, Thursday = true, Friday = true,
  Saturday = true, Sunday = true }

local function http_day_ok(y, mon, d, hh, mm, ss)
  local m = MONTHS[mon]
  if not m then
    return false
  end
  y, d, hh, mm, ss = tonumber(y), tonumber(d), tonumber(hh), tonumber(mm), tonumber(ss)
  local max = DAYS[m]
  if m == 2 and leap(y) then
    max = 29
  end
  return d >= 1 and d <= max and hh <= 23 and mm <= 59 and ss <= 60
end

local function http_date(s)
  local dn, d, mon, y, hh, mm, ss = match(s, "^(%a%a%a), (%d%d) (%a%a%a) (%d%d%d%d) (%d%d):(%d%d):(%d%d) GMT$")
  if dn then
    return DAY_NAMES[dn] == true and http_day_ok(y, mon, d, hh, mm, ss)
  end
  dn, d, mon, y, hh, mm, ss = match(s, "^(%a+), (%d%d)%-(%a%a%a)%-(%d%d) (%d%d):(%d%d):(%d%d) GMT$")
  if dn then
    y = tonumber(y)
    return LONG_DAY_NAMES[dn] == true and http_day_ok(y < 70 and 2000 + y or 1900 + y, mon, d, hh, mm, ss)
  end
  dn, mon, d, hh, mm, ss, y = match(s, "^(%a%a%a) (%a%a%a) ([ %d]%d) (%d%d):(%d%d):(%d%d) (%d%d%d%d)$")
  if dn and not match(d, "^%d ") then
    return DAY_NAMES[dn] == true and http_day_ok(y, mon, (d:gsub(" ", "")), hh, mm, ss)
  end
  return false
end

local function base64(s)
  return #s % 4 == 0 and match(s, "^[%w%+/]*=?=?$") ~= nil
end

local strings = {
  ["date"] = date,
  ["time"] = time,
  ["date-time"] = date_time,
  ["duration"] = duration,
  ["http-date"] = http_date,
  ["email"] = email,
  ["hostname"] = hostname,
  ["ipv4"] = ipv4,
  ["ipv6"] = ipv6,
  ["uri"] = uri,
  ["uri-reference"] = uri_reference,
  ["uri-template"] = uri_template,
  ["uuid"] = uuid,
  ["json-pointer"] = json_pointer,
  ["relative-json-pointer"] = relative_json_pointer,
  ["regex"] = function(s)
    return regex.compile(s) ~= nil
  end,
  ["byte"] = base64,
}

local numbers = {
  ["int32"] = function(n)
    return is_integer(n) and n >= -2147483648 and n <= 2147483647
  end,
  ["int64"] = function(n)
    return is_integer(n) and n >= -9223372036854775808 and n <= 9223372036854775807
  end,
}

-- A checker `(instance, json_type) -> boolean` for `name`, or nil for a format this library
-- doesn't know. `extra` maps names to `{ type = "string" | "number", check = function }` and wins
-- over the built-in ones.
function M.checker(name, extra)
  local custom = extra and extra[name]
  if custom then
    local want, check = custom.type or "string", custom.check
    return function(v, t)
      if want == "number" then
        return t ~= "number" or check(v)
      end
      return t ~= want or check(v)
    end
  end
  local s = strings[name]
  if s then
    return function(v, t)
      return t ~= "string" or s(v)
    end
  end
  local n = numbers[name]
  if n then
    return function(v, t)
      return t ~= "number" or n(v)
    end
  end
  return nil
end

M.base64 = base64

return M
