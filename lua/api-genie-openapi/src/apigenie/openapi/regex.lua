-- ECMA-262 regular expressions, as JSON Schema and OpenAPI specify them, on PCRE2.
--
-- `translate` rewrites a pattern token by token (never with a chain of substitutions) into a PCRE2
-- pattern meant for UTF mode without UCP, where `\d`, `\w` and `\b` are ASCII as in ECMA-262:
--
--   `.`         does not match \n, \r, U+2028 or U+2029
--   `$`         matches only at the end of the string (`\z`), not before a final newline
--   `\s`, `\S`  include the Unicode white space and line terminators of ECMA-262
--   `\uXXXX`, `\u{X}`, `\xHH`, `\0`, `\v`  become `\x{...}` escapes; surrogate pairs combine
--   `[^]`, `[]` match any character and no character
--
-- Syntax PCRE accepts but ECMA-262 (with the `u` flag) rejects, such as possessive quantifiers,
-- atomic groups, inline flags and `\A`, `\Z`, `\h`, `\Q`, is refused rather than given PCRE's
-- meaning. One approximation is left: `\S` inside a character class excludes only ASCII white
-- space.
--
-- The matcher uses OpenResty's `ngx.re` when it is there (with the JIT and the compile cache) and
-- lrexlib's `rex_pcre2` otherwise.
--
-- Where PCRE was built without UTF support (OpenResty's in Kong before 3.6), the translation is
-- made for byte mode instead: the pattern matches the UTF-8 bytes of the text, and whatever stands
-- for one character matches its whole byte sequence (`.`, `\s`, `\S`, `\D`, `\W`, negated classes,
-- characters beyond ASCII), so the verdicts are those of UTF mode. What can't be written that way
-- is refused: `\p{...}`, ranges beyond ASCII, and `\S`, `\D`, `\W` inside a class.

local M = {}

local sub, byte, char, find, format, tonumber = string.sub, string.byte, string.char, string.find, string.format, tonumber
local floor = math.floor
local concat = table.concat

local WHITE = "\\t\\x{0B}\\f \\x{A0}\\x{FEFF}\\n\\r\\x{2028}\\x{2029}\\x{1680}\\x{2000}-\\x{200A}\\x{202F}\\x{205F}\\x{3000}"
local DOT = "[^\\n\\r\\x{2028}\\x{2029}]"

-- escapes ECMA-262 knows, copied as they are
local KEEP = {
  d = true, D = true, w = true, W = true, b = true, B = true,
  t = true, n = true, r = true, f = true,
}
-- characters that may be escaped to stand for themselves (SyntaxCharacter and "/", and "-" in
-- classes)
local SYNTAX = {}
for c in ("^$\\.*+?()[]{}|/-"):gmatch(".") do
  SYNTAX[c] = true
end

-- The long names of Unicode general categories ECMA-262 accepts, and PCRE2's short ones
local CATEGORIES = {
  Letter = "L", Cased_Letter = "L&", Uppercase_Letter = "Lu", Lowercase_Letter = "Ll", Titlecase_Letter = "Lt",
  Modifier_Letter = "Lm", Other_Letter = "Lo",
  Mark = "M", Combining_Mark = "M", Nonspacing_Mark = "Mn", Spacing_Mark = "Mc", Enclosing_Mark = "Me",
  Number = "N", Decimal_Number = "Nd", digit = "Nd", Letter_Number = "Nl", Other_Number = "No",
  Punctuation = "P", punct = "P", Connector_Punctuation = "Pc", Dash_Punctuation = "Pd", Open_Punctuation = "Ps",
  Close_Punctuation = "Pe", Initial_Punctuation = "Pi", Final_Punctuation = "Pf", Other_Punctuation = "Po",
  Symbol = "S", Math_Symbol = "Sm", Currency_Symbol = "Sc", Modifier_Symbol = "Sk", Other_Symbol = "So",
  Separator = "Z", Space_Separator = "Zs", Line_Separator = "Zl", Paragraph_Separator = "Zp",
  Other = "C", Control = "Cc", cntrl = "Cc", Format = "Cf", Surrogate = "Cs", Private_Use = "Co", Unassigned = "Cn",
  LC = "L&",
}

local function hex_escape(cp)
  return format("\\x{%X}", cp)
end

-- Byte mode ---------------------------------------------------------------------------------

local NO_UTF = " needs PCRE with UTF support (Kong 3.6 or later)"
-- one UTF-8 character, line terminators included
local ANY = "(?:[\\x00-\\x7F]|[\\xC0-\\xDF][\\x80-\\xBF]|[\\xE0-\\xEF][\\x80-\\xBF]{2}|[\\xF0-\\xF7][\\x80-\\xBF]{3})"
-- WHITE in two parts: the ASCII characters for a class, and the sequences of the others
local WHITE_ASCII = "\\t\\x{0B}\\f \\n\\r"
local WHITE_WIDE = "\\xC2\\xA0|\\xEF\\xBB\\xBF|\\xE1\\x9A\\x80|\\xE2\\x80[\\x80-\\x8A\\xA8\\xA9\\xAF]|\\xE2\\x81\\x9F|\\xE3\\x80\\x80"
local WHITE_BYTES = "(?:[" .. WHITE_ASCII .. "]|" .. WHITE_WIDE .. ")"
local DOT_BYTES = "(?:(?![\\n\\r]|\\xE2\\x80[\\xA8\\xA9])" .. ANY .. ")"

-- One character that matches none of `alternatives`
local function none_of(alternatives)
  return "(?:(?!" .. alternatives .. ")" .. ANY .. ")"
end

-- One character in byte mode: below 0x80 as an escape, above as its UTF-8 bytes in a group.
local function char_bytes(cp)
  if cp < 0x80 then
    return hex_escape(cp)
  end
  local b
  if cp < 0x800 then
    b = { 0xC0 + floor(cp / 0x40), 0x80 + cp % 0x40 }
  elseif cp < 0x10000 then
    b = { 0xE0 + floor(cp / 0x1000), 0x80 + floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40 }
  else
    b = { 0xF0 + floor(cp / 0x40000), 0x80 + floor(cp / 0x1000) % 0x40, 0x80 + floor(cp / 0x40) % 0x40,
      0x80 + cp % 0x40 }
  end
  for k, v in ipairs(b) do
    b[k] = format("\\x%02X", v)
  end
  return "(?:" .. concat(b) .. ")"
end

-- Reads the UTF-8 character at i; returns its code point and the next index, or nil.
local function read_utf8(p, i)
  local b = byte(p, i)
  local n, cp
  if b < 0x80 then
    return b, i + 1
  elseif b >= 0xC2 and b <= 0xDF then
    n, cp = 1, b - 0xC0
  elseif b >= 0xE0 and b <= 0xEF then
    n, cp = 2, b - 0xE0
  elseif b >= 0xF0 and b <= 0xF4 then
    n, cp = 3, b - 0xF0
  else
    return nil
  end
  for k = 1, n do
    local c = byte(p, i + k)
    if not c or c < 0x80 or c > 0xBF then
      return nil
    end
    cp = cp * 0x40 + (c - 0x80)
  end
  return cp, i + n + 1
end

-- Reads `\u` escapes at i (just after the "u"); returns the code point and the next index.
local function read_unicode(p, i)
  if sub(p, i, i) == "{" then
    local close = find(p, "}", i + 1, true)
    if not close then
      return nil
    end
    local digits = sub(p, i + 1, close - 1)
    if not digits:match("^%x+$") then
      return nil
    end
    local cp = tonumber(digits, 16)
    if cp > 0x10FFFF then
      return nil
    end
    return cp, close + 1
  end
  local digits = sub(p, i, i + 3)
  if not digits:match("^%x%x%x%x$") then
    return nil
  end
  local cp = tonumber(digits, 16)
  local nexti = i + 4
  -- a high surrogate followed by an escaped low surrogate is one code point
  if cp >= 0xD800 and cp <= 0xDBFF and sub(p, nexti, nexti + 1) == "\\u" then
    local low = sub(p, nexti + 2, nexti + 5)
    if low:match("^%x%x%x%x$") then
      local lo = tonumber(low, 16)
      if lo >= 0xDC00 and lo <= 0xDFFF then
        return 0x10000 + (cp - 0xD800) * 0x400 + (lo - 0xDC00), nexti + 6
      end
    end
  end
  return cp, nexti
end

-- Translates one escape starting at `p[i] == "\\"`; returns the PCRE text, the next index and,
-- when the escape stands for one character, its code point; or nil and a message. `bytes` is for
-- byte mode outside classes (class_bytes reads the code points).
local CONTROL = { t = 9, n = 10, r = 13, f = 12 }
local function escape(p, i, in_class, bytes)
  local c = sub(p, i + 1, i + 1)
  if c == "" then
    return nil, "the pattern ends with a backslash"
  end
  if bytes and (c == "D" or c == "W") then
    return none_of("\\" .. c:lower()), i + 2
  end
  local one = bytes and char_bytes or hex_escape
  if KEEP[c] then
    if c == "b" and in_class then
      return "\\x{8}", i + 2, 8
    end
    if c == "B" and in_class then
      return nil, "\\B in a character class"
    end
    return "\\" .. c, i + 2, CONTROL[c]
  elseif c == "s" then
    if bytes then
      return WHITE_BYTES, i + 2
    end
    return in_class and WHITE or "[" .. WHITE .. "]", i + 2
  elseif c == "S" then
    if bytes then
      return none_of(WHITE_BYTES), i + 2
    end
    return in_class and "\\S" or "[^" .. WHITE .. "]", i + 2
  elseif c == "v" then
    return "\\x{B}", i + 2, 11
  elseif c == "0" then
    if sub(p, i + 2, i + 2):match("%d") then
      return nil, "octal escapes are not allowed"
    end
    return "\\x{0}", i + 2, 0
  elseif c:match("%d") then
    if in_class then
      return nil, "a back reference in a character class"
    end
    local digits = p:match("^%d+", i + 1)
    return "\\" .. digits, i + 1 + #digits
  elseif c == "u" then
    local cp, nexti = read_unicode(p, i + 2)
    if not cp then
      return nil, "malformed \\u escape"
    end
    return one(cp), nexti, cp
  elseif c == "x" then
    local digits = sub(p, i + 2, i + 3)
    if not digits:match("^%x%x$") then
      return nil, "malformed \\x escape"
    end
    local cp = tonumber(digits, 16)
    return one(cp), i + 4, cp
  elseif c == "c" then
    local letter = sub(p, i + 2, i + 2)
    if not letter:match("^%a$") then
      return nil, "malformed \\c escape"
    end
    local cp = byte(letter:upper()) % 32
    return hex_escape(cp), i + 3, cp
  elseif c == "p" or c == "P" then
    if bytes then
      return nil, "\\" .. c .. "{...}" .. NO_UTF
    end
    local close = find(p, "}", i + 3, true)
    if sub(p, i + 2, i + 2) ~= "{" or not close then
      return nil, "malformed \\" .. c .. " escape"
    end
    local name = sub(p, i + 3, close - 1)
    if not name:match("^[%w_=]+$") then
      return nil, "malformed \\" .. c .. " escape"
    end
    -- PCRE2 spells "Script=Greek" and "General_Category=Lu" as the bare value, and knows the
    -- general categories only by their short names
    name = name:gsub("^General_Category=", ""):gsub("^gc=", ""):gsub("^Script=", ""):gsub("^sc=", "")
    name = CATEGORIES[name] or name
    return "\\" .. c .. "{" .. name .. "}", close + 1
  elseif c == "k" then
    local name, close = p:match("^<([%a_][%w_]*)>()", i + 2)
    if not name then
      return nil, "malformed \\k escape"
    end
    return "\\k<" .. name .. ">", close
  elseif SYNTAX[c] then
    if c == "-" and not in_class then
      return nil, "\\- outside a character class"
    end
    return "\\" .. c, i + 2, byte(c)
  end
  return nil, "\\" .. c .. " is not an ECMA-262 escape"
end

-- Reads a quantifier at i, if any; returns its text and the next index.
local function quantifier(p, i)
  local c = sub(p, i, i)
  local q, nexti
  if c == "*" or c == "+" or c == "?" then
    q, nexti = c, i + 1
  elseif c == "{" then
    local body, close = p:match("^{(%d+,?%d*)}()", i)
    if not body then
      return nil
    end
    q, nexti = "{" .. body .. "}", close
  else
    return nil
  end
  local after = sub(p, nexti, nexti)
  if after == "?" then
    return q .. "?", nexti + 1
  elseif after == "+" then
    return false, "possessive quantifiers are not ECMA-262"
  end
  return q, nexti
end

-- Reads one member of a class in byte mode at j: its code point (nil for `\\d`, `\\w`, `\\s`), the
-- text of its ASCII part, the alternative for its other characters, and the next index; or nil and
-- a message.
local function class_member(p, j)
  local d = sub(p, j, j)
  if d == "\\" then
    local c = sub(p, j + 1, j + 1)
    if c == "s" then
      return nil, WHITE_ASCII, WHITE_WIDE, j + 2
    elseif c == "S" or c == "D" or c == "W" or c == "p" or c == "P" then
      return false, "\\" .. c .. " in a character class" .. NO_UTF
    end
    local text, nextj, cp = escape(p, j, true, false)
    if not text then
      return false, nextj
    end
    if not cp then
      return nil, text, nil, nextj
    end
    return cp, nil, nil, nextj
  end
  local cp, nextj = read_utf8(p, j)
  if not cp then
    return false, "the pattern isn't UTF-8"
  end
  return cp, nil, nil, nextj
end

-- Translates a class for byte mode, `p[i] == "["`: its ASCII members stay a class, the others
-- become alternatives, and a negated class is one character that matches none of them. Returns
-- the text and the next index, or nil and a message.
local function class_bytes(p, i)
  local negated = sub(p, i + 1, i + 1) == "^"
  local j = negated and i + 2 or i + 1
  local ascii, wide = {}, {}
  while j <= #p do
    if sub(p, j, j) == "]" then
      local alternatives = wide
      if #ascii > 0 then
        table.insert(alternatives, 1, "[" .. concat(ascii) .. "]")
      end
      local all = concat(alternatives, "|")
      if negated then
        return #alternatives > 0 and none_of(all) or ANY, j + 1
      end
      return #alternatives > 0 and "(?:" .. all .. ")" or "(?!)", j + 1
    end
    local cp, text, other, nextj = class_member(p, j)
    if cp == false then
      return nil, text
    end
    if cp and sub(p, nextj, nextj) == "-" and sub(p, nextj + 1, nextj + 1) ~= "]" and nextj + 1 <= #p then
      local hi, hi_text, _, after = class_member(p, nextj + 1)
      if hi == false then
        return nil, hi_text
      elseif not hi then
        return nil, "a class escape in a range"
      elseif hi < cp then
        return nil, "a range out of order"
      elseif hi >= 0x80 then
        return nil, "a range beyond ASCII" .. NO_UTF
      end
      ascii[#ascii + 1] = hex_escape(cp) .. "-" .. hex_escape(hi)
      nextj = after
    elseif cp and cp >= 0x80 then
      wide[#wide + 1] = char_bytes(cp)
    elseif cp then
      ascii[#ascii + 1] = hex_escape(cp)
    else
      ascii[#ascii + 1] = text
      wide[#wide + 1] = other
    end
    j = nextj
  end
  return nil, "unterminated character class"
end

-- Returns the PCRE2 pattern, or nil and a message. `bytes` translates for byte mode.
function M.translate(p, bytes)
  local out = {}
  local i, n = 1, #p
  local depth = 0
  while i <= n do
    local c = sub(p, i, i)
    if c == "\\" then
      local text, nexti = escape(p, i, false, bytes)
      if not text then
        return nil, nexti
      end
      out[#out + 1] = text
      i = nexti
    elseif c == "[" and bytes then
      local text, nexti = class_bytes(p, i)
      if not text then
        return nil, nexti
      end
      out[#out + 1] = text
      i = nexti
    elseif c == "[" then
      local negated = sub(p, i + 1, i + 1) == "^"
      local j = negated and i + 2 or i + 1
      if sub(p, j, j) == "]" then
        out[#out + 1] = negated and "[\\s\\S]" or "(?!)"
        i = j + 1
      else
        local parts = { negated and "[^" or "[" }
        local closed = false
        while j <= n do
          local d = sub(p, j, j)
          if d == "]" then
            closed = true
            j = j + 1
            break
          elseif d == "\\" then
            local text, nextj = escape(p, j, true)
            if not text then
              return nil, nextj
            end
            parts[#parts + 1] = text
            j = nextj
          elseif d == "[" then
            parts[#parts + 1] = "\\["
            j = j + 1
          else
            parts[#parts + 1] = d
            j = j + 1
          end
        end
        if not closed then
          return nil, "unterminated character class"
        end
        parts[#parts + 1] = "]"
        out[#out + 1] = concat(parts)
        i = j
      end
    elseif c == "(" then
      if sub(p, i + 1, i + 1) == "?" then
        local two = sub(p, i + 2, i + 2)
        local three = sub(p, i + 2, i + 3)
        if two == ":" or two == "=" or two == "!" then
          out[#out + 1] = "(?" .. two
          i = i + 3
        elseif three == "<=" or three == "<!" then
          out[#out + 1] = "(?" .. three
          i = i + 4
        elseif two == "<" then
          local name, close = p:match("^<([%a_][%w_]*)>()", i + 2)
          if not name then
            return nil, "malformed group name"
          end
          out[#out + 1] = "(?<" .. name .. ">"
          i = close
        else
          return nil, "(?" .. two .. " is not an ECMA-262 group"
        end
      else
        out[#out + 1] = "("
        i = i + 1
      end
      depth = depth + 1
    elseif c == ")" then
      depth = depth - 1
      if depth < 0 then
        return nil, "unbalanced parenthesis"
      end
      out[#out + 1] = ")"
      i = i + 1
    elseif c == "." then
      out[#out + 1] = bytes and DOT_BYTES or DOT
      i = i + 1
    elseif bytes and byte(c) >= 0x80 then
      local cp, nexti = read_utf8(p, i)
      if not cp then
        return nil, "the pattern isn't UTF-8"
      end
      out[#out + 1] = char_bytes(cp)
      i = nexti
    elseif c == "$" then
      out[#out + 1] = "\\z"
      i = i + 1
    else
      out[#out + 1] = c
      i = i + 1
    end
    -- a quantifier after an atom: refuse the PCRE-only possessive form, and one with nothing to
    -- repeat, which would let PCRE2 read `(*VERB)` and `(*UCP)`
    local q, nexti = quantifier(p, i)
    if q == false then
      return nil, nexti
    elseif q then
      if c == "(" or c == "|" or c == "^" then
        return nil, "nothing to repeat"
      end
      out[#out + 1] = q
      i = nexti
    end
  end
  if depth ~= 0 then
    return nil, "unbalanced parenthesis"
  end
  return concat(out)
end

-- Matchers ---------------------------------------------------------------------------------

local ngx_re = rawget(_G, "ngx") and ngx.re
local rex
if not ngx_re then
  local ok, lib = pcall(require, "rex_pcre2")
  if ok then
    rex = lib
  end
end

-- Whether ngx.re's PCRE has UTF support, found out on first use
local ngx_utf

-- A function `(s) -> true | false | nil, err` that tells whether `s` contains a match of the
-- ECMA-262 pattern `p`, or nil and a message when the pattern can't be used. `bytes` uses byte
-- mode even where PCRE has UTF support (for the specs).
function M.compile(p, bytes)
  if ngx_re and ngx_utf == nil then
    local _, _, utf_err = ngx_re.find("", "a", "jou")
    ngx_utf = utf_err == nil
  end
  bytes = bytes == true or (ngx_re ~= nil and not ngx_utf)
  local translated, err = M.translate(p, bytes)
  if not translated then
    return nil, err
  end
  if ngx_re then
    local re_find = ngx_re.find
    -- "j" JIT, "o" compile once per worker, "u" UTF-8
    local flags = bytes and "jo" or "jou"
    local _, _, compile_err = re_find("", translated, flags)
    if compile_err then
      return nil, compile_err
    end
    return function(s)
      local from, _, match_err = re_find(s, translated, flags)
      if match_err then
        return nil, match_err
      end
      return from ~= nil
    end
  elseif rex then
    local ok, re = pcall(rex.new, translated, bytes and 0 or rex.flags().UTF)
    if not ok then
      return nil, tostring(re)
    end
    return function(s)
      local ok_find, from = pcall(re.find, re, s)
      if not ok_find then
        return nil, tostring(from)
      end
      return from ~= nil
    end
  end
  return nil, "no regular expression engine: run in OpenResty or install lrexlib-pcre2"
end

return M
