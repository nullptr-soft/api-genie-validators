/* A strict JSON parser (RFC 8259) into the value model of internal.h, and a writer.
 *
 * Containers are parsed recursively, at most `max_depth` deep. The members of the open
 * containers wait on one shared stack; when a container closes, its members move into the arena
 * in one piece, so arrays and objects are contiguous and nothing is copied twice. */

#include "internal.h"

#include <locale.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>

typedef struct parser {
    const char* p;
    const char* start;
    const char* end;
    apg_arena* arena;
    apg_json_stack* stack;
    const apg_json_options* opt;
    int depth;
    char* err;
    size_t errn;
    bool failed;
} parser;

static void fail_at(parser* ps, const char* what)
{
    if (!ps->failed) {
        ps->failed = true;
        snprintf(ps->err, ps->errn, "%s at character %zu", what, (size_t)(ps->p - ps->start) + 1);
    }
}

static void skip_ws(parser* ps)
{
    while (ps->p < ps->end) {
        char c = *ps->p;
        if (c != ' ' && c != '\t' && c != '\n' && c != '\r')
            break;
        ps->p++;
    }
}

static void stack_push(parser* ps, const apg_value* v)
{
    apg_json_stack* st = ps->stack;
    if (st->n == st->cap) {
        size_t cap = st->cap ? st->cap * 2 : 64;
        if (cap > SIZE_MAX / sizeof(apg_value))
            apg_arena_fail(ps->arena);
        apg_value* items = realloc(st->items, cap * sizeof(apg_value));
        if (!items)
            apg_arena_fail(ps->arena);
        st->items = items;
        st->cap = cap;
    }
    st->items[st->n++] = *v;
}

apg_temp* apg_temp_new(size_t block)
{
    apg_temp* t = calloc(1, sizeof(apg_temp));
    if (t)
        apg_arena_init(&t->arena, block, 0);
    return t;
}

void apg_temp_free(apg_temp* t)
{
    if (!t)
        return;
    apg_json_stack_free(&t->stack);
    apg_arena_free(&t->arena);
    free(t);
}

void apg_json_stack_free(apg_json_stack* stack)
{
    free(stack->items);
    stack->items = NULL;
    stack->n = stack->cap = 0;
}

static int hexval(char c)
{
    if (c >= '0' && c <= '9')
        return c - '0';
    if (c >= 'a' && c <= 'f')
        return c - 'a' + 10;
    if (c >= 'A' && c <= 'F')
        return c - 'A' + 10;
    return -1;
}

static int read_hex4(const char* p)
{
    int v = 0;
    for (int i = 0; i < 4; i++) {
        int h = hexval(p[i]);
        if (h < 0)
            return -1;
        v = v * 16 + h;
    }
    return v;
}

