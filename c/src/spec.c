/* The operations of an OpenAPI 3.x or Swagger 2.0 document, and the validation of HTTP requests
 * and responses against them: a port of the Lua library's spec.lua, with the same rules, error
 * codes and messages.
 *
 * A request is matched to an operation by its path below one of the servers' paths (Swagger's
 * `basePath`) or below none, then its path, query, header and cookie parameters are read in their
 * styles and validated, then its body is read by its Content-Type (JSON, form, multipart, text)
 * and validated against the media type's schema. A response is checked against the response its
 * operation declares for the status (the exact code, then a range like 2XX, then default): its
 * headers, Content-Type and body.
 *
 * Swagger 2.0 documents are read as their conversion to OpenAPI 3 reads them: `body` parameters
 * become the request body (one media type per non-form `consumes` entry, application/json
 * without), `formData` parameters an object schema of a form or multipart body, and
 * `collectionFormat` a style.
 *
 * Compiling keeps nothing of the document: the schemas are compiled, and what reading parameters
 * and forms needs of them is worked out into facts (params.h). */

#include <stdio.h>
#include <stdlib.h>

#include "context.h"
#include "media.h"
#include "params.h"
#include "router.h"

#define GENERATED "x-apigenie-generated"

/* The model ------------------------------------------------------------------------------------ */

typedef struct sp_schema {
    const char* name; /* "request:/paths/..." while building */
    const apg_node* node; /* NULL when it couldn't be compiled */
    uint32_t root_resource;
} sp_schema;

typedef struct sp_media {
    const char* key;
    const apg_media* media; /* NULL when the key isn't a media type */
    int schema; /* index in schemas, or -1 */
    const apg_value* schema_value; /* while building */
    const apg_facts* facts; /* a form's or multipart body's schema */
} sp_media;

typedef struct sp_content {
    sp_media* items;
    const apg_media** medias; /* items[i].media, for apg_media_match */
    size_t n;
} sp_content;

typedef struct sp_body {
    bool required;
    sp_content content;
} sp_body;

typedef struct sp_header {
    const char* name;
    const char* location; /* "response.header.<name>" */
    bool required;
    int schema;
    const apg_value* schema_value;
    const apg_facts* facts;
} sp_header;

typedef struct sp_response {
    const char* key;
    int status; /* the code, or 0 */
    int range; /* 2 for "2XX", or 0 */
    const sp_content* content;
    const sp_header* const* headers;
    size_t nheaders;
} sp_response;

typedef struct sp_param {
    apg_param_rules rules;
    bool required;
    bool deprecated;
    int schema;
    const apg_value* schema_value;
    const char* location; /* "query.limit" */
    apg_map
        direct_props; /* the properties of the resolved schema: names reject_unknown_query takes */
} sp_param;

typedef struct sp_op {
    const char* method;
    const char* path;
    const char* operation_id;
    bool deprecated;
    const char* pointer;
    sp_param** params;
    size_t nparams;
    int* capture_of; /* for each parameter, its capture, or -1 */
    sp_body* body;
    sp_response** responses;
    size_t nresponses;
    const char** request_headers;
    size_t nrequest_headers;
    const char** response_headers;
    size_t nresponse_headers;
} sp_op;

struct apg_spec {
    apg_arena arena;
    apg_compiled compiled;
    char version[4];
    const char* problems;
    sp_op** ops;
    size_t nops;
    sp_schema* schemas;
    size_t nschemas;
    apg_router* router;
    apg_str* bases; /* longest first */
    size_t nbases;
    bool reject_unknown_query;
    bool all_errors;
};

/* Building ------------------------------------------------------------------------------------- */

typedef struct builder {
    apg_arena* out; /* the spec's */
    apg_arena* tmp; /* the document's, freed after compiling */
    const apg_value* doc;
    bool swagger;
    apg_vec problems; /* char* */
    apg_map schema_index; /* name -> 1 + index */
    apg_vec schemas; /* sp_schema* */
    apg_map built; /* shared records by kind and pointer */
    apg_vec generated; /* apg_value*: Swagger schemas made for parameters */
    apg_vec params_all; /* sp_param* whose facts are worked out at the end */
    apg_vec media_all; /* sp_media* */
    apg_vec headers_all; /* sp_header* */
} builder;

static void problem(builder* b, const char* message)
{
    apg_vec_push(&b->problems, b->tmp, (void*)message);
}

static const char* keep(builder* b, apg_str s) { return apg_strndup(b->out, s.p ? s.p : "", s.n); }

static const char* esc(builder* b, apg_str token)
{
    apg_buf buf;
    apg_buf_init(&buf, b->tmp, token.n + 8);
    apg_pointer_escape(&buf, token);
    return apg_buf_cstr(&buf);
}

static int cmp_str(const void* x, const void* y)
{
    apg_str a = *(const apg_str*)x, c = *(const apg_str*)y;
    size_t n = a.n < c.n ? a.n : c.n;
    int r = n ? memcmp(a.p, c.p, n) : 0;
    if (r)
        return r;
    return a.n < c.n ? -1 : a.n > c.n ? 1 : 0;
}

/* An object's keys in byte order, as Lua's sorted_keys gives them. */
static apg_str* sorted_keys(builder* b, const apg_value* o, size_t* n)
{
    *n = apg_is_object(o) ? o->len : 0;
    apg_str* keys = apg_alloc(b->tmp, (*n ? *n : 1) * sizeof(apg_str));
    for (size_t i = 0; i < *n; i++)
        keys[i] = apg_vstr(apg_key_at(o, i));
    qsort(keys, *n, sizeof(apg_str), cmp_str);
    return keys;
}

/* Follows a local `$ref` chain of a non-schema object: the object and its pointer in *ptr, or
 * NULL and a message in *ptr. */
static const apg_value* deref(builder* b, const apg_value* node, const char** ptr)
{
    int hops = 0;
    while (apg_is_object(node)) {
        const apg_value* ref = apg_get(node, "$ref");
        if (!apg_is_string(ref))
            break;
        apg_str r = apg_vstr(ref);
        if (r.n == 0 || r.p[0] != '#') {
            *ptr = apg_printf(b->tmp,
                "'%.*s' is in another document; bundle the document with `apigenie bundle` first",
                (int)r.n, r.p);
            return NULL;
        }
        hops++;
        if (hops > 32) {
            *ptr = apg_printf(b->tmp, "'%.*s' is a cycle of references", (int)r.n, r.p);
            return NULL;
        }
        apg_str p = apg_percent_decode(b->tmp, apg_sub(r, 1, r.n), false);
        *ptr = apg_strndup(b->tmp, p.p, p.n);
        node = apg_pointer_get(b->doc, p);
        if (!node) {
            *ptr = apg_printf(b->tmp, "'%.*s' points to nothing", (int)r.n, r.p);
            return NULL;
        }
    }
    return node;
}

/* Registers the schema at `ptr` to be compiled for `usage` ("request" or "response"); returns its
 * index. */
static int schema_at(builder* b, const char* ptr, const char* usage)
{
    const char* name = apg_printf(b->tmp, "%s:%s", usage, ptr);
    apg_str key = apg_str_of(name);
    void* known = apg_smap_get(&b->schema_index, key);
    if (known)
        return (int)(uintptr_t)known - 1;
    sp_schema* s = apg_calloc(b->tmp, 1, sizeof(sp_schema));
    s->name = name;
    apg_vec_push(&b->schemas, b->tmp, s);
    apg_smap_put(&b->schema_index, b->tmp, key, (void*)(uintptr_t)b->schemas.n);
    return (int)b->schemas.n - 1;
}

static void* built_get(builder* b, const char* key)
{
    return apg_smap_get(&b->built, apg_str_of(key));
}
static void built_put(builder* b, const char* key, void* v)
{
    apg_smap_put(&b->built, b->tmp, apg_str_of(key), v);
}

/* What building a shared record reported, to report again where the record is used again. */
typedef struct reported {
    char** items;
    size_t n;
} reported;

static reported* problems_since(builder* b, size_t mark)
{
    reported* r = apg_calloc(b->tmp, 1, sizeof(reported));
    r->n = b->problems.n - mark;
    r->items = NULL;
    if (r->n) {
        r->items = apg_alloc(b->tmp, r->n * sizeof(char*));
        memcpy(r->items, b->problems.items + mark, r->n * sizeof(char*));
    }
    return r;
}

static void report_again(builder* b, const reported* r)
{
    for (size_t i = 0; r && i < r->n; i++)
        problem(b, r->items[i]);
}

/* A schema value made for Swagger 2.0: an object of the given members. */
typedef struct objw {
    apg_value* items;
    size_t n, cap;
} objw;

static void objw_set(apg_arena* a, objw* o, const char* key, const apg_value* v)
{
    for (size_t i = 0; i < o->n; i++) {
        if (apg_str_eqz(apg_vstr(&o->items[2 * i]), key)) {
            o->items[2 * i + 1] = *v;
            return;
        }
    }
    if (o->n == o->cap) {
        size_t cap = o->cap ? o->cap * 2 : 8;
        apg_value* items = apg_alloc(a, 2 * cap * sizeof(apg_value));
        if (o->n)
            memcpy(items, o->items, 2 * o->n * sizeof(apg_value));
        o->items = items;
        o->cap = cap;
    }
    apg_value* k = &o->items[2 * o->n];
    memset(k, 0, sizeof *k);
    k->type = APG_STRING;
    k->len = (uint32_t)strlen(key);
    k->u.s = key;
    o->items[2 * o->n + 1] = *v;
    o->n++;
}

static apg_value* objw_done(apg_arena* a, const objw* o)
{
    apg_value* v = apg_calloc(a, 1, sizeof(apg_value));
    v->type = APG_OBJECT;
    v->len = (uint32_t)o->n;
    v->u.items = o->items;
    return v;
}

static apg_value* string_of(apg_arena* a, const char* s)
{
    apg_value* v = apg_calloc(a, 1, sizeof(apg_value));
    v->type = APG_STRING;
    v->len = (uint32_t)strlen(s);
    v->u.s = s;
    return v;
}

/* Swagger 2.0 parameter keywords that move into the parameter's schema */
static const char* const SCHEMA_KEYWORDS[] = { "type", "format", "items", "default", "maximum",
    "exclusiveMaximum", "minimum", "exclusiveMinimum", "maxLength", "minLength", "pattern",
    "maxItems", "minItems", "uniqueItems", "enum", "multipleOf", "x-nullable" };

static apg_value* swagger_parameter_schema(builder* b, const apg_value* p, bool form_field)
{
    objw o = { NULL, 0, 0 };
    for (size_t i = 0; i < sizeof SCHEMA_KEYWORDS / sizeof SCHEMA_KEYWORDS[0]; i++) {
        const apg_value* v = apg_get(p, SCHEMA_KEYWORDS[i]);
        if (v)
            objw_set(b->tmp, &o, SCHEMA_KEYWORDS[i], v);
    }
    if (form_field && apg_str_eqz(apg_get_str(p, "type"), "file"))
        objw_set(b->tmp, &o, "type", string_of(b->tmp, "string"));
    return objw_done(b->tmp, &o);
}

