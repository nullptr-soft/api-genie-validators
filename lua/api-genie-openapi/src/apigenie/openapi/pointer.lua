-- JSON Pointers (RFC 6901) and their URI fragment form.

local value = require("apigenie.openapi.value")

local json_type = value.json_type
local gsub, sub, find, tonumber, char = string.gsub, string.sub, string.find, tonumber, string.char

local M = {}

function M.escape(token)
  token = gsub(tostring(token), "~", "~0")
  return (gsub(token, "/", "~1"))
end

function M.unescape(token)
  if not find(token, "~", 1, true) then
    return token
  end
  token = gsub(token, "~1", "/")
  return (gsub(token, "~0", "~"))
end

local function hex_char(h)
  return char(tonumber(h, 16))
end

local function percent_decode(s)
  if not find(s, "%", 1, true) then
    return s
  end
  return (gsub(s, "%%(%x%x)", hex_char))
end
M.percent_decode = percent_decode

-- The value at `pointer` ("" or "/a/0"), or nil when there is none.
function M.get(root, pointer)
  if pointer == "" then
    return root
  end
  if sub(pointer, 1, 1) ~= "/" then
    return nil
  end
  local node = root
  local pos = 2
  while true do
    local stop = find(pointer, "/", pos, true)
    local token = M.unescape(sub(pointer, pos, stop and stop - 1 or #pointer))
    local t = json_type(node)
    if t == "object" then
      node = node[token]
    elseif t == "array" then
      if not token:match("^%d+$") or (#token > 1 and sub(token, 1, 1) == "0") then
        return nil
      end
      node = node[tonumber(token) + 1]
    else
      return nil
    end
    if node == nil then
      return nil
    end
    if not stop then
      return node
    end
    pos = stop + 1
  end
end

-- The value a URI fragment ("/a/b", percent-encoded) points to.
function M.get_fragment(root, fragment)
  return M.get(root, percent_decode(fragment))
end

return M
