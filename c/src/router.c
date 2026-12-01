/* Path templates and routing (router.lua). The Lua library's router has a fast way through its
 * tree (`descend`) that gives the same answers as its whole search; this is the whole search. */

#include "router.h"

typedef struct piece {
    bool param;
    apg_str lit;
} piece;

typedef struct segment {
    bool literal;
    apg_str text; /* a literal segment's text; otherwise the pattern's key: literals and "{}" */
    piece* pieces; /* a segment with parameters */
    size_t npieces;
    bool whole; /* the segment is one parameter */
} segment;

struct apg_template {
    apg_str text;
    segment* segs;
    size_t nsegs;
    apg_str* names;
    size_t nnames;
};

typedef struct route_method {
    apg_str method;
    int op;
} route_method;

struct apg_route {
    apg_template* t;
    route_method* methods;
    size_t nmethods, cap;
    size_t rank;
    const char* allowed;
};

typedef struct node node;

typedef struct param_edge {
    const segment* seg; /* the pattern */
    node* child;
} param_edge;

struct node {
    apg_map lit; /* text -> node* */
    param_edge* params;
    size_t nparams, cap;
    apg_route** routes;
    size_t nroutes, rcap;
};

struct apg_router {
    apg_arena* arena;
    apg_route** routes;
    size_t nroutes, cap;
    node* tree;
    size_t max_params;
};

apg_template* apg_template_parse(apg_arena* a, apg_str text, const char** err)
{
    apg_template* t = apg_calloc(a, 1, sizeof(apg_template));
    t->text = (apg_str) { apg_strndup(a, text.p ? text.p : "", text.n), text.n };
    apg_str rest = t->text;
    if (rest.n && rest.p[0] == '/')
        rest = apg_sub(rest, 1, rest.n);
    if (rest.n && rest.p[rest.n - 1] == '/')
        rest = apg_sub(rest, 0, rest.n - 1);
    if (rest.n == 0)
        return t;
    size_t nsegs = 1, nbraces = 0;
    for (size_t i = 0; i < rest.n; i++) {
        nsegs += rest.p[i] == '/';
        nbraces += rest.p[i] == '{';
    }
    t->segs = apg_calloc(a, nsegs, sizeof(segment));
    t->names = apg_calloc(a, nbraces ? nbraces : 1, sizeof(apg_str));
    size_t start = 0;
    for (size_t s = 0; s < nsegs; s++) {
        size_t slash = apg_find_char(rest, '/', start);
        apg_str text_s = apg_sub(rest, start, slash == SIZE_MAX ? rest.n : slash);
        start = slash == SIZE_MAX ? rest.n : slash + 1;
        segment* seg = &t->segs[t->nsegs++];
        size_t pieces = 0;
        for (size_t i = 0; i < text_s.n; i++)
            pieces += text_s.p[i] == '{';
        seg->pieces = apg_calloc(a, 2 * pieces + 1, sizeof(piece));
        apg_buf key;
        apg_buf_init(&key, a, text_s.n + 4);
        bool literal = true;
        size_t pos = 0;
        while (pos < text_s.n) {
            size_t open = apg_find_char(text_s, '{', pos);
            apg_str lit = apg_sub(text_s, pos, open == SIZE_MAX ? text_s.n : open);
            if (apg_find_char(lit, '}', 0) != SIZE_MAX) {
                *err = "unbalanced braces";
                return NULL;
            }
            if (lit.n) {
                seg->pieces[seg->npieces++] = (piece) { false, lit };
                apg_buf_adds(&key, lit);
            }
            if (open == SIZE_MAX)
                break;
            size_t close = apg_find_char(text_s, '}', open);
            if (close == SIZE_MAX) {
                *err = "unbalanced braces";
                return NULL;
            }
            apg_str name = apg_sub(text_s, open + 1, close);
            if (name.n == 0 || apg_find_char(name, '{', 0) != SIZE_MAX) {
                *err = "empty or nested parameter name";
                return NULL;
            }
            t->names[t->nnames++] = name;
            seg->pieces[seg->npieces++] = (piece) { true, { NULL, 0 } };
            apg_buf_add(&key, "{}", 2);
            literal = false;
            pos = close + 1;
        }
        seg->literal = literal;
        if (literal) {
            seg->text = text_s;
            seg->npieces = 0;
        } else {
            seg->text = (apg_str) { apg_buf_cstr(&key), key.n };
            seg->whole = seg->npieces == 1;
        }
    }
    return t;
}

size_t apg_template_param_count(const apg_template* t) { return t->nnames; }
apg_str apg_template_param(const apg_template* t, size_t i) { return t->names[i]; }