/* Keeps a made schema under the compile root's GENERATED list; returns its pointer. */
static const char* generated(builder* b, apg_value* s)
{
    apg_vec_push(&b->generated, b->tmp, s);
    return apg_printf(b->tmp, "/" GENERATED "/%zu", b->generated.n - 1);
}

static sp_param* new_param(builder* b)
{
    sp_param* p = apg_calloc(b->out, 1, sizeof(sp_param));
    p->schema = -1;
    apg_map_init(&p->direct_props, false);
    apg_vec_push(&b->params_all, b->tmp, p);
    return p;
}

static uint8_t param_in(apg_str s)
{
    if (apg_str_eqz(s, "path"))
        return APG_IN_PATH;
    if (apg_str_eqz(s, "query"))
        return APG_IN_QUERY;
    if (apg_str_eqz(s, "header"))
        return APG_IN_HEADER;
    if (apg_str_eqz(s, "cookie"))
        return APG_IN_COOKIE;
    return 255;
}

static const char* const IN_NAMES[] = { "path", "query", "header", "cookie" };

static void param_location(builder* b, sp_param* p)
{
    p->location = apg_printf(
        b->out, "%s.%.*s", IN_NAMES[p->rules.in], (int)p->rules.name.n, p->rules.name.p);
}

/* An OpenAPI 3 parameter, or NULL and a message. */
static sp_param* parameter3_at(builder* b, const apg_value* p, const char* ptr, const char** err)
{
    const apg_value* name = apg_get(p, "name");
    uint8_t in = param_in(apg_get_str(p, "in"));
    if (!apg_is_string(name) || in == 255) {
        *err = apg_printf(b->tmp, "the parameter at %s has no name or no valid 'in'", ptr);
        return NULL;
    }
    sp_param* out = new_param(b);
    out->rules.name = (apg_str) { keep(b, apg_vstr(name)), name->len };
    out->rules.in = in;
    const apg_value* style = apg_get(p, "style");
    apg_str style_name = apg_is_string(style)         ? apg_vstr(style)
        : (in == APG_IN_QUERY || in == APG_IN_COOKIE) ? APG_LIT("form")
                                                      : APG_LIT("simple");
    out->rules.style = (uint8_t)apg_style_of(style_name);
    const apg_value* explode = apg_get(p, "explode");
    out->rules.explode
        = apg_is_bool(explode) ? explode->type == APG_TRUE : out->rules.style == APG_STYLE_FORM;
    out->required = apg_get_true(p, "required") || in == APG_IN_PATH;
    out->deprecated = apg_get_true(p, "deprecated");
    const apg_value* schema = apg_get(p, "schema");
    const apg_value* content = apg_get(p, "content");
    if (schema) {
        out->schema_value = schema;
        out->schema = schema_at(b, apg_printf(b->tmp, "%s/schema", ptr), "request");
    } else if (apg_is_object(content)) {
        size_t nkeys;
        apg_str* keys = sorted_keys(b, content, &nkeys);
        if (nkeys) {
            out->rules.content = true;
            apg_media m;
            out->rules.content_json = apg_media_parse(b->tmp, keys[0], &m) && apg_media_is_json(&m);
            const apg_value* mt = apg_get_s(content, keys[0]);
            const apg_value* ms = apg_get(mt, "schema");
            if (apg_is_object(mt) && ms) {
                out->schema_value = ms;
                out->schema = schema_at(
                    b, apg_printf(b->tmp, "%s/content/%s/schema", ptr, esc(b, keys[0])), "request");
            }
        }
    }
    param_location(b, out);
    return out;
}

typedef struct built_param {
    sp_param* p;
    const char* err;
} built_param;

static sp_param* parameter3(builder* b, const apg_value* p, const char* ptr, const char** err)
{
    const char* key = apg_printf(b->tmp, "parameter:%s", ptr);
    built_param* known = built_get(b, key);
    if (!known) {
        known = apg_calloc(b->tmp, 1, sizeof(built_param));
        known->p = parameter3_at(b, p, ptr, &known->err);
        built_put(b, key, known);
    }
    *err = known->err;
    return known->p;
}

/* A Swagger 2.0 path, query or header parameter. */
static sp_param* parameter2(builder* b, const apg_value* p)
{
    sp_param* out = new_param(b);
    apg_str loc = apg_get_str(p, "in");
    out->rules.name = (apg_str) { keep(b, apg_get_str(p, "name")), apg_get_str(p, "name").n };
    out->rules.in = param_in(loc);
    out->required = apg_get_true(p, "required") || out->rules.in == APG_IN_PATH;
    out->deprecated = apg_get_true(p, "deprecated");
    apg_value* s = swagger_parameter_schema(b, p, false);
    out->schema_value = s;
    out->schema = schema_at(b, generated(b, s), "request");
    bool query = out->rules.in == APG_IN_QUERY;
    if (apg_str_eqz(apg_get_str(s, "type"), "array")) {
        apg_str cf = apg_get_str(p, "collectionFormat");
        if (!cf.p)
            cf = APG_LIT("csv");
        if (query) {
            if (apg_str_eqz(cf, "multi")) {
                out->rules.style = APG_STYLE_FORM;
                out->rules.explode = true;
            } else if (apg_str_eqz(cf, "ssv")) {
                out->rules.style = APG_STYLE_SPACE_DELIMITED;
            } else if (apg_str_eqz(cf, "pipes")) {
                out->rules.style = APG_STYLE_PIPE_DELIMITED;
            } else {
                out->rules.style = APG_STYLE_FORM;
            }
        } else {
            out->rules.style = APG_STYLE_SIMPLE;
        }
    } else {
        out->rules.style = query ? APG_STYLE_FORM : APG_STYLE_SIMPLE;
        out->rules.explode = out->rules.style == APG_STYLE_FORM;
    }
    param_location(b, out);
    return out;
}

static sp_media* media_entry(builder* b, apg_str key)
{
    sp_media* m = apg_calloc(b->out, 1, sizeof(sp_media));
    m->key = keep(b, key);
    m->schema = -1;
    apg_media* parsed = apg_calloc(b->out, 1, sizeof(apg_media));
    m->media = apg_media_parse(b->out, apg_str_of(m->key), parsed) ? parsed : NULL;
    apg_vec_push(&b->media_all, b->tmp, m);
    return m;
}

static sp_content* content_of(builder* b, sp_media** items, size_t n)
{
    sp_content* c = apg_calloc(b->out, 1, sizeof(sp_content));
    c->n = n;
    c->items = apg_alloc(b->out, (n ? n : 1) * sizeof(sp_media));
    c->medias = apg_alloc(b->out, (n ? n : 1) * sizeof(apg_media*));
    for (size_t i = 0; i < n; i++) {
        c->items[i] = *items[i];
        c->medias[i] = items[i]->media;
    }
    return c;
}

static const sp_content EMPTY_CONTENT = { NULL, NULL, 0 };

static const sp_content* media_list(
    builder* b, const apg_value* content, const char* ptr, const char* usage)
{
    if (!apg_is_object(content) || content->len == 0)
        return &EMPTY_CONTENT;
    size_t n;
    apg_str* keys = sorted_keys(b, content, &n);
    sp_media** items = apg_alloc(b->tmp, n * sizeof(sp_media*));
    for (size_t i = 0; i < n; i++) {
        /* OpenAPI 3.2 lets a Media Type Object be a reference (components/mediaTypes) */
        const char* mtptr = apg_printf(b->tmp, "%s/%s", ptr, esc(b, keys[i]));
        const char* resolved = mtptr;
        const apg_value* mt = deref(b, apg_get_s(content, keys[i]), &resolved);
        sp_media* entry = media_entry(b, keys[i]);
        if (!mt) {
            problem(b, apg_printf(b->tmp, "%s: %s", mtptr, resolved));
        } else if (apg_is_object(mt) && apg_get(mt, "schema")) {
            entry->schema_value = apg_get(mt, "schema");
            entry->schema = schema_at(b, apg_printf(b->tmp, "%s/schema", resolved), usage);
        }
        items[i] = entry;
    }
    /* entries are copied into the list: the copies are the ones whose facts are worked out */
    const sp_content* c = content_of(b, items, n);
    for (size_t i = 0; i < n; i++)
        b->media_all.items[b->media_all.n - n + i] = &c->items[i];
    return c;
}

typedef struct built_body {
    sp_body* body;
    reported* problems;
} built_body;

static void add_param(builder* b, apg_vec* list, sp_param* p) { apg_vec_push(list, b->tmp, p); }

static bool same_param(const sp_param* p, uint8_t in, apg_str name)
{
    return p->rules.in == in && apg_str_eq(p->rules.name, name);
}

static void operation3(builder* b, const apg_value* item, const char* item_ptr, const apg_value* op,
    const char* op_ptr, apg_vec* result, sp_body** body)
{
    apg_vec own = { NULL, 0, 0 };
    const apg_value* list = apg_get(op, "parameters");
    if (apg_is_array(list)) {
        for (uint32_t i = 0; i < list->len; i++) {
            const char* pptr = apg_printf(b->tmp, "%s/parameters/%u", op_ptr, i);
            const apg_value* p = deref(b, apg_item_at(list, i), &pptr);
            if (!p) {
                problem(b, pptr);
                continue;
            }
            const char* err;
            sp_param* parsed = parameter3(b, p, pptr, &err);
            if (!parsed)
                problem(b, err);
            else
                add_param(b, &own, parsed);
        }
    }
    list = apg_get(item, "parameters");
    if (apg_is_array(list)) {
        for (uint32_t i = 0; i < list->len; i++) {
            const char* pptr = apg_printf(b->tmp, "%s/parameters/%u", item_ptr, i);
            const apg_value* p = deref(b, apg_item_at(list, i), &pptr);
            if (!p) {
                problem(b, pptr);
                continue;
            }
            const char* err;
            sp_param* parsed = parameter3(b, p, pptr, &err);
            if (!parsed) {
                problem(b, err);
                continue;
            }
            bool overridden = false;
            for (size_t k = 0; k < own.n && !overridden; k++)
                overridden = same_param(own.items[k], parsed->rules.in, parsed->rules.name);
            if (!overridden)
                add_param(b, result, parsed);
        }
    }
    for (size_t k = 0; k < own.n; k++)
        add_param(b, result, own.items[k]);
    const apg_value* rb_raw = apg_get(op, "requestBody");
    if (rb_raw) {
        const char* rbptr = apg_printf(b->tmp, "%s/requestBody", op_ptr);
        const apg_value* rb = deref(b, rb_raw, &rbptr);
        if (!rb) {
            problem(b, rbptr);
        } else if (apg_is_object(rb)) {
            const char* key = apg_printf(b->tmp, "body:%s", rbptr);
            built_body* known = built_get(b, key);
            if (known) {
                report_again(b, known->problems);
            } else {
                size_t mark = b->problems.n;
                known = apg_calloc(b->tmp, 1, sizeof(built_body));
                known->body = apg_calloc(b->out, 1, sizeof(sp_body));
                known->body->required = apg_get_true(rb, "required");
                known->body->content = *media_list(
                    b, apg_get(rb, "content"), apg_printf(b->tmp, "%s/content", rbptr), "request");
                known->problems = problems_since(b, mark);
                built_put(b, key, known);
            }
            *body = known->body;
        }
    }
}

