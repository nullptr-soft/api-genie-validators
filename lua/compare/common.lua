-- What the comparison scripts share: JSON files, directory listings, and the resolver that serves
-- the Test Suite's remotes and the JSON Schema meta-schemas.

local cjson = require("cjson.safe")
cjson.decode_array_with_array_mt(true)
cjson.decode_max_depth(10000)

local M = {}

function M.read(path)
  local f, err = io.open(path, "rb")
  if not f then
    return nil, err
  end
  local text = f:read("*a")
  f:close()
  return text
end

function M.read_json(path)
  local text, err = M.read(path)
  if not text then
    return nil, err
  end
  local v, decode_err = cjson.decode(text)
  if v == nil then
    return nil, path .. ": " .. tostring(decode_err)
  end
  return v
end

function M.write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

-- The `.json` files of a directory, sorted.
function M.json_files(dir)
  local files = {}
  local p = io.popen('ls -1 "' .. dir .. '" 2>/dev/null')
  for name in p:lines() do
    if name:match("%.json$") then
      files[#files + 1] = name
    end
  end
  p:close()
  table.sort(files)
  return files
end

local META = {
  ["http://json-schema.org/draft-04/schema"] = "draft4.meta-schema.json",
  ["http://json-schema.org/draft-06/schema"] = "draft6.meta-schema.json",
  ["http://json-schema.org/draft-07/schema"] = "draft7.meta-schema.json",
  ["https://json-schema.org/draft/2019-09/schema"] = "draft2019-09.meta-schema.json",
  ["https://json-schema.org/draft/2019-09/meta/core"] = "draft2019-09.vocab-core.json",
  ["https://json-schema.org/draft/2019-09/meta/applicator"] = "draft2019-09.vocab-applicator.json",
  ["https://json-schema.org/draft/2019-09/meta/validation"] = "draft2019-09.vocab-validation.json",
  ["https://json-schema.org/draft/2019-09/meta/meta-data"] = "draft2019-09.vocab-meta-data.json",
  ["https://json-schema.org/draft/2019-09/meta/format"] = "draft2019-09.vocab-format.json",
  ["https://json-schema.org/draft/2019-09/meta/content"] = "draft2019-09.vocab-content.json",
  ["https://json-schema.org/draft/2020-12/schema"] = "draft2020-12.meta-schema.json",
  ["https://json-schema.org/draft/2020-12/meta/core"] = "draft2020-12.vocab-core.json",
  ["https://json-schema.org/draft/2020-12/meta/applicator"] = "draft2020-12.vocab-applicator.json",
  ["https://json-schema.org/draft/2020-12/meta/unevaluated"] = "draft2020-12.vocab-unevaluated.json",
  ["https://json-schema.org/draft/2020-12/meta/validation"] = "draft2020-12.vocab-validation.json",
  ["https://json-schema.org/draft/2020-12/meta/meta-data"] = "draft2020-12.vocab-meta-data.json",
  ["https://json-schema.org/draft/2020-12/meta/format-annotation"] = "draft2020-12.vocab-format-annotation.json",
  ["https://json-schema.org/draft/2020-12/meta/content"] = "draft2020-12.vocab-content.json",
}

-- A resolver for `schema.compile`: http://localhost:1234/ from the suite's remotes, meta-schemas
-- from jv_schema's resources.
function M.resolver(suite_dir, meta_dir)
  return function(u)
    local doc = u:gsub("#$", "")
    local rel = doc:match("^http://localhost:1234/(.*)$")
    if rel then
      return (M.read_json(suite_dir .. "/remotes/" .. rel))
    end
    local meta = META[doc]
    if meta and meta_dir then
      return (M.read_json(meta_dir .. "/" .. meta))
    end
    return nil
  end
end

-- The directory of this script, to find the package's sources.
function M.here()
  local src = debug.getinfo(2, "S").source:sub(2)
  return src:match("^(.*)/[^/]*$") or "."
end

function M.use_package()
  local here = M.here()
  package.path = here .. "/../api-genie-openapi/src/?.lua;" .. here .. "/?.lua;" .. package.path
end

-- JSON with every object's keys in sorted order, so that the cases written for jv_schema are the
-- same from run to run: lua-cjson writes keys in hash order, which changes between runs, and some
-- of jv_schema's verdicts depend on the order of keys.
function M.encode_sorted(v)
  local out = {}
  local function put(x)
    if type(x) ~= "table" or x == cjson.null then
      out[#out + 1] = assert(cjson.encode(x))
    elseif getmetatable(x) == cjson.array_mt then
      out[#out + 1] = "["
      for i = 1, #x do
        if i > 1 then
          out[#out + 1] = ","
        end
        put(x[i])
      end
      out[#out + 1] = "]"
    else
      local keys = {}
      for k in pairs(x) do
        keys[#keys + 1] = k
      end
      table.sort(keys)
      out[#out + 1] = "{"
      for i, k in ipairs(keys) do
        if i > 1 then
          out[#out + 1] = ","
        end
        out[#out + 1] = assert(cjson.encode(tostring(k))) .. ":"
        put(x[k])
      end
      out[#out + 1] = "}"
    end
  end
  put(v)
  return table.concat(out)
end

M.cjson = cjson

return M