static bool parse_string(parser* ps, apg_value* out)
{
    /* ps->p is just past the opening quote */
    const char* s = ps->p;
    const char* q = s;
    bool escaped = false;
    while (q < ps->end) {
        unsigned char c = (unsigned char)*q;
        if (c == '"')
            break;
        if (c == '\\') {
            escaped = true;
            if (ps->end - q < 2) {
                q = ps->end;
                break;
            }
            q += 2;
            continue;
        }
        if (c < 0x20) {
            ps->p = q;
            fail_at(ps, "a control character in a string");
            return false;
        }
        q++;
    }
    if (q >= ps->end) {
        ps->p = ps->end;
        fail_at(ps, "an unterminated string");
        return false;
    }
    size_t raw = (size_t)(q - s);
    if (raw > UINT32_MAX) {
        fail_at(ps, "a string longer than 4 GiB");
        return false;
    }
    out->type = APG_STRING;
    if (!escaped) {
        out->len = (uint32_t)raw;
        out->u.s = ps->opt->copy_strings ? apg_strndup(ps->arena, s, raw) : s;
        ps->p = q + 1;
        return true;
    }
    /* unescaping never makes a string longer */
    char* buf = apg_alloc(ps->arena, raw + 1);
    size_t o = 0;
    const char* r = s;
    while (r < q) {
        char c = *r;
        if (c != '\\') {
            buf[o++] = c;
            r++;
            continue;
        }
        char e = r[1];
        r += 2;
        switch (e) {
        case '"':
            buf[o++] = '"';
            break;
        case '\\':
            buf[o++] = '\\';
            break;
        case '/':
            buf[o++] = '/';
            break;
        case 'b':
            buf[o++] = '\b';
            break;
        case 'f':
            buf[o++] = '\f';
            break;
        case 'n':
            buf[o++] = '\n';
            break;
        case 'r':
            buf[o++] = '\r';
            break;
        case 't':
            buf[o++] = '\t';
            break;
        case 'u': {
            if (q - r < 4 || read_hex4(r) < 0) {
                ps->p = r - 2;
                fail_at(ps, "an invalid \\u escape");
                return false;
            }
            uint32_t cp = (uint32_t)read_hex4(r);
            r += 4;
            if (cp >= 0xDC00 && cp <= 0xDFFF) {
                ps->p = r - 6;
                fail_at(ps, "a lone low surrogate");
                return false;
            }
            if (cp >= 0xD800 && cp <= 0xDBFF) {
                int lo = (q - r >= 6 && r[0] == '\\' && r[1] == 'u') ? read_hex4(r + 2) : -1;
                if (lo < 0xDC00 || lo > 0xDFFF) {
                    ps->p = r - 6;
                    fail_at(ps, "a high surrogate without its low surrogate");
                    return false;
                }
                cp = 0x10000 + ((cp - 0xD800) << 10) + ((uint32_t)lo - 0xDC00);
                r += 6;
            }
            /* at most 6 escaped bytes become at most 4 */
            if (cp < 0x80) {
                buf[o++] = (char)cp;
            } else if (cp < 0x800) {
                buf[o++] = (char)(0xC0 | (cp >> 6));
                buf[o++] = (char)(0x80 | (cp & 0x3F));
            } else if (cp < 0x10000) {
                buf[o++] = (char)(0xE0 | (cp >> 12));
                buf[o++] = (char)(0x80 | ((cp >> 6) & 0x3F));
                buf[o++] = (char)(0x80 | (cp & 0x3F));
            } else {
                buf[o++] = (char)(0xF0 | (cp >> 18));
                buf[o++] = (char)(0x80 | ((cp >> 12) & 0x3F));
                buf[o++] = (char)(0x80 | ((cp >> 6) & 0x3F));
                buf[o++] = (char)(0x80 | (cp & 0x3F));
            }
            break;
        }
        default:
            ps->p = r - 2;
            fail_at(ps, "an invalid escape");
            return false;
        }
    }
    buf[o] = 0;
    out->len = (uint32_t)o;
    out->u.s = buf;
    ps->p = q + 1;
    return true;
}

/* The C library reads numbers in the current locale; JSON's decimal point is always '.'. */
bool apg_parse_double(const char* s, size_t n, double* out)
{
    char small[64];
    char* text = small;
    char* heap = NULL;
    if (n >= sizeof small) {
        heap = malloc(n + 1);
        if (!heap)
            return false;
        text = heap;
    }
    memcpy(text, s, n);
    text[n] = 0;
    const char* point = localeconv()->decimal_point;
    if (point && point[0] && point[0] != '.' && !point[1]) {
        char* dot = memchr(text, '.', n);
        if (dot)
            *dot = point[0];
    }
    char* endp = NULL;
    double v = strtod(text, &endp);
    bool ok = endp == text + n;
    free(heap);
    if (ok)
        *out = v;
    return ok;
}

static bool parse_number(parser* ps, apg_value* out)
{
    const char* s = ps->p;
    const char* r = s;
    const char* e = ps->end;
    if (r < e && *r == '-')
        r++;
    if (r >= e || *r < '0' || *r > '9') {
        ps->p = r;
        fail_at(ps, "an invalid number");
        return false;
    }
    if (*r == '0') {
        r++;
    } else {
        while (r < e && *r >= '0' && *r <= '9')
            r++;
    }
    if (r < e && *r == '.') {
        r++;
        if (r >= e || *r < '0' || *r > '9') {
            ps->p = r;
            fail_at(ps, "an invalid number");
            return false;
        }
        while (r < e && *r >= '0' && *r <= '9')
            r++;
    }
    if (r < e && (*r == 'e' || *r == 'E')) {
        r++;
        if (r < e && (*r == '+' || *r == '-'))
            r++;
        if (r >= e || *r < '0' || *r > '9') {
            ps->p = r;
            fail_at(ps, "an invalid number");
            return false;
        }
        while (r < e && *r >= '0' && *r <= '9')
            r++;
    }
    double v;
    /* a short integer needs no strtod */
    size_t len = (size_t)(r - s);
    bool simple = len <= 15;
    for (const char* t = s; simple && t < r; t++)
        simple = (*t >= '0' && *t <= '9') || (t == s && *t == '-');
    if (simple) {
        int64_t acc = 0;
        for (const char* t = (*s == '-') ? s + 1 : s; t < r; t++)
            acc = acc * 10 + (*t - '0');
        v = (*s == '-') ? -(double)acc : (double)acc;
    } else if (!apg_parse_double(s, len, &v)) {
        fail_at(ps, "an invalid number");
        return false;
    }
    out->type = APG_NUMBER;
    out->len = 0;
    out->u.n = v;
    ps->p = r;
    return true;
}

