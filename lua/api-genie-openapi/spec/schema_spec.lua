local schema = require("apigenie.openapi.schema")
local value = require("apigenie.openapi.value")

local array, null = value.array, value.null

local function check(s, instance, options)
  local validator = assert(schema.compile(s, options))
  return validator:validate(instance)
end

describe("schema", function()
  it("fails a property name that patternProperties can't be run on", function()
    local s = { patternProperties = { ["^secret"] = { type = "integer" } } }
    assert.is_true(check(s, { secret = 1 }))
    assert.is_false(check(s, { secret = "x" }))
    local ok, errors = check(s, { ["secret\255"] = "x" })
    assert.is_false(ok)
    assert.are.equal("patternProperties", errors[1].keyword)
  end)

  it("refuses a patternProperties pattern it can't compile, naming it", function()
    local s, err = schema.compile({ patternProperties = { ["(?<x"] = {} } })
    assert.is_nil(s)
    assert.is_true(err:find("pattern '(?<x' is not supported", 1, true) ~= nil)
  end)

  describe("OpenAPI 3.0", function()
    it("lets nullable add null to the type", function()
      local s = { type = "string", nullable = true }
      assert.is_true(check(s, null, { dialect = "oas30" }))
      assert.is_true(check(s, "x", { dialect = "oas30" }))
      assert.is_false(check(s, 1, { dialect = "oas30" }))
    end)

    it("ignores nullable in OpenAPI 3.1", function()
      assert.is_false(check({ type = "string", nullable = true }, null, { dialect = "oas31" }))
    end)

    it("reads boolean exclusiveMinimum and exclusiveMaximum", function()
      local s = { minimum = 1, exclusiveMinimum = true, maximum = 3, exclusiveMaximum = true }
      assert.is_false(check(s, 1, { dialect = "oas30" }))
      assert.is_true(check(s, 2, { dialect = "oas30" }))
      assert.is_false(check(s, 3, { dialect = "oas30" }))
    end)

    it("ignores the keywords beside $ref", function()
      local doc = { components = { schemas = { A = { ["$ref"] = "#/components/schemas/B", type = "integer" },
        B = { type = "string" } } } }
      assert.is_true(check(doc, "x", { dialect = "oas30", pointer = "/components/schemas/A" }))
    end)

    it("asserts formats by default, and 3.1 doesn't", function()
      assert.is_false(check({ type = "string", format = "uuid" }, "nope", { dialect = "oas30" }))
      assert.is_true(check({ type = "string", format = "uuid" }, "nope", { dialect = "oas31" }))
      assert.is_false(check({ type = "string", format = "uuid" }, "nope", { dialect = "oas31", formats = "assert" }))
    end)

    it("checks the OpenAPI number formats", function()
      local s = { type = "integer", format = "int32" }
      assert.is_true(check(s, 2147483647, { dialect = "oas30" }))
      assert.is_false(check(s, 2147483648, { dialect = "oas30" }))
    end)
  end)

  describe("usage", function()
    local s = { type = "object", required = array({ "id", "password" }),
      properties = { id = { type = "string", readOnly = true }, password = { type = "string", writeOnly = true } } }

    it("doesn't require readOnly properties in requests", function()
      assert.is_true(check(s, { password = "p" }, { dialect = "oas31", usage = "request" }))
      assert.is_false(check(s, { id = "1" }, { dialect = "oas31", usage = "request" }))
    end)

    it("doesn't require writeOnly properties in responses", function()
      assert.is_true(check(s, { id = "1" }, { dialect = "oas31", usage = "response" }))
    end)

    it("requires both without a usage", function()
      assert.is_false(check(s, { id = "1" }, { dialect = "oas31" }))
    end)
  end)

  describe("a schema whose checks need nothing below the value", function()
    -- the same validator without its expression: every value runs the schema's function
    local function slow(validator)
      return setmetatable({ quick = false }, { __index = validator })
    end
    local values = { 1, -0, 1.5, 2 ^ 53, 1 / 0, "", "a", "ab", "\195\169t\195\169", true, false, null, {}, array({}),
      array({ 1 }), array({ 1, 1 }), { a = 1 } }

    it("is answered by an expression that agrees with the schema's function", function()
      local schemas = {
        { type = "string" },
        { type = { "integer", "null" } },
        { type = "string", nullable = true },
        { type = "string", minLength = 2, maxLength = 3, pattern = "^[a-z]" },
        { type = "number", minimum = 0, exclusiveMaximum = 10, multipleOf = 0.5 },
        { enum = { "a", 1, true } },
        { enum = { array({ 1 }), "a" } },
        { const = "a" },
        { const = { a = 1 } },
        { type = "array", minItems = 1, maxItems = 1, uniqueItems = true },
        { allOf = { { type = "number" }, { minimum = 1 } } },
        { anyOf = { { type = "string" }, { type = "boolean" } } },
        { ["not"] = { type = "string" } },
        { type = "string", format = "date" },
        { ["$ref"] = "#/$defs/n", ["$defs"] = { n = { type = "integer" } } },
        {},
      }
      for _, dialect in ipairs({ "draft4", "2020-12", "oas30", "oas31", "swagger20" }) do
        for _, s in ipairs(schemas) do
          local v = assert(schema.compile(s, { dialect = dialect }))
          assert.is_not_nil(v.quick)
          local plain = slow(v)
          for _, x in ipairs(values) do
            local ok, errors = v:validate(x)
            local expected, expected_errors = plain:validate(x)
            assert.are.equal(expected, ok)
            assert.are.same(expected_errors, errors)
          end
        end
      end
    end)

    it("still reports a failure as the schema's function does", function()
      for _, name in ipairs(schema.TYPE_NAMES) do
        local v = assert(schema.compile({ type = name, description = "one type" }))
        for _, x in ipairs(values) do
          local ok, errors = v:validate(x)
          if not ok then
            assert.are.equal("type", errors[1].keyword)
            assert.are.equal("#/type", errors[1].schema_path)
          end
        end
      end
    end)

    it("is no schema that checks properties, items or depth", function()
      local function quick(s, options)
        return assert(schema.compile(s, options)).quick
      end
      assert.is_nil(quick({ type = "object", properties = { a = { type = "string" } } }))
      assert.is_nil(quick({ type = "array", items = { type = "string" } }))
      assert.is_nil(quick({ required = { "a" } }))
      assert.is_nil(quick({ type = "object", ["x-apigenie-max-depth"] = 2 }))
      assert.is_nil(quick({ unevaluatedProperties = false }))
      assert.is_nil(quick({ anyOf = { { type = "string" }, { required = { "a" } } } }))
      assert.is_nil(quick(false))
      -- inside a document, and from a compiler for many schemas
      assert.is_not_nil(quick({ s = { type = "boolean" } }, { pointer = "/s" }))
      local doc = { components = { schemas = { Id = { type = "integer" },
        Pet = { type = "object", required = { "id" } } } } }
      local c = assert(schema.compiler(doc, { dialect = "oas31" }))
      local id, pet = assert(c:compile("/components/schemas/Id")), assert(c:compile("/components/schemas/Pet"))
      -- their code is written once for both
      c:release()
      assert.is_not_nil(id.quick)
      assert.is_nil(pet.quick)
    end)
  end)

  describe("the code written for a schema", function()
    local code = require("apigenie.openapi.schema_code")
    -- every byte, and text that would end a string literal or a comment in Lua
    local all_bytes = {}
    for byte = 0, 255 do
      all_bytes[#all_bytes + 1] = string.char(byte)
    end
    local NASTY = { table.concat(all_bytes), '"', "\\", "\n", "]]", "]=]", "--[[", '" .. os.exit(1) .. "',
      "\0", "end end F[1] = nil --", string.rep("x", 300) .. '"' }

    it("quotes a string into a literal of printable ASCII that reads back as the string", function()
      for _, text in ipairs(NASTY) do
        local literal = code.quote(text)
        assert.is_nil(literal:find("[^ -~]"))
        assert.are.equal(text, assert(loadstring("return " .. literal))())
      end
    end)

    it("checks properties, values and patterns whose text would break the code", function()
      for _, all_errors in ipairs({ false, true }) do
        for _, text in ipairs(NASTY) do
          local s = { type = "object", required = { text }, properties = { [text] = { enum = { text, "other" } } },
            propertyNames = { ["not"] = { const = text .. "!" } } }
          local v = assert(schema.compile(s, { all_errors = all_errors }))
          assert.is_true((v:validate({ [text] = text })))
          local ok, errors = v:validate({ [text] = "x" })
          assert.is_false(ok)
          assert.are.equal("enum", errors[1].keyword)
          assert.are.equal("/" .. text:gsub("~", "~0"):gsub("/", "~1"), errors[1].instance_path)
          ok, errors = v:validate({})
          assert.is_false(ok)
          assert.are.equal("required", errors[1].keyword)
          assert.is_true(errors[1].message:find(text, 1, true) ~= nil)
          assert.is_false((v:validate({ [text .. "!"] = 1, [text] = text })))
        end
      end
    end)

    it("stays within bounds for schemas of any size", function()
      local props, names, enum = {}, {}, {}
      for i = 1, 500 do
        local name = "p" .. i
        props[name] = { type = "integer", minimum = i }
        names[i] = name
        enum[i] = name
      end
      local wide = assert(schema.compile({ type = "object", properties = props, required = names }))
      local object = {}
      for i = 1, 500 do
        object["p" .. i] = i
      end
      assert.is_true((wide:validate(object)))
      object.p250 = 1
      local ok, errors = wide:validate(object)
      assert.is_false(ok)
      assert.are.equal("/p250", errors[1].instance_path)
      object.p250, object.p500 = 250, nil
      assert.is_false((wide:validate(object)))
      local values = assert(schema.compile({ enum = enum }))
      assert.is_true((values:validate("p499")))
      assert.is_false((values:validate("p501")))
      -- a schema nested 400 levels deep, each level in line in the one above
      local deep = { type = "string" }
      for _ = 1, 400 do
        deep = { allOf = { deep, { minLength = 1 } } }
      end
      local nested = assert(schema.compile(deep))
      assert.is_true((nested:validate("a")))
      assert.is_false((nested:validate("")))
      assert.is_false((nested:validate(1)))
      local long = string.rep("long text ", 10000)
      local literal = assert(schema.compile({ const = long }))
      assert.is_true((literal:validate(long)))
      assert.is_false((literal:validate(long .. ".")))
    end)

    it("compiles NaN and infinite numbers, which some JSON decoders accept", function()
      local nan, inf = 0 / 0, 1 / 0
      for _, s in ipairs({ { minimum = nan }, { const = nan }, { maxLength = nan },
        { type = "object", properties = { a = { maximum = nan } } } }) do
        local v = assert(schema.compile(s))
        assert.are.equal("boolean", type((v:validate(1))))
        assert.are.equal("boolean", type((v:validate({ a = 1 }))))
      end
      assert.is_true((assert(schema.compile({ maximum = inf })):validate(1)))
      assert.is_false((assert(schema.compile({ minimum = inf })):validate(1)))
      assert.is_true((assert(schema.compile({ const = -inf })):validate(-inf)))
      assert.is_true((assert(schema.compile({ enum = { inf, 1 } })):validate(inf)))
    end)
  end)

  describe("errors", function()
    it("point at the failing value and keyword", function()
      local s = { type = "object", properties = { items = { type = "array", items = { type = "integer" } } } }
      local ok, errors = check(s, { items = array({ 1, "two" }) })
      assert.is_false(ok)
      assert.are.same({ { instance_path = "/items/1", schema_path = "#/properties/items/items/type",
        keyword = "type", message = "expected type integer, found string" } }, errors)
    end)

    it("name a property additionalProperties rejects at the object", function()
      local ok, errors = check({ type = "object", additionalProperties = false }, { extra = 1 })
      assert.is_false(ok)
      assert.are.equal("", errors[1].instance_path)
      assert.are.equal("additionalProperties", errors[1].keyword)
      assert.are.equal("property 'extra' is not allowed", errors[1].message)
    end)

    it("escape pointer tokens", function()
      local s = { properties = { ["a/b~c"] = { type = "string" } } }
      local _, errors = check(s, { ["a/b~c"] = 1 })
      assert.are.equal("/a~1b~0c", errors[1].instance_path)
    end)

    it("stop at the first failure unless all_errors is set", function()
      local s = { type = "object", required = array({ "a", "b" }) }
      local _, first = check(s, {})
      assert.are.equal(1, #first)
      local _, all = check(s, {}, { all_errors = true })
      assert.are.equal(2, #all)
    end)

    it("keep the alternatives' failures as causes", function()
      local s = { anyOf = array({ { type = "string" }, { type = "integer" } }) }
      local _, errors = check(s, true)
      assert.are.equal("anyOf", errors[1].keyword)
      assert.are.equal(2, #errors[1].causes)
    end)

    it("give the causes the paths of the values that failed", function()
      local s = { oneOf = array({
        { type = "object", properties = { a = { type = "string" } } },
        { type = "object", properties = { a = { type = "integer" } } },
      }) }
      local _, errors = check(s, { a = true })
      assert.are.equal("oneOf", errors[1].keyword)
      assert.are.same({ "/a", "/a" }, { errors[1].causes[1].instance_path, errors[1].causes[2].instance_path })
      assert.are.same({ "#/oneOf/0/properties/a/type", "#/oneOf/1/properties/a/type" },
        { errors[1].causes[1].schema_path, errors[1].causes[2].schema_path })
    end)

    it("leave out the failures of alternatives that didn't decide the verdict", function()
      local s = { anyOf = array({ { type = "string" }, { type = "integer" } }) }
      assert.are.same({ true }, { check(s, 1) })
      local both = { oneOf = array({ { type = "integer" }, { minimum = 0 } }) }
      local _, errors = check(both, 1)
      assert.are.same({ { instance_path = "", schema_path = "#/oneOf", keyword = "oneOf",
        message = "value matches more than one oneOf subschema" } }, errors)
      local cond = { ["if"] = { type = "string" }, ["then"] = { minLength = 2 }, ["else"] = { minimum = 0 } }
      assert.is_true(check(cond, 1))
      _, errors = check(cond, -1)
      assert.are.same({ "minimum" }, { errors[1].keyword })
      local some = { contains = { type = "string" }, minContains = 2 }
      assert.is_true(check(some, array({ "a", 1, "b" }), { dialect = "2020-12" }))
      _, errors = check(some, array({ "a", 1 }), { dialect = "2020-12" })
      assert.are.same({ "minContains" }, { errors[1].keyword })
    end)

    it("aren't recorded inside a keyword that discards them", function()
      -- oneOf and anyOf inside not: their failures decide not's verdict and leave no error
      local s = { ["not"] = { oneOf = array({ { type = "string" }, { type = "integer" } }) } }
      assert.is_true(check(s, true))
      local _, errors = check(s, "x")
      assert.are.same({ { instance_path = "", schema_path = "#/not", keyword = "not",
        message = "value matches the disallowed subschema" } }, errors)
      local any = { ["not"] = { anyOf = array({ { type = "string" }, { type = "integer" } }) } }
      assert.is_true(check(any, true))
      assert.is_false(check(any, 1))
      -- the same validator answers again with a context it reuses
      local validator = assert(schema.compile(s, { all_errors = true }))
      for _ = 1, 3 do
        assert.is_true(validator:validate(true))
        assert.is_false(validator:validate(2))
      end
    end)
  end)

  describe("references", function()
    it("follow references between component schemas", function()
      local doc = { components = { schemas = {
        Pet = { type = "object", properties = { owner = { ["$ref"] = "#/components/schemas/Person" } } },
        Person = { type = "object", required = array({ "name" }) },
      } } }
      local options = { dialect = "oas31", pointer = "/components/schemas/Pet" }
      assert.is_true(check(doc, { owner = { name = "x" } }, options))
      assert.is_false(check(doc, { owner = {} }, options))
    end)

    it("validate recursive data", function()
      local doc = { components = { schemas = {
        Node = { type = "object", properties = { next = { ["$ref"] = "#/components/schemas/Node" },
          value = { type = "integer" } } },
      } } }
      local options = { dialect = "oas31", pointer = "/components/schemas/Node" }
      assert.is_true(check(doc, { value = 1, next = { value = 2, next = { value = 3 } } }, options))
      assert.is_false(check(doc, { value = 1, next = { value = "2" } }, options))
    end)

    it("stop a reference that comes back to the same instance", function()
      local doc = { components = { schemas = {
        Pet = { oneOf = array({ { ["$ref"] = "#/components/schemas/Cat" } }) },
        Cat = { allOf = array({ { ["$ref"] = "#/components/schemas/Pet" } }) },
      } } }
      local ok, errors = check(doc, {}, { dialect = "oas30", pointer = "/components/schemas/Pet" })
      assert.is_false(ok)
      assert.are.equal("a reference leads back to its own evaluation of the same instance", errors[1].message)
    end)

    it("refuse to compile a reference that resolves nowhere", function()
      local validator, err = schema.compile({ ["$ref"] = "other.yaml#/Pet" })
      assert.is_nil(validator)
      assert.truthy(err:find("cannot resolve reference 'other.yaml#/Pet'", 1, true))
    end)

    it("refuse to compile a pattern ECMA-262 doesn't allow", function()
      local validator, err = schema.compile({ pattern = "a++" })
      assert.is_nil(validator)
      assert.truthy(err:find("possessive", 1, true))
    end)
  end)

  describe("unevaluatedProperties", function()
    it("sees the properties an allOf branch evaluated", function()
      local s = { allOf = array({ { properties = { a = true } } }), properties = { b = true },
        unevaluatedProperties = false }
      assert.is_true(check(s, { a = 1, b = 2 }))
      local ok, errors = check(s, { a = 1, c = 3 })
      assert.is_false(ok)
      assert.are.equal("property 'c' was not successfully evaluated", errors[1].message)
    end)
  end)

  describe("a compiler for many schemas of one document", function()
    local doc = { components = { schemas = {
      Pet = { type = "object", properties = { owner = { ["$ref"] = "#/components/schemas/Person" } } },
      Shop = { type = "object", properties = { staff = { type = "array", items = { ["$ref"] = "#/components/schemas/Person" } } } },
      Person = { type = "object", required = array({ "name" }),
        properties = { friend = { ["$ref"] = "#/components/schemas/Person" } } },
      Broken = { type = "object", properties = { code = { ["$ref"] = "#/components/schemas/Bad" } } },
      AlsoBroken = { type = "array", items = { ["$ref"] = "#/components/schemas/Bad" } },
      Bad = { type = "string", pattern = "a++" },
    } } }

    it("compiles schemas that share components, and they keep working after release", function()
      local c = assert(schema.compiler(doc, { dialect = "oas31" }))
      local pet = assert(c:compile("/components/schemas/Pet"))
      local shop = assert(c:compile("/components/schemas/Shop"))
      c:release()
      assert.is_true(pet:validate({ owner = { name = "x", friend = { name = "y" } } }))
      local ok, errors = pet:validate({ owner = { friend = {} } })
      assert.is_false(ok)
      assert.are.equal("/owner", errors[1].instance_path)
      assert.is_true(shop:validate({ staff = array({ { name = "x" } }) }))
      _, errors = shop:validate({ staff = array({ { name = "x" }, {} }) })
      assert.are.equal("/staff/1", errors[1].instance_path)
    end)

    it("reports a component that fails to compile for every schema that reaches it", function()
      local c = assert(schema.compiler(doc, { dialect = "oas31" }))
      local broken, err = c:compile("/components/schemas/Broken")
      assert.is_nil(broken)
      assert.truthy(err:find("possessive", 1, true))
      local also, also_err = c:compile("/components/schemas/AlsoBroken")
      assert.is_nil(also)
      assert.truthy(also_err:find("possessive", 1, true))
      local pet = assert(c:compile("/components/schemas/Pet"))
      assert.is_true(pet:validate({ owner = { name = "x" } }))
      local missing, missing_err = c:compile("/components/schemas/Nothing")
      assert.is_nil(missing)
      assert.are.equal("no schema at '/components/schemas/Nothing'", missing_err)
    end)
  end)

  describe("the checks of a schema", function()
    it("fail in the order of their keywords, all of them only when asked", function()
      local defs = { big = { minimum = 5 } }
      local cases = {
        -- two, three and four checks
        { { minimum = 5, multipleOf = 2 }, 3, { "minimum", "multipleOf" }, 6 },
        { { enum = array({ 4, 6 }), minimum = 5, multipleOf = 2 }, 3, { "enum", "minimum", "multipleOf" }, 6 },
        { { type = "string", enum = array({ 4, 6 }), minimum = 5, multipleOf = 2 }, 3,
          { "type", "enum", "minimum", "multipleOf" } },
        -- a reference alone, and among other keywords
        { { ["$ref"] = "#/$defs/big", ["$defs"] = defs }, 3, { "minimum" }, 6 },
        { { ["$ref"] = "#/$defs/big", multipleOf = 2, ["$defs"] = defs }, 3, { "minimum", "multipleOf" }, 6 },
        -- properties alone, and with the properties that aren't declared
        { { properties = { a = { type = "integer" }, b = { type = "integer" } } }, { a = "x", b = "y", c = "z" },
          { "type", "type" }, { a = 1, c = "z" } },
        { { properties = { a = { type = "integer" } }, additionalProperties = { type = "integer" } }, { a = "x", c = "z" },
          { "type", "type" }, { a = 1, c = 2 } },
        -- one schema for every item, and one for each of the first
        { { items = { type = "integer" } }, array({ "x", 1, "y" }), { "type", "type" }, array({ 1, 2 }) },
        { { prefixItems = array({ { type = "integer" } }), items = { type = "string" } }, array({ "x", 1 }),
          { "type", "type" }, array({ 1, "x" }) },
        -- an enum of scalars, and one with an array in it
        { { enum = array({ 1, "a" }) }, array({ 1 }), { "enum" }, "a" },
        { { enum = array({ 1, array({ 1 }) }) }, array({ 2 }), { "enum" }, array({ 1 }) },
      }
      for n, case in ipairs(cases) do
        for _, paths in ipairs({ true, false }) do
          local every = assert(schema.compile(case[1], { all_errors = true, schema_paths = paths }))
          local first = assert(schema.compile(case[1], { schema_paths = paths }))
          local ok, errors = every:validate(case[2])
          assert.is_false(ok, "case " .. n)
          local keywords = {}
          for i, e in ipairs(errors) do
            keywords[i] = e.keyword
          end
          assert.are.same(case[3], keywords, "case " .. n)
          ok, errors = first:validate(case[2])
          assert.is_false(ok, "case " .. n)
          assert.are.equal(1, #errors, "case " .. n)
          assert.are.equal(case[3][1], errors[1].keyword, "case " .. n)
          if case[4] ~= nil then
            assert.is_true((every:validate(case[4])), "case " .. n)
            assert.is_true((first:validate(case[4])), "case " .. n)
          end
        end
      end
    end)
  end)

  describe("schemas compiled without schema paths", function()
    local doc = { components = { schemas = {
      Name = { type = "string", minLength = 1, description = "a name" },
      Title = { minLength = 1, type = "string", description = "a title", example = "Dr", ["x-order"] = 2 },
      Code = { type = "string", minLength = 2 },
      Owner = { type = "object", required = array({ "id", "name" }),
        properties = { id = { type = "integer", readOnly = true }, name = { ["$ref"] = "#/components/schemas/Name" } } },
      Keeper = { type = "object", required = array({ "id", "name" }),
        properties = { id = { type = "integer", readOnly = true }, name = { ["$ref"] = "#/components/schemas/Name" } } },
      Visitor = { type = "object", required = array({ "id", "name" }),
        properties = { id = { type = "integer", readOnly = true }, name = { ["$ref"] = "#/components/schemas/Title" } } },
      Pair = { type = "array", items = array({ { type = "integer" }, { type = "integer" } }) },
      List = { type = "array", items = { type = "integer" } },
      Shut = { type = "object", additionalProperties = false },
      Open = { type = "object", additionalProperties = true },
      Loop = { type = "object", properties = { next = { ["$ref"] = "#/components/schemas/Loop" } } },
    } } }
    local function at(name)
      return "/components/schemas/" .. name
    end

    it("leaves schema_path out of the errors, and nothing else", function()
      local s = { type = "object", properties = { tags = { type = "array", items = { type = "string" } } },
        additionalProperties = false }
      for _, all in ipairs({ false, true }) do
        local with = assert(schema.compile(s, { all_errors = all }))
        local without = assert(schema.compile(s, { all_errors = all, schema_paths = false }))
        for _, instance in ipairs({ { tags = array({ "a" }) }, { tags = array({ "a", 1 }), extra = true }, 3 }) do
          local ok, errors = with:validate(instance)
          local same_ok, same_errors = without:validate(instance)
          assert.are.equal(ok, same_ok)
          for _, e in ipairs(errors or {}) do
            assert.truthy(e.schema_path)
            e.schema_path = nil
          end
          assert.are.same(errors, same_errors)
        end
      end
    end)

    it("gives schemas that accept the same values one validator", function()
      local c = assert(schema.compiler(doc, { dialect = "oas30", schema_paths = false }))
      local name = assert(c:compile(at("Name")))
      -- the keywords in another order, and other annotations
      assert.is_true(rawequal(name, assert(c:compile(at("Title")))))
      assert.is_false(rawequal(name, assert(c:compile(at("Code")))))
      -- the same members, the same references
      local owner = assert(c:compile(at("Owner")))
      assert.is_true(rawequal(owner, assert(c:compile(at("Keeper")))))
      -- a reference to another schema, though that one accepts the same values
      assert.is_false(rawequal(owner, assert(c:compile(at("Visitor")))))
      assert.is_false(rawequal(assert(c:compile(at("Pair"))), assert(c:compile(at("List")))))
      assert.is_false(rawequal(assert(c:compile(at("Shut"))), assert(c:compile(at("Open")))))
      c:release()
      assert.is_true(name:validate("x"))
      assert.is_false(name:validate(""))
      assert.is_true(owner:validate({ id = 1, name = "x" }))
      local ok, errors = owner:validate({ id = 1, name = "" })
      assert.is_false(ok)
      assert.are.equal("/name", errors[1].instance_path)
      assert.is_nil(errors[1].schema_path)
    end)

    it("keeps apart what a usage makes different", function()
      local c = assert(schema.compiler(doc, { dialect = "oas30", schema_paths = false }))
      local sent = assert(c:compile(at("Owner"), "request"))
      local answered = assert(c:compile(at("Owner"), "response"))
      assert.is_false(rawequal(sent, answered))
      -- `id` is readOnly: a request may leave it out
      assert.is_true(sent:validate({ name = "x" }))
      assert.is_false(answered:validate({ name = "x" }))
      assert.is_true(answered:validate({ id = 1, name = "x" }))
      -- a schema the usage changes nothing in is one for both
      assert.is_true(rawequal(assert(c:compile(at("Code"), "request")), assert(c:compile(at("Code"), "response"))))
      assert.is_true(rawequal(sent, assert(c:compile(at("Keeper"), "request"))))
    end)

    it("follows a schema that refers to itself", function()
      local c = assert(schema.compiler(doc, { dialect = "oas30", schema_paths = false }))
      local loop = assert(c:compile(at("Loop")))
      assert.is_true(loop:validate({ next = { next = {} } }))
      local ok, errors = loop:validate({ next = { next = 1 } })
      assert.is_false(ok)
      assert.are.equal("/next/next", errors[1].instance_path)
    end)

    it("names every place of a mistake, as with schema paths", function()
      local broken = { components = { schemas = {
        A = { type = "object", properties = { code = { type = "string", pattern = "a++" } } },
        B = { type = "object", properties = { code = { type = "string", pattern = "a++" } } },
        Both = { allOf = array({ { ["$ref"] = "#/components/schemas/A" }, { ["$ref"] = "#/components/schemas/B" },
          { ["$ref"] = "#/components/schemas/Missing" }, { ["$ref"] = "#/components/schemas/Missing" } }) },
        Fine = { type = "string" },
      } } }
      local _, expected = schema.compile(broken, { dialect = "oas30", pointer = at("Both") })
      local _, got = schema.compile(broken, { dialect = "oas30", pointer = at("Both"), schema_paths = false })
      assert.truthy(expected:find("#/components/schemas/B/properties/code/pattern", 1, true))
      assert.truthy(expected:find("#/components/schemas/Both/allOf/3/$ref", 1, true))
      assert.are.equal(expected, got)
      local c = assert(schema.compiler(broken, { dialect = "oas30", schema_paths = false }))
      assert.is_true(assert(c:compile(at("Fine"))):validate("x"))
      local _, shared_err = c:compile(at("Both"))
      assert.are.equal(expected, shared_err)
      assert.is_true(assert(c:compile(at("Fine"))):validate("x"))
    end)
  end)

  it("reports the same errors again after a failed validation, and paths with escaped names", function()
    local s = { type = "object", properties = { ["a/b"] = { type = "array", items = { type = "object",
      properties = { ["c~d"] = { type = "integer" }, e = { type = "string" } } } } } }
    for _, all in ipairs({ false, true }) do
      local validator = assert(schema.compile(s, { all_errors = all }))
      local bad = { ["a/b"] = array({ { e = "x" }, { ["c~d"] = "x" } }) }
      local ok, first = validator:validate(bad)
      assert.is_false(ok)
      assert.are.equal(1, #first)
      assert.are.equal("/a~1b/1/c~0d", first[1].instance_path)
      assert.are.equal("type", first[1].keyword)
      assert.is_true(validator:validate({ ["a/b"] = array({ { ["c~d"] = 1 } }) }))
      local _, second = validator:validate(bad)
      assert.are.same(first, second)
      -- the report of one validation isn't changed by the next
      local _, other = validator:validate({ ["a/b"] = 1 })
      assert.are.equal("/a~1b", other[1].instance_path)
      assert.are.equal("/a~1b/1/c~0d", first[1].instance_path)
      assert.are.equal(1, #second)
    end
  end)

  describe("draft 2019-09", function()
    it("follows $recursiveRef to the outermost root with $recursiveAnchor", function()
      local tree = { ["$id"] = "https://example.com/tree", ["$recursiveAnchor"] = true, type = "object",
        properties = { children = { type = "array", items = { ["$recursiveRef"] = "#" } } } }
      local strict = { ["$id"] = "https://example.com/strict", ["$recursiveAnchor"] = true,
        ["$ref"] = "https://example.com/tree", unevaluatedProperties = false }
      local root = { ["$defs"] = { tree = tree, strict = strict }, ["$ref"] = "https://example.com/strict" }
      local deep = { children = array({ { children = array({ { extra = 1 } }) } }) }
      assert.is_false(check(root, deep, { dialect = "2019-09" }))
      assert.is_true(check(tree, deep, { dialect = "2019-09" }))
      -- in 2020-12 `$recursiveRef` is no keyword
      assert.is_true(check({ ["$recursiveRef"] = "#", type = "object" }, {}, { dialect = "2020-12" }))
    end)

    it("doesn't let contains evaluate items for unevaluatedItems", function()
      local s = { contains = { type = "string" }, unevaluatedItems = false }
      assert.is_false(check(s, array({ "a" }), { dialect = "2019-09" }))
      assert.is_true(check(s, array({ "a" }), { dialect = "2020-12" }))
    end)
  end)

  describe("$vocabulary", function()
    local metas = {
      ["https://example.com/no-validation"] = {
        ["$schema"] = "https://json-schema.org/draft/2020-12/schema",
        ["$vocabulary"] = {
          ["https://json-schema.org/draft/2020-12/vocab/core"] = true,
          ["https://json-schema.org/draft/2020-12/vocab/applicator"] = true,
        },
      },
      ["https://example.com/format-assertion"] = {
        ["$schema"] = "https://json-schema.org/draft/2020-12/schema",
        ["$vocabulary"] = {
          ["https://json-schema.org/draft/2020-12/vocab/core"] = true,
          ["https://json-schema.org/draft/2020-12/vocab/format-assertion"] = false,
        },
      },
      ["https://example.com/unknown"] = {
        ["$schema"] = "https://json-schema.org/draft/2020-12/schema",
        ["$vocabulary"] = {
          ["https://json-schema.org/draft/2020-12/vocab/core"] = true,
          ["https://example.com/vocab/mine"] = true,
        },
      },
    }
    local function resolve(u)
      return metas[u]
    end

    it("ignores the keywords of a vocabulary the meta-schema leaves out", function()
      local s = { ["$schema"] = "https://example.com/no-validation", properties = { n = { minimum = 10 }, bad = false } }
      assert.is_true(check(s, { n = 1 }, { resolve = resolve }))
      assert.is_false(check(s, { bad = 1 }, { resolve = resolve }))
    end)

    it("asserts formats with the format-assertion vocabulary", function()
      local s = { ["$schema"] = "https://example.com/format-assertion", format = "ipv4" }
      assert.is_false(check(s, "not an address", { resolve = resolve }))
      assert.is_true(check(s, "127.0.0.1", { resolve = resolve }))
    end)

    it("refuses a required vocabulary it doesn't know", function()
      local validator, err = schema.compile({ ["$schema"] = "https://example.com/unknown" }, { resolve = resolve })
      assert.is_nil(validator)
      assert.is_not_nil(err:find("requires the vocabulary 'https://example.com/vocab/mine'", 1, true))
    end)

    it("reads a $schema the resolver doesn't serve as the dialect around it", function()
      assert.is_false(check({ ["$schema"] = "https://example.com/elsewhere", type = "string" }, 1))
    end)
  end)

  it("finds a schema by its $id anywhere in the document given", function()
    local doc = { components = { schemas = { Pet = { ["$id"] = "https://example.com/pet", type = "string" } } },
      paths = { ["/a"] = { schema = { ["$ref"] = "https://example.com/pet" } } } }
    local options = { dialect = "oas31", pointer = "/paths/~1a/schema" }
    assert.is_nil(schema.compile(doc, options))
    options.document = doc
    assert.is_false(check(doc, 1, options))
    assert.is_true(check(doc, "Rex", options))
  end)

  it("rejects an unknown dialect", function()
    local validator, err = schema.compile({}, { dialect = "draft3" })
    assert.is_nil(validator)
    assert.are.equal("unknown dialect 'draft3'", err)
  end)
end)

describe("apigenie.openapi", function()
  local openapi = require("apigenie.openapi")

  it("compiles a component schema of a loaded document", function()
    local doc, version = assert(openapi.load([[
openapi: 3.0.3
info: {title: Pets, version: "1"}
paths: {}
components:
  schemas:
    Pet:
      type: object
      required: [name]
      properties:
        name: {type: string}
        tag: {type: string, nullable: true}
]]))
    local pet = assert(openapi.compile_schema(doc, version, "/components/schemas/Pet"))
    assert.is_true(pet:validate({ name = "Rex", tag = openapi.null }))
    assert.is_false(pet:validate({ tag = "x" }))
  end)
end)
