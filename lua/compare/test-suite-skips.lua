-- Test Suite cases test-suite.lua skips, with the reason. Keys are "<dir>/<file> | <group>" for a
-- whole group or "<dir>/<file> | <group> | <test>" for one test; a key ending in "*" matches every
-- key it starts.

local DOUBLES = "Lua numbers are doubles: 1e20 and 1.0 can't be told from their neighbours"
local IDN = "internationalized names (IDNA 2008 and IRI tables) are not implemented; OpenAPI rarely uses them"

-- `each` adds one key for each of the drafts it is given
local skips = {}
local function each(drafts, key, reason)
  for _, draft in ipairs(drafts) do
    skips[draft .. "/" .. key] = reason
  end
end

local FROM_6 = { "draft6", "draft7", "draft2019-09", "draft2020-12" }
local FROM_7 = { "draft7", "draft2019-09", "draft2020-12" }

skips["draft4/optional/bignum.json | multipleOf with integers above 2^53"] = DOUBLES
each(FROM_6, "optional/bignum.json | multipleOf with integers above 2^53", DOUBLES)
skips["draft4/optional/zeroTerminatedFloats.json | some languages do not distinguish between different types of numeric value"] = DOUBLES

each(FROM_7, "optional/format/ecmascript-regex.json | ECMA 262 lookbehind is valid, including variable width",
  "variable-width lookbehind needs PCRE2 10.43; this machine has 10.42")

each(FROM_7, "optional/format/idn-hostname.json*", IDN)
each(FROM_7, "optional/format/idn-email.json*", IDN)
each(FROM_7, "optional/format/iri.json*", IDN)
each(FROM_7, "optional/format/iri-reference.json*", IDN)
each(FROM_7, "optional/format/hostname.json | validation of A-label (punycode) host names", IDN)

return skips
