/* ECMA-262 regular expressions on PCRE2, translated token by token (never with a chain of
 * substitutions) as the Lua library's regex.lua translates them for UTF mode:
 *
 *   `.`         does not match \n, \r, U+2028 or U+2029
 *   `$`         matches only at the end of the string (`\z`), not before a final newline
 *   `\s`, `\S`  include the Unicode white space and line terminators of ECMA-262
 *   `\uXXXX`, `\u{X}`, `\xHH`, `\0`, `\v`  become `\x{...}` escapes; surrogate pairs combine
 *   `[^]`, `[]` match any character and no character
 *
 * Syntax PCRE accepts but ECMA-262 (with the `u` flag) rejects, such as possessive quantifiers,
 * atomic groups, inline flags and `\A`, `\Z`, `\h`, `\Q`, is refused rather than given PCRE's
 * meaning. One approximation is left: `\S` inside a character class excludes only ASCII white
 * space.
 *
 * Matching is bounded: PCRE2's match limit caps the steps of backtracking, its depth and heap
 * limits the memory of the interpreter, and the JIT runs on a stack of fixed size. A match that
 * reaches a limit fails, and the value is reported as too costly to match. */

#include "regex.h"

#include <stdio.h>

#define WHITE                                                                                      \
    "\\t\\x{0B}\\f \\x{A0}\\x{FEFF}\\n\\r\\x{2028}\\x{2029}\\x{1680}\\x{2000}-\\x{200A}\\x{202F}"  \
    "\\x{205F}\\x{3000}"
#define DOT "[^\\n\\r\\x{2028}\\x{2029}]"

typedef struct category {
    const char* name;
    const char* pcre;
} category;

/* The long names of Unicode general categories ECMA-262 accepts, and PCRE2's short ones */
static const category CATEGORIES[] = {
    { "Letter", "L" },
    { "Cased_Letter", "L&" },
    { "Uppercase_Letter", "Lu" },
    { "Lowercase_Letter", "Ll" },
    { "Titlecase_Letter", "Lt" },
    { "Modifier_Letter", "Lm" },
    { "Other_Letter", "Lo" },
    { "Mark", "M" },
    { "Combining_Mark", "M" },
    { "Nonspacing_Mark", "Mn" },
    { "Spacing_Mark", "Mc" },
    { "Enclosing_Mark", "Me" },
    { "Number", "N" },
    { "Decimal_Number", "Nd" },
    { "digit", "Nd" },
    { "Letter_Number", "Nl" },
    { "Other_Number", "No" },
    { "Punctuation", "P" },
    { "punct", "P" },
    { "Connector_Punctuation", "Pc" },
    { "Dash_Punctuation", "Pd" },
    { "Open_Punctuation", "Ps" },
    { "Close_Punctuation", "Pe" },
    { "Initial_Punctuation", "Pi" },
    { "Final_Punctuation", "Pf" },
    { "Other_Punctuation", "Po" },
    { "Symbol", "S" },
    { "Math_Symbol", "Sm" },
    { "Currency_Symbol", "Sc" },
    { "Modifier_Symbol", "Sk" },
    { "Other_Symbol", "So" },
    { "Separator", "Z" },
    { "Space_Separator", "Zs" },
    { "Line_Separator", "Zl" },
    { "Paragraph_Separator", "Zp" },
    { "Other", "C" },
    { "Control", "Cc" },
    { "cntrl", "Cc" },
    { "Format", "Cf" },
    { "Surrogate", "Cs" },
    { "Private_Use", "Co" },
    { "Unassigned", "Cn" },
    { "LC", "L&" },
};

