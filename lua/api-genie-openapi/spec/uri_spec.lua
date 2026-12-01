local uri = require("apigenie.openapi.uri")

describe("uri", function()
  -- RFC 3986, section 5.4
  local base = "http://a/b/c/d;p?q"
  local cases = {
    { "g", "http://a/b/c/g" }, { "./g", "http://a/b/c/g" }, { "g/", "http://a/b/c/g/" },
    { "/g", "http://a/g" }, { "//g", "http://g" }, { "?y", "http://a/b/c/d;p?y" },
    { "#s", "http://a/b/c/d;p?q#s" }, { "", "http://a/b/c/d;p?q" }, { ".", "http://a/b/c/" },
    { "..", "http://a/b/" }, { "../g", "http://a/b/g" }, { "../../g", "http://a/g" },
    { "../../../g", "http://a/g" }, { "g;x=1/../y", "http://a/b/c/y" },
  }
  for _, c in ipairs(cases) do
    it("resolves '" .. c[1] .. "'", function()
      assert.are.equal(c[2], uri.resolve(base, c[1]))
    end)
  end

  it("resolves a fragment against a URN", function()
    assert.are.equal("urn:example:root#foo", uri.resolve("urn:example:root", "#foo"))
  end)

  it("splits off the fragment", function()
    assert.are.same({ "http://x/y", "a" }, { uri.split("http://x/y#a") })
    assert.are.same({ "http://x/y" }, { uri.split("http://x/y") })
  end)
end)
