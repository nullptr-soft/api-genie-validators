local regex = require("apigenie.openapi.regex")

local function matches(p, s)
  return assert(regex.compile(p))(s)
end

describe("regex", function()
  it("anchors $ at the very end, not before a final newline", function()
    assert.is_true(matches("^abc$", "abc"))
    assert.is_false(matches("^abc$", "abc\n"))
  end)

  it("keeps . off line terminators", function()
    assert.is_false(matches("^.$", "\n"))
    assert.is_false(matches("^.$", "\226\128\168")) -- U+2028
    assert.is_true(matches("^.$", "\195\169")) -- é, one code point
  end)

  it("gives \\s the Unicode white space and \\d only ASCII digits", function()
    assert.is_true(matches("^\\s$", "\194\160")) -- U+00A0
    assert.is_false(matches("^\\d$", "\224\167\170")) -- BENGALI DIGIT FOUR
  end)

  it("translates \\u escapes, surrogate pairs included", function()
    assert.are.equal("\\x{E9}", regex.translate("\\u00e9"))
    assert.are.equal("\\x{1F600}", regex.translate("\\uD83D\\uDE00"))
    assert.are.equal("\\x{1F600}", regex.translate("\\u{1F600}"))
  end)

  it("reads Unicode properties by their long names", function()
    local _, err = regex.compile("\\p{L}")
    if err and err:find("UTF support", 1, true) then
      return -- PCRE without UTF support refuses them
    end
    assert.is_true(matches("^\\p{Letter}+$", "\195\169cole"))
    assert.is_true(matches("^\\p{digit}+$", "\224\167\170"))
  end)

  it("matches nothing with [] and anything with [^]", function()
    assert.is_false(matches("[]", "a"))
    assert.is_true(matches("^[^]$", "\n"))
  end)

  for _, p in ipairs({ "a++", "(?>a)", "(?i)a", "\\A", "\\Z", "\\h", "\\Q", "(a", "a)", "[a", "\\" }) do
    it("refuses " .. p, function()
      local translated, err = regex.translate(p)
      assert.is_nil(translated)
      assert.is_not_nil(err)
    end)
  end

  -- PCRE without UTF support (Kong before 3.6): byte mode gives the verdicts of UTF mode
  local BYTE_PATTERNS = {
    "^.$", "^.{2}$", "^.+$", "^\\s+$", "^\\S{2}$", "^\\D$", "^\\W+$", "^[^a-z]$", "^[^]{2}$", "^[]$",
    "^[a-z\\u00e9]+$", "^[^\\u00e9x]$", "^\\u00e9{2}$", "^é+$", "^[\\s\\d]+$", "^[^\\s]$", "^[\\-\\]a]+$",
    "^[\\t-\\r]$", "^\\u{1F600}$", "\\bab\\b", "^(a|é)\\1$", "^[A-Z]{2}$", "^\\x41\\cJ?$",
  }
  local BYTE_TEXTS = { "", "a", "é", "éé", "ab", "aé", "\n", "\226\128\168", "\194\160", "\194\160 ", "\t\r",
    "x", "-]a", "\240\159\152\128", "ab cd", "aa", "éé", "DE", "A\n", "1", "日本" }
  it("matches in byte mode as in UTF mode", function()
    for _, p in ipairs(BYTE_PATTERNS) do
      local utf, bytes = assert(regex.compile(p)), assert(regex.compile(p, true))
      for _, s in ipairs(BYTE_TEXTS) do
        if utf(s) ~= bytes(s) then
          error(string.format("%q on %q: UTF mode %s, byte mode %s", p, s, tostring(utf(s)), tostring(bytes(s))))
        end
      end
    end
  end)

  for _, p in ipairs({ "\\p{L}", "[\\u00e0-\\u00ff]", "[\\S]", "[\\D]", "[\\Wa]" }) do
    it("refuses " .. p .. " in byte mode, naming why", function()
      assert.is_not_nil(regex.translate(p))
      local translated, err = regex.translate(p, true)
      assert.is_nil(translated)
      assert.truthy(err:find("UTF support", 1, true))
    end)
  end

  for _, p in ipairs({ "^(*ACCEPT)b$", "(*UCP)\\d", "a|*b", "^*", "(?:+a)" }) do
    it("refuses " .. p .. ", which has nothing to repeat", function()
      local translated, err = regex.translate(p)
      assert.is_nil(translated)
      assert.are.equal("nothing to repeat", err)
    end)
  end
end)