static bool is_digit(char c) { return c >= '0' && c <= '9'; }
static bool is_alpha(char c) { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'); }
static bool is_word(char c) { return is_alpha(c) || is_digit(c) || c == '_'; }
static int hexval(char c)
{
    if (is_digit(c))
        return c - '0';
    if (c >= 'a' && c <= 'f')
        return c - 'a' + 10;
    if (c >= 'A' && c <= 'F')
        return c - 'A' + 10;
    return -1;
}

static void hex_escape(apg_buf* b, uint32_t cp) { apg_buf_printf(b, "\\x{%X}", cp); }

/* An item of a metered pattern: what it may read beyond what moving the position shows. */
typedef struct item_info {
    size_t at; /* where the item starts in the translated pattern, after its callout */
    uint32_t min; /* its quantifier's minimum; 0 for none */
    uint32_t weight; /* the cost of a byte it reads: 1, more for a large character class */
    uint32_t group; /* a back reference's group, ITEM_UNKNOWN_GROUP for a name; 0 for none */
    apg_str name; /* a named back reference's name */
} item_info;

#define ITEM_UNKNOWN_GROUP UINT32_MAX

typedef struct tr {
    apg_str p;
    apg_buf* out;
    const char* err;
    uint32_t q_min; /* the minimum of the quantifier just read */
    uint32_t group; /* the back reference just written, as item_info.group */
    apg_str name;
} tr;

static char at(const tr* t, size_t i) { return i < t->p.n ? t->p.p[i] : 0; }
static bool has(const tr* t, size_t i) { return i < t->p.n; }

/* Reads `\u` escapes at i (just after the "u"); returns the code point and moves *next, or -1. */
static int64_t read_unicode(const tr* t, size_t i, size_t* next)
{
    if (at(t, i) == '{') {
        size_t close = apg_find_char(t->p, '}', i + 1);
        if (close == SIZE_MAX || close == i + 1)
            return -1;
        int64_t cp = 0;
        for (size_t k = i + 1; k < close; k++) {
            int h = hexval(t->p.p[k]);
            if (h < 0)
                return -1;
            cp = cp * 16 + h;
            if (cp > 0x10FFFF)
                return -1;
        }
        *next = close + 1;
        return cp;
    }
    if (i + 4 > t->p.n)
        return -1;
    int64_t cp = 0;
    for (size_t k = i; k < i + 4; k++) {
        int h = hexval(t->p.p[k]);
        if (h < 0)
            return -1;
        cp = cp * 16 + h;
    }
    size_t n = i + 4;
    /* a high surrogate followed by an escaped low surrogate is one code point */
    if (cp >= 0xD800 && cp <= 0xDBFF && at(t, n) == '\\' && at(t, n + 1) == 'u'
        && n + 6 <= t->p.n) {
        int64_t lo = 0;
        bool ok = true;
        for (size_t k = n + 2; k < n + 6; k++) {
            int h = hexval(t->p.p[k]);
            if (h < 0) {
                ok = false;
                break;
            }
            lo = lo * 16 + h;
        }
        if (ok && lo >= 0xDC00 && lo <= 0xDFFF) {
            *next = n + 6;
            return 0x10000 + (cp - 0xD800) * 0x400 + (lo - 0xDC00);
        }
    }
    *next = n;
    return cp;
}

/* Translates the escape at t->p[i] == '\\'; returns the next index, or SIZE_MAX with t->err. */
static size_t escape(tr* t, size_t i, bool in_class)
{
    apg_buf* b = t->out;
    if (!has(t, i + 1)) {
        t->err = "the pattern ends with a backslash";
        return SIZE_MAX;
    }
    char c = at(t, i + 1);
    switch (c) {
    case 'd':
    case 'D':
    case 'w':
    case 'W':
    case 't':
    case 'n':
    case 'r':
    case 'f':
        apg_buf_addc(b, '\\');
        apg_buf_addc(b, c);
        return i + 2;
    case 'b':
        if (in_class)
            apg_buf_addz(b, "\\x{8}");
        else
            apg_buf_addz(b, "\\b");
        return i + 2;
    case 'B':
        if (in_class) {
            t->err = "\\B in a character class";
            return SIZE_MAX;
        }
        apg_buf_addz(b, "\\B");
        return i + 2;
    case 's':
        apg_buf_addz(b, in_class ? WHITE : "[" WHITE "]");
        return i + 2;
    case 'S':
        apg_buf_addz(b, in_class ? "\\S" : "[^" WHITE "]");
        return i + 2;
    case 'v':
        apg_buf_addz(b, "\\x{B}");
        return i + 2;
    case '0':
        if (is_digit(at(t, i + 2))) {
            t->err = "octal escapes are not allowed";
            return SIZE_MAX;
        }
        apg_buf_addz(b, "\\x{0}");
        return i + 2;
    case 'u': {
        size_t next = 0;
        int64_t cp = read_unicode(t, i + 2, &next);
        if (cp < 0) {
            t->err = "malformed \\u escape";
            return SIZE_MAX;
        }
        hex_escape(b, (uint32_t)cp);
        return next;
    }
    case 'x': {
        int h = hexval(at(t, i + 2)), l = hexval(at(t, i + 3));
        if (!has(t, i + 3) || h < 0 || l < 0) {
            t->err = "malformed \\x escape";
            return SIZE_MAX;
        }
        hex_escape(b, (uint32_t)(h * 16 + l));
        return i + 4;
    }
    case 'c': {
        char letter = at(t, i + 2);
        if (!is_alpha(letter)) {
            t->err = "malformed \\c escape";
            return SIZE_MAX;
        }
        char upper = (letter >= 'a') ? (char)(letter - 32) : letter;
        hex_escape(b, (uint32_t)((unsigned char)upper % 32));
        return i + 3;
    }
    case 'p':
    case 'P': {
        size_t close = apg_find_char(t->p, '}', i + 3);
        if (at(t, i + 2) != '{' || close == SIZE_MAX) {
            t->err = c == 'p' ? "malformed \\p escape" : "malformed \\P escape";
            return SIZE_MAX;
        }
        apg_str name = apg_sub(t->p, i + 3, close);
        if (name.n == 0) {
            t->err = c == 'p' ? "malformed \\p escape" : "malformed \\P escape";
            return SIZE_MAX;
        }
        for (size_t k = 0; k < name.n; k++) {
            if (!is_word(name.p[k]) && name.p[k] != '=') {
                t->err = c == 'p' ? "malformed \\p escape" : "malformed \\P escape";
                return SIZE_MAX;
            }
        }
        /* PCRE2 spells "Script=Greek" and "General_Category=Lu" as the bare value, and knows the
         * general categories only by their short names */
        static const char* const PREFIXES[] = { "General_Category=", "gc=", "Script=", "sc=" };
        for (size_t k = 0; k < sizeof PREFIXES / sizeof PREFIXES[0]; k++)
            if (apg_starts(name, PREFIXES[k]))
                name = apg_sub(name, strlen(PREFIXES[k]), name.n);
        const char* mapped = NULL;
        for (size_t k = 0; k < sizeof CATEGORIES / sizeof CATEGORIES[0]; k++)
            if (apg_str_eqz(name, CATEGORIES[k].name))
                mapped = CATEGORIES[k].pcre;
        apg_buf_addc(b, '\\');
        apg_buf_addc(b, c);
        apg_buf_addc(b, '{');
        if (mapped)
            apg_buf_addz(b, mapped);
        else
            apg_buf_adds(b, name);
        apg_buf_addc(b, '}');
        return close + 1;
    }
    case 'k': {
        size_t j = i + 2;
        if (at(t, j) != '<' || !(is_alpha(at(t, j + 1)) || at(t, j + 1) == '_')) {
            t->err = "malformed \\k escape";
            return SIZE_MAX;
        }
        size_t k = j + 2;
        while (is_word(at(t, k)))
            k++;
        if (at(t, k) != '>') {
            t->err = "malformed \\k escape";
            return SIZE_MAX;
        }
        apg_buf_addz(b, "\\k<");
        apg_buf_adds(b, apg_sub(t->p, j + 1, k));
        apg_buf_addc(b, '>');
        t->group = ITEM_UNKNOWN_GROUP;
        t->name = apg_sub(t->p, j + 1, k);
        return k + 1;
    }
    default:
        break;
    }
    if (is_digit(c)) {
        if (in_class) {
            t->err = "a back reference in a character class";
            return SIZE_MAX;
        }
        size_t k = i + 1;
        uint64_t group = 0;
        while (is_digit(at(t, k))) {
            if (group < ITEM_UNKNOWN_GROUP)
                group = group * 10 + (uint64_t)(at(t, k) - '0');
            k++;
        }
        apg_buf_addc(b, '\\');
        apg_buf_adds(b, apg_sub(t->p, i + 1, k));
        t->group = group && group < ITEM_UNKNOWN_GROUP ? (uint32_t)group : ITEM_UNKNOWN_GROUP;
        return k;
    }
    if (c && strchr("^$\\.*+?()[]{}|/-", c)) {
        if (c == '-' && !in_class) {
            t->err = "\\- outside a character class";
            return SIZE_MAX;
        }
        apg_buf_addc(b, '\\');
        apg_buf_addc(b, c);
        return i + 2;
    }
    t->err = apg_printf(b->arena, "\\%c is not an ECMA-262 escape", c);
    return SIZE_MAX;
}

static uint32_t digits_at(const tr* t, size_t* k)
{
    uint64_t m = 0;
    while (is_digit(at(t, *k))) {
        if (m < UINT32_MAX)
            m = m * 10 + (uint64_t)(at(t, *k) - '0');
        (*k)++;
    }
    return m < UINT32_MAX ? (uint32_t)m : UINT32_MAX;
}

/* Where a quantifier at i ends (i when there is none), with its minimum. */
static size_t quantifier_end(const tr* t, size_t i, uint32_t* min)
{
    char c = at(t, i);
    *min = c == '+' ? 1 : 0;
    if (!has(t, i))
        return i;
    if (c == '*' || c == '+' || c == '?')
        return i + 1;
    if (c != '{')
        return i;
    size_t k = i + 1;
    if (!is_digit(at(t, k)))
        return i;
    uint32_t m = digits_at(t, &k);
    if (at(t, k) == ',') {
        k++;
        (void)digits_at(t, &k);
    }
    if (at(t, k) != '}')
        return i;
    *min = m;
    return k + 1;
}

/* Reads a quantifier at i, if any, and its minimum into t->q_min; returns the next
 * index (i when there is none), or SIZE_MAX with t->err. */
static size_t quantifier(tr* t, size_t i)
{
    size_t next = quantifier_end(t, i, &t->q_min);
    if (next == i)
        return i;
    char after = at(t, next);
    if (has(t, next) && after == '+') {
        t->err = "possessive quantifiers are not ECMA-262";
        return SIZE_MAX;
    }
    apg_buf_adds(t->out, apg_sub(t->p, i, next));
    if (has(t, next) && after == '?') {
        apg_buf_addc(t->out, '?');
        next++;
    }
    return next;
}

/* The bytes of the UTF-8 character whose first byte is c, at most `left`. */
static size_t utf8_len(unsigned char c, size_t left)
{
    size_t n = c < 0xC0 ? 1 : c < 0xE0 ? 2 : c < 0xF0 ? 3 : 4;
    return n < left ? n : left;
}

/* The cost of a byte a translated class reads, against a byte of a scan: PCRE2 tests characters
 * up to U+00FF against a bitmap, and the others against the class's list of characters, ranges
 * and properties past U+00FF one by one. So a class costs one more per 4 entries of that list
 * (a property counts as 2); a range is one entry. */
static uint32_t class_weight(apg_str cls)
{
    uint64_t entries = 0;
    bool in_range = false; /* the entry before a '-' was counted, and so covers this one */
    for (size_t i = 1; i + 1 < cls.n; i++) { /* inside the brackets */
        unsigned char c = (unsigned char)cls.p[i];
        uint64_t entry = 0;
        size_t len = 1;
        if (c >= 0xC0) {
            entry = c >= 0xC4; /* past U+00FF */
            len = utf8_len(c, cls.n - i);
        } else if (c == '\\' && i + 2 < cls.n) {
            char e = cls.p[i + 1];
            len = 2;
            if (e == 'p' || e == 'P' || (e == 'x' && cls.p[i + 2] == '{')) {
                const char* close = memchr(cls.p + i, '}', cls.n - i);
                len = close ? (size_t)(close - (cls.p + i)) + 1 : cls.n - i;
                entry = e == 'x' ? (len > 6 ? 1 : 0) : 2; /* \x{..}: past FF with 3 digits */
            }
        }
        if (in_range) {
            entry = 0;
            in_range = false;
        } else if (entry && i + len + 1 < cls.n && cls.p[i + len] == '-') {
            in_range = true;
            len++; /* the '-' */
        }
        entries += entry;
        i += len - 1;
    }
    uint64_t w = 1 + entries / 4;
    return w < UINT16_MAX ? (uint32_t)w : UINT16_MAX;
}

/* Translates; with `items`, also writes a callout "(?C)" before every item whose work the meter
 * must see (see apg_regex_search) and lists what each may read in `items` (item_info*): every
 * atom and assertion, '^' too, but a literal character that follows another one unquantified
 * within 16 bytes of the last callout (a run of them reads no more than that before it fails),
 * the closing parenthesis of a lookaround, and the end. The callouts make the compiled code
 * larger, so they are kept to these. A literal '{' is escaped and a NUL written as \x{0}, so
 * that neither depends on how a PCRE2 version reads braces or ends the pattern early. */
static const char* translate(apg_arena* a, apg_str p, apg_vec* items, const char** err)
{
    apg_buf out;
    apg_buf_init(&out, a, p.n * 2 + 16);
    tr t = { .p = p, .out = &out };
    size_t i = 0;
    long depth = 0;
    bool after_literal = false; /* the last item was a literal character, unquantified */
    size_t run = 0; /* bytes of literal characters since the last callout */
    apg_buf groups; /* for each open group, 'L' for a lookaround and 'G' for another */
    apg_buf_init(&groups, a, 16);
    while (i < p.n) {
        char c = p.p[i];
        bool literal = c && !strchr("\\[().$|^", c);
        size_t clen = literal ? utf8_len((unsigned char)c, p.n - i) : 1;
        item_info* item = NULL;
        /* a group's closing parenthesis needs no callout of its own, but a lookaround's, whose
         * end moves the position back over what it read */
        bool plain_close = c == ')' && groups.n && groups.p[groups.n - 1] == 'G';
        if (items && c != '|' && !plain_close) { /* '^' too: a repeat backtracks into it */
            uint32_t lo;
            bool quantified = quantifier_end(&t, i + clen, &lo) != i + clen;
            /* a run of literals fails after reading at most 16 bytes past its callout */
            if (!(literal && after_literal && !quantified && run < 16)) {
                run = 0;
                apg_buf_addz(&out, "(?C)");
                item = apg_calloc(a, 1, sizeof(item_info));
                item->at = out.n;
                item->weight = 1;
                apg_vec_push(items, a, item);
            }
            after_literal = literal && !quantified;
            run = after_literal ? run + clen : 0;
        } else {
            after_literal = false;
        }
        size_t start = out.n;
        t.q_min = 0;
        t.group = 0;
        t.name = (apg_str) { NULL, 0 };
        /* a quantifier where an atom should be, at the start or after another quantifier, which
         * PCRE2 refuses as it would without the callout written before it */
        if (c == '{') {
            uint32_t lo;
            if (quantifier_end(&t, i, &lo) != i) {
                *err = "quantifier does not follow a repeatable item";
                return NULL;
            }
        }
        if (c == '\\') {
            i = escape(&t, i, false);
            if (i == SIZE_MAX) {
                *err = t.err;
                return NULL;
            }
        } else if (c == '[') {
            bool negated = at(&t, i + 1) == '^';
            size_t j = negated ? i + 2 : i + 1;
            if (has(&t, j) && at(&t, j) == ']') {
                apg_buf_addz(&out, negated ? "[\\s\\S]" : "(?!)");
                i = j + 1;
            } else {
                apg_buf_addz(&out, negated ? "[^" : "[");
                bool closed = false;
                while (j < p.n) {
                    char d = p.p[j];
                    if (d == ']') {
                        closed = true;
                        j++;
                        break;
                    } else if (d == '\\') {
                        j = escape(&t, j, true);
                        if (j == SIZE_MAX) {
                            *err = t.err;
                            return NULL;
                        }
                    } else if (d == '[') {
                        apg_buf_addz(&out, "\\[");
                        j++;
                    } else if (d == 0) {
                        apg_buf_addz(&out, "\\x{0}");
                        j++;
                    } else {
                        apg_buf_addc(&out, d);
                        j++;
                    }
                }
                if (!closed) {
                    *err = "unterminated character class";
                    return NULL;
                }
                apg_buf_addc(&out, ']');
                i = j;
            }
        } else if (c == '(') {
            bool lookaround = at(&t, i + 1) == '?'
                && (at(&t, i + 2) == '=' || at(&t, i + 2) == '!'
                    || (at(&t, i + 2) == '<' && (at(&t, i + 3) == '=' || at(&t, i + 3) == '!')));
            apg_buf_addc(&groups, lookaround ? 'L' : 'G');
            if (at(&t, i + 1) == '?' && has(&t, i + 1)) {
                char two = at(&t, i + 2);
                char three = at(&t, i + 3);
                if (has(&t, i + 2) && (two == ':' || two == '=' || two == '!')) {
                    apg_buf_addz(&out, "(?");
                    apg_buf_addc(&out, two);
                    i += 3;
                } else if (two == '<' && has(&t, i + 3) && (three == '=' || three == '!')) {
                    apg_buf_addz(&out, "(?<");
                    apg_buf_addc(&out, three);
                    i += 4;
                } else if (two == '<' && has(&t, i + 2)) {
                    size_t k = i + 3;
                    if (!(is_alpha(at(&t, k)) || at(&t, k) == '_')) {
                        *err = "malformed group name";
                        return NULL;
                    }
                    while (is_word(at(&t, k)))
                        k++;
                    if (at(&t, k) != '>') {
                        *err = "malformed group name";
                        return NULL;
                    }
                    apg_buf_addz(&out, "(?<");
                    apg_buf_adds(&out, apg_sub(p, i + 3, k));
                    apg_buf_addc(&out, '>');
                    i = k + 1;
                } else {
                    *err = apg_printf(a, "(?%c is not an ECMA-262 group", two);
                    return NULL;
                }
            } else {
                apg_buf_addc(&out, '(');
                i++;
            }
            depth++;
        } else if (c == ')') {
            if (--depth < 0) {
                *err = "unbalanced parenthesis";
                return NULL;
            }
            groups.n--;
            apg_buf_addc(&out, ')');
            i++;
        } else if (c == '.') {
            apg_buf_addz(&out, DOT);
            i++;
        } else if (c == '$') {
            apg_buf_addz(&out, "\\z");
            i++;
        } else if (c == '{') {
            apg_buf_addz(&out, "\\{");
            i++;
        } else if (c == 0) {
            apg_buf_addz(&out, "\\x{0}");
            i++;
        } else {
            apg_buf_adds(&out, apg_sub(p, i, i + clen));
            i += clen;
        }
        /* a class tests a character past U+00FF against its whole list */
        if (item && c == '[')
            item->weight = class_weight(apg_sub((apg_str) { out.p, out.n }, start, out.n));
        /* a quantifier after an atom: refuse the PCRE-only possessive form, and one with
         * nothing to repeat, which would let PCRE2 read `(*VERB)` and `(*UCP)` */
        size_t q = quantifier(&t, i);
        if (q == SIZE_MAX) {
            *err = t.err;
            return NULL;
        }
        if (q != i && (c == '(' || c == '|' || c == '^')) {
            *err = "nothing to repeat";
            return NULL;
        }
        if (item) {
            item->min = q != i ? t.q_min : 0;
            item->group = t.group;
            item->name = t.name;
        }
        i = q;
    }
    if (depth != 0) {
        *err = "unbalanced parenthesis";
        return NULL;
    }
    if (items)
        apg_buf_addz(&out, "(?C)");
    return apg_buf_cstr(&out);
}

const char* apg_regex_translate(apg_arena* a, apg_str p, const char** err)
{
    return translate(a, p, NULL, err);
}

apg_regex* apg_regex_compile(apg_arena* a, apg_vec* owned, apg_str pattern, const char** err)
{
    apg_vec list = { NULL, 0, 0 };
    const char* translated = translate(a, pattern, &list, err);
    if (!translated)
        return NULL;
    apg_regex* out = apg_calloc(a, 1, sizeof(apg_regex));
    apg_vec_push(owned, a, out);
    int code = 0;
    PCRE2_SIZE offset = 0;
    pcre2_code* re = pcre2_compile(
        (PCRE2_SPTR)translated, PCRE2_ZERO_TERMINATED, PCRE2_UTF, &code, &offset, NULL);
    if (!re) {
        PCRE2_UCHAR message[256];
        pcre2_get_error_message(code, message, sizeof message);
        *err = apg_strdup(a, (const char*)message);
        return NULL;
    }
    out->code = re;
    /* the items that may read more than moving the position shows, in the order of the pattern,
     * found by the position PCRE2 gives their callout */
    size_t count = 0;
    for (size_t i = 0; i < list.n; i++) {
        const item_info* info = list.items[i];
        count += info->min || info->group;
    }
    apg_regex_item* items = apg_calloc(a, count ? count : 1, sizeof(apg_regex_item));
    count = 0;
    for (size_t i = 0; i < list.n; i++) {
        const item_info* info = list.items[i];
        if (info->weight > out->weight)
            out->weight = info->weight;
        if (!info->min && !info->group)
            continue;
        apg_regex_item* it = &items[count++];
        it->at = info->at;
        it->min = info->min;
        it->group = info->group;
        if (info->group == ITEM_UNKNOWN_GROUP && info->name.n) {
            const char* name = apg_strndup(a, info->name.p, info->name.n);
            int number = pcre2_substring_number_from_name(re, (PCRE2_SPTR)name);
            if (number > 0)
                it->group = (uint32_t)number;
        }
    }
    out->items = items;
    out->item_count = count;
    if (!out->weight)
        out->weight = 1;
    /* without the JIT the interpreter runs, with the same limits */
    (void)pcre2_jit_compile(re, PCRE2_JIT_COMPLETE);
    return out;
}

size_t apg_regex_valid(apg_arena* a, apg_str pattern)
{
    const char* err = NULL;
    const char* translated = translate(a, pattern, NULL, &err);
    if (!translated)
        return 0;
    int code = 0;
    PCRE2_SIZE offset = 0;
    pcre2_code* re = pcre2_compile(
        (PCRE2_SPTR)translated, PCRE2_ZERO_TERMINATED, PCRE2_UTF, &code, &offset, NULL);
    if (!re)
        return 0;
    size_t size = 0;
    pcre2_pattern_info(re, PCRE2_INFO_SIZE, &size);
    pcre2_code_free(re);
    return size ? size : 1;
}

void apg_regex_free(apg_regex* re)
{
    if (re && re->code) {
        pcre2_code_free(re->code);
        re->code = NULL;
    }
}

bool apg_regex_scratch_init(apg_regex_scratch* s, const apg_regex_limits* limits)
{
    memset(s, 0, sizeof *s);
    s->data = pcre2_match_data_create(1, NULL);
    s->context = pcre2_match_context_create(NULL);
    if (!s->data || !s->context) {
        apg_regex_scratch_free(s);
        return false;
    }
    pcre2_set_match_limit(s->context, limits->match_limit);
    pcre2_set_depth_limit(s->context, limits->depth_limit);
    pcre2_set_heap_limit(s->context, limits->heap_limit);
    if (limits->jit_stack) {
        s->jit_stack = pcre2_jit_stack_create(
            limits->jit_stack < 32768 ? limits->jit_stack : 32768, limits->jit_stack, NULL);
        if (s->jit_stack)
            pcre2_jit_stack_assign(s->context, NULL, s->jit_stack);
    }
    return true;
}

void apg_regex_scratch_free(apg_regex_scratch* s)
{
    if (s->data)
        pcre2_match_data_free(s->data);
    if (s->context)
        pcre2_match_context_free(s->context);
    if (s->jit_stack)
        pcre2_jit_stack_free(s->jit_stack);
    memset(s, 0, sizeof *s);
}

/* PCRE2 calls this before each item of the pattern the translator marked (see translate). Between
 * two calls PCRE2 runs items without the meter seeing them, so the work there is bounded by what
 * shows: an item that moves the position by d bytes read about d bytes (a scan of a repeat or a
 * lookaround, a comparison with a group, characters a repeat gives back or a lazy one takes), and
 * one that fails without moving read a constant, a run of literals or a character's test, but
 * for a repeat's minimum and a back reference, which the translator recorded. Every byte and every
 * test is priced at the pattern's weight, its costliest class's (see class_weight), whichever item
 * did it, since an item between two calls can't tell which. So every call costs a unit and a test
 * at that weight, and a unit per 16 bytes the position moved since the last call, either way, at
 * that weight; a repeat's minimum, up to 4 bytes a character, and a back reference's group, as
 * many times as it repeats, up to the subject's length, are paid before the item runs. */
static int meter(pcre2_callout_block* b, void* data)
{
    apg_regex_meter* m = data;
    const apg_regex* re = m->re;
    size_t at = b->current_position;
    size_t n = b->subject_length;
    /* PCRE2's skips to where a match can start, to the first attempt and from where an attempt
     * stopped reading forward to the next, are a plain scan that no item did, each past the last,
     * which the entry paid for; a new attempt that starts back where the last one read is charged
     * as any move */
    size_t from = m->last;
    if (!m->started || (b->start_match != m->start && b->start_match > m->last))
        from = b->start_match;
    m->start = b->start_match;
    m->started = true;
    m->last = at;
    uint64_t moved = at > from ? at - from : from - at;
    m->used += 1 + (moved + (re->weight > 1 ? 4 : 0)) * re->weight / 16;
    size_t lo = 0, hi = re->item_count;
    while (lo < hi) {
        size_t mid = lo + (hi - lo) / 2;
        if (re->items[mid].at < b->pattern_position)
            lo = mid + 1;
        else
            hi = mid;
    }
    const apg_regex_item* it
        = lo < re->item_count && re->items[lo].at == b->pattern_position ? &re->items[lo] : NULL;
    if (it && it->group) {
        uint64_t group = n;
        if (it->group != ITEM_UNKNOWN_GROUP) {
            size_t g = it->group;
            group = 0;
            if (g < b->capture_top && b->offset_vector[2 * g] != PCRE2_UNSET)
                group = b->offset_vector[2 * g + 1] - b->offset_vector[2 * g];
        }
        uint64_t reads = group * (it->min > 1 ? it->min : 1);
        m->used += (reads < n ? reads : n) / 16;
    } else if (it && it->min) {
        uint64_t reads = (uint64_t)it->min * 4;
        m->used += (reads < n ? reads : n) * re->weight / 16;
    }
    return m->used > m->allow ? PCRE2_ERROR_CALLOUT : 0;
}

int apg_regex_search(const apg_regex* re, apg_regex_scratch* s, const char* subject, size_t n,
    uint64_t allow, uint64_t* used)
{
    /* the work PCRE2 does without calling the meter, before the first call (checking the subject's
     * UTF-8, skipping to where a match can start) and after the last one (moving on to the next
     * start), is at most a plain scan of the subject, with no class tested: each search pays for
     * it, at a byte's price, before it starts, or isn't started; and so does the call itself,
     * setting up and leaving a match, about 40 ns, priced as a step */
    uint64_t entry = APG_REGEX_ENTRY + (uint64_t)n / 16;
    if (entry > allow) {
        *used = 0;
        return APG_REGEX_LIMIT;
    }
    s->meter = (apg_regex_meter) { .re = re, .allow = allow, .used = entry };
    pcre2_set_callout(s->context, meter, &s->meter);
    int rc = pcre2_match(
        re->code, (PCRE2_SPTR)(subject ? subject : ""), n, 0, 0, s->data, s->context);
    pcre2_set_callout(s->context, NULL, NULL);
    *used = s->meter.used;
    if (rc >= 0)
        return 1;
    if (rc == PCRE2_ERROR_NOMATCH)
        return 0;
    return rc == PCRE2_ERROR_CALLOUT ? APG_REGEX_LIMIT : -1;
}