static bool is_form_type(builder* b, apg_str key)
{
    apg_media m;
    return apg_media_parse(b->tmp, key, &m)
        && (apg_media_is_form(&m) || apg_media_is_multipart_form(&m));
}

static size_t string_list(const apg_value* v, apg_str* out)
{
    size_t n = 0;
    if (apg_is_array(v))
        for (uint32_t i = 0; i < v->len; i++)
            if (apg_is_string(apg_item_at(v, i)))
                out[n++] = apg_vstr(apg_item_at(v, i));
    return n;
}

typedef struct raw_param {
    const apg_value* p;
    const char* ptr;
} raw_param;

static size_t list_of2(builder* b, const apg_value* raws, const char* base, raw_param* out)
{
    size_t n = 0;
    if (!apg_is_array(raws))
        return 0;
    for (uint32_t i = 0; i < raws->len; i++) {
        const char* pptr = apg_printf(b->tmp, "%s/parameters/%u", base, i);
        const apg_value* p = deref(b, apg_item_at(raws, i), &pptr);
        if (!p) {
            problem(b, pptr);
        } else if (!apg_is_string(apg_get(p, "name")) || !apg_is_string(apg_get(p, "in"))) {
            problem(b, apg_printf(b->tmp, "the parameter at %s has no name or no 'in'", pptr));
        } else {
            out[n++] = (raw_param) { p, pptr };
        }
    }
    return n;
}

static void operation2(builder* b, const apg_value* item, const char* item_ptr, const apg_value* op,
    const char* op_ptr, apg_vec* result, sp_body** body)
{
    const apg_value* consumes_v = apg_get(op, "consumes");
    if (!consumes_v)
        consumes_v = apg_get(b->doc, "consumes");
    apg_str* consumes = apg_alloc(
        b->tmp, ((apg_is_array(consumes_v) ? consumes_v->len : 0) + 1) * sizeof(apg_str));
    size_t nconsumes = string_list(consumes_v, consumes);
    const apg_value* op_params = apg_get(op, "parameters");
    const apg_value* item_params = apg_get(item, "parameters");
    raw_param* own = apg_alloc(
        b->tmp, ((apg_is_array(op_params) ? op_params->len : 0) + 1) * sizeof(raw_param));
    size_t nown = list_of2(b, op_params, op_ptr, own);
    raw_param* inherited = apg_alloc(
        b->tmp, ((apg_is_array(item_params) ? item_params->len : 0) + 1) * sizeof(raw_param));
    size_t ninherited = list_of2(b, item_params, item_ptr, inherited);
    raw_param* collected = apg_alloc(b->tmp, (nown + ninherited + 1) * sizeof(raw_param));
    size_t ncollected = 0;
    for (size_t i = 0; i < ninherited; i++) {
        bool overridden = false;
        for (size_t k = 0; k < nown && !overridden; k++)
            overridden = apg_str_eq(apg_get_str(own[k].p, "in"), apg_get_str(inherited[i].p, "in"))
                && apg_str_eq(apg_get_str(own[k].p, "name"), apg_get_str(inherited[i].p, "name"));
        if (!overridden)
            collected[ncollected++] = inherited[i];
    }
    for (size_t k = 0; k < nown; k++)
        collected[ncollected++] = own[k];

    raw_param* fields = apg_alloc(b->tmp, (ncollected + 1) * sizeof(raw_param));
    size_t nfields = 0;
    for (size_t i = 0; i < ncollected; i++) {
        const apg_value* p = collected[i].p;
        apg_str loc = apg_get_str(p, "in");
        if (apg_str_eqz(loc, "body")) {
            apg_str* types = apg_alloc(b->tmp, (nconsumes + 1) * sizeof(apg_str));
            size_t ntypes = 0;
            for (size_t k = 0; k < nconsumes; k++)
                if (!is_form_type(b, consumes[k]))
                    types[ntypes++] = consumes[k];
            if (ntypes == 0)
                types[ntypes++] = APG_LIT("application/json");
            sp_media** items = apg_alloc(b->tmp, ntypes * sizeof(sp_media*));
            const apg_value* schema = apg_get(p, "schema");
            int key = schema
                ? schema_at(b, apg_printf(b->tmp, "%s/schema", collected[i].ptr), "request")
                : -1;
            for (size_t k = 0; k < ntypes; k++) {
                items[k] = media_entry(b, types[k]);
                items[k]->schema_value = schema;
                items[k]->schema = key;
            }
            sp_body* bd = apg_calloc(b->out, 1, sizeof(sp_body));
            bd->required = apg_get_true(p, "required");
            bd->content = *content_of(b, items, ntypes);
            for (size_t k = 0; k < ntypes; k++)
                b->media_all.items[b->media_all.n - ntypes + k] = &bd->content.items[k];
            *body = bd;
        } else if (apg_str_eqz(loc, "formData")) {
            fields[nfields++] = collected[i];
        } else if (apg_str_eqz(loc, "path") || apg_str_eqz(loc, "query")
            || apg_str_eqz(loc, "header")) {
            add_param(b, result, parameter2(b, p));
        }
    }
    if (nfields > 0 && !*body) {
        apg_str* types = apg_alloc(b->tmp, (nconsumes + 1) * sizeof(apg_str));
        size_t ntypes = 0;
        for (size_t k = 0; k < nconsumes; k++)
            if (is_form_type(b, consumes[k]))
                types[ntypes++] = consumes[k];
        if (ntypes == 0) {
            bool files = false;
            for (size_t k = 0; k < nfields; k++)
                files = files || apg_str_eqz(apg_get_str(fields[k].p, "type"), "file");
            types[ntypes++] = files ? APG_LIT("multipart/form-data")
                                    : APG_LIT("application/x-www-form-urlencoded");
        }
        objw props = { NULL, 0, 0 };
        apg_value* required = apg_alloc(b->tmp, nfields * sizeof(apg_value));
        size_t nrequired = 0;
        for (size_t k = 0; k < nfields; k++) {
            const apg_value* p = fields[k].p;
            apg_str name = apg_get_str(p, "name");
            objw_set(b->tmp, &props, apg_strndup(b->tmp, name.p, name.n),
                swagger_parameter_schema(b, p, true));
            if (apg_get_true(p, "required"))
                required[nrequired++] = *apg_get(p, "name");
        }
        objw s = { NULL, 0, 0 };
        objw_set(b->tmp, &s, "type", string_of(b->tmp, "object"));
        objw_set(b->tmp, &s, "properties", objw_done(b->tmp, &props));
        if (nrequired > 0) {
            apg_value* arr = apg_calloc(b->tmp, 1, sizeof(apg_value));
            arr->type = APG_ARRAY;
            arr->len = (uint32_t)nrequired;
            arr->u.items = required;
            objw_set(b->tmp, &s, "required", arr);
        }
        apg_value* schema = objw_done(b->tmp, &s);
        int key = schema_at(b, generated(b, schema), "request");
        sp_media** items = apg_alloc(b->tmp, ntypes * sizeof(sp_media*));
        for (size_t k = 0; k < ntypes; k++) {
            items[k] = media_entry(b, types[k]);
            items[k]->schema_value = schema;
            items[k]->schema = key;
        }
        sp_body* bd = apg_calloc(b->out, 1, sizeof(sp_body));
        bd->required = nrequired > 0;
        bd->content = *content_of(b, items, ntypes);
        for (size_t k = 0; k < ntypes; k++)
            b->media_all.items[b->media_all.n - ntypes + k] = &bd->content.items[k];
        *body = bd;
    }
}

/* Responses ------------------------------------------------------------------------------------ */

static int status_number(apg_str key)
{
    if (key.n != 3)
        return 0;
    for (size_t i = 0; i < 3; i++)
        if (key.p[i] < '0' || key.p[i] > '9')
            return 0;
    int n = (key.p[0] - '0') * 100 + (key.p[1] - '0') * 10 + (key.p[2] - '0');
    return n >= 100 && n <= 599 ? n : 0;
}

static int status_range(apg_str key)
{
    if (key.n == 3 && key.p[0] >= '1' && key.p[0] <= '5' && (key.p[1] == 'x' || key.p[1] == 'X')
        && (key.p[2] == 'x' || key.p[2] == 'X'))
        return key.p[0] - '0';
    return 0;
}

static sp_header* new_header(builder* b, apg_str name)
{
    sp_header* h = apg_calloc(b->out, 1, sizeof(sp_header));
    h->name = keep(b, name);
    h->location = apg_printf(b->out, "response.header.%s", h->name);
    h->schema = -1;
    apg_vec_push(&b->headers_all, b->tmp, h);
    return h;
}

static sp_header* header3(builder* b, apg_str name, const apg_value* raw, const char* ptr)
{
    const char* hptr = ptr;
    const apg_value* h = deref(b, raw, &hptr);
    if (!h) {
        problem(b, hptr);
        return NULL;
    }
    if (!apg_is_object(h))
        return NULL;
    /* a component can be the header of several names */
    apg_buf key;
    apg_buf_init(&key, b->tmp, 64);
    apg_buf_addz(&key, "header:");
    apg_buf_adds(&key, name);
    apg_buf_addc(&key, 0);
    apg_buf_addz(&key, hptr);
    apg_str k = apg_buf_str(&key);
    sp_header* out = apg_smap_get(&b->built, k);
    if (out)
        return out;
    out = new_header(b, name);
    out->required = apg_get_true(h, "required");
    const apg_value* schema = apg_get(h, "schema");
    const apg_value* content = apg_get(h, "content");
    if (schema) {
        out->schema_value = schema;
        out->schema = schema_at(b, apg_printf(b->tmp, "%s/schema", hptr), "response");
    } else if (apg_is_object(content)) {
        size_t n;
        apg_str* keys = sorted_keys(b, content, &n);
        const apg_value* mt = n ? apg_get_s(content, keys[0]) : NULL;
        if (apg_is_object(mt) && apg_get(mt, "schema")) {
            out->schema_value = apg_get(mt, "schema");
            out->schema = schema_at(
                b, apg_printf(b->tmp, "%s/content/%s/schema", hptr, esc(b, keys[0])), "response");
        }
    }
    apg_smap_put(&b->built, b->tmp, k, out);
    return out;
}