static bool parse_value(parser* ps, apg_value* out);

static bool match_word(parser* ps, const char* word, size_t n)
{
    if ((size_t)(ps->end - ps->p) < n || memcmp(ps->p, word, n) != 0) {
        fail_at(ps, "an invalid token");
        return false;
    }
    ps->p += n;
    return true;
}

/* Moves the members from `start` on off the stack into the arena. */
static apg_value* settle(parser* ps, size_t start)
{
    size_t n = ps->stack->n - start;
    apg_value* items = NULL;
    if (n) {
        if (n > SIZE_MAX / sizeof(apg_value))
            apg_arena_fail(ps->arena);
        items = apg_alloc(ps->arena, n * sizeof(apg_value));
        memcpy(items, ps->stack->items + start, n * sizeof(apg_value));
    }
    ps->stack->n = start;
    return items;
}

/* Keeps one member per key: the first one's place, the last one's value. */
static uint32_t dedupe(parser* ps, apg_value* items, uint32_t count)
{
    if (count < 2)
        return count;
    bool* dropped = NULL;
    uint32_t drops = 0;
    if (count <= 16) {
        for (uint32_t i = 1; i < count; i++) {
            apg_value* k = &items[2 * i];
            for (uint32_t j = 0; j < i; j++) {
                apg_value* kj = &items[2 * j];
                if ((dropped && dropped[j]) || kj->len != k->len
                    || memcmp(kj->u.s, k->u.s, k->len) != 0)
                    continue;
                items[2 * j + 1] = items[2 * i + 1];
                if (!dropped)
                    dropped = apg_calloc(ps->arena, count, sizeof(bool));
                dropped[i] = true;
                drops++;
                break;
            }
        }
    } else {
        apg_map seen;
        apg_map_init(&seen, false);
        for (uint32_t i = 0; i < count; i++) {
            apg_value* k = &items[2 * i];
            apg_map_entry* e = apg_map_find(&seen, k->len ? k->u.s : "", k->len);
            if (e) {
                uint32_t j = (uint32_t)(uintptr_t)e->value;
                items[2 * j + 1] = items[2 * i + 1];
                if (!dropped)
                    dropped = apg_calloc(ps->arena, count, sizeof(bool));
                dropped[i] = true;
                drops++;
            } else {
                apg_map_put(&seen, ps->arena, k->len ? k->u.s : "", k->len, (void*)(uintptr_t)i);
            }
        }
    }
    if (!drops)
        return count;
    uint32_t o = 0;
    for (uint32_t i = 0; i < count; i++) {
        if (dropped[i])
            continue;
        items[2 * o] = items[2 * i];
        items[2 * o + 1] = items[2 * i + 1];
        o++;
    }
    return o;
}

static bool parse_container(parser* ps, apg_value* out, bool object)
{
    if (++ps->depth > ps->opt->max_depth) {
        fail_at(ps, "too many nested arrays and objects");
        return false;
    }
    ps->p++; /* past [ or { */
    size_t start = ps->stack->n;
    char close = object ? '}' : ']';
    skip_ws(ps);
    if (ps->p < ps->end && *ps->p == close) {
        ps->p++;
    } else {
        for (;;) {
            apg_value v;
            if (object) {
                skip_ws(ps);
                if (ps->p >= ps->end || *ps->p != '"') {
                    fail_at(ps, "expected a string key");
                    return false;
                }
                ps->p++;
                if (!parse_string(ps, &v))
                    return false;
                stack_push(ps, &v);
                skip_ws(ps);
                if (ps->p >= ps->end || *ps->p != ':') {
                    fail_at(ps, "expected ':'");
                    return false;
                }
                ps->p++;
            }
            if (!parse_value(ps, &v))
                return false;
            stack_push(ps, &v);
            skip_ws(ps);
            if (ps->p < ps->end && *ps->p == ',') {
                ps->p++;
                continue;
            }
            if (ps->p < ps->end && *ps->p == close) {
                ps->p++;
                break;
            }
            fail_at(ps, object ? "expected ',' or '}'" : "expected ',' or ']'");
            return false;
        }
    }
    size_t n = ps->stack->n - start;
    size_t count = object ? n / 2 : n;
    if (count > UINT32_MAX) {
        fail_at(ps, "too many members");
        return false;
    }
    out->type = object ? APG_OBJECT : APG_ARRAY;
    out->u.items = settle(ps, start);
    out->len = (uint32_t)count;
    if (object)
        out->len = dedupe(ps, out->u.items, out->len);
    ps->depth--;
    return true;
}

