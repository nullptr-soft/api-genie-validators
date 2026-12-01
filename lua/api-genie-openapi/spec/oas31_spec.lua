-- Runs the OpenAPI 3.1 documents of fixtures/oas31.lua with the spec compiled at once, on first
-- use, with shared results and with the document kept: the JSON Schema 2020-12 dialect inside a
-- whole document, `$id`s and anchors that references name, `$dynamicRef`, `jsonSchemaDialect`,
-- `$schema` in a schema, and the fields of a Path Item and a Reference Object that 3.1 adds.

local here = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]*$") or "."
local loader = require("apigenie.openapi.loader")
local spec_mod = require("apigenie.openapi.spec")
local documents = dofile(here .. "/fixtures/oas31.lua")

local OPTIONS = {
  { label = "at once", options = {} },
  { label = "lazy", options = { lazy = true } },
  { label = "shared results", options = { share_results = true } },
  { label = "document kept", options = { keep_document = true } },
}

local function errors_of(result)
  local out = {}
  for i, e in ipairs(result.errors) do
    out[i] = e.location .. " " .. e.code
  end
  table.sort(out)
  return out
end

for _, entry in ipairs(documents) do
  describe("an OpenAPI 3.1 document: " .. entry.name, function()
    for _, run in ipairs(OPTIONS) do
      it("compiles (" .. run.label .. ")", function()
        local doc, version = assert(loader.load(entry.document))
        local spec = assert(spec_mod.new(doc, version, run.options))
        assert.are.same({}, spec.problems)
      end)
      for _, case in ipairs(entry.cases) do
        it(case.it .. " (" .. run.label .. ")", function()
          local doc, version = assert(loader.load(entry.document))
          local spec = assert(spec_mod.new(doc, version, run.options))
          local ok, result = spec:validate_request(case.request)
          assert.are.same(case.errors, errors_of(result))
          assert.are.equal(#case.errors == 0, ok)
          if case.response then
            local checked
            ok, checked = spec:validate_response(result, case.response)
            assert.are.same(case.response_errors, errors_of(checked))
            assert.are.equal(#case.response_errors == 0, ok)
          end
        end)
      end
    end
  end)
end