typedef struct built_response {
    const sp_content* content;
    sp_header** headers;
    size_t nheaders;
    reported* problems;
    apg_map by_key;
} built_response;

static sp_response* response_entry(
    builder* b, apg_str key, const sp_content* content, sp_header** headers, size_t n)
{
    sp_response* r = apg_calloc(b->out, 1, sizeof(sp_response));
    r->key = keep(b, key);
    r->status = status_number(key);
    r->range = status_range(key);
    r->content = content;
    r->headers = (const sp_header* const*)headers;
    r->nheaders = n;
    return r;
}

static size_t responses3(builder* b, const apg_value* op, const char* op_ptr, sp_response** out)
{
    const apg_value* responses = apg_get(op, "responses");
    if (!apg_is_object(responses))
        return 0;
    size_t n, count = 0;
    apg_str* keys = sorted_keys(b, responses, &n);
    for (size_t i = 0; i < n; i++) {
        const char* rptr = apg_printf(b->tmp, "%s/responses/%s", op_ptr, esc(b, keys[i]));
        const apg_value* r = deref(b, apg_get_s(responses, keys[i]), &rptr);
        if (!r) {
            problem(b, rptr);
            continue;
        }
        if (!apg_is_object(r))
            continue;
        const char* bkey = apg_printf(b->tmp, "response:%s", rptr);
        built_response* known = built_get(b, bkey);
        if (known) {
            report_again(b, known->problems);
        } else {
            size_t mark = b->problems.n;
            known = apg_calloc(b->tmp, 1, sizeof(built_response));
            apg_map_init(&known->by_key, false);
            known->content = media_list(
                b, apg_get(r, "content"), apg_printf(b->tmp, "%s/content", rptr), "response");
            const apg_value* headers = apg_get(r, "headers");
            if (apg_is_object(headers)) {
                size_t nh;
                apg_str* names = sorted_keys(b, headers, &nh);
                known->headers = apg_alloc(b->out, (nh ? nh : 1) * sizeof(sp_header*));
                for (size_t k = 0; k < nh; k++) {
                    if (apg_str_ieq(names[k], APG_LIT("content-type")))
                        continue;
                    sp_header* h = header3(b, names[k], apg_get_s(headers, names[k]),
                        apg_printf(b->tmp, "%s/headers/%s", rptr, esc(b, names[k])));
                    if (h)
                        known->headers[known->nheaders++] = h;
                }
            }
            known->problems = problems_since(b, mark);
            built_put(b, bkey, known);
        }
        /* a component that is the 404 of five hundred operations is one entry */
        sp_response* entry = apg_smap_get(&known->by_key, keys[i]);
        if (!entry) {
            entry = response_entry(b, keys[i], known->content, known->headers, known->nheaders);
            apg_smap_put(&known->by_key, b->tmp, keys[i], entry);
        }
        out[count++] = entry;
    }
    return count;
}

static size_t responses2(builder* b, const apg_value* op, const char* op_ptr, sp_response** out)
{
    const apg_value* responses = apg_get(op, "responses");
    if (!apg_is_object(responses))
        return 0;
    const apg_value* produces_v = apg_get(op, "produces");
    if (!produces_v)
        produces_v = apg_get(b->doc, "produces");
    apg_str* produces = apg_alloc(
        b->tmp, ((apg_is_array(produces_v) ? produces_v->len : 0) + 1) * sizeof(apg_str));
    size_t nproduces = string_list(produces_v, produces);
    if (nproduces == 0)
        produces[nproduces++] = APG_LIT("application/json");
    size_t n, count = 0;
    apg_str* keys = sorted_keys(b, responses, &n);
    for (size_t i = 0; i < n; i++) {
        const apg_value* raw = apg_get_s(responses, keys[i]);
        const char* rptr = apg_printf(b->tmp, "%s/responses/%s", op_ptr, esc(b, keys[i]));
        const char* schema_ptr = NULL;
        const apg_value* r = NULL;
        const apg_value* schema = NULL;
        const apg_value* ref = apg_get(raw, "$ref");
        /* a reference to a definition (an error some documents make) stands for a response with
         * that schema */
        bool definition = apg_is_object(raw) && apg_is_string(ref)
            && apg_starts(apg_vstr(ref), "#/definitions/");
        if (definition) {
            schema = raw;
            schema_ptr = rptr;
        } else {
            const char* resolved = rptr;
            r = deref(b, raw, &resolved);
            if (!r) {
                problem(b, resolved);
                continue;
            }
            if (!apg_is_object(r))
                continue;
            rptr = resolved;
            schema_ptr = apg_printf(b->tmp, "%s/schema", rptr);
            schema = apg_get(r, "schema");
        }
        sp_media** items = apg_alloc(b->tmp, nproduces * sizeof(sp_media*));
        size_t nitems = 0;
        if (schema) {
            int key = schema_at(b, schema_ptr, "response");
            for (size_t k = 0; k < nproduces; k++) {
                items[nitems] = media_entry(b, produces[k]);
                items[nitems]->schema_value = schema;
                items[nitems]->schema = key;
                nitems++;
            }
        }
        const sp_content* content = &EMPTY_CONTENT;
        if (nitems) {
            content = content_of(b, items, nitems);
            for (size_t k = 0; k < nitems; k++)
                b->media_all.items[b->media_all.n - nitems + k] = &content->items[k];
        }
        sp_header** headers = NULL;
        size_t nheaders = 0;
        const apg_value* hs = definition ? NULL : apg_get(r, "headers");
        if (apg_is_object(hs)) {
            size_t nh;
            apg_str* names = sorted_keys(b, hs, &nh);
            headers = apg_alloc(b->out, (nh ? nh : 1) * sizeof(sp_header*));
            for (size_t k = 0; k < nh; k++) {
                const apg_value* h = apg_get_s(hs, names[k]);
                if (!apg_is_object(h) || apg_str_ieq(names[k], APG_LIT("content-type")))
                    continue;
                sp_header* out_h = new_header(b, names[k]);
                apg_value* s = swagger_parameter_schema(b, h, false);
                out_h->schema_value = s;
                out_h->schema = schema_at(b, generated(b, s), "response");
                headers[nheaders++] = out_h;
            }
        }
        out[count++] = response_entry(b, keys[i], content, headers, nheaders);
    }
    return count;
}

/* Servers -------------------------------------------------------------------------------------- */