static bool parse_value(parser* ps, apg_value* out)
{
    skip_ws(ps);
    if (ps->p >= ps->end) {
        fail_at(ps, "expected a value");
        return false;
    }
    switch (*ps->p) {
    case '{':
        return parse_container(ps, out, true);
    case '[':
        return parse_container(ps, out, false);
    case '"':
        ps->p++;
        return parse_string(ps, out);
    case 't':
        out->type = APG_TRUE;
        out->len = 0;
        return match_word(ps, "true", 4);
    case 'f':
        out->type = APG_FALSE;
        out->len = 0;
        return match_word(ps, "false", 5);
    case 'n':
        out->type = APG_NULL;
        out->len = 0;
        return match_word(ps, "null", 4);
    default:
        if (*ps->p == '-' || (*ps->p >= '0' && *ps->p <= '9'))
            return parse_number(ps, out);
        fail_at(ps, "expected a value");
        return false;
    }
}

apg_value* apg_json_parse(apg_arena* a, apg_json_stack* stack, const char* text, size_t n,
    const apg_json_options* opt, char* err, size_t errn)
{
    if (!text) {
        text = "";
        n = 0;
    }
    parser ps = { text, text, text + n, a, stack, opt, 0, err, errn, false };
    if (errn)
        err[0] = 0;
    stack->n = 0;
    apg_value v;
    if (!parse_value(&ps, &v)) {
        stack->n = 0;
        return NULL;
    }
    skip_ws(&ps);
    if (ps.p != ps.end) {
        fail_at(&ps, "unexpected text after the value");
        return NULL;
    }
    apg_value* out = apg_alloc(a, sizeof(apg_value));
    *out = v;
    return out;
}

/* Writing ---------------------------------------------------------------------------------- */

static void write_string(apg_buf* b, const char* s, size_t n)
{
    apg_buf_addc(b, '"');
    for (size_t i = 0; i < n; i++) {
        unsigned char c = (unsigned char)s[i];
        switch (c) {
        case '"':
            apg_buf_add(b, "\\\"", 2);
            break;
        case '\\':
            apg_buf_add(b, "\\\\", 2);
            break;
        case '\n':
            apg_buf_add(b, "\\n", 2);
            break;
        case '\r':
            apg_buf_add(b, "\\r", 2);
            break;
        case '\t':
            apg_buf_add(b, "\\t", 2);
            break;
        default:
            if (c < 0x20)
                apg_buf_printf(b, "\\u%04x", c);
            else
                apg_buf_addc(b, (char)c);
        }
    }
    apg_buf_addc(b, '"');
}

void apg_json_write(apg_buf* b, const apg_value* v)
{
    switch (v->type) {
    case APG_NULL:
        apg_buf_add(b, "null", 4);
        break;
    case APG_TRUE:
        apg_buf_add(b, "true", 4);
        break;
    case APG_FALSE:
        apg_buf_add(b, "false", 5);
        break;
    case APG_NUMBER:
        /* a number too large for a double (1e400) was read as an infinity: written so that it
           reads back as one */
        if (isinf(v->u.n))
            apg_buf_addz(b, v->u.n > 0 ? "1e999" : "-1e999");
        else if (apg_is_integer(v->u.n) && fabs(v->u.n) < 1e15)
            apg_buf_printf(b, "%.0f", v->u.n);
        else
            apg_buf_printf(b, "%.17g", v->u.n);
        break;
    case APG_STRING:
        write_string(b, v->u.s, v->len);
        break;
    case APG_ARRAY:
        apg_buf_addc(b, '[');
        for (uint32_t i = 0; i < v->len; i++) {
            if (i)
                apg_buf_addc(b, ',');
            apg_json_write(b, apg_item_at(v, i));
        }
        apg_buf_addc(b, ']');
        break;
    case APG_OBJECT:
        apg_buf_addc(b, '{');
        for (uint32_t i = 0; i < v->len; i++) {
            if (i)
                apg_buf_addc(b, ',');
            const apg_value* k = apg_key_at(v, i);
            write_string(b, k->u.s, k->len);
            apg_buf_addc(b, ':');
            apg_json_write(b, apg_member_at(v, i));
        }
        apg_buf_addc(b, '}');
        break;
    default:
        break;
    }
}
