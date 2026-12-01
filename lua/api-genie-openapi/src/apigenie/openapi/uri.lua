-- URI references (RFC 3986, section 5): what `$id` and `$ref` resolve against.

local M = {}

local match, sub, find = string.match, string.sub, string.find

-- scheme, authority, path, query, fragment; nil for each absent part (an empty path is "").
local function parse(s)
  local scheme, rest = match(s, "^([%a][%w+.-]*):(.*)$")
  if not scheme then
    rest = s
  end
  local fragment
  local hash = find(rest, "#", 1, true)
  if hash then
    fragment = sub(rest, hash + 1)
    rest = sub(rest, 1, hash - 1)
  end
  local query
  local q = find(rest, "?", 1, true)
  if q then
    query = sub(rest, q + 1)
    rest = sub(rest, 1, q - 1)
  end
  local authority
  if sub(rest, 1, 2) == "//" then
    local slash = find(rest, "/", 3, true)
    authority = sub(rest, 3, slash and slash - 1 or #rest)
    rest = slash and sub(rest, slash) or ""
  end
  return scheme, authority, rest, query, fragment
end
M.parse = parse

local function remove_dot_segments(path)
  local output = {}
  local absolute = sub(path, 1, 1) == "/"
  local segments = {}
  for segment in (path .. "/"):gmatch("([^/]*)/") do
    segments[#segments + 1] = segment
  end
  -- the loop above sees a leading "/" as an empty first segment
  if absolute then
    table.remove(segments, 1)
  end
  -- a final "." or ".." leaves the path ending in "/"
  local trailing = false
  for i, segment in ipairs(segments) do
    if segment == "." or segment == ".." then
      if segment == ".." and #output > 0 then
        output[#output] = nil
      end
      trailing = i == #segments
    else
      output[#output + 1] = segment
      trailing = false
    end
  end
  local result = table.concat(output, "/")
  if trailing and #output > 0 then
    result = result .. "/"
  end
  if absolute then
    result = "/" .. result
  end
  return result
end

local function merge(base_authority, base_path, ref_path)
  if base_authority and base_path == "" then
    return "/" .. ref_path
  end
  local dir = match(base_path, "^(.*/)") or ""
  return dir .. ref_path
end

local function build(scheme, authority, path, query, fragment)
  local out = {}
  if scheme then
    out[#out + 1] = scheme .. ":"
  end
  if authority then
    out[#out + 1] = "//" .. authority
  end
  out[#out + 1] = path or ""
  if query then
    out[#out + 1] = "?" .. query
  end
  if fragment then
    out[#out + 1] = "#" .. fragment
  end
  return table.concat(out)
end

-- Resolves `ref` against `base` (both strings; base may be "").
function M.resolve(base, ref)
  local rs, ra, rp, rq, rf = parse(ref)
  if rs then
    return build(rs, ra, remove_dot_segments(rp), rq, rf)
  end
  local bs, ba, bp, bq = parse(base or "")
  local ts, ta, tp, tq
  ts = bs
  if ra then
    ta, tp, tq = ra, remove_dot_segments(rp), rq
  else
    ta = ba
    if rp == "" then
      tp = bp
      tq = rq or bq
    else
      if sub(rp, 1, 1) == "/" then
        tp = remove_dot_segments(rp)
      elseif bs and not ba and sub(bp, 1, 1) ~= "/" then
        -- a base without a hierarchy, such as a URN: the reference replaces its last segment
        tp = remove_dot_segments(merge(nil, bp, rp))
      else
        tp = remove_dot_segments(merge(ba, bp, rp))
      end
      tq = rq
    end
  end
  return build(ts, ta, tp, tq, rf)
end

-- The URI without its fragment, and the fragment ("" when there is a "#" with nothing after it,
-- nil without one).
function M.split(u)
  local hash = find(u, "#", 1, true)
  if not hash then
    return u, nil
  end
  return sub(u, 1, hash - 1), sub(u, hash + 1)
end

return M