static bool is_alpha(char c) { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'); }
static bool is_alnum(char c) { return is_alpha(c) || (c >= '0' && c <= '9'); }

/* The path of a server URL, its variables replaced by their defaults: "" for the root. */
static bool server_path(builder* b, const apg_value* server, apg_str* out)
{
    const apg_value* url_v = apg_get(server, "url");
    if (!apg_is_object(server) || !apg_is_string(url_v))
        return false;
    apg_str url = apg_vstr(url_v);
    const apg_value* vars = apg_get(server, "variables");
    if (apg_is_object(vars)) {
        for (uint32_t i = 0; i < vars->len; i++) {
            const apg_value* var = apg_member_at(vars, i);
            const apg_value* def = apg_get(var, "default");
            if (!apg_is_object(var) || !apg_is_string(def))
                continue;
            apg_str name = apg_vstr(apg_key_at(vars, i));
            apg_buf pat;
            apg_buf_init(&pat, b->tmp, name.n + 2);
            apg_buf_addc(&pat, '{');
            apg_buf_adds(&pat, name);
            apg_buf_addc(&pat, '}');
            apg_str needle = apg_buf_str(&pat);
            apg_buf res;
            apg_buf_init(&res, b->tmp, url.n + 16);
            size_t pos = 0;
            for (;;) {
                size_t at = apg_find(url, needle, pos);
                if (at == SIZE_MAX)
                    break;
                apg_buf_add(&res, url.p + pos, at - pos);
                apg_buf_adds(&res, apg_vstr(def));
                pos = at + needle.n;
            }
            apg_buf_add(&res, url.p + pos, url.n - pos);
            url = apg_buf_str(&res);
        }
    }
    apg_str rest = url;
    size_t i = 0;
    if (url.n && is_alpha(url.p[0])) {
        i = 1;
        while (i < url.n
            && (is_alnum(url.p[i]) || url.p[i] == '+' || url.p[i] == '.' || url.p[i] == '-'))
            i++;
        if (i + 3 <= url.n && memcmp(url.p + i, "://", 3) == 0) {
            size_t k = i + 3;
            while (k < url.n && url.p[k] != '/' && url.p[k] != '?' && url.p[k] != '#')
                k++;
            rest = apg_sub(url, k, url.n);
            i = SIZE_MAX;
        }
    }
    if (i != SIZE_MAX && apg_starts(url, "//")) {
        size_t k = 2;
        while (k < url.n && url.p[k] != '/' && url.p[k] != '?' && url.p[k] != '#')
            k++;
        rest = apg_sub(url, k, url.n);
    }
    size_t cut = rest.n;
    for (size_t k = 0; k < rest.n; k++) {
        if (rest.p[k] == '?' || rest.p[k] == '#') {
            cut = k;
            break;
        }
    }
    *out = apg_sub(rest, 0, cut);
    return true;
}

static void add_base(builder* b, apg_vec* bases, apg_str path)
{
    while (path.n && path.p[path.n - 1] == '/')
        path.n--;
    apg_buf buf;
    apg_buf_init(&buf, b->out, path.n + 2);
    if (path.n && path.p[0] != '/')
        apg_buf_addc(&buf, '/');
    apg_buf_adds(&buf, path);
    apg_str* s = apg_alloc(b->tmp, sizeof(apg_str));
    *s = (apg_str) { apg_buf_cstr(&buf), buf.n };
    for (size_t i = 0; i < bases->n; i++)
        if (apg_str_eq(*(apg_str*)bases->items[i], *s))
            return;
    apg_vec_push(bases, b->tmp, s);
}

static int cmp_base(const void* x, const void* y)
{
    apg_str a = *(const apg_str*)x, c = *(const apg_str*)y;
    if (a.n != c.n)
        return a.n > c.n ? -1 : 1;
    return cmp_str(x, y);
}

/* Versions ------------------------------------------------------------------------------------- */

static bool document_version(apg_arena* a, const apg_value* doc, char* out, const char** err)
{
    if (!apg_is_object(doc)) {
        *err = "the document is not an object";
        return false;
    }
    const apg_value* v = apg_get(doc, "openapi");
    if (!apg_is_string(v)) {
        const apg_value* sw = apg_get(doc, "swagger");
        if (sw) {
            if (apg_is_string(sw) && apg_str_eqz(apg_vstr(sw), "2.0")) {
                memcpy(out, "2.0", 4);
                return true;
            }
            apg_buf buf;
            apg_buf_init(&buf, a, 32);
            if (apg_is_string(sw))
                apg_buf_adds(&buf, apg_vstr(sw));
            else
                apg_json_write(&buf, sw);
            *err = apg_printf(a, "Swagger %s is not supported", apg_buf_cstr(&buf));
            return false;
        }
        *err = "the document has no 'openapi' version";
        return false;
    }
    apg_str s = apg_vstr(v);
    size_t i = 0;
    while (i < s.n && s.p[i] >= '0' && s.p[i] <= '9')
        i++;
    size_t major_end = i;
    bool ok = major_end > 0 && i < s.n && s.p[i] == '.';
    size_t minor_start = i + 1, minor_end = minor_start;
    if (ok) {
        while (minor_end < s.n && s.p[minor_end] >= '0' && s.p[minor_end] <= '9')
            minor_end++;
        ok = minor_end > minor_start;
    }
    if (ok) {
        apg_str major = apg_sub(s, 0, major_end), minor = apg_sub(s, minor_start, minor_end);
        if (apg_str_eqz(major, "3") && apg_str_eqz(minor, "0")) {
            memcpy(out, "3.0", 4);
            return true;
        }
        if (apg_str_eqz(major, "3") && (apg_str_eqz(minor, "1") || apg_str_eqz(minor, "2"))) {
            memcpy(out, "3.1", 4);
            return true;
        }
    }
    *err = apg_printf(a, "OpenAPI %.*s is not supported", (int)s.n, s.p);
    return false;
}

int apg_document_version(const char* json, size_t len, char* out, char* err, size_t err_len)
{
    apg_temp* volatile t = apg_temp_new(1 << 16);
    if (!t) {
        if (err && err_len)
            snprintf(err, err_len, "out of memory");
        return 0;
    }
    jmp_buf fail;
    if (setjmp(fail)) {
        if (err && err_len)
            snprintf(err, err_len, "out of memory");
        apg_temp_free(t);
        return 0;
    }
    t->arena.fail = &fail;
    apg_json_options jo = { 1000, false };
    char perr[160];
    apg_value* doc = apg_json_parse(&t->arena, &t->stack, json, len, &jo, perr, sizeof perr);
    const char* message = NULL;
    int ok = 0;
    if (!doc)
        message = apg_printf(&t->arena, "invalid JSON: %s", perr);
    else
        ok = document_version(&t->arena, doc, out, &message);
    if (!ok && err && err_len)
        snprintf(err, err_len, "%s", message);
    apg_temp_free(t);
    return ok;
}

/* Compiling ------------------------------------------------------------------------------------ */

static const char* const METHODS[]
    = { "get", "put", "post", "delete", "options", "head", "patch", "trace" };

static const char* upper_copy(apg_arena* a, apg_str s)
{
    char* out = apg_alloc(a, s.n + 1);
    for (size_t i = 0; i < s.n; i++)
        out[i] = (s.p[i] >= 'a' && s.p[i] <= 'z') ? (char)(s.p[i] - 32) : s.p[i];
    out[s.n] = 0;
    return out;
}

static const char* lower_copy(apg_arena* a, const char* s)
{
    size_t n = strlen(s);
    char* out = apg_alloc(a, n + 1);
    for (size_t i = 0; i <= n; i++)
        out[i] = apg_lower_char(s[i]);
    return out;
}

/* The lists of header names an operation reads (operation_info) */
static void add_name(apg_arena* a, const char*** list, size_t* n, size_t* cap, const char* name)
{
    for (size_t i = 0; i < *n; i++)
        if (apg_str_ieq(apg_str_of((*list)[i]), apg_str_of(name)))
            return;
    if (*n == *cap) {
        size_t c = *cap ? *cap * 2 : 4;
        const char** items = apg_alloc(a, c * sizeof(char*));
        if (*n)
            memcpy(items, *list, *n * sizeof(char*));
        *list = items;
        *cap = c;
    }
    (*list)[(*n)++] = lower_copy(a, name);
}

static void header_lists(apg_arena* a, sp_op* op)
{
    size_t cap = 0;
    for (size_t i = 0; i < op->nparams; i++) {
        const sp_param* p = op->params[i];
        if (p->rules.in == APG_IN_HEADER)
            add_name(a, &op->request_headers, &op->nrequest_headers, &cap,
                apg_strndup(a, p->rules.name.p, p->rules.name.n));
        else if (p->rules.in == APG_IN_COOKIE)
            add_name(a, &op->request_headers, &op->nrequest_headers, &cap, "cookie");
    }
    if (op->body)
        add_name(a, &op->request_headers, &op->nrequest_headers, &cap, "content-type");
    cap = 0;
    add_name(a, &op->response_headers, &op->nresponse_headers, &cap, "content-type");
    add_name(a, &op->response_headers, &op->nresponse_headers, &cap, "content-encoding");
    for (size_t r = 0; r < op->nresponses; r++)
        for (size_t h = 0; h < op->responses[r]->nheaders; h++)
            add_name(a, &op->response_headers, &op->nresponse_headers, &cap,
                op->responses[r]->headers[h]->name);
}

typedef struct path_op {
    const char* method; /* as in the document */
    const apg_value* op;
    const char* ptr;
} path_op;

static size_t path_operations(
    builder* b, const apg_value* item, const char* iptr, bool is_32, path_op* out)
{
    size_t n = 0;
    for (size_t i = 0; i < 8; i++) {
        const apg_value* op = apg_get(item, METHODS[i]);
        if (apg_is_object(op))
            out[n++] = (path_op) { METHODS[i], op, apg_printf(b->tmp, "%s/%s", iptr, METHODS[i]) };
    }
    if (is_32) {
        const apg_value* op = apg_get(item, "query");
        if (apg_is_object(op))
            out[n++] = (path_op) { "query", op, apg_printf(b->tmp, "%s/query", iptr) };
    }
    return n;
}

void apg_spec_options_init(apg_spec_options* o)
{
    memset(o, 0, sizeof *o);
    o->strict = 1;
}

void apg_spec_free(apg_spec* spec)
{
    if (!spec)
        return;
    apg_compiled_free(&spec->compiled);
    apg_arena_free(&spec->arena);
    free(spec);
}

static char* own_message(const char* s)
{
    size_t n = strlen(s);
    char* out = malloc(n + 1);
    if (out)
        memcpy(out, s, n + 1);
    return out;
}

static const char* joined_problems(builder* b)
{
    apg_buf buf;
    apg_buf_init(&buf, b->tmp, 256);
    for (size_t i = 0; i < b->problems.n; i++) {
        if (i)
            apg_buf_addc(&buf, '\n');
        apg_buf_addz(&buf, b->problems.items[i]);
    }
    return apg_buf_cstr(&buf);
}

static int cmp_schema_name(const void* x, const void* y)
{
    const sp_schema* a = *(sp_schema* const*)x;
    const sp_schema* c = *(sp_schema* const*)y;
    return strcmp(a->name, c->name);
}

/* The root schemas compile in: the document, and for Swagger 2.0 a copy with the GENERATED list. */
static const apg_value* compile_root(builder* b)
{
    if (!b->swagger)
        return b->doc;
    size_t n = b->doc->len;
    apg_value* items = apg_alloc(b->tmp, 2 * (n + 1) * sizeof(apg_value));
    size_t k = 0;
    for (size_t i = 0; i < n; i++) {
        if (apg_str_eqz(apg_vstr(apg_key_at(b->doc, i)), GENERATED))
            continue;
        items[2 * k] = *apg_key_at(b->doc, i);
        items[2 * k + 1] = *apg_member_at(b->doc, i);
        k++;
    }
    apg_value* list = apg_calloc(b->tmp, 1, sizeof(apg_value));
    list->type = APG_ARRAY;
    list->len = (uint32_t)b->generated.n;
    list->u.items = apg_alloc(b->tmp, (b->generated.n ? b->generated.n : 1) * sizeof(apg_value));
    for (size_t i = 0; i < b->generated.n; i++)
        list->u.items[i] = *(apg_value*)b->generated.items[i];
    items[2 * k] = *string_of(b->tmp, GENERATED);
    items[2 * k + 1] = *list;
    k++;
    apg_value* root = apg_calloc(b->tmp, 1, sizeof(apg_value));
    root->type = APG_OBJECT;
    root->len = (uint32_t)k;
    root->u.items = items;
    return root;
}

/* The facts of every schema that parameters, headers and form bodies are read by, and the
 * properties reject_unknown_query takes. */
static void work_out_facts(builder* b, const apg_value* root)
{
    apg_facts_builder* fb = apg_facts_builder_new(b->out, b->tmp, root);
    for (size_t i = 0; i < b->params_all.n; i++) {
        sp_param* p = b->params_all.items[i];
        p->rules.facts = apg_facts_of(fb, p->schema_value);
        apg_param_rules_finish(&p->rules);
        if (p->rules.in == APG_IN_QUERY && p->schema_value) {
            const apg_value* s = apg_facts_resolve(fb, p->schema_value);
            const apg_value* props = apg_get(s, "properties");
            if (apg_is_object(s) && apg_is_object(props))
                for (uint32_t k = 0; k < props->len; k++) {
                    apg_str name = apg_vstr(apg_key_at(props, k));
                    apg_smap_put(
                        &p->direct_props, b->out, (apg_str) { keep(b, name), name.n }, (void*)1);
                }
        }
        p->schema_value = NULL;
    }
    for (size_t i = 0; i < b->media_all.n; i++) {
        sp_media* m = b->media_all.items[i];
        /* only bodies read by their schema need it: a form, a multipart body, or a range that can
         * stand for either */
        const apg_media* t = m->media;
        if (t
            && (apg_str_eqz(t->type, "*") || apg_str_eqz(t->subtype, "*") || apg_media_is_form(t)
                || apg_str_eqz(t->type, "multipart")))
            m->facts = apg_facts_of(fb, m->schema_value);
        m->schema_value = NULL;
    }
    for (size_t i = 0; i < b->headers_all.n; i++) {
        sp_header* h = b->headers_all.items[i];
        h->facts = apg_facts_of(fb, h->schema_value);
        h->schema_value = NULL;
    }
}

apg_spec* apg_spec_compile(
    const char* json, size_t len, const apg_spec_options* given, char** error)
{
    /* a copy: a pointer kept in a register may not survive the jump of a failed allocation */
    apg_spec_options opts;
    if (given)
        opts = *given;
    else
        apg_spec_options_init(&opts);
    const apg_spec_options* const options = &opts;
    if (error)
        *error = NULL;
    /* volatile: it is read after the jump of a failed allocation */
    apg_spec* volatile spec = calloc(1, sizeof(apg_spec));
    if (!spec) {
        if (error)
            *error = own_message("out of memory");
        return NULL;
    }
    apg_arena_init(&spec->arena, 1 << 16, 0);
    spec->compiled.arena = &spec->arena;
    apg_temp* volatile work = apg_temp_new(1 << 16);
    if (!work) {
        apg_spec_free(spec);
        if (error)
            *error = own_message("out of memory");
        return NULL;
    }
    apg_compiler* volatile compiler = NULL;
    jmp_buf fail;
    if (setjmp(fail)) {
        apg_compiler_free(compiler);
        apg_temp_free(work);
        apg_spec_free(spec);
        if (error)
            *error = own_message("out of memory");
        return NULL;
    }
    spec->arena.fail = &fail;
    work->arena.fail = &fail;

    builder bld;
    memset(&bld, 0, sizeof bld);
    builder* b = &bld;
    b->out = &spec->arena;
    b->tmp = &work->arena;
    apg_map_init(&b->schema_index, false);
    apg_map_init(&b->built, false);

    const char* fatal = NULL;
    apg_json_options jo = { 1000, false };
    char perr[160];
    apg_value* doc = apg_json_parse(&work->arena, &work->stack, json, len, &jo, perr, sizeof perr);
    if (!doc)
        fatal = apg_printf(&work->arena, "invalid JSON: %s", perr);
    else if (!document_version(&work->arena, doc, spec->version, &fatal))
        doc = NULL;
    apg_json_stack_free(&work->stack);
    if (fatal) {
        if (error)
            *error = own_message(fatal);
        apg_temp_free(work);
        spec->arena.fail = NULL;
        apg_spec_free(spec);
        return NULL;
    }
    b->doc = doc;
    b->swagger = strcmp(spec->version, "2.0") == 0;
    spec->reject_unknown_query = options->reject_unknown_query != 0;
    spec->all_errors = options->all_errors != 0;

    apg_dialect_id dialect = b->swagger     ? APG_SWAGGER20
        : strcmp(spec->version, "3.0") == 0 ? APG_OAS30
                                            : APG_OAS31;
    if (!b->swagger && dialect == APG_OAS31) {
        const apg_value* declared = apg_get(doc, "jsonSchemaDialect");
        apg_dialect_id d;
        if (apg_is_string(declared) && apg_dialect_from_uri(apg_vstr(declared), &d))
            dialect = d;
    }

    /* base paths, longest first, then "" unless strict */
    apg_vec bases = { NULL, 0, 0 };
    if (options->base_path) {
        add_base(b, &bases, apg_str_of(options->base_path));
    } else if (b->swagger) {
        const apg_value* bp = apg_get(doc, "basePath");
        if (apg_is_string(bp))
            add_base(b, &bases, apg_vstr(bp));
    } else {
        const apg_value* servers = apg_get(doc, "servers");
        if (apg_is_array(servers)) {
            for (uint32_t i = 0; i < servers->len; i++) {
                apg_str p;
                if (server_path(b, apg_item_at(servers, i), &p))
                    add_base(b, &bases, p);
            }
        }
    }
    if (!options->strict_base_path || bases.n == 0) {
        /* not a compound literal: one in this function would be a variable the jump may clobber */
        static const apg_str ROOT = { "", 0 };
        add_base(b, &bases, ROOT);
    }
    spec->nbases = bases.n;
    spec->bases = apg_alloc(&spec->arena, bases.n * sizeof(apg_str));
    for (size_t i = 0; i < bases.n; i++)
        spec->bases[i] = *(apg_str*)bases.items[i];
    qsort(spec->bases, spec->nbases, sizeof(apg_str), cmp_base);

    spec->router = apg_router_new(&spec->arena);
    const apg_value* openapi = apg_get(doc, "openapi");
    bool is_32 = strcmp(spec->version, "3.1") == 0 && apg_is_string(openapi)
        && apg_starts(apg_vstr(openapi), "3.2");
    apg_vec ops = { NULL, 0, 0 };
    const apg_value* paths = apg_get(doc, "paths");
    if (apg_is_object(paths)) {
        size_t npaths;
        apg_str* keys = sorted_keys(b, paths, &npaths);
        for (size_t pi = 0; pi < npaths; pi++) {
            apg_str path = keys[pi];
            const char* iptr = apg_printf(&work->arena, "/paths/%s", esc(b, path));
            const apg_value* item = deref(b, apg_get_s(paths, path), &iptr);
            if (!item) {
                problem(b, iptr);
                continue;
            }
            if (!apg_is_object(item))
                continue;
            const char* terr = NULL;
            apg_template* t = apg_template_parse(&spec->arena, path, &terr);
            if (!t) {
                problem(b,
                    apg_printf(&work->arena, "the path '%.*s' can't be routed: %s", (int)path.n,
                        path.p, terr));
                continue;
            }
            const apg_value* extra = is_32 ? apg_get(item, "additionalOperations") : NULL;
            size_t nextra = apg_is_object(extra) ? extra->len : 0;
            path_op* list = apg_alloc(&work->arena, (9 + nextra) * sizeof(path_op));
            size_t nlist = path_operations(b, item, iptr, is_32, list);
            if (nextra) {
                size_t nk;
                apg_str* ek = sorted_keys(b, extra, &nk);
                for (size_t k = 0; k < nk; k++) {
                    const apg_value* op = apg_get_s(extra, ek[k]);
                    if (apg_is_object(op))
                        list[nlist++] = (path_op) { apg_strndup(&work->arena, ek[k].p, ek[k].n), op,
                            apg_printf(
                                &work->arena, "%s/additionalOperations/%s", iptr, esc(b, ek[k])) };
                }
            }
            for (size_t k = 0; k < nlist; k++) {
                apg_vec plist = { NULL, 0, 0 };
                sp_body* body = NULL;
                sp_response** responses = apg_alloc(&work->arena,
                    ((apg_is_object(apg_get(list[k].op, "responses"))
                             ? apg_get(list[k].op, "responses")->len
                             : 0)
                        + 1)
                        * sizeof(sp_response*));
                size_t nresponses;
                if (b->swagger) {
                    operation2(b, item, iptr, list[k].op, list[k].ptr, &plist, &body);
                    nresponses = responses2(b, list[k].op, list[k].ptr, responses);
                } else {
                    operation3(b, item, iptr, list[k].op, list[k].ptr, &plist, &body);
                    nresponses = responses3(b, list[k].op, list[k].ptr, responses);
                }
                sp_op* op = apg_calloc(&spec->arena, 1, sizeof(sp_op));
                op->method = upper_copy(&spec->arena, apg_str_of(list[k].method));
                op->path = apg_strndup(&spec->arena, path.p ? path.p : "", path.n);
                const apg_value* opid = apg_get(list[k].op, "operationId");
                op->operation_id = apg_is_string(opid) ? keep(b, apg_vstr(opid)) : NULL;
                op->deprecated = apg_get_true(list[k].op, "deprecated");
                op->pointer = keep(b, apg_str_of(list[k].ptr));
                op->nparams = plist.n;
                op->params = apg_alloc(&spec->arena, (plist.n ? plist.n : 1) * sizeof(sp_param*));
                op->capture_of = apg_alloc(&spec->arena, (plist.n ? plist.n : 1) * sizeof(int));
                for (size_t i = 0; i < plist.n; i++) {
                    sp_param* p = plist.items[i];
                    op->params[i] = p;
                    op->capture_of[i] = -1;
                    if (p->rules.in == APG_IN_PATH)
                        for (size_t c = 0; c < apg_template_param_count(t); c++)
                            if (apg_str_eq(apg_template_param(t, c), p->rules.name)) {
                                op->capture_of[i] = (int)c;
                                break;
                            }
                }
                op->body = body;
                op->nresponses = nresponses;
                op->responses
                    = apg_alloc(&spec->arena, (nresponses ? nresponses : 1) * sizeof(sp_response*));
                memcpy(op->responses, responses, nresponses * sizeof(sp_response*));
                header_lists(&spec->arena, op);
                apg_vec_push(&ops, &work->arena, op);
                apg_router_add(spec->router, t, apg_str_of(op->method), (int)ops.n - 1);
            }
        }
    }
    apg_router_seal(spec->router);
    spec->nops = ops.n;
    spec->ops = apg_alloc(&spec->arena, (ops.n ? ops.n : 1) * sizeof(sp_op*));
    if (ops.n)
        memcpy(spec->ops, ops.items, ops.n * sizeof(sp_op*));

    /* compile the schemas the operations use */
    const apg_value* root = compile_root(b);
    work_out_facts(b, root);
    spec->nschemas = b->schemas.n;
    spec->schemas = apg_calloc(&spec->arena, b->schemas.n ? b->schemas.n : 1, sizeof(sp_schema));
    if (b->schemas.n) {
        apg_compile_options co;
        memset(&co, 0, sizeof co);
        co.dialect = dialect;
        co.base_uri = "";
        co.formats
            = options->formats == APG_FORMATS_ANNOTATED ? APG_FORMATS_ANNOTATE : APG_FORMATS_ASSERT;
        co.schema_paths = false;
        co.content = true;
        /* in OpenAPI 3.1 a reference may name a schema by its `$id` or anchor, wherever it is */
        if (apg_dialect_is_modern(dialect))
            co.document = root;
        compiler = apg_compiler_new(&spec->compiled, root, &co);
        sp_schema** sorted = apg_alloc(&work->arena, b->schemas.n * sizeof(sp_schema*));
        memcpy(sorted, b->schemas.items, b->schemas.n * sizeof(sp_schema*));
        qsort(sorted, b->schemas.n, sizeof(sp_schema*), cmp_schema_name);
        for (size_t i = 0; i < b->schemas.n; i++) {
            sp_schema* s = sorted[i];
            const char* colon = strchr(s->name, ':');
            apg_usage usage
                = strncmp(s->name, "response:", 9) == 0 ? APG_USAGE_RESPONSE : APG_USAGE_REQUEST;
            const char* err = NULL;
            s->node = apg_compiler_compile(
                compiler, apg_str_of(colon + 1), usage, &s->root_resource, &err);
            if (!s->node)
                problem(b, err ? err : "the schema can't be compiled");
        }
        apg_compiler_free(compiler);
        compiler = NULL;
        for (size_t i = 0; i < b->schemas.n; i++) {
            const sp_schema* s = b->schemas.items[i];
            spec->schemas[i].node = s->node;
            spec->schemas[i].root_resource = s->root_resource;
        }
    }
    if (b->problems.n) {
        const char* joined = joined_problems(b);
        if (options->strict) {
            if (error)
                *error = own_message(joined);
            apg_temp_free(work);
            spec->arena.fail = NULL;
            apg_spec_free(spec);
            return NULL;
        }
        spec->problems = apg_strdup(&spec->arena, joined);
    }
    apg_temp_free(work);
    spec->arena.fail = NULL;
    return spec;
}

const char* apg_spec_version(const apg_spec* spec) { return spec->version; }
const char* apg_spec_problems(const apg_spec* spec) { return spec->problems; }
size_t apg_spec_operation_count(const apg_spec* spec) { return spec->nops; }

int apg_spec_operation(const apg_spec* spec, size_t index, apg_operation_info* out)
{
    if (index >= spec->nops)
        return 0;
    const sp_op* op = spec->ops[index];
    out->method = op->method;
    out->path = op->path;
    out->operation_id = op->operation_id;
    out->deprecated = op->deprecated;
    out->pointer = op->pointer;
    out->request_headers = op->request_headers;
    out->request_header_count = op->nrequest_headers;
    out->response_headers = op->response_headers;
    out->response_header_count = op->nresponse_headers;
    return 1;
}

/* Validating ----------------------------------------------------------------------------------- */

typedef struct vctx {
    const apg_spec* spec;
    apg_context* ctx;
    apg_errlist errors;
    apg_errlist warnings;
} vctx;

static void add(
    apg_errlist* l, const char* where, const char* location, const char* code, const char* message)
{
    apg_errlist_add(l, where, location, code, message);
}

/* Validates `instance` with a compiled schema; each failure becomes an error at `location` with
 * the instance's pointer appended. A schema whose recursion makes it undefined for the instance,
 * and one that couldn't be compiled, pass, as they do in API Genie's mock. */
static bool check_value(vctx* v, const apg_value* instance, int key, const char* where,
    const char* location, apg_errlist* errors)
{
    if (key < 0)
        return true;
    const sp_schema* s = &v->spec->schemas[key];
    if (!s->node)
        return true;
    apg_vstate st;
    apg_context_vstate(v->ctx, &st, &v->spec->compiled, v->spec->all_errors);
    if (apg_validate(&st, s->node, s->root_resource, instance))
        return true;
    if (st.recursion) {
        /* going on after a failure may reach the recursion that stopping at the first failure
         * doesn't: ask the first failure */
        if (!v->spec->all_errors)
            return true;
        apg_context_vstate(v->ctx, &st, &v->spec->compiled, false);
        if (apg_validate(&st, s->node, s->root_resource, instance) || st.recursion)
            return true;
    }
    apg_arena* a = &v->ctx->scratch;
    for (size_t i = 0; i < st.nerrors; i++) {
        const apg_verr* e = &st.errors[i];
        apg_buf path;
        apg_buf_init(&path, a, 64);
        apg_buf_addz(&path, location);
        apg_verr_path(&path, e);
        add(errors, where, apg_buf_cstr(&path), e->keyword && e->keyword[0] ? e->keyword : "schema",
            e->message);
    }
    if (st.nerrors == 0)
        add(errors, where, location, "schema", "does not match the schema");
    return false;
}

/* Where the part of `path` below `base` starts, or SIZE_MAX when it isn't below it. */
static size_t below_base(apg_str path, apg_str base)
{
    if (base.n == 0)
        return 0;
    if (path.n < base.n || memcmp(path.p, base.p, base.n) != 0)
        return SIZE_MAX;
    if (path.n > base.n && path.p[base.n] != '/')
        return SIZE_MAX;
    return base.n;
}

typedef struct located {
    int op;
    apg_route_status status;
    const apg_route* route; /* METHOD_NOT_ALLOWED: the route whose methods the path allows */
    apg_str* caps;
    size_t ncaps;
} located;

/* Routes the path below each base path in turn: the first one that has the operation wins, then
 * the first one that has the path. */
static void locate(const apg_spec* spec, apg_arena* a, apg_str method, apg_str path, located* out)
{
    size_t room = apg_router_max_params(spec->router);
    out->caps = apg_alloc(a, (room ? room : 1) * sizeof(apg_str));
    out->ncaps = 0;
    out->op = -1;
    const apg_route* missed = NULL;
    for (size_t k = 0; k < spec->nbases; k++) {
        size_t from = below_base(path, spec->bases[k]);
        if (from == SIZE_MAX)
            continue;
        apg_str rest = apg_sub(path, from, path.n);
        apg_route_match m;
        m.caps = out->caps;
        apg_router_search(spec->router, a, method, rest, &m);
        if (m.status == APG_ROUTE_METHOD_NOT_ALLOWED && apg_str_eqz(method, "HEAD"))
            apg_router_search(spec->router, a, APG_LIT("GET"), rest, &m);
        if (m.status == APG_ROUTE_FOUND) {
            out->status = APG_ROUTE_FOUND;
            out->op = m.op;
            out->route = m.route;
            out->ncaps = m.ncaps;
            return;
        }
        if (m.status == APG_ROUTE_METHOD_NOT_ALLOWED && !missed)
            missed = m.route;
    }
    out->status = missed ? APG_ROUTE_METHOD_NOT_ALLOWED : APG_ROUTE_NOT_FOUND;
    out->route = missed;
}

static apg_str upper_method(apg_arena* a, const char* method, size_t len)
{
    if (!method)
        return APG_LIT("GET");
    apg_str m = { method, len };
    for (size_t i = 0; i < len; i++)
        if (method[i] >= 'a' && method[i] <= 'z')
            return apg_str_of(upper_copy(a, m));
    return m;
}

/* Routing a request; sets the result of one the document has no operation for. */
static bool route_request(vctx* v, apg_str method, apg_str path, located* where, apg_result* result)
{
    apg_arena* a = &v->ctx->scratch;
    locate(v->spec, a, method, path, where);
    /* quoted in messages */
    method = apg_quote(a, method);
    path = apg_quote(a, path);
    if (where->status == APG_ROUTE_FOUND)
        return true;
    if (where->status == APG_ROUTE_METHOD_NOT_ALLOWED) {
        const char* allowed = apg_route_allowed(where->route);
        add(&v->errors, "path", "path", "method-not-allowed",
            apg_printf(a, "%.*s %.*s is not in the document; the path allows %s", (int)method.n,
                method.p, (int)path.n, path.p, allowed));
        result->status = 405;
        result->allowed = allowed;
    } else {
        add(&v->errors, "path", "path", "unknown-path",
            apg_printf(a, "%.*s %.*s matches no path of the document", (int)method.n, method.p,
                (int)path.n, path.p));
        result->status = 404;
    }
    return false;
}

static void validate_parameters(
    vctx* v, const sp_op* op, const located* where, apg_str query, const apg_headers* headers)
{
    apg_arena* a = &v->ctx->scratch;
    apg_read_env env = { a, &v->ctx->json, (int)v->ctx->limits.max_json_depth };
    apg_query q = { NULL, NULL, 0 };
    bool scanned = false;
    apg_cookies cookies = { NULL, NULL, 0 };
    bool cookies_read = false;
    for (size_t i = 0; i < op->nparams; i++) {
        const sp_param* p = op->params[i];
        apg_read r;
        if (p->rules.in == APG_IN_PATH) {
            int k = op->capture_of[i];
            apg_read_path(
                &env, &p->rules, k >= 0 && (size_t)k < where->ncaps ? &where->caps[k] : NULL, &r);
        } else {
            if (p->rules.in == APG_IN_QUERY && !scanned) {
                apg_query_scan(a, query, &q);
                scanned = true;
            } else if (p->rules.in == APG_IN_COOKIE && !cookies_read) {
                apg_cookies_scan(a, headers, &cookies);
                cookies_read = true;
            }
            apg_read_parameter(&env, &p->rules, &q, &cookies, headers, &r);
        }
        const char* loc = IN_NAMES[p->rules.in];
        if (!r.present) {
            if (p->required)
                add(&v->errors, loc, p->location, "required", "is required");
        } else if (r.error) {
            add(&v->errors, loc, p->location, "style", r.error);
        } else if (r.value) {
            check_value(v, r.value, p->schema, loc, p->location, &v->errors);
        }
    }
    if (!v->spec->reject_unknown_query)
        return;
    if (!scanned)
        apg_query_scan(a, query, &q);
    for (size_t i = 0; i < q.n; i++) {
        apg_str name = q.names[i];
        bool declared = false;
        for (size_t k = 0; k < op->nparams && !declared; k++) {
            const sp_param* p = op->params[k];
            if (p->rules.in != APG_IN_QUERY)
                continue;
            apg_str pn = p->rules.name;
            declared = apg_str_eq(name, pn)
                || (name.n > pn.n && memcmp(name.p, pn.p, pn.n) == 0 && name.p[pn.n] == '[')
                || (p->direct_props.count
                    && apg_map_find(&p->direct_props, name.p ? name.p : "", name.n));
        }
        name = apg_quote(a, name);
        if (!declared)
            add(&v->errors, "query", apg_printf(a, "query.%.*s", (int)name.n, name.p),
                "unknown-parameter", "is not a parameter of the operation");
    }
}

static const apg_value* parse_json(vctx* v, apg_str text, const char** err)
{
    apg_json_options jo = { (int)v->ctx->limits.max_json_depth, false };
    char buf[160];
    const apg_value* value = apg_json_parse(
        &v->ctx->scratch, &v->ctx->json, text.p ? text.p : "", text.n, &jo, buf, sizeof buf);
    if (!value)
        *err = apg_strdup(&v->ctx->scratch, buf);
    return value;
}

static const char* declared_list(apg_arena* a, const sp_content* c)
{
    apg_buf b;
    apg_buf_init(&b, a, 64);
    for (size_t i = 0; i < c->n; i++) {
        if (i)
            apg_buf_add(&b, ", ", 2);
        apg_buf_addz(&b, c->items[i].key);
    }
    return apg_buf_cstr(&b);
}

/* the status a gateway answers with, from the error that decides it, or 0 */
static int validate_body(
    vctx* v, const sp_op* op, const apg_request* req, const apg_headers* headers)
{
    const sp_body* declared = op->body;
    if (!declared)
        return 0;
    apg_arena* a = &v->ctx->scratch;
    apg_str body = { req->body ? req->body : "", req->body ? req->body_len : 0 };
    if (!req->has_body || body.n == 0) {
        if (declared->required)
            add(&v->errors, "body", "body", "required", "a body is required");
        return 0;
    }
    apg_str header = { "", 0 };
    bool has_header = apg_header_first(headers, APG_LIT("content-type"), &header);
    apg_media actual_m;
    const apg_media* actual
        = has_header && apg_media_parse(a, header, &actual_m) ? &actual_m : NULL;
    long idx = apg_media_match(declared->content.medias, declared->content.n, actual);
    if (idx < 0) {
        if (has_header)
            header = apg_quote(a, header);
        add(&v->errors, "body", "header.Content-Type", "unsupported-media-type",
            apg_printf(a, "%.*s is not one of %s", has_header ? (int)header.n : 6,
                has_header ? header.p : "(none)", declared_list(a, &declared->content)));
        return 415;
    }
    const sp_media* entry = &declared->content.items[idx];
    if (entry->schema < 0)
        return 0;
    const apg_media* effective = actual ? actual : entry->media;
    if (!effective)
        return 0;
    const apg_value* instance = NULL;
    if (apg_media_is_json(effective)) {
        const char* err = NULL;
        instance = parse_json(v, body, &err);
        if (!instance) {
            add(&v->errors, "body", "body", "malformed-json", err);
            return 400;
        }
    } else if (apg_media_is_form(effective)) {
        instance = apg_decode_form(a, body, entry->facts);
    } else if (apg_str_eqz(effective->type, "multipart")) {
        instance = apg_decode_multipart(
            a, body, apg_media_param_get(effective, "boundary"), entry->facts);
        if (!instance) {
            add(&v->errors, "body", "body", "malformed-multipart",
                "the body is not a multipart body with the Content-Type's boundary");
            return 400;
        }
    } else if (apg_str_eqz(effective->type, "text") && !apg_media_is_xml(effective)) {
        if (body.n > UINT32_MAX)
            apg_arena_fail(a);
        apg_value* s = apg_calloc(a, 1, sizeof(apg_value));
        s->type = APG_STRING;
        s->len = (uint32_t)body.n;
        s->u.s = body.p;
        instance = s;
    }
    if (instance)
        check_value(v, instance, entry->schema, "body", "body", &v->errors);
    return 0;
}

static void begin(
    vctx* v, const apg_spec* spec, apg_context* ctx, jmp_buf* fail, apg_result* result)
{
    apg_context_begin(ctx, fail);
    memset(result, 0, sizeof *result);
    result->operation = -1;
    v->spec = spec;
    v->ctx = ctx;
    apg_errlist_init(&v->errors, &ctx->scratch);
    apg_errlist_init(&v->warnings, &ctx->scratch);
}

static void finish(vctx* v, apg_result* result)
{
    result->errors = v->errors.items;
    result->error_count = v->errors.n;
    result->warnings = v->warnings.items;
    result->warning_count = v->warnings.n;
    result->valid = v->errors.n == 0;
    apg_context_end(v->ctx);
}

static int validate_request_in(const apg_spec* spec, apg_context* ctx, const apg_request* req,
    apg_result* result, jmp_buf* fail)
{
    vctx v;
    begin(&v, spec, ctx, fail, result);
    apg_arena* a = &ctx->scratch;
    apg_str path = req->path ? (apg_str) { req->path, req->path_len } : APG_LIT("/");
    apg_str query = { req->query ? req->query : "", req->query ? req->query_len : 0 };
    if (!req->has_query) {
        size_t at = apg_find_char(path, '?', 0);
        query = at == SIZE_MAX ? APG_LIT("") : apg_sub(path, at + 1, path.n);
        if (at != SIZE_MAX)
            path = apg_sub(path, 0, at);
    }
    apg_str method = upper_method(a, req->method, req->method_len);
    located where;
    if (!route_request(&v, method, path, &where, result)) {
        finish(&v, result);
        return 0;
    }
    const sp_op* op = spec->ops[where.op];
    result->operation = where.op;
    apg_headers headers = { req->headers, req->headers ? req->header_count : 0 };
    validate_parameters(&v, op, &where, query, &headers);
    int status = validate_body(&v, op, req, &headers);
    if (v.errors.n)
        result->status = status ? status : 422;
    finish(&v, result);
    return result->valid;
}

int apg_validate_request(
    const apg_spec* spec, apg_context* ctx, const apg_request* req, apg_result* result)
{
    /* the work is done by a function of its own, whose variables the jump can't clobber */
    jmp_buf fail;
    if (setjmp(fail)) {
        apg_context_end(ctx);
        apg_result_too_large(result, false);
        return 0;
    }
    return validate_request_in(spec, ctx, req, result, &fail);
}

static int find_operation_in(const apg_spec* spec, apg_context* ctx, const char* method,
    size_t method_len, const char* path, size_t path_len, apg_result* result, jmp_buf* fail)
{
    vctx v;
    begin(&v, spec, ctx, fail, result);
    apg_str m = upper_method(&ctx->scratch, method, method_len);
    apg_str p = path ? (apg_str) { path, path_len } : APG_LIT("/");
    located where;
    if (route_request(&v, m, p, &where, result))
        result->operation = where.op;
    finish(&v, result);
    result->valid = result->operation >= 0;
    return result->operation;
}

int apg_find_operation(const apg_spec* spec, apg_context* ctx, const char* method,
    size_t method_len, const char* path, size_t path_len, apg_result* result)
{
    /* the work is done by a function of its own, whose variables the jump can't clobber */
    jmp_buf fail;
    if (setjmp(fail)) {
        apg_context_end(ctx);
        apg_result_too_large(result, false);
        return -1;
    }
    return find_operation_in(spec, ctx, method, method_len, path, path_len, result, &fail);
}

/* The declared response a status falls under: its own, else the first range ("2XX"), else
 * "default". */
static const sp_response* declared_response(const sp_op* op, int status)
{
    const sp_response *range = NULL, *fallback = NULL;
    int hundreds = status >= 0 ? status / 100 : -((-status + 99) / 100);
    for (size_t i = 0; i < op->nresponses; i++) {
        const sp_response* r = op->responses[i];
        if (r->status && r->status == status)
            return r;
        if (!range && r->range && r->range == hundreds)
            range = r;
        if (!fallback && strcmp(r->key, "default") == 0)
            fallback = r;
    }
    return range ? range : fallback;
}

static const char* declared_statuses(apg_arena* a, const sp_op* op)
{
    if (op->nresponses == 0)
        return "none";
    apg_buf b;
    apg_buf_init(&b, a, 64);
    for (size_t i = 0; i < op->nresponses; i++) {
        if (i)
            apg_buf_add(&b, ", ", 2);
        apg_buf_addz(&b, op->responses[i]->key);
    }
    return apg_buf_cstr(&b);
}

static int validate_response_in(const apg_spec* spec, apg_context* ctx, int operation,
    const char* method, size_t method_len, const char* path, size_t path_len,
    const apg_response* res, apg_result* result, jmp_buf* fail)
{
    vctx v;
    begin(&v, spec, ctx, fail, result);
    apg_arena* a = &ctx->scratch;
    const sp_op* op = NULL;
    apg_str m;
    if (method)
        m = upper_method(a, method, method_len);
    else if (operation >= 0 && (size_t)operation < spec->nops)
        m = apg_str_of(spec->ops[operation]->method);
    else
        m = APG_LIT("GET");
    if (operation >= 0 && (size_t)operation < spec->nops) {
        op = spec->ops[operation];
        result->operation = operation;
    } else {
        located where;
        locate(spec, a, m, path ? (apg_str) { path, path_len } : APG_LIT("/"), &where);
        if (where.status == APG_ROUTE_FOUND) {
            op = spec->ops[where.op];
            result->operation = where.op;
        }
    }
    if (!op) {
        finish(&v, result);
        return 1;
    }
    int status = res->status;
    apg_str body = { res->body ? res->body : "", res->body ? res->body_len : 0 };
    const sp_response* declared = declared_response(op, status);
    if (!declared) {
        apg_errlist* list = (status >= 200 && status < 300) ? &v.errors : &v.warnings;
        add(list, "response", "response.status", "unknown-status",
            apg_printf(a, "%s %s declares no response for status %d; it has %s", op->method,
                op->path, status, declared_statuses(a, op)));
        finish(&v, result);
        return result->valid;
    }
    result->response = declared->key;
    apg_headers headers = { res->headers, res->headers ? res->header_count : 0 };
    bool no_body = status == 204 || status == 304 || apg_str_eqz(m, "HEAD")
        || (status >= 100 && status < 200);
    if (!no_body) {
        const sp_content* content = declared->content;
        if (content->n == 0) {
            if (body.n)
                add(&v.warnings, "response", "response.body", "unexpected",
                    apg_printf(a,
                        "the %s response declares no content, but has a body of %zu bytes",
                        declared->key, body.n));
        } else if (body.n == 0) {
            add(&v.errors, "response", "response.body", "required",
                apg_printf(a, "the response has no body; the %s response declares %s",
                    declared->key, declared_list(a, content)));
        } else {
            apg_str header = { "", 0 }, encoding = { "", 0 };
            bool has_header = apg_header_first(&headers, APG_LIT("content-type"), &header);
            apg_media actual_m;
            const apg_media* actual
                = has_header && apg_media_parse(a, header, &actual_m) ? &actual_m : NULL;
            long idx = apg_media_match(content->medias, content->n, actual);
            bool encoded = apg_header_first(&headers, APG_LIT("content-encoding"), &encoding)
                && encoding.n && !apg_str_ieq(encoding, APG_LIT("identity"));
            if (idx < 0) {
                if (has_header)
                    header = apg_quote(a, header);
                add(&v.errors, "response", "response.header.Content-Type", "unsupported-media-type",
                    apg_printf(a, "%.*s is not one of %s", has_header ? (int)header.n : 6,
                        has_header ? header.p : "(none)", declared_list(a, content)));
            } else if (content->items[idx].schema >= 0 && !encoded) {
                const sp_media* entry = &content->items[idx];
                const apg_media* effective = actual ? actual : entry->media;
                const apg_value* instance = NULL;
                if (effective && apg_media_is_json(effective)) {
                    const char* err = NULL;
                    instance = parse_json(&v, body, &err);
                    if (!instance)
                        add(&v.errors, "response", "response.body", "malformed-json", err);
                } else if (effective && apg_str_eqz(effective->type, "text")
                    && !apg_media_is_xml(effective)) {
                    if (body.n > UINT32_MAX)
                        apg_arena_fail(a);
                    apg_value* s = apg_calloc(a, 1, sizeof(apg_value));
                    s->type = APG_STRING;
                    s->len = (uint32_t)body.n;
                    s->u.s = body.p;
                    instance = s;
                } else if (effective && apg_media_is_form(effective)) {
                    instance = apg_decode_form(a, body, entry->facts);
                }
                if (instance)
                    check_value(
                        &v, instance, entry->schema, "response", "response.body", &v.errors);
            }
        }
    }
    for (size_t i = 0; i < declared->nheaders; i++) {
        const sp_header* h = declared->headers[i];
        apg_str first = { "", 0 };
        if (!apg_header_first(&headers, apg_str_of(h->name), &first)) {
            if (h->required)
                add(&v.errors, "response", h->location, "required", "is required");
        } else if (h->schema >= 0) {
            check_value(
                &v, apg_typed(a, h->facts, first), h->schema, "response", h->location, &v.errors);
        }
    }
    finish(&v, result);
    return result->valid;
}

int apg_validate_response(const apg_spec* spec, apg_context* ctx, int operation, const char* method,
    size_t method_len, const char* path, size_t path_len, const apg_response* res,
    apg_result* result)
{
    /* the work is done by a function of its own, whose variables the jump can't clobber */
    jmp_buf fail;
    if (setjmp(fail)) {
        apg_context_end(ctx);
        apg_result_too_large(result, true);
        return 0;
    }
    return validate_response_in(
        spec, ctx, operation, method, method_len, path, path_len, res, result, &fail);
}