/* < 0 when `a` is more specific than `b` */
static int compare(const apg_template* a, const apg_template* b)
{
    size_t common = a->nsegs < b->nsegs ? a->nsegs : b->nsegs;
    for (size_t i = 0; i < common; i++) {
        bool left = a->segs[i].literal, right = b->segs[i].literal;
        if (left != right)
            return left ? -1 : 1;
    }
    if (a->nsegs != b->nsegs)
        return a->nsegs > b->nsegs ? -1 : 1;
    if (a->nnames != b->nnames)
        return a->nnames < b->nnames ? -1 : 1;
    return 0;
}

static node* new_node(apg_arena* a)
{
    node* n = apg_calloc(a, 1, sizeof(node));
    apg_map_init(&n->lit, false);
    return n;
}

apg_router* apg_router_new(apg_arena* a)
{
    apg_router* r = apg_calloc(a, 1, sizeof(apg_router));
    r->arena = a;
    r->tree = new_node(a);
    return r;
}

#define GROW(arr, n, cap, a)                                                                       \
    do {                                                                                           \
        if ((n) == (cap)) {                                                                        \
            size_t c_ = (cap) ? (cap) * 2 : 4;                                                     \
            void* p_ = apg_alloc((a), c_ * sizeof(*(arr)));                                        \
            if (n)                                                                                 \
                memcpy(p_, (arr), (n) * sizeof(*(arr)));                                           \
            (arr) = p_;                                                                            \
            (cap) = c_;                                                                            \
        }                                                                                          \
    } while (0)

void apg_router_add(apg_router* r, apg_template* t, apg_str method, int op)
{
    apg_arena* a = r->arena;
    for (size_t i = 0; i < r->nroutes; i++) {
        apg_route* route = r->routes[i];
        if (apg_str_eq(route->t->text, t->text)) {
            GROW(route->methods, route->nmethods, route->cap, a);
            route->methods[route->nmethods++] = (route_method) { method, op };
            return;
        }
    }
    apg_route* route = apg_calloc(a, 1, sizeof(apg_route));
    route->t = t;
    GROW(route->methods, route->nmethods, route->cap, a);
    route->methods[route->nmethods++] = (route_method) { method, op };
    GROW(r->routes, r->nroutes, r->cap, a);
    size_t position = r->nroutes;
    while (position > 0 && compare(t, r->routes[position - 1]->t) < 0)
        position--;
    memmove(&r->routes[position + 1], &r->routes[position],
        (r->nroutes - position) * sizeof(apg_route*));
    r->routes[position] = route;
    r->nroutes++;
    if (t->nnames > r->max_params)
        r->max_params = t->nnames;
    node* n = r->tree;
    for (size_t s = 0; s < t->nsegs; s++) {
        const segment* seg = &t->segs[s];
        node* child = NULL;
        if (seg->literal) {
            child = apg_smap_get(&n->lit, seg->text);
            if (!child) {
                child = new_node(a);
                apg_smap_put(&n->lit, a, seg->text, child);
            }
        } else {
            for (size_t p = 0; p < n->nparams && !child; p++)
                if (apg_str_eq(n->params[p].seg->text, seg->text))
                    child = n->params[p].child;
            if (!child) {
                child = new_node(a);
                GROW(n->params, n->nparams, n->cap, a);
                n->params[n->nparams++] = (param_edge) { seg, child };
            }
        }
        n = child;
    }
    GROW(n->routes, n->nroutes, n->rcap, a);
    n->routes[n->nroutes++] = route;
}

void apg_router_seal(apg_router* r)
{
    for (size_t i = 0; i < r->nroutes; i++) {
        apg_route* route = r->routes[i];
        route->rank = i;
        apg_buf b;
        apg_buf_init(&b, r->arena, 32);
        for (size_t m = 0; m < route->nmethods; m++) {
            if (m)
                apg_buf_add(&b, ", ", 2);
            apg_buf_adds(&b, route->methods[m].method);
        }
        route->allowed = apg_buf_cstr(&b);
    }
}

size_t apg_router_max_params(const apg_router* r) { return r->max_params; }
const char* apg_route_allowed(const apg_route* route) { return route->allowed; }

/* Matching ------------------------------------------------------------------------------------ */

/* Matches a segment against a pattern of literals and parameters, as Lua's `^lit([^/]+)lit$`
 * does: each parameter takes the longest non-empty run that lets the rest match. A table of
 * which suffixes the rest of the pattern matches makes it linear in the segment's length for each
 * piece, where backtracking would not be. Writes the captures to `out`; returns their number or
 * -1. */
