/* URI references (RFC 3986, section 5): what `$id` and `$ref` resolve against. A port of the Lua
 * library's uri.lua. */

#include "uri.h"

typedef struct uri_parts {
    apg_str scheme, authority, path, query, fragment;
    bool has_scheme, has_authority, has_query, has_fragment;
} uri_parts;

static bool is_alpha(char c) { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'); }
static bool is_digit(char c) { return c >= '0' && c <= '9'; }

static uri_parts parse(apg_str s)
{
    uri_parts u;
    memset(&u, 0, sizeof u);
    apg_str rest = s;
    if (s.n && is_alpha(s.p[0])) {
        size_t i = 1;
        while (i < s.n
            && (is_alpha(s.p[i]) || is_digit(s.p[i]) || s.p[i] == '+' || s.p[i] == '.'
                || s.p[i] == '-'))
            i++;
        if (i < s.n && s.p[i] == ':') {
            u.has_scheme = true;
            u.scheme = apg_sub(s, 0, i);
            rest = apg_sub(s, i + 1, s.n);
        }
    }
    size_t hash = apg_find_char(rest, '#', 0);
    if (hash != SIZE_MAX) {
        u.has_fragment = true;
        u.fragment = apg_sub(rest, hash + 1, rest.n);
        rest = apg_sub(rest, 0, hash);
    }
    size_t q = apg_find_char(rest, '?', 0);
    if (q != SIZE_MAX) {
        u.has_query = true;
        u.query = apg_sub(rest, q + 1, rest.n);
        rest = apg_sub(rest, 0, q);
    }
    if (rest.n >= 2 && rest.p[0] == '/' && rest.p[1] == '/') {
        size_t slash = apg_find_char(rest, '/', 2);
        u.has_authority = true;
        u.authority = apg_sub(rest, 2, slash == SIZE_MAX ? rest.n : slash);
        rest = slash == SIZE_MAX ? apg_sub(rest, rest.n, rest.n) : apg_sub(rest, slash, rest.n);
    }
    u.path = rest;
    return u;
}

static apg_str remove_dot_segments(apg_arena* a, apg_str path)
{
    bool absolute = path.n && path.p[0] == '/';
    /* segments of path .. "/", without the empty first one of an absolute path */
    apg_str* out = apg_alloc(a, (path.n + 2) * sizeof(apg_str));
    size_t nout = 0;
    /* count the segments to know which is last */
    size_t count = 1;
    for (size_t i = 0; i < path.n; i++)
        if (path.p[i] == '/')
            count++;
    bool trailing = false;
    size_t pos = 0;
    for (size_t k = 0; k < count; k++) {
        size_t stop = apg_find_char(path, '/', pos);
        apg_str seg = apg_sub(path, pos, stop == SIZE_MAX ? path.n : stop);
        pos = stop == SIZE_MAX ? path.n : stop + 1;
        if (k == 0 && absolute)
            continue;
        bool last = k == count - 1;
        if (apg_str_eqz(seg, ".") || apg_str_eqz(seg, "..")) {
            if (apg_str_eqz(seg, "..") && nout > 0)
                nout--;
            trailing = last;
        } else {
            out[nout++] = seg;
            trailing = false;
        }
    }
    apg_buf b;
    apg_buf_init(&b, a, path.n + 2);
    if (absolute)
        apg_buf_addc(&b, '/');
    for (size_t i = 0; i < nout; i++) {
        if (i)
            apg_buf_addc(&b, '/');
        apg_buf_adds(&b, out[i]);
    }
    if (trailing && nout > 0)
        apg_buf_addc(&b, '/');
    apg_buf_cstr(&b);
    return apg_buf_str(&b);
}

static apg_str merge(apg_arena* a, bool base_authority, apg_str base_path, apg_str ref_path)
{
    apg_buf b;
    apg_buf_init(&b, a, base_path.n + ref_path.n + 2);
    if (base_authority && base_path.n == 0) {
        apg_buf_addc(&b, '/');
        apg_buf_adds(&b, ref_path);
        return apg_buf_str(&b);
    }
    size_t last = SIZE_MAX;
    for (size_t i = 0; i < base_path.n; i++)
        if (base_path.p[i] == '/')
            last = i;
    if (last != SIZE_MAX)
        apg_buf_adds(&b, apg_sub(base_path, 0, last + 1));
    apg_buf_adds(&b, ref_path);
    return apg_buf_str(&b);
}

static const char* build(apg_arena* a, const uri_parts* u)
{
    apg_buf b;
    apg_buf_init(&b, a, 64);
    if (u->has_scheme) {
        apg_buf_adds(&b, u->scheme);
        apg_buf_addc(&b, ':');
    }
    if (u->has_authority) {
        apg_buf_add(&b, "//", 2);
        apg_buf_adds(&b, u->authority);
    }
    apg_buf_adds(&b, u->path);
    if (u->has_query) {
        apg_buf_addc(&b, '?');
        apg_buf_adds(&b, u->query);
    }
    if (u->has_fragment) {
        apg_buf_addc(&b, '#');
        apg_buf_adds(&b, u->fragment);
    }
    return apg_buf_cstr(&b);
}

const char* apg_uri_resolve(apg_arena* a, const char* base, apg_str ref)
{
    uri_parts r = parse(ref);
    uri_parts t;
    memset(&t, 0, sizeof t);
    if (r.has_scheme) {
        t = r;
        t.path = remove_dot_segments(a, r.path);
        return build(a, &t);
    }
    uri_parts bu = parse(apg_str_of(base ? base : ""));
    t.has_scheme = bu.has_scheme;
    t.scheme = bu.scheme;
    if (r.has_authority) {
        t.has_authority = true;
        t.authority = r.authority;
        t.path = remove_dot_segments(a, r.path);
        t.has_query = r.has_query;
        t.query = r.query;
    } else {
        t.has_authority = bu.has_authority;
        t.authority = bu.authority;
        if (r.path.n == 0) {
            t.path = bu.path;
            if (r.has_query) {
                t.has_query = true;
                t.query = r.query;
            } else {
                t.has_query = bu.has_query;
                t.query = bu.query;
            }
        } else {
            if (r.path.p[0] == '/') {
                t.path = remove_dot_segments(a, r.path);
            } else if (bu.has_scheme && !bu.has_authority && !(bu.path.n && bu.path.p[0] == '/')) {
                /* a base without a hierarchy, such as a URN: the reference replaces its last
                 * segment */
                t.path = remove_dot_segments(a, merge(a, false, bu.path, r.path));
            } else {
                t.path = remove_dot_segments(a, merge(a, bu.has_authority, bu.path, r.path));
            }
            t.has_query = r.has_query;
            t.query = r.query;
        }
    }
    t.has_fragment = r.has_fragment;
    t.fragment = r.fragment;
    return build(a, &t);
}

apg_str apg_uri_doc(apg_str u)
{
    size_t hash = apg_find_char(u, '#', 0);
    return hash == SIZE_MAX ? u : apg_sub(u, 0, hash);
}

bool apg_uri_fragment(apg_str u, apg_str* frag)
{
    size_t hash = apg_find_char(u, '#', 0);
    if (hash == SIZE_MAX) {
        *frag = (apg_str) { u.p + u.n, 0 };
        return false;
    }
    *frag = apg_sub(u, hash + 1, u.n);
    return true;
}
