-- Runs the cases of fixtures/max_depth.lua (`x-apigenie-max-depth`) with every failure and with
-- the first, and with schemas shared as a spec compiles them, and checks the error it reports.

local here = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]*$") or "."
local schema = require("apigenie.openapi.schema")
local cjson = require("cjson.safe")
local groups = dofile(here .. "/fixtures/max_depth.lua")

local function decode(text)
  cjson.decode_array_with_array_mt(true)
  cjson.decode_max_depth(10000)
  local v = cjson.decode(text)
  assert(v ~= nil, "not JSON: " .. text)
  return v
end

describe("x-apigenie-max-depth", function()
  for _, group in ipairs(groups) do
    if group.tests then
      for _, options in ipairs({ { all_errors = true }, { all_errors = false }, { schema_paths = false } }) do
        it(group.description .. " (" .. (next(options)) .. "=" .. tostring(options[next(options)]) .. ")", function()
          options.dialect = group.dialect
          local validator = assert(schema.compile(decode(group.schema), options))
          for _, case in ipairs(group.tests) do
            local valid = validator:validate(decode(case.data))
            assert.are.equal(case.valid, valid, case.data)
          end
        end)
      end
    else
      it("refuses " .. group.description, function()
        local validator, err = schema.compile(decode(group.schema))
        assert.is_nil(validator)
        assert.are.equal("#/x-apigenie-max-depth: 'x-apigenie-max-depth' must be a non-negative integer", err)
      end)
    end
  end

  it("reports one error, at the value, naming the keyword", function()
    local validator = assert(schema.compile(decode([[{"properties": {"tree": {"x-apigenie-max-depth": 2,
      "properties": {"next": {"$ref": "#/properties/tree"}}}}}]]), { all_errors = true }))
    local ok, errors = validator:validate(decode('{"tree": {"next": {"next": {"next": 1}}}}'))
    assert.is_false(ok)
    assert.are.same({ { instance_path = "/tree", schema_path = "#/properties/tree/x-apigenie-max-depth",
      keyword = "x-apigenie-max-depth", message = "value nests deeper than x-apigenie-max-depth allows (2 levels)" } },
      errors)
  end)

  it("keeps schemas that differ only by the limit apart when they are shared", function()
    local doc = decode([[{"a": {"type": "array"}, "b": {"type": "array", "x-apigenie-max-depth": 0}}]])
    local c = assert(schema.compiler(doc, { schema_paths = false }))
    local a, b = assert(c:compile("/a")), assert(c:compile("/b"))
    assert.is_true(a:validate(decode("[[1]]")))
    assert.is_false(b:validate(decode("[[1]]")))
  end)
end)