static long match_segment(apg_arena* scratch, const segment* seg, apg_str s, apg_str* out)
{
    size_t np = seg->npieces, n = s.n;
    /* ok[i * (n + 2) + p]: pieces i.. match s[p..]; any[i * (n + 2) + p]: some p' >= p does */
    size_t w = n + 2;
    uint8_t* ok = apg_calloc(scratch, (np + 1) * w, 1);
    uint8_t* any = apg_calloc(scratch, (np + 1) * w, 1);
    ok[np * w + n] = 1;
    for (size_t p = n + 1; p-- > 0;)
        any[np * w + p] = (uint8_t)(ok[np * w + p] | any[np * w + p + 1]);
    for (size_t i = np; i-- > 0;) {
        const piece* pc = &seg->pieces[i];
        for (size_t p = n + 1; p-- > 0;) {
            uint8_t v = 0;
            if (pc->param) {
                v = p + 1 <= n && any[(i + 1) * w + p + 1];
            } else if (p + pc->lit.n <= n && memcmp(s.p + p, pc->lit.p, pc->lit.n) == 0) {
                v = ok[(i + 1) * w + p + pc->lit.n];
            }
            ok[i * w + p] = v;
            any[i * w + p] = (uint8_t)(v | any[i * w + p + 1]);
        }
    }
    if (!ok[0])
        return -1;
    long ncaps = 0;
    size_t p = 0;
    for (size_t i = 0; i < np; i++) {
        const piece* pc = &seg->pieces[i];
        if (!pc->param) {
            p += pc->lit.n;
            continue;
        }
        size_t e = n;
        while (!ok[(i + 1) * w + e])
            e--;
        out[ncaps++] = apg_sub(s, p, e);
        p = e;
    }
    return ncaps;
}

typedef struct walk_state {
    apg_arena* scratch;
    apg_str method;
    apg_str* segs;
    size_t nsegs;
    apg_str* values;
    apg_str* best_values;
    const apg_route* best_any;
    const apg_route* best_route;
    int best_op;
    size_t best_n;
} walk_state;

static int op_of(const apg_route* route, apg_str method)
{
    for (size_t m = 0; m < route->nmethods; m++)
        if (apg_str_eq(route->methods[m].method, method))
            return route->methods[m].op;
    return -1;
}

/* Recursion is as deep as the deepest template, not as the path. */
static void walk(walk_state* w, const node* n, size_t i, size_t nv)
{
    if (i == w->nsegs) {
        for (size_t r = 0; r < n->nroutes; r++) {
            const apg_route* route = n->routes[r];
            if (!w->best_any || route->rank < w->best_any->rank)
                w->best_any = route;
            if (!w->best_route || route->rank < w->best_route->rank) {
                int op = op_of(route, w->method);
                if (op >= 0) {
                    w->best_route = route;
                    w->best_op = op;
                    w->best_n = nv;
                    memcpy(w->best_values, w->values, nv * sizeof(apg_str));
                }
            }
        }
        return;
    }
    apg_str s = w->segs[i];
    const node* child = apg_smap_get(&n->lit, s);
    if (child)
        walk(w, child, i + 1, nv);
    for (size_t p = 0; p < n->nparams; p++) {
        const param_edge* e = &n->params[p];
        if (e->seg->whole) {
            if (s.n) {
                w->values[nv] = s;
                walk(w, e->child, i + 1, nv + 1);
            }
        } else {
            long k = match_segment(w->scratch, e->seg, s, w->values + nv);
            if (k >= 0)
                walk(w, e->child, i + 1, nv + (size_t)k);
        }
    }
}

void apg_router_search(
    const apg_router* r, apg_arena* scratch, apg_str method, apg_str path, apg_route_match* m)
{
    /* "/" is added where it is missing, one trailing slash dropped; "" and "/" have no segments */
    apg_str rest = path;
    bool lead = rest.n && rest.p[0] == '/';
    size_t len = rest.n + (lead ? 0 : 1);
    if (len > 1 && rest.n && rest.p[rest.n - 1] == '/')
        rest.n--, len--;
    walk_state w;
    memset(&w, 0, sizeof w);
    w.scratch = scratch;
    w.method = method;
    if (len > 1) {
        apg_str body = lead ? apg_sub(rest, 1, rest.n) : rest;
        size_t count = 1;
        for (size_t i = 0; i < body.n; i++)
            count += body.p[i] == '/';
        w.segs = apg_alloc(scratch, count * sizeof(apg_str));
        size_t start = 0;
        for (size_t s = 0; s < count; s++) {
            size_t slash = apg_find_char(body, '/', start);
            w.segs[w.nsegs++] = apg_sub(body, start, slash == SIZE_MAX ? body.n : slash);
            start = slash == SIZE_MAX ? body.n : slash + 1;
        }
    }
    size_t room = r->max_params ? r->max_params : 1;
    w.values = apg_alloc(scratch, room * sizeof(apg_str));
    w.best_values = m->caps;
    w.best_op = -1;
    walk(&w, r->tree, 0, 0);
    m->ncaps = 0;
    m->op = -1;
    m->route = NULL;
    if (!w.best_any) {
        m->status = APG_ROUTE_NOT_FOUND;
        return;
    }
    if (!w.best_route) {
        m->status = APG_ROUTE_METHOD_NOT_ALLOWED;
        m->route = w.best_any;
        return;
    }
    m->status = APG_ROUTE_FOUND;
    m->op = w.best_op;
    m->route = w.best_route;
    m->ncaps = w.best_n;
}
