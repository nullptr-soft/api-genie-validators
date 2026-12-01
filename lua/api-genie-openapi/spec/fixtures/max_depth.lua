-- API Genie's extension `x-apigenie-max-depth`, as data that any engine with the API of
-- `apigenie.openapi.schema` can run (`max_depth_spec.lua` runs it), with the cases of jv_schema's
-- tests (src/spec/jv_schema/tests/max_depth_test.cpp). Schemas and values are JSON text; a group
-- without `tests` has a schema that must not compile.

local function nested(levels)
  local text = "1"
  for _ = 1, levels do
    text = '{"next": ' .. text .. "}"
  end
  return text
end

local COUNTS_EVERY_LEVEL = {
  { data = "[[]]", valid = true },
  { data = "[1, [], {}]", valid = true },
  { data = "[[1]]", valid = false },
  { data = '[1, [{"a": 1}]]', valid = false },
}

local groups = {
  {
    description = "rejects a value nested deeper than the limit",
    schema = '{"x-apigenie-max-depth": 3, "type": ["object", "integer"], "properties": {"next": {"$ref": "#"}}}',
    tests = {
      { data = nested(0), valid = true },
      { data = nested(3), valid = true },
      { data = nested(4), valid = false },
      { data = nested(50), valid = false },
    },
  },
  {
    description = "stops a value too deep for the stack",
    schema = '{"x-apigenie-max-depth": 16, "properties": {"next": {"$ref": "#"}}}',
    tests = { { data = nested(900), valid = false } },
  },
  {
    description = "objects count as arrays do, scalars nest no levels",
    schema = '{"x-apigenie-max-depth": 0}',
    tests = {
      { data = "1", valid = true },
      { data = '"text"', valid = true },
      { data = "null", valid = true },
      { data = "[]", valid = true },
      { data = "{}", valid = true },
      { data = "[1]", valid = false },
      { data = '{"a": 1}', valid = false },
    },
  },
  {
    description = "a limit counts from the value its schema applies to",
    schema = '{"x-apigenie-max-depth": 10, "properties": {"next": {"x-apigenie-max-depth": 1}}}',
    tests = { { data = nested(2), valid = true }, { data = nested(3), valid = false } },
  },
  {
    description = "the limits of alternatives are the alternatives' own",
    schema = '{"anyOf": [{"x-apigenie-max-depth": 0, "type": "array"}, {"x-apigenie-max-depth": 2, "type": "object"}]}',
    tests = {
      { data = "[]", valid = true },
      { data = "[1]", valid = false },
      { data = '{"a": {"b": 1}}', valid = true },
      { data = '{"a": {"b": {"c": 1}}}', valid = false },
    },
  },
  {
    description = "not negates a limit as any other assertion",
    schema = '{"not": {"x-apigenie-max-depth": 0}}',
    tests = { { data = "[]", valid = false }, { data = "[1]", valid = true } },
  },
  {
    description = "applies where a referenced schema is used",
    schema = [[{"$schema": "https://json-schema.org/draft/2020-12/schema",
      "properties": {"tree": {"$ref": "#/$defs/node"},
        "shallow": {"x-apigenie-max-depth": 1, "$ref": "#/$defs/node"}},
      "$defs": {"node": {"x-apigenie-max-depth": 3, "properties": {"next": {"$ref": "#/$defs/node"}}}}}]],
    tests = {
      { data = '{"tree": {"next": {"next": {"next": 1}}}}', valid = true },
      { data = '{"tree": {"next": {"next": {"next": {"next": 1}}}}}', valid = false },
      { data = '{"shallow": {"next": 1}}', valid = true },
      { data = '{"shallow": {"next": {"next": 1}}}', valid = false },
    },
  },
  {
    description = "keeps unevaluatedProperties exact",
    schema = [[{"$schema": "https://json-schema.org/draft/2020-12/schema",
      "allOf": [{"$ref": "#/$defs/node"}, {"x-apigenie-max-depth": 1, "$ref": "#/$defs/node"}],
      "$defs": {"node": {"properties": {"next": {"$ref": "#/$defs/node"}}, "unevaluatedProperties": false}}}]],
    tests = {
      { data = '{"next": {}}', valid = true },
      { data = '{"next": {"next": {}}}', valid = false },
      { data = '{"other": 1}', valid = false },
    },
  },
  {
    description = "is ignored next to $ref in draft 7",
    schema = [[{"$schema": "http://json-schema.org/draft-07/schema#",
      "properties": {"a": {"x-apigenie-max-depth": 0, "$ref": "#/definitions/any"}}, "definitions": {"any": {}}}]],
    tests = { { data = '{"a": [[1]]}', valid = true } },
  },
  {
    description = "an integral number and a huge one are fine",
    schema = '{"x-apigenie-max-depth": 1.0}',
    tests = { { data = "[[[]]]", valid = false } },
  },
  {
    description = "a huge limit is no limit",
    schema = '{"x-apigenie-max-depth": 18446744073709551615}',
    tests = { { data = "[[[]]]", valid = true } },
  },
  {
    description = "a huge limit above leaves the limits inside it in force",
    schema = '{"items": {"x-apigenie-max-depth": 18446744073709551615, "items": {"x-apigenie-max-depth": 0}}}',
    tests = { { data = "[[[]]]", valid = true }, { data = "[[[1]]]", valid = false } },
  },
  { description = "a negative limit", schema = '{"x-apigenie-max-depth": -1}' },
  { description = "a fractional limit", schema = '{"x-apigenie-max-depth": 1.5}' },
  { description = "a limit that is a string", schema = '{"x-apigenie-max-depth": "3"}' },
  { description = "a limit that is null", schema = '{"x-apigenie-max-depth": null}' },
  { description = "a limit that is a boolean", schema = '{"x-apigenie-max-depth": true}' },
}

for _, schema in ipairs({
  '{"x-apigenie-max-depth": 1}',
  '{"x-apigenie-max-depth": 1, "type": "array"}',
  '{"x-apigenie-max-depth": 1, "items": {"items": {}}}',
  '{"x-apigenie-max-depth": 1, "anyOf": [{"items": {"items": {}}}, {"type": "array"}]}',
  '{"x-apigenie-max-depth": 1, "anyOf": [{"type": "array"}, {"items": {"items": {}}}]}',
  '{"x-apigenie-max-depth": 1, "not": {"type": "string"}}',
}) do
  groups[#groups + 1] = { description = "counts every level of the value: " .. schema, schema = schema,
    tests = COUNTS_EVERY_LEVEL }
end

for _, uri in ipairs({ "http://json-schema.org/draft-04/schema#", "http://json-schema.org/draft-06/schema#",
  "http://json-schema.org/draft-07/schema#", "https://json-schema.org/draft/2019-09/schema",
  "https://json-schema.org/draft/2020-12/schema" }) do
  groups[#groups + 1] = { description = "is read in " .. uri,
    schema = '{"$schema": "' .. uri .. '", "x-apigenie-max-depth": 1}',
    tests = { { data = "[[]]", valid = true }, { data = "[[[]]]", valid = false } } }
end
for _, dialect in ipairs({ "oas30", "oas31", "swagger20" }) do
  groups[#groups + 1] = { description = "is read in " .. dialect, dialect = dialect,
    schema = '{"x-apigenie-max-depth": 1}',
    tests = { { data = "[[]]", valid = true }, { data = "[[[]]]", valid = false } } }
end

return groups
