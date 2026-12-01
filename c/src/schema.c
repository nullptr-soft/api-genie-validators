/* JSON Schema compiled into nodes of checks, and validated over JSON values.
 *
 * `apg_compiler_compile` walks the schema once to find its resources (`$id`), anchors and dynamic
 * anchors, then turns every schema object it reaches into a node: a list of checks, one per
 * keyword, in the order the Lua library runs them. References are resolved before the node is
 * returned, so a bad pattern or a dangling `$ref` is a compile error, never a validation-time one.
 *
 * Dialects: draft 4, 6, 7, 2019-09, 2020-12, and OpenAPI's oas30 (draft 7's keywords plus
 * `nullable`, `$ref` hiding its siblings, boolean `exclusiveMinimum`/`exclusiveMaximum`
 * accepted), oas31 (2020-12) and Swagger 2.0's (draft 4 plus `x-nullable` and `type: file`). A
 * `$schema` naming another meta-schema that the resources hold is read for its `$vocabulary`
 * (`custom_dialect`).
 *
 * `unevaluatedProperties` and `unevaluatedItems` need to know what the other keywords evaluated.
 * Those annotations are collected only below a node that has one of them; everywhere else
 * validation passes NULL and pays nothing for them.
 *
 * Validation is bounded: references nest at most `max_depth` deep, a reference that comes back to
 * its own evaluation of the same instance aborts the validation (as jv_schema does), and every
 * allocation comes from the caller's scratch arena, whose limit ends a validation that would need
 * more. Everything else nests as deep as the schema, which compiling bounds, or as the value,
 * which parsing bounds. */

#include "schema.h"

#include <math.h>
#include <stdio.h>

#include "formats.h"
#include "ids.h"
#include "uri.h"

/* Dialects --------------------------------------------------------------------------------- */

typedef struct dialect {
    const char* id; /* the keyword of a schema's identifier */
    bool ref_alone, bool_exclusive, num_exclusive, legacy_items, dependencies, has_const, contains,
        property_names, conditionals, content_asserts, format_asserts, legacy_anchor, modern,
        nullable, x_nullable, file_type;
    bool dynamic; /* $dynamicRef and $dynamicAnchor (2020-12) */
    bool recursive; /* $recursiveRef and $recursiveAnchor (2019-09) */
    bool contains_evaluates; /* the items `contains` matches count as evaluated (2020-12) */
    /* a custom meta-schema's `$vocabulary` left these out: their keywords are ignored */
    bool no_validation, no_applicator, no_unevaluated;
} dialect;

static const dialect DIALECTS[APG_DIALECT_COUNT] = {
    [APG_DRAFT4] = { .id = "id",
        .ref_alone = true,
        .bool_exclusive = true,
        .legacy_items = true,
        .dependencies = true,
        .format_asserts = true },
    [APG_DRAFT6] = { .id = "$id",
        .ref_alone = true,
        .legacy_items = true,
        .dependencies = true,
        .has_const = true,
        .contains = true,
        .property_names = true,
        .format_asserts = true,
        .legacy_anchor = true },
    [APG_DRAFT7] = { .id = "$id",
        .ref_alone = true,
        .legacy_items = true,
        .dependencies = true,
        .has_const = true,
        .contains = true,
        .property_names = true,
        .conditionals = true,
        .content_asserts = true,
        .format_asserts = true,
        .legacy_anchor = true },
    /* `items` as an array and `additionalItems` as in draft 7, `$recursiveRef` and
       `$recursiveAnchor`, and `contains` evaluates no item for `unevaluatedItems` */
    [APG_2019_09] = { .id = "$id",
        .has_const = true,
        .contains = true,
        .property_names = true,
        .conditionals = true,
        .modern = true,
        .legacy_items = true,
        .recursive = true,
        .dependencies = true },
    /* `dependencies` stays, as most 2020-12 validators keep it for schemas written for draft 7 */
    [APG_2020_12] = { .id = "$id",
        .has_const = true,
        .contains = true,
        .property_names = true,
        .conditionals = true,
        .modern = true,
        .dynamic = true,
        .contains_evaluates = true,
        .dependencies = true },
    [APG_OAS30] = { .id = "$id",
        .ref_alone = true,
        .legacy_items = true,
        .dependencies = true,
        .has_const = true,
        .contains = true,
        .property_names = true,
        .conditionals = true,
        .content_asserts = true,
        .format_asserts = true,
        .legacy_anchor = true,
        .nullable = true,
        .bool_exclusive = true,
        .num_exclusive = true },
    [APG_OAS31] = { .id = "$id",
        .has_const = true,
        .contains = true,
        .property_names = true,
        .conditionals = true,
        .modern = true,
        .dynamic = true,
        .contains_evaluates = true,
        .dependencies = true },
    [APG_SWAGGER20] = { .id = "id",
        .ref_alone = true,
        .bool_exclusive = true,
        .legacy_items = true,
        .dependencies = true,
        .format_asserts = true,
        .x_nullable = true,
        .file_type = true },
};

bool apg_dialect_is_modern(apg_dialect_id d) { return DIALECTS[d].modern; }

/* The keywords of the validation and applicator vocabularies, which a dialect without them
 * ignores. */
static const char* const VALIDATION[] = { "type", "enum", "const", "multipleOf", "maximum",
    "exclusiveMaximum", "minimum", "exclusiveMinimum", "maxLength", "minLength", "pattern",
    "maxItems", "minItems", "uniqueItems", "maxContains", "minContains", "maxProperties",
    "minProperties", "required", "dependentRequired" };
static const char* const APPLICATOR[] = { "prefixItems", "items", "additionalItems", "contains",
    "additionalProperties", "properties", "patternProperties", "dependentSchemas", "propertyNames",
    "if", "then", "else", "allOf", "anyOf", "oneOf", "not" };

static bool listed(const char* const* list, size_t n, const char* name)
{
    for (size_t i = 0; i < n; i++)
        if (strcmp(list[i], name) == 0)
            return true;
    return false;
}

/* The member `name` of a schema as its dialect sees it: NULL for a keyword of a vocabulary the
 * dialect leaves out. */
static const apg_value* kw(const dialect* spec, const apg_value* node, const char* name)
{
    if ((spec->no_validation && listed(VALIDATION, sizeof VALIDATION / sizeof VALIDATION[0], name))
        || (spec->no_applicator
            && listed(APPLICATOR, sizeof APPLICATOR / sizeof APPLICATOR[0], name)))
        return NULL;
    return apg_get(node, name);
}

static bool kw_true(const dialect* spec, const apg_value* node, const char* name)
{
    const apg_value* v = kw(spec, node, name);
    return v && v->type == APG_TRUE;
}

static apg_str kw_str(const dialect* spec, const apg_value* node, const char* name)
{
    const apg_value* v = kw(spec, node, name);
    return apg_is_string(v) ? apg_vstr(v) : (apg_str) { NULL, 0 };
}

static const struct {
    const char* name;
    apg_dialect_id id;
} DIALECT_NAMES[] = {
    { "draft4", APG_DRAFT4 },
    { "draft6", APG_DRAFT6 },
    { "draft7", APG_DRAFT7 },
    { "2019-09", APG_2019_09 },
    { "2020-12", APG_2020_12 },
    { "oas30", APG_OAS30 },
    { "oas31", APG_OAS31 },
    { "swagger20", APG_SWAGGER20 },
};

bool apg_dialect_by_name(const char* name, apg_dialect_id* out)
{
    for (size_t i = 0; i < sizeof DIALECT_NAMES / sizeof DIALECT_NAMES[0]; i++) {
        if (strcmp(name, DIALECT_NAMES[i].name) == 0) {
            *out = DIALECT_NAMES[i].id;
            return true;
        }
    }
    return false;
}

static const struct {
    const char* uri;
    apg_dialect_id id;
} DIALECT_URIS[] = {
    { "http://json-schema.org/draft-04/schema", APG_DRAFT4 },
    { "http://json-schema.org/draft-06/schema", APG_DRAFT6 },
    { "http://json-schema.org/draft-07/schema", APG_DRAFT7 },
    { "https://json-schema.org/draft/2019-09/schema", APG_2019_09 },
    { "https://json-schema.org/draft/2020-12/schema", APG_2020_12 },
    { "https://spec.openapis.org/oas/3.1/dialect/base", APG_OAS31 },
    { "https://spec.openapis.org/oas/3.1/dialect/2024-11-10", APG_OAS31 },
};

bool apg_dialect_from_uri(apg_str s, apg_dialect_id* out)
{
    apg_str doc = apg_uri_doc(s);
    for (int pass = 0; pass < 2; pass++) {
        for (size_t i = 0; i < sizeof DIALECT_URIS / sizeof DIALECT_URIS[0]; i++) {
            if (apg_str_eqz(doc, DIALECT_URIS[i].uri)) {
                *out = DIALECT_URIS[i].id;
                return true;
            }
        }
        if (doc.n && doc.p[doc.n - 1] == '#')
            doc.n--;
        else
            break;
    }
    return false;
}

/* Subschema keywords, for walking: single schemas, arrays of schemas, maps of schemas. */
static const char* const SINGLE[]
    = { "additionalProperties", "additionalItems", "contains", "propertyNames", "not", "if", "then",
          "else", "unevaluatedProperties", "unevaluatedItems", "contentSchema" };
static const char* const ARRAYS[] = { "allOf", "anyOf", "oneOf", "prefixItems" };
static const char* const MAPS[] = { "properties", "patternProperties", "$defs", "definitions",
    "dependentSchemas", "dependencies" };
#define COUNT(a) (sizeof(a) / sizeof((a)[0]))

/* Nodes and checks -------------------------------------------------------------------------- */

typedef enum check_kind {
    CK_FALSE,
    CK_TYPE,
    CK_ENUM,
    CK_CONST,
    CK_MINIMUM,
    CK_MAXIMUM,
    CK_XMIN,
    CK_XMAX,
    CK_MULTIPLE,
    CK_MINLEN,
    CK_MAXLEN,
    CK_PATTERN,
    CK_FORMAT,
    CK_CONTENT,
    CK_MINITEMS,
    CK_MAXITEMS,
    CK_UNIQUE,
    CK_ITEMS,
    CK_CONTAINS,
    CK_REQUIRED,
    CK_PROPCOUNT,
    CK_PROPS,
    CK_PROPNAMES,
    CK_DEPS,
    CK_ALLOF,
    CK_ANYOF,
    CK_ONEOF,
    CK_NOT,
    CK_IF,
    CK_IF_ALONE,
    CK_REF,
    CK_DYNREF,
    CK_RECREF,
    CK_MAXDEPTH,
    CK_UNEVAL_ITEMS,
    CK_UNEVAL_PROPS,
} check_kind;

/* type names as bits */
enum {
    T_NULL = 1,
    T_BOOLEAN = 2,
    T_OBJECT = 4,
    T_ARRAY = 8,
    T_NUMBER = 16,
    T_INTEGER = 32,
    T_STRING = 64,
};

typedef struct ref_slot {
    const apg_node* target;
    uint32_t resource;
    const char* where;
    /* $dynamicRef: the anchor's name when the reference is dynamic */
    apg_str name;
    bool dynamic;
    /* $recursiveRef: the target is a root with `"$recursiveAnchor": true` */
    bool recursive;
    apg_usage usage;
} ref_slot;

typedef enum ref_kind { REF_PLAIN, REF_DYNAMIC, REF_RECURSIVE } ref_kind;
static const char* const REF_KEYWORDS[] = { "$ref", "$dynamicRef", "$recursiveRef" };

typedef struct items_check {
    const apg_node** prefix;
    uint32_t np;
    const apg_node* rest;
} items_check;

typedef struct contains_check {
    const apg_node* node;
    double min_c, max_c;
    bool has_max, min_default;
    bool evaluates; /* the items it matches count as evaluated (2020-12, not 2019-09) */
    const char *where_min, *where_max;
} contains_check;

typedef struct names_check {
    apg_str* names;
    uint32_t n;
} names_check;

typedef struct count_check {
    bool has_min, has_max;
    double min, max;
    const char *where_min, *where_max;
} count_check;

typedef struct pattern_prop {
    apg_regex* re;
    const apg_node* node;
    const char* where;
} pattern_prop;

typedef struct props_check {
    apg_map props; /* name -> node */
    bool has_props;
    pattern_prop* patterns;
    uint32_t npat;
    const apg_node* additional;
    bool additional_false;
} props_check;

typedef struct dep_required {
    apg_str name;
    apg_str* names;
    uint32_t n;
    const char* where;
    const char* kw;
} dep_required;

typedef struct dep_schema {
    apg_str name;
    const apg_node* node;
} dep_schema;

typedef struct deps_check {
    dep_required* req;
    uint32_t nreq;
    dep_schema* sch;
    uint32_t nsch;
} deps_check;

typedef struct if_check {
    const apg_node *if_node, *then_node, *else_node;
} if_check;

typedef struct content_check {
    bool base64, json;
    const char *where_e, *where_m;
} content_check;

typedef struct check {
    uint8_t kind;
    bool flag; /* exclusive for minimum and maximum; `false` for the unevaluated ones */
    uint32_t n;
    const char* where;
    union {
        double num;
        uint32_t types;
        const apg_value* value;
        const apg_node* node;
        const apg_node** nodes;
        apg_regex* re;
        int fmt;
        void* p;
    } u;
    const char* text; /* the expected types of `type` */
} check;

/* API Genie's extension `x-apigenie-max-depth`: a value that nests deeper fails the schema with one
 * error, and the schema's other keywords don't see it. */
#define MAX_DEPTH "x-apigenie-max-depth"

typedef struct max_depth_check {
    double levels;
    const char* where;
    const char* message;
} max_depth_check;

struct apg_node {
    check* checks;
    uint32_t n;
    bool unevaluated;
    uint32_t resource; /* the resource a node that is one's root enters, 0 for none */
    const max_depth_check* max_depth; /* or NULL */
};

static const apg_node ALWAYS = { NULL, 0, false, 0, NULL };
static check NEVER_CHECK = { CK_FALSE, false, 0, NULL, { 0 }, NULL };
static const apg_node NEVER = { &NEVER_CHECK, 1, false, 0, NULL };

typedef struct dyn_anchor {
    uint32_t resource;
    apg_str name;
    const apg_value* schema;
    const apg_node* node[3]; /* by usage */
} dyn_anchor;

void apg_compiled_free(apg_compiled* c)
{
    for (size_t i = 0; i < c->regexes.n; i++)
        apg_regex_free(c->regexes.items[i]);
    c->regexes.n = 0;
}

/* The compiler ------------------------------------------------------------------------------ */

typedef struct winfo {
    const char* base;
    const dialect* dialect;
    const char* resource;
    const char* ptr; /* NULL until pointer_of works it out */
    struct winfo* parent;
    const char* kw;
    apg_str key;
    int64_t index; /* -1 when the key is a name */
    bool has_key;
} winfo;

typedef struct pending {
    ref_slot* slot;
    winfo* info;
    const char* absolute;
    apg_str ref;
    ref_kind kind;
    apg_usage usage;
} pending;

struct apg_compiler {
    apg_compiled* out;
    apg_arena* arena; /* the compiled schemas' */
    apg_arena tmp; /* what only compiling needs */
    apg_compile_options opt;
    const apg_value* root;
    apg_map resources; /* absolute URI without fragment -> schema */
    apg_map anchors; /* "uri#name" -> schema */
    apg_map info; /* schema -> winfo */
    apg_map compiled[3]; /* schema -> node, by usage */
    apg_map resource_ids; /* URI -> number */
    apg_map loading; /* documents of `resources` already walked */
    apg_map meta; /* meta-schema URI -> its dialect, or &NO_DIALECT */
    apg_ids* ids; /* the document's $ids and anchors, made on the first reference that needs it */
    apg_vec pending;
    size_t next_pending;
    apg_vec errors;
    apg_usage usage; /* of the schema being compiled */
};

static void cerror(apg_compiler* c, const char* location, const char* fmt, ...) APG_PRINTF(3, 4);

#include <stdarg.h>
static void cerror(apg_compiler* c, const char* location, const char* fmt, ...)
{
    apg_buf b;
    apg_buf_init(&b, c->arena, 128);
    apg_buf_addz(&b, location);
    apg_buf_add(&b, ": ", 2);
    char small[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(small, sizeof small, fmt, ap);
    va_end(ap);
    apg_buf_addz(&b, small);
    apg_vec_push(&c->errors, &c->tmp, (void*)apg_buf_cstr(&b));
}

static uint32_t resource_id(apg_compiler* c, const char* uri)
{
    if (!uri)
        return 0;
    apg_map_entry* e = apg_map_find(&c->resource_ids, uri, strlen(uri));
    if (e)
        return (uint32_t)(uintptr_t)e->value;
    uint32_t id = ++c->out->resources;
    apg_map_put(&c->resource_ids, &c->tmp, uri, strlen(uri), (void*)(uintptr_t)id);
    return id;
}

static const char* cat3(apg_arena* a, const char* x, const char* y, const char* z)
{
    return apg_printf(a, "%s%s%s", x ? x : "", y ? y : "", z ? z : "");
}

static winfo* info_of(apg_compiler* c, const apg_value* node)
{
    return apg_pmap_get(&c->info, node);
}

/* The vocabularies a meta-schema's `$vocabulary` may list, and the part each plays. */
enum {
    V_CORE = 1,
    V_APPLICATOR = 2,
    V_UNEVALUATED = 4,
    V_VALIDATION = 8,
    V_META = 16,
    V_FORMAT = 32,
    V_FORMAT_ASSERTION = 64,
    V_CONTENT = 128
};

static const struct {
    const char* uri;
    int kind;
} VOCABULARIES[] = {
    { "https://json-schema.org/draft/2020-12/vocab/core", V_CORE },
    { "https://json-schema.org/draft/2020-12/vocab/applicator", V_APPLICATOR },
    { "https://json-schema.org/draft/2020-12/vocab/unevaluated", V_UNEVALUATED },
    { "https://json-schema.org/draft/2020-12/vocab/validation", V_VALIDATION },
    { "https://json-schema.org/draft/2020-12/vocab/meta-data", V_META },
    { "https://json-schema.org/draft/2020-12/vocab/format-annotation", V_FORMAT },
    { "https://json-schema.org/draft/2020-12/vocab/format-assertion", V_FORMAT_ASSERTION },
    { "https://json-schema.org/draft/2020-12/vocab/content", V_CONTENT },
    { "https://json-schema.org/draft/2019-09/vocab/core", V_CORE },
    { "https://json-schema.org/draft/2019-09/vocab/applicator", V_APPLICATOR },
    { "https://json-schema.org/draft/2019-09/vocab/validation", V_VALIDATION },
    { "https://json-schema.org/draft/2019-09/vocab/meta-data", V_META },
    { "https://json-schema.org/draft/2019-09/vocab/format", V_FORMAT },
    { "https://json-schema.org/draft/2019-09/vocab/content", V_CONTENT },
    /* OpenAPI 3.1's own vocabulary: discriminator, xml, externalDocs and example annotate */
    { "https://spec.openapis.org/oas/3.1/vocab/base", V_META },
};

/* what `meta` holds for a meta-schema that names no dialect */
static const dialect NO_DIALECT;

/* The document `resources` holds under a URI (without fragment), or NULL. */
static const apg_value* resource_doc(apg_compiler* c, apg_str doc)
{
    for (size_t i = 0; i < c->opt.resource_count; i++)
        if (apg_str_eqz(doc, c->opt.resources[i].uri))
            return c->opt.resources[i].doc;
    return NULL;
}

/* The dialect a `$schema` naming a meta-schema of its own stands for, or NULL when the resources
 * don't hold it (the schema then keeps the dialect around it). The meta-schema's own `$schema`
 * gives the dialect it builds on (2019-09 or 2020-12), and its `$vocabulary` what it keeps of
 * that: without the validation vocabulary, `type`, `minimum`, `required` and the rest are ignored;
 * without the applicator one, `properties`, `allOf` and the rest; without the unevaluated one,
 * `unevaluated*`; with format-assertion, `format` asserts. A required vocabulary this library
 * doesn't know, or a dialect without the core vocabulary, is a compile error. */
static const dialect* custom_dialect(apg_compiler* c, apg_str declared, const char* location)
{
    apg_str doc = apg_uri_doc(declared);
    const dialect* known = apg_smap_get(&c->meta, doc);
    if (known)
        return known == &NO_DIALECT ? NULL : known;
    const char* docz = apg_strndup(&c->tmp, doc.p, doc.n);
    /* until it is known, and for good when the resources don't hold it */
    apg_smap_put(&c->meta, &c->tmp, apg_str_of(docz), (void*)&NO_DIALECT);
    const apg_value* meta = resource_doc(c, doc);
    if (!apg_is_object(meta))
        return NULL;
    /* a meta-schema that names itself (draft 2020-12's own vocabulary meta-schemas do) or that
       names none builds on 2020-12 */
    const dialect* parent = NULL;
    apg_str named = apg_get_str(meta, "$schema");
    if (named.p && !apg_str_eq(apg_uri_doc(named), doc)) {
        apg_dialect_id id;
        if (apg_dialect_from_uri(named, &id))
            parent = &DIALECTS[id];
        else
            parent = custom_dialect(c, named, location);
    }
    if (!parent)
        parent = &DIALECTS[APG_2020_12];
    const apg_value* vocabulary = apg_get(meta, "$vocabulary");
    if (!apg_is_object(vocabulary)) {
        apg_smap_put(&c->meta, &c->tmp, apg_str_of(docz), (void*)parent);
        return parent;
    }
    int has = 0;
    for (uint32_t i = 0; i < vocabulary->len; i++) {
        apg_str name = apg_vstr(apg_key_at(vocabulary, i));
        int kind = 0;
        for (size_t v = 0; v < sizeof VOCABULARIES / sizeof VOCABULARIES[0]; v++)
            if (apg_str_eqz(name, VOCABULARIES[v].uri))
                kind = VOCABULARIES[v].kind;
        if (kind) {
            has |= kind;
        } else if (apg_member_at(vocabulary, i)->type == APG_TRUE) {
            apg_str shown = apg_quote(&c->tmp, name);
            cerror(c, location,
                "the meta-schema '%s' requires the vocabulary '%.*s', which is not supported", docz,
                (int)shown.n, shown.p);
        }
    }
    if (!(has & V_CORE))
        cerror(c, location, "the meta-schema '%s' leaves out the core vocabulary", docz);
    /* 2019-09 has `unevaluated*` in its applicator vocabulary */
    bool unevaluated = (has & V_UNEVALUATED) || (!parent->dynamic && (has & V_APPLICATOR));
    dialect* spec = apg_alloc(&c->tmp, sizeof(dialect));
    *spec = *parent;
    spec->no_validation = !(has & V_VALIDATION) || parent->no_validation;
    spec->no_applicator = !(has & V_APPLICATOR) || parent->no_applicator;
    spec->no_unevaluated = !unevaluated || parent->no_unevaluated;
    spec->format_asserts = (has & V_FORMAT_ASSERTION) || parent->format_asserts;
    spec->content_asserts = false;
    apg_smap_put(&c->meta, &c->tmp, apg_str_of(docz), spec);
    return spec;
}

static void walk(apg_compiler* c, const apg_value* node, const char* base, const dialect* d,
    const char* resource, const char* ptr, winfo* parent, const char* kw, apg_str key,
    int64_t index, bool has_key)
{
    if (!apg_is_object(node) || info_of(c, node))
        return;
    apg_str declared = apg_get_str(node, "$schema");
    if (declared.p) {
        apg_dialect_id named;
        if (apg_dialect_from_uri(declared, &named)) {
            d = &DIALECTS[named];
        } else {
            const dialect* custom = custom_dialect(
                c, declared, apg_printf(&c->tmp, "%s#%s", base ? base : "", ptr ? ptr : ""));
            if (custom)
                d = custom;
        }
    }
    const dialect* spec = d;
    apg_str id = apg_get_str(node, spec->id);
    if (id.p && !(spec->ref_alone && apg_get(node, "$ref"))) {
        const char* absolute = apg_uri_resolve(&c->tmp, base, id);
        apg_str abs = apg_str_of(absolute);
        apg_str doc = apg_uri_doc(abs);
        apg_str frag;
        bool has_frag = apg_uri_fragment(abs, &frag);
        const char* docz = apg_strndup(c->arena, doc.p, doc.n);
        if (has_frag && frag.n && !spec->modern) {
            /* draft 6 and 7 `"$id": "#name"` names a location; `"$id": "other#name"` both moves
             * the base and names it */
            if (!(id.n && id.p[0] == '#')) {
                base = docz;
                resource = docz;
                ptr = "";
                parent = NULL;
                if (!apg_smap_get(&c->resources, doc))
                    apg_smap_put(&c->resources, &c->tmp, apg_str_of(docz), (void*)node);
            }
            const char* name = cat3(&c->tmp, docz, "#", apg_strndup(&c->tmp, frag.p, frag.n));
            apg_smap_put(&c->anchors, &c->tmp, apg_str_of(name), (void*)node);
        } else if (!spec->modern || !has_frag || frag.n == 0) {
            base = docz;
            resource = docz;
            ptr = "";
            parent = NULL;
            apg_smap_put(&c->resources, &c->tmp, apg_str_of(docz), (void*)node);
        }
    }
    if (spec->modern) {
        apg_str anchor = apg_get_str(node, "$anchor");
        if (anchor.p) {
            const char* name = apg_printf(&c->tmp, "%s#%.*s", base, (int)anchor.n, anchor.p);
            apg_smap_put(&c->anchors, &c->tmp, apg_str_of(name), (void*)node);
        }
        apg_str dyn = spec->dynamic ? apg_get_str(node, "$dynamicAnchor") : (apg_str) { NULL, 0 };
        if (dyn.p) {
            const char* name = apg_printf(&c->tmp, "%s#%.*s", base, (int)dyn.n, dyn.p);
            if (!apg_smap_get(&c->anchors, apg_str_of(name)))
                apg_smap_put(&c->anchors, &c->tmp, apg_str_of(name), (void*)node);
            uint32_t rid = resource_id(c, base);
            /* one entry per resource and name: a later one replaces it */
            dyn_anchor* found = NULL;
            for (size_t i = 0; i < c->out->dynamic.n; i++) {
                dyn_anchor* a = c->out->dynamic.items[i];
                if (a->resource == rid && apg_str_eq(a->name, dyn))
                    found = a;
            }
            if (!found) {
                found = apg_calloc(c->arena, 1, sizeof(dyn_anchor));
                found->resource = rid;
                found->name = (apg_str) { apg_strndup(c->arena, dyn.p, dyn.n), dyn.n };
                apg_vec_push(&c->out->dynamic, c->arena, found);
            }
            found->schema = node;
        }
    }
    if (spec->recursive && ptr && !*ptr && apg_get(node, "$recursiveAnchor")
        && apg_get(node, "$recursiveAnchor")->type == APG_TRUE) {
        uint32_t rid = resource_id(c, base);
        dyn_anchor* found = NULL;
        for (size_t i = 0; i < c->out->recursive.n; i++) {
            dyn_anchor* a = c->out->recursive.items[i];
            if (a->resource == rid)
                found = a;
        }
        if (!found) {
            found = apg_calloc(c->arena, 1, sizeof(dyn_anchor));
            found->resource = rid;
            apg_vec_push(&c->out->recursive, c->arena, found);
        }
        found->schema = node;
    }
    winfo* info = apg_calloc(&c->tmp, 1, sizeof(winfo));
    info->base = base;
    info->dialect = d;
    info->resource = resource;
    info->ptr = ptr;
    info->parent = parent;
    info->kw = kw;
    info->key = key;
    info->index = index;
    info->has_key = has_key;
    apg_pmap_put(&c->info, &c->tmp, node, info);

    apg_str none = { NULL, 0 };
    for (size_t i = 0; i < COUNT(SINGLE); i++) {
        const apg_value* v = apg_get(node, SINGLE[i]);
        if (v)
            walk(c, v, base, d, resource, NULL, info, SINGLE[i], none, -1, false);
    }
    const apg_value* items = apg_get(node, "items");
    if (items) {
        if (apg_is_array(items)) {
            for (uint32_t i = 0; i < items->len; i++)
                walk(c, apg_item_at(items, i), base, d, resource, NULL, info, "items", none, i,
                    true);
        } else {
            walk(c, items, base, d, resource, NULL, info, "items", none, -1, false);
        }
    }
    for (size_t k = 0; k < COUNT(ARRAYS); k++) {
        const apg_value* list = apg_get(node, ARRAYS[k]);
        if (apg_is_array(list))
            for (uint32_t i = 0; i < list->len; i++)
                walk(c, apg_item_at(list, i), base, d, resource, NULL, info, ARRAYS[k], none, i,
                    true);
    }
    for (size_t k = 0; k < COUNT(MAPS); k++) {
        const apg_value* map = apg_get(node, MAPS[k]);
        if (apg_is_object(map))
            for (uint32_t i = 0; i < map->len; i++)
                walk(c, apg_member_at(map, i), base, d, resource, NULL, info, MAPS[k],
                    apg_vstr(apg_key_at(map, i)), -1, true);
    }
}

/* The JSON Pointer of a walked schema inside its resource. */
static const char* pointer_of(apg_compiler* c, winfo* info)
{
    if (info->ptr)
        return info->ptr;
    apg_buf b;
    apg_buf_init(&b, &c->tmp, 64);
    apg_buf_addz(&b, pointer_of(c, info->parent));
    apg_buf_addc(&b, '/');
    apg_buf_addz(&b, info->kw);
    if (info->has_key) {
        apg_buf_addc(&b, '/');
        if (info->index >= 0)
            apg_buf_printf(&b, "%lld", (long long)info->index);
        else
            apg_pointer_escape(&b, info->key);
    }
    info->ptr = apg_buf_cstr(&b);
    return info->ptr;
}

/* "<resource>#<pointer><extra>", in the compiled arena */
static const char* location_of(apg_compiler* c, winfo* info, const char* extra)
{
    const char* r = info->resource ? info->resource : (info->base ? info->base : "");
    return apg_printf(c->arena, "%s#%s%s", r, pointer_of(c, info), extra ? extra : "");
}

/* The index of the document's $ids and anchors, made on first use. */
static const apg_ids* document_ids(apg_compiler* c)
{
    if (!c->ids) {
        c->ids = apg_calloc(&c->tmp, 1, sizeof(apg_ids));
        apg_ids_index(c->ids, &c->tmp, c->opt.document, c->opt.base_uri);
    }
    return c->ids;
}

/* Finds the schema an absolute URI names. */
static const apg_value* lookup(apg_compiler* c, const char* absolute, const dialect* d)
{
    apg_str abs = apg_str_of(absolute);
    apg_str doc = apg_uri_doc(abs);
    apg_str frag;
    apg_uri_fragment(abs, &frag);
    const apg_value* root = apg_smap_get(&c->resources, doc);
    if (!root && !apg_smap_get(&c->loading, doc)) {
        for (size_t i = 0; i < c->opt.resource_count; i++) {
            if (!apg_str_eqz(doc, c->opt.resources[i].uri))
                continue;
            const char* docz = apg_strndup(c->arena, doc.p, doc.n);
            apg_smap_put(&c->loading, &c->tmp, apg_str_of(docz), (void*)1);
            const apg_value* remote = c->opt.resources[i].doc;
            walk(c, remote, docz, d, docz, "", NULL, NULL, (apg_str) { NULL, 0 }, -1, false);
            if (!apg_smap_get(&c->resources, doc))
                apg_smap_put(&c->resources, &c->tmp, apg_str_of(docz), (void*)remote);
            root = apg_smap_get(&c->resources, doc);
            break;
        }
    }
    /* in an OpenAPI document, a schema's `$id` may be anywhere in it: the index of them is made on
       the first reference the walked schemas don't answer */
    if (!root && c->opt.document) {
        const apg_value* node = apg_ids_get(document_ids(c), doc);
        if (node) {
            const char* around = apg_strdup(
                c->arena, apg_ids_base(c->ids, node) ? apg_ids_base(c->ids, node) : "");
            walk(c, node, around, d, around, "", NULL, NULL, (apg_str) { NULL, 0 }, -1, false);
            root = apg_smap_get(&c->resources, doc);
        }
    }
    if (!root)
        return NULL;
    if (frag.n == 0)
        return root;
    if (frag.p[0] == '/') {
        apg_str decoded = apg_percent_decode(&c->tmp, frag, false);
        const apg_value* target = apg_pointer_get(root, decoded);
        if (apg_is_object(target) && !info_of(c, target)) {
            winfo* ri = info_of(c, root);
            const char* docz = apg_strndup(c->arena, doc.p, doc.n);
            walk(c, target, docz, ri ? ri->dialect : d, docz,
                apg_strndup(&c->tmp, decoded.p, decoded.n), NULL, NULL, (apg_str) { NULL, 0 }, -1,
                false);
        }
        return target;
    }
    const char* name = apg_printf(&c->tmp, "%.*s#%.*s", (int)doc.n, doc.p, (int)frag.n, frag.p);
    const apg_value* found = apg_smap_get(&c->anchors, apg_str_of(name));
    if (!found && c->opt.document) {
        const apg_value* node = apg_ids_get(document_ids(c), abs);
        if (node && !info_of(c, node)) {
            const char* around = apg_strdup(
                c->arena, apg_ids_base(c->ids, node) ? apg_ids_base(c->ids, node) : "");
            walk(c, node, around, d, around, "", NULL, NULL, (apg_str) { NULL, 0 }, -1, false);
            found = apg_smap_get(&c->anchors, apg_str_of(name));
        }
    }
    return found;
}

static apg_node* compile_node(
    apg_compiler* c, const apg_value* node, const dialect* d, const char* base, const char* ptr);

static const apg_node* sub(apg_compiler* c, const apg_value* node, winfo* info, const char* token)
{
    if (node->type == APG_TRUE)
        return &ALWAYS;
    if (node->type == APG_FALSE && !c->opt.schema_paths)
        return &NEVER;
    if (apg_is_object(node) && info_of(c, node))
        return compile_node(c, node, info->dialect, NULL, NULL);
    const char* r = info->resource ? info->resource : info->base;
    return compile_node(
        c, node, info->dialect, r, apg_printf(&c->tmp, "%s/%s", pointer_of(c, info), token));
}

static const char* token_key(apg_compiler* c, const char* kw, apg_str key)
{
    apg_buf b;
    apg_buf_init(&b, &c->tmp, kw ? strlen(kw) + key.n + 8 : 16);
    apg_buf_addz(&b, kw);
    apg_buf_addc(&b, '/');
    apg_pointer_escape(&b, key);
    return apg_buf_cstr(&b);
}

typedef struct checks {
    check* items;
    uint32_t n, cap;
    apg_compiler* c;
} checks;

static check* add_check(checks* cs, check_kind kind, const char* where)
{
    if (cs->n == cs->cap) {
        uint32_t cap = cs->cap ? cs->cap * 2 : 8;
        check* items = apg_alloc(cs->c->arena, cap * sizeof(check));
        if (cs->n)
            memcpy(items, cs->items, cs->n * sizeof(check));
        cs->items = items;
        cs->cap = cap;
    }
    check* k = &cs->items[cs->n++];
    memset(k, 0, sizeof *k);
    k->kind = (uint8_t)kind;
    k->where = where;
    return k;
}

/* where a keyword is, for the errors of values (NULL when they don't say) */
static const char* loc(apg_compiler* c, winfo* info, const char* kw)
{
    if (!c->opt.schema_paths)
        return NULL;
    return location_of(c, info, apg_printf(&c->tmp, "/%s", kw));
}

static const char* loc_always(apg_compiler* c, winfo* info, const char* kw)
{
    return location_of(c, info, apg_printf(&c->tmp, "/%s", kw));
}

static ref_slot* add_reference(
    apg_compiler* c, checks* cs, const apg_value* node, winfo* info, ref_kind kind)
{
    const char* kw = REF_KEYWORDS[kind];
    apg_str ref = apg_get_str(node, kw);
    ref_slot* slot = apg_calloc(c->arena, 1, sizeof(ref_slot));
    slot->where = c->opt.schema_paths ? location_of(c, info, apg_printf(&c->tmp, "/%s", kw)) : NULL;
    slot->usage = c->usage;
    pending* p = apg_calloc(&c->tmp, 1, sizeof(pending));
    p->slot = slot;
    p->info = info;
    p->absolute = apg_uri_resolve(&c->tmp, info->base, ref);
    p->ref = ref;
    p->kind = kind;
    p->usage = c->usage;
    apg_vec_push(&c->pending, &c->tmp, p);
    check* k = add_check(cs,
        kind == REF_DYNAMIC         ? CK_DYNREF
            : kind == REF_RECURSIVE ? CK_RECREF
                                    : CK_REF,
        slot->where);
    k->u.p = slot;
    return slot;
}

static void build_type(
    apg_compiler* c, checks* cs, const apg_value* node, winfo* info, const dialect* spec)
{
    const apg_value* declared = kw(spec, node, "type");
    if (!declared)
        return;
    const apg_value* names[16];
    const apg_value** list = names;
    size_t n = 0;
    if (apg_is_string(declared)) {
        names[n++] = declared;
    } else if (apg_is_array(declared)) {
        if (declared->len > 14)
            list = apg_alloc(&c->tmp, (declared->len + 2) * sizeof(apg_value*));
        for (uint32_t i = 0; i < declared->len; i++)
            list[n++] = apg_item_at(declared, i);
    } else {
        cerror(c, loc_always(c, info, "type"), "'type' must be a string or an array");
        return;
    }
    static const apg_value NULL_NAME = { APG_STRING, 4, { .s = "null" } };
    if (spec->nullable && kw_true(spec, node, "nullable"))
        list[n++] = &NULL_NAME;
    if (spec->x_nullable && kw_true(spec, node, "x-nullable"))
        list[n++] = &NULL_NAME;
    uint32_t mask = 0;
    apg_buf expected;
    apg_buf_init(&expected, c->arena, 32);
    for (size_t i = 0; i < n; i++) {
        apg_str name = apg_is_string(list[i]) ? apg_vstr(list[i]) : (apg_str) { NULL, 0 };
        if (spec->file_type && apg_str_eqz(name, "file"))
            name = APG_LIT("string");
        uint32_t bit = 0;
        if (apg_str_eqz(name, "null"))
            bit = T_NULL;
        else if (apg_str_eqz(name, "boolean"))
            bit = T_BOOLEAN;
        else if (apg_str_eqz(name, "object"))
            bit = T_OBJECT;
        else if (apg_str_eqz(name, "array"))
            bit = T_ARRAY;
        else if (apg_str_eqz(name, "number"))
            bit = T_NUMBER;
        else if (apg_str_eqz(name, "integer"))
            bit = T_INTEGER;
        else if (apg_str_eqz(name, "string"))
            bit = T_STRING;
        if (!bit) {
            apg_buf shown;
            apg_buf_init(&shown, &c->tmp, 32);
            if (name.p)
                apg_buf_adds(&shown, name);
            else
                apg_json_write(&shown, list[i]);
            cerror(c, loc_always(c, info, "type"), "'type' names an unknown type '%s'",
                apg_buf_cstr(&shown));
            return;
        }
        mask |= bit;
        if (i)
            apg_buf_add(&expected, ", ", 2);
        apg_buf_adds(&expected, name);
    }
    check* k = add_check(cs, CK_TYPE, loc(c, info, "type"));
    k->u.types = mask;
    k->text = apg_buf_cstr(&expected);
}

static void build_values(
    apg_compiler* c, checks* cs, const apg_value* node, winfo* info, const dialect* spec)
{
    const apg_value* en = kw(spec, node, "enum");
    if (en) {
        if (!apg_is_array(en)) {
            cerror(c, loc_always(c, info, "enum"), "'enum' must be an array");
        } else {
            check* k = add_check(cs, CK_ENUM, loc(c, info, "enum"));
            k->u.value = apg_value_copy(c->arena, en);
        }
    }
    const apg_value* cv = kw(spec, node, "const");
    if (spec->has_const && cv) {
        check* k = add_check(cs, CK_CONST, loc(c, info, "const"));
        k->u.value = apg_value_copy(c->arena, cv);
    }
}

static void build_numbers(
    apg_compiler* c, checks* cs, const apg_value* node, winfo* info, const dialect* spec)
{
    const apg_value* minimum = kw(spec, node, "minimum");
    const apg_value* maximum = kw(spec, node, "maximum");
    const apg_value* xmin = kw(spec, node, "exclusiveMinimum");
    const apg_value* xmax = kw(spec, node, "exclusiveMaximum");
    bool min_excl = spec->bool_exclusive && xmin && xmin->type == APG_TRUE;
    bool max_excl = spec->bool_exclusive && xmax && xmax->type == APG_TRUE;
    if (apg_is_number(minimum)) {
        check* k
            = add_check(cs, CK_MINIMUM, loc(c, info, min_excl ? "exclusiveMinimum" : "minimum"));
        k->u.num = minimum->u.n;
        k->flag = min_excl;
    }
    if (apg_is_number(maximum)) {
        check* k
            = add_check(cs, CK_MAXIMUM, loc(c, info, max_excl ? "exclusiveMaximum" : "maximum"));
        k->u.num = maximum->u.n;
        k->flag = max_excl;
    }
    bool numeric = !spec->bool_exclusive || spec->num_exclusive;
    if (numeric && apg_is_number(xmin)) {
        check* k = add_check(cs, CK_XMIN, loc(c, info, "exclusiveMinimum"));
        k->u.num = xmin->u.n;
    }
    if (numeric && apg_is_number(xmax)) {
        check* k = add_check(cs, CK_XMAX, loc(c, info, "exclusiveMaximum"));
        k->u.num = xmax->u.n;
    }
    const apg_value* multiple = kw(spec, node, "multipleOf");
    if (apg_is_number(multiple) && multiple->u.n > 0) {
        check* k = add_check(cs, CK_MULTIPLE, loc(c, info, "multipleOf"));
        k->u.num = multiple->u.n;
    }
}

static void build_strings(
    apg_compiler* c, checks* cs, const apg_value* node, winfo* info, const dialect* spec)
{
    const apg_value* min_length = kw(spec, node, "minLength");
    const apg_value* max_length = kw(spec, node, "maxLength");
    if (apg_is_number(min_length)) {
        check* k = add_check(cs, CK_MINLEN, loc(c, info, "minLength"));
        k->u.num = min_length->u.n;
    }
    if (apg_is_number(max_length)) {
        check* k = add_check(cs, CK_MAXLEN, loc(c, info, "maxLength"));
        k->u.num = max_length->u.n;
    }
    const apg_value* pattern = kw(spec, node, "pattern");
    if (apg_is_string(pattern)) {
        const char* err = NULL;
        apg_regex* re = apg_regex_compile(c->arena, &c->out->regexes, apg_vstr(pattern), &err);
        if (!re) {
            cerror(c, loc_always(c, info, "pattern"), "pattern '%.*s' is not supported: %s",
                (int)pattern->len, pattern->u.s, err ? err : "");
        } else {
            check* k = add_check(cs, CK_PATTERN, loc(c, info, "pattern"));
            k->u.re = re;
        }
    }
    const apg_value* fmt = kw(spec, node, "format");
    if (apg_is_string(fmt)) {
        bool asserts = c->opt.formats == APG_FORMATS_ASSERT
            || (c->opt.formats == APG_FORMATS_DEFAULT && spec->format_asserts);
        apg_format_kind kind = asserts ? apg_format_lookup(apg_vstr(fmt)) : APG_FMT_NONE;
        if (kind != APG_FMT_NONE) {
            check* k = add_check(cs, CK_FORMAT, loc(c, info, "format"));
            k->u.fmt = (int)kind;
        }
    }
    if (spec->content_asserts && c->opt.content) {
        apg_str encoding = kw_str(spec, node, "contentEncoding");
        apg_str media = kw_str(spec, node, "contentMediaType");
        bool base64 = apg_str_eqz(encoding, "base64");
        bool json = apg_str_eqz(media, "application/json");
        if (base64 || json) {
            content_check* cc = apg_calloc(c->arena, 1, sizeof(content_check));
            cc->base64 = base64;
            cc->json = json;
            cc->where_e = loc(c, info, "contentEncoding");
            cc->where_m = loc(c, info, "contentMediaType");
            check* k = add_check(cs, CK_CONTENT, NULL);
            k->u.p = cc;
        }
    }
}

static void build_arrays(
    apg_compiler* c, checks* cs, const apg_value* node, winfo* info, const dialect* spec)
{
    const apg_value* min_items = kw(spec, node, "minItems");
    const apg_value* max_items = kw(spec, node, "maxItems");
    if (apg_is_number(min_items)) {
        check* k = add_check(cs, CK_MINITEMS, loc(c, info, "minItems"));
        k->u.num = min_items->u.n;
    }
    if (apg_is_number(max_items)) {
        check* k = add_check(cs, CK_MAXITEMS, loc(c, info, "maxItems"));
        k->u.num = max_items->u.n;
    }
    if (kw_true(spec, node, "uniqueItems"))
        add_check(cs, CK_UNIQUE, loc(c, info, "uniqueItems"));

    /* prefix items: `items` as an array (draft 4 to 7) or `prefixItems` (2020-12) */
    const apg_value* prefix_list = NULL;
    const apg_value* rest = NULL;
    const char* rest_kw = NULL;
    const apg_value* items = kw(spec, node, "items");
    if (spec->legacy_items) {
        if (apg_is_array(items)) {
            prefix_list = items;
            rest = kw(spec, node, "additionalItems");
            rest_kw = "additionalItems";
        } else if (items) {
            rest = items;
            rest_kw = "items";
        }
    } else {
        const apg_value* pi = kw(spec, node, "prefixItems");
        if (apg_is_array(pi))
            prefix_list = pi;
        if (items) {
            rest = items;
            rest_kw = "items";
        }
    }
    items_check* ic = NULL;
    if (prefix_list && prefix_list->len > 0) {
        const char* kw = spec->legacy_items ? "items" : "prefixItems";
        ic = apg_calloc(c->arena, 1, sizeof(items_check));
        ic->np = prefix_list->len;
        ic->prefix = apg_alloc(c->arena, ic->np * sizeof(apg_node*));
        for (uint32_t i = 0; i < ic->np; i++)
            ic->prefix[i]
                = sub(c, apg_item_at(prefix_list, i), info, apg_printf(&c->tmp, "%s/%u", kw, i));
    }
    const apg_node* rest_node = rest ? sub(c, rest, info, rest_kw) : NULL;
    if (rest_node || ic) {
        if (!ic)
            ic = apg_calloc(c->arena, 1, sizeof(items_check));
        ic->rest = rest_node;
        check* k = add_check(cs, CK_ITEMS, NULL);
        k->u.p = ic;
    }

    const apg_value* contains = kw(spec, node, "contains");
    if (spec->contains && contains) {
        contains_check* cc = apg_calloc(c->arena, 1, sizeof(contains_check));
        cc->node = sub(c, contains, info, "contains");
        const apg_value* min_c = spec->modern ? kw(spec, node, "minContains") : NULL;
        const apg_value* max_c = spec->modern ? kw(spec, node, "maxContains") : NULL;
        cc->min_c = apg_is_number(min_c) ? min_c->u.n : 1;
        cc->min_default = kw(spec, node, "minContains") == NULL;
        cc->has_max = apg_is_number(max_c);
        cc->max_c = cc->has_max ? max_c->u.n : 0;
        cc->evaluates = spec->contains_evaluates;
        cc->where_min = loc(c, info, "minContains");
        cc->where_max = loc(c, info, "maxContains");
        check* k = add_check(cs, CK_CONTAINS, loc(c, info, "contains"));
        k->u.p = cc;
    }
}

/* The properties `required` may leave out: OpenAPI's readOnly ones in requests, writeOnly ones in
 * responses. */
static bool skippable(const dialect* spec, const apg_value* node, apg_str name, apg_usage usage)
{
    if (usage == APG_USAGE_NONE)
        return false;
    const apg_value* prop = apg_get_s(kw(spec, node, "properties"), name);
    if (!apg_is_object(prop))
        return false;
    return apg_get_true(prop, usage == APG_USAGE_REQUEST ? "readOnly" : "writeOnly");
}

static apg_str keep_str(apg_compiler* c, apg_str s)
{
    return (apg_str) { apg_strndup(c->arena, s.p, s.n), s.n };
}

static void build_objects(
    apg_compiler* c, checks* cs, const apg_value* node, winfo* info, const dialect* spec)
{
    const apg_value* required = kw(spec, node, "required");
    if (apg_is_array(required) && required->len > 0) {
        names_check* nc = apg_calloc(c->arena, 1, sizeof(names_check));
        nc->names = apg_alloc(c->arena, required->len * sizeof(apg_str));
        for (uint32_t i = 0; i < required->len; i++) {
            const apg_value* name = apg_item_at(required, i);
            if (apg_is_string(name) && !skippable(spec, node, apg_vstr(name), c->usage))
                nc->names[nc->n++] = keep_str(c, apg_vstr(name));
        }
        if (nc->n > 0) {
            check* k = add_check(cs, CK_REQUIRED, loc(c, info, "required"));
            k->u.p = nc;
        }
    }
    const apg_value* min_p = kw(spec, node, "minProperties");
    const apg_value* max_p = kw(spec, node, "maxProperties");
    if (apg_is_number(min_p) || apg_is_number(max_p)) {
        count_check* cc = apg_calloc(c->arena, 1, sizeof(count_check));
        cc->has_min = apg_is_number(min_p);
        cc->min = cc->has_min ? min_p->u.n : 0;
        cc->has_max = apg_is_number(max_p);
        cc->max = cc->has_max ? max_p->u.n : 0;
        cc->where_min = loc(c, info, "minProperties");
        cc->where_max = loc(c, info, "maxProperties");
        check* k = add_check(cs, CK_PROPCOUNT, NULL);
        k->u.p = cc;
    }

    /* properties, patternProperties and additionalProperties share one pass over the members */
    const apg_value* props = kw(spec, node, "properties");
    if (!apg_is_object(props))
        props = NULL;
    const apg_value* pp = kw(spec, node, "patternProperties");
    const apg_value* additional = kw(spec, node, "additionalProperties");
    props_check* pc = apg_calloc(c->arena, 1, sizeof(props_check));
    apg_map_init(&pc->props, false);
    if (props) {
        pc->has_props = true;
        for (uint32_t i = 0; i < props->len; i++) {
            apg_str name = apg_vstr(apg_key_at(props, i));
            const apg_node* sn
                = sub(c, apg_member_at(props, i), info, token_key(c, "properties", name));
            apg_smap_put(&pc->props, c->arena, keep_str(c, name), (void*)sn);
        }
    }
    if (apg_is_object(pp) && pp->len > 0) {
        /* in the order of their names, as the Lua library sorts them */
        uint32_t n = pp->len;
        uint32_t* order = apg_alloc(&c->tmp, n * sizeof(uint32_t));
        for (uint32_t i = 0; i < n; i++)
            order[i] = i;
        for (uint32_t i = 1; i < n; i++) {
            uint32_t x = order[i];
            apg_str kx = apg_vstr(apg_key_at(pp, x));
            uint32_t j = i;
            while (j > 0) {
                apg_str kj = apg_vstr(apg_key_at(pp, order[j - 1]));
                size_t m = kx.n < kj.n ? kx.n : kj.n;
                int cmp = memcmp(kj.p, kx.p, m);
                if (cmp < 0 || (cmp == 0 && kj.n <= kx.n))
                    break;
                order[j] = order[j - 1];
                j--;
            }
            order[j] = x;
        }
        pc->patterns = apg_calloc(c->arena, n, sizeof(pattern_prop));
        const char* where = loc(c, info, "patternProperties");
        for (uint32_t i = 0; i < n; i++) {
            apg_str p = apg_vstr(apg_key_at(pp, order[i]));
            const char* err = NULL;
            apg_regex* re = apg_regex_compile(c->arena, &c->out->regexes, p, &err);
            if (!re) {
                cerror(c, loc_always(c, info, "patternProperties"),
                    "pattern '%.*s' is not supported: %s", (int)p.n, p.p, err ? err : "");
                continue;
            }
            pattern_prop* e = &pc->patterns[pc->npat++];
            e->re = re;
            e->where = where;
            e->node
                = sub(c, apg_member_at(pp, order[i]), info, token_key(c, "patternProperties", p));
        }
    }
    if (additional) {
        pc->additional = sub(c, additional, info, "additionalProperties");
        pc->additional_false = additional->type == APG_FALSE;
    }
    if (pc->has_props || pc->npat > 0 || pc->additional) {
        check* k = add_check(cs, CK_PROPS, loc(c, info, "additionalProperties"));
        k->u.p = pc;
    }

    const apg_value* pn = kw(spec, node, "propertyNames");
    if (spec->property_names && pn) {
        check* k = add_check(cs, CK_PROPNAMES, NULL);
        k->u.node = sub(c, pn, info, "propertyNames");
    }

    /* dependencies (draft 4 to 7), dependentRequired and dependentSchemas (2020-12) */
    deps_check* dc = apg_calloc(c->arena, 1, sizeof(deps_check));
    const apg_value* deps = spec->dependencies ? kw(spec, node, "dependencies") : NULL;
    const apg_value* dreq = spec->modern ? kw(spec, node, "dependentRequired") : NULL;
    const apg_value* dsch = spec->modern ? kw(spec, node, "dependentSchemas") : NULL;
    uint32_t cap = (apg_is_object(deps) ? deps->len : 0) + (apg_is_object(dreq) ? dreq->len : 0)
        + (apg_is_object(dsch) ? dsch->len : 0);
    if (cap) {
        dc->req = apg_calloc(c->arena, cap, sizeof(dep_required));
        dc->sch = apg_calloc(c->arena, cap, sizeof(dep_schema));
    }
    const apg_value* sources[2]
        = { apg_is_object(deps) ? deps : NULL, apg_is_object(dreq) ? dreq : NULL };
    const char* kws[2] = { "dependencies", "dependentRequired" };
    for (int s = 0; s < 2; s++) {
        const apg_value* src = sources[s];
        if (!src)
            continue;
        for (uint32_t i = 0; i < src->len; i++) {
            const apg_value* d = apg_member_at(src, i);
            apg_str name = apg_vstr(apg_key_at(src, i));
            if (apg_is_array(d)) {
                dep_required* r = &dc->req[dc->nreq++];
                r->name = keep_str(c, name);
                r->kw = kws[s];
                r->where = c->opt.schema_paths
                    ? location_of(c, info, apg_printf(&c->tmp, "/%s", token_key(c, kws[s], name)))
                    : NULL;
                r->names = apg_alloc(c->arena, (d->len ? d->len : 1) * sizeof(apg_str));
                for (uint32_t j = 0; j < d->len; j++)
                    if (apg_is_string(apg_item_at(d, j)))
                        r->names[r->n++] = keep_str(c, apg_vstr(apg_item_at(d, j)));
            } else if (s == 0) {
                dep_schema* e = &dc->sch[dc->nsch++];
                e->name = keep_str(c, name);
                e->node = sub(c, d, info, token_key(c, "dependencies", name));
            }
        }
    }
    if (apg_is_object(dsch)) {
        for (uint32_t i = 0; i < dsch->len; i++) {
            apg_str name = apg_vstr(apg_key_at(dsch, i));
            dep_schema* e = &dc->sch[dc->nsch++];
            e->name = keep_str(c, name);
            e->node = sub(c, apg_member_at(dsch, i), info, token_key(c, "dependentSchemas", name));
        }
    }
    if (dc->nreq || dc->nsch) {
        check* k = add_check(cs, CK_DEPS, NULL);
        k->u.p = dc;
    }
}

static const apg_node** node_list(
    apg_compiler* c, const apg_value* l, winfo* info, const char* kw, uint32_t* n)
{
    *n = l->len;
    const apg_node** nodes = apg_alloc(c->arena, (l->len ? l->len : 1) * sizeof(apg_node*));
    for (uint32_t i = 0; i < l->len; i++)
        nodes[i] = sub(c, apg_item_at(l, i), info, apg_printf(&c->tmp, "%s/%u", kw, i));
    return nodes;
}

static void build_applicators(
    apg_compiler* c, checks* cs, const apg_value* node, winfo* info, const dialect* spec)
{
    static const char* const KWS[] = { "allOf", "anyOf", "oneOf" };
    static const check_kind KINDS[] = { CK_ALLOF, CK_ANYOF, CK_ONEOF };
    for (int i = 0; i < 3; i++) {
        const apg_value* l = kw(spec, node, KWS[i]);
        if (!apg_is_array(l))
            continue;
        uint32_t n;
        const apg_node** nodes = node_list(c, l, info, KWS[i], &n);
        check* k = add_check(cs, KINDS[i], loc(c, info, KWS[i]));
        k->u.nodes = nodes;
        k->n = n;
        if (n > c->out->widest)
            c->out->widest = n;
    }
    const apg_value* not_ = kw(spec, node, "not");
    if (not_) {
        const apg_node* sn = sub(c, not_, info, "not");
        check* k = add_check(cs, CK_NOT, loc(c, info, "not"));
        k->u.node = sn;
    }
    const apg_value* if_ = kw(spec, node, "if");
    if (spec->conditionals && if_) {
        const apg_value* then_ = kw(spec, node, "then");
        const apg_value* else_ = kw(spec, node, "else");
        if_check* ic = apg_calloc(c->arena, 1, sizeof(if_check));
        ic->if_node = sub(c, if_, info, "if");
        ic->then_node = then_ ? sub(c, then_, info, "then") : NULL;
        ic->else_node = else_ ? sub(c, else_, info, "else") : NULL;
        if (ic->then_node || ic->else_node) {
            check* k = add_check(cs, CK_IF, NULL);
            k->u.p = ic;
        } else if (spec->modern) {
            /* `if` alone only contributes annotations */
            check* k = add_check(cs, CK_IF_ALONE, NULL);
            k->u.p = ic;
        }
    }
}

static void build_unevaluated(apg_compiler* c, checks* cs, const apg_value* node, winfo* info)
{
    const apg_value* ui = apg_get(node, "unevaluatedItems");
    if (ui) {
        const apg_node* sn = sub(c, ui, info, "unevaluatedItems");
        check* k = add_check(cs, CK_UNEVAL_ITEMS, loc(c, info, "unevaluatedItems"));
        k->u.node = sn;
        k->flag = ui->type == APG_FALSE;
    }
    const apg_value* up = apg_get(node, "unevaluatedProperties");
    if (up) {
        const apg_node* sn = sub(c, up, info, "unevaluatedProperties");
        check* k = add_check(cs, CK_UNEVAL_PROPS, loc(c, info, "unevaluatedProperties"));
        k->u.node = sn;
        k->flag = up->type == APG_FALSE;
    }
}

/* The check of `x-apigenie-max-depth`, or NULL when it limits nothing. Its value is a
 * non-negative integer; anything else is a compile error. */
static const max_depth_check* build_max_depth(apg_compiler* c, const apg_value* node, winfo* info)
{
    const apg_value* v = apg_get(node, MAX_DEPTH);
    if (!apg_is_number(v) || v->u.n < 0 || v->u.n != floor(v->u.n)) {
        cerror(c, loc_always(c, info, MAX_DEPTH), "'" MAX_DEPTH "' must be a non-negative integer");
        return NULL;
    }
    /* a limit this high is no limit */
    if (v->u.n >= 9007199254740992.0)
        return NULL;
    max_depth_check* m = apg_calloc(c->arena, 1, sizeof(max_depth_check));
    m->levels = v->u.n;
    m->where = loc(c, info, MAX_DEPTH);
    m->message = apg_printf(
        c->arena, "value nests deeper than " MAX_DEPTH " allows (%.0f levels)", v->u.n);
    return m;
}

static void build(apg_compiler* c, apg_node* out, const apg_value* node, winfo* info)
{
    const dialect* spec = info->dialect;
    checks cs = { NULL, 0, 0, c };
    bool has_ref = apg_is_string(apg_get(node, "$ref"));
    if (has_ref)
        add_reference(c, &cs, node, info, REF_PLAIN);
    if (!(spec->ref_alone && has_ref)) {
        if (spec->dynamic && apg_is_string(apg_get(node, "$dynamicRef")))
            add_reference(c, &cs, node, info, REF_DYNAMIC);
        if (spec->recursive && apg_is_string(apg_get(node, "$recursiveRef")))
            add_reference(c, &cs, node, info, REF_RECURSIVE);
        build_type(c, &cs, node, info, spec);
        build_values(c, &cs, node, info, spec);
        build_numbers(c, &cs, node, info, spec);
        build_strings(c, &cs, node, info, spec);
        build_arrays(c, &cs, node, info, spec);
        build_objects(c, &cs, node, info, spec);
        build_applicators(c, &cs, node, info, spec);
    }
    bool unevaluated = spec->modern && !spec->no_unevaluated
        && (apg_get(node, "unevaluatedProperties") || apg_get(node, "unevaluatedItems"));
    if (unevaluated)
        build_unevaluated(c, &cs, node, info);
    out->checks = cs.items;
    out->n = cs.n;
    out->unevaluated = unevaluated;
    if (apg_get(node, MAX_DEPTH) && !(spec->ref_alone && has_ref))
        out->max_depth = build_max_depth(c, node, info);
    const char* resource = info->resource;
    out->resource = 0;
    if (resource && apg_smap_get(&c->resources, apg_str_of(resource)) == node)
        out->resource = resource_id(c, resource);
}

static apg_node* compile_node(
    apg_compiler* c, const apg_value* node, const dialect* d, const char* base, const char* ptr)
{
    if (node->type == APG_TRUE)
        return (apg_node*)&ALWAYS;
    if (node->type == APG_FALSE) {
        if (!c->opt.schema_paths)
            return (apg_node*)&NEVER;
        apg_node* out = apg_calloc(c->arena, 1, sizeof(apg_node));
        out->checks = apg_calloc(c->arena, 1, sizeof(check));
        out->checks[0].kind = CK_FALSE;
        out->checks[0].where = apg_printf(c->arena, "%s#%s", base ? base : "", ptr ? ptr : "");
        out->n = 1;
        return out;
    }
    if (!apg_is_object(node)) {
        cerror(c, apg_printf(c->arena, "%s#%s", base ? base : "", ptr ? ptr : ""),
            "a schema must be an object or a boolean");
        return (apg_node*)&ALWAYS;
    }
    apg_map* compiled = &c->compiled[c->usage];
    apg_node* cached = apg_pmap_get(compiled, node);
    if (cached)
        return cached;
    winfo* info = info_of(c, node);
    if (!info) {
        walk(c, node, base ? base : "", d, base ? base : "", ptr ? ptr : "", NULL, NULL,
            (apg_str) { NULL, 0 }, -1, false);
        info = info_of(c, node);
    }
    /* the node exists before its checks, so that subschemas reaching it again find it */
    apg_node* out = apg_calloc(c->arena, 1, sizeof(apg_node));
    apg_pmap_put(compiled, &c->tmp, node, out);
    build(c, out, node, info);
    return out;
}

/* Compiles the references met so far, and those their targets bring. */
static void resolve_pending(apg_compiler* c)
{
    while (c->next_pending < c->pending.n) {
        pending* p = c->pending.items[c->next_pending++];
        apg_usage saved = c->usage;
        c->usage = p->usage;
        const char* kw = apg_printf(&c->tmp, "/%s", REF_KEYWORDS[p->kind]);
        const apg_value* target = lookup(c, p->absolute, p->info->dialect);
        if (!target) {
            cerror(c, location_of(c, p->info, kw), "cannot resolve reference '%.*s'", (int)p->ref.n,
                p->ref.p);
            c->usage = saved;
            continue;
        }
        apg_str doc = apg_uri_doc(apg_str_of(p->absolute));
        p->slot->target
            = compile_node(c, target, p->info->dialect, apg_strndup(c->arena, doc.p, doc.n), "");
        winfo* ti = info_of(c, target);
        p->slot->resource = ti ? resource_id(c, ti->resource) : 0;
        if (p->kind == REF_RECURSIVE && apg_is_object(target) && apg_get(target, "$recursiveAnchor")
            && apg_get(target, "$recursiveAnchor")->type == APG_TRUE) {
            p->slot->recursive = true;
            /* every root it might land on must be compiled too */
            for (size_t i = 0; i < c->out->recursive.n; i++) {
                dyn_anchor* a = c->out->recursive.items[i];
                winfo* ai = info_of(c, a->schema);
                a->node[c->usage]
                    = compile_node(c, a->schema, ai ? ai->dialect : p->info->dialect, NULL, NULL);
            }
        }
        if (p->kind == REF_DYNAMIC) {
            apg_str frag;
            apg_uri_fragment(apg_str_of(p->absolute), &frag);
            if (frag.n && frag.p[0] != '/' && ti) {
                uint32_t rid = resource_id(c, ti->base);
                bool is_anchor = false;
                for (size_t i = 0; i < c->out->dynamic.n; i++) {
                    dyn_anchor* a = c->out->dynamic.items[i];
                    if (a->resource == rid && apg_str_eq(a->name, frag) && a->schema == target)
                        is_anchor = true;
                }
                if (is_anchor) {
                    p->slot->dynamic = true;
                    p->slot->name = keep_str(c, frag);
                    /* every schema it might land on must be compiled too */
                    for (size_t i = 0; i < c->out->dynamic.n; i++) {
                        dyn_anchor* a = c->out->dynamic.items[i];
                        if (apg_str_eq(a->name, frag) && a->schema)
                            a->node[c->usage]
                                = compile_node(c, a->schema, p->info->dialect, NULL, NULL);
                    }
                }
            }
        }
        c->usage = saved;
    }
}

apg_compiler* apg_compiler_new(
    apg_compiled* out, const apg_value* root, const apg_compile_options* opt)
{
    apg_compiler* c = apg_calloc(out->arena, 1, sizeof(apg_compiler));
    c->out = out;
    c->arena = out->arena;
    apg_arena_init(&c->tmp, 1 << 16, 0);
    c->tmp.fail = out->arena->fail;
    c->opt = *opt;
    c->root = root;
    apg_map_init(&c->resources, false);
    apg_map_init(&c->anchors, false);
    apg_map_init(&c->info, true);
    for (int i = 0; i < 3; i++)
        apg_map_init(&c->compiled[i], true);
    apg_map_init(&c->resource_ids, false);
    apg_map_init(&c->loading, false);
    apg_map_init(&c->meta, false);
    const char* base = opt->base_uri ? opt->base_uri : "";
    c->opt.base_uri = apg_strdup(c->arena, base);
    if (apg_is_object(root) || apg_is_bool(root))
        apg_smap_put(&c->resources, &c->tmp, apg_str_of(c->opt.base_uri), (void*)root);
    return c;
}

void apg_compiler_free(apg_compiler* c)
{
    if (c)
        apg_arena_free(&c->tmp);
}

apg_node* apg_compiler_compile(
    apg_compiler* c, apg_str pointer, apg_usage usage, uint32_t* root_resource, const char** err)
{
    *err = NULL;
    *root_resource = 0;
    const apg_value* entry = apg_pointer_get(c->root, pointer);
    if (!entry) {
        *err = apg_printf(c->arena, "no schema at '%.*s'", (int)pointer.n, pointer.p);
        return NULL;
    }
    size_t mark = c->errors.n;
    c->usage = usage;
    const char* base = c->opt.base_uri;
    const char* ptr = apg_strndup(&c->tmp, pointer.p, pointer.n);
    walk(c, entry, base, &DIALECTS[c->opt.dialect], base, ptr, NULL, NULL, (apg_str) { NULL, 0 },
        -1, false);
    apg_node* node = compile_node(c, entry, &DIALECTS[c->opt.dialect], base, ptr);
    resolve_pending(c);
    if (c->errors.n > mark) {
        apg_buf b;
        apg_buf_init(&b, c->arena, 256);
        for (size_t i = mark; i < c->errors.n; i++) {
            if (i > mark)
                apg_buf_addc(&b, '\n');
            apg_buf_addz(&b, c->errors.items[i]);
        }
        *err = apg_buf_cstr(&b);
        return NULL;
    }
    /* the root's resource is the scope a validation starts in */
    winfo* ri = info_of(c, c->root);
    *root_resource = resource_id(c, ri && ri->resource ? ri->resource : base);
    return node;
}

/* Validating ------------------------------------------------------------------------------- */

struct apg_seg {
    apg_seg* next;
    const char* s;
    uint32_t len;
    uint32_t index;
    bool is_index;
};

typedef struct ann {
    uint8_t* props; /* evaluated members, by index */
    bool all_props;
    uint32_t items;
    bool all_items;
    uint8_t* contains; /* items a `contains` matched */
} ann;

typedef struct active {
    const apg_node* node;
    const apg_value* inst;
} active;

typedef struct vctx {
    apg_vstate* st;
    apg_arena* a;
    jmp_buf abort;
    int quiet;
    bool all;
    int depth;
    uint32_t* scope;
    size_t nscope, scope_cap;
    active* active;
    size_t nactive, active_cap;
    apg_verr* errs;
    size_t nerr, errcap;
    const char* abort_where;
    apg_map* depths; /* value -> 1 + how deeply it nests, for x-apigenie-max-depth */
    const apg_value* root; /* the instance validated */
    uint64_t steps, budget; /* evaluations so far, and how many are allowed */
    uint64_t size; /* the instance's size (total_size), once counted; 0 before */
    uint64_t fan; /* how many times the value is evaluated: the product of the widths of the
                     allOf, anyOf and oneOf being evaluated, capped at FAN_CAP; 0 outside them */
    uint64_t widest_fan, scaled_fan; /* the largest fan so far, and the one the budget allows */
} vctx;

/* Evaluations every validation may make before the instance's size is counted. */
#define STEPS_FLOOR ((uint64_t)1 << 20)
/* The most evaluations of a value nested lists of subschemas earn (10 oneOf in each of 10 is 100),
 * or the width of the document's widest list when that is more. */
#define FAN_CAP 128

enum { ABORT_RECURSION = 1, ABORT_STEPS = 2 };

static APG_NORETURN void abort_recursion(vctx* c, const char* where)
{
    c->abort_where = where;
    longjmp(c->abort, ABORT_RECURSION);
}

/* The cost model of the step budget. A step is about what evaluating a subschema costs. Every
 * check reads at most a value's own data: the items of an array, the members and key bytes of an
 * object, the bytes of a string, and not its children, which are evaluated, and charged, as
 * values of their own. So an evaluation costs one step plus the value's own size, in steps:
 *
 *   string: a step per 64 bytes; array: a step per item; object: a step per member and per 64
 *   bytes of keys.
 *
 * The few checks that read deeper or run longer charge that work themselves: uniqueItems for the
 * items it hashes, format "regex" for the code it compiles, contentMediaType for decoding,
 * patterns for what PCRE2 meters (see search), references for the scans of the dynamic scope.
 * const and enum compare against a value of the schema, which bounds what they read. The budget
 * counts the instance in the same units, so each value buys, once, the cost of reading it. */
static uint64_t own_size(const apg_value* v)
{
    switch (v->type) {
    case APG_STRING:
        return v->len / 64;
    case APG_ARRAY:
        return v->len;
    case APG_OBJECT: {
        uint64_t keys = 0;
        for (uint32_t i = 0; i < v->len; i++)
            keys += apg_key_at(v, i)->len;
        return v->len + keys / 64;
    }
    default:
        return 0;
    }
}

/* A value's size with its children's: one per value plus each value's own size. */
static uint64_t total_size(const apg_value* v)
{
    uint64_t n = 1 + own_size(v);
    if (v->type == APG_ARRAY) {
        for (uint32_t i = 0; i < v->len; i++)
            n += total_size(apg_item_at(v, i));
    } else if (v->type == APG_OBJECT) {
        for (uint32_t i = 0; i < v->len; i++)
            n += total_size(apg_member_at(v, i));
    }
    return n;
}

/* Sets the budget: allow `steps_per_value`, and two more per evaluation the lists of subschemas
 * make of a value (the most nested allOf, anyOf and oneOf have multiplied so far, or the width of
 * the document's widest one), per unit of the instance's size, so a large body gets the time its
 * size and its schemas need. Each branch may walk the whole value before it fails, hence two. */
static void scale_budget(vctx* c)
{
    if (c->size && c->widest_fan <= c->scaled_fan)
        return;
    if (!c->size)
        c->size = total_size(c->root);
    c->scaled_fan = c->widest_fan;
    uint64_t fan = c->st->compiled->widest;
    if (c->widest_fan > fan)
        fan = c->widest_fan;
    c->budget = STEPS_FLOOR + c->size * (c->st->limits.steps_per_value + 2 * fan);
}

/* The steps ran past the budget: scale it, and stop a validation that goes past that. */
static void over_budget(vctx* c)
{
    scale_budget(c);
    if (c->steps > c->budget)
        longjmp(c->abort, ABORT_STEPS);
}

/* Work a check does on the value, beyond what its evaluation was charged. */
static void charge(vctx* c, uint64_t units)
{
    c->steps += units;
    if (c->steps > c->budget)
        over_budget(c);
}

/* Enters a list of n subschemas, each evaluating the value again; returns the fan to restore. */
static uint64_t widen(vctx* c, uint32_t n)
{
    uint64_t was = c->fan;
    uint64_t fan = (was ? was : 1) * n;
    c->fan = fan < FAN_CAP ? fan : FAN_CAP;
    if (c->fan > c->widest_fan)
        c->widest_fan = c->fan;
    return was;
}

/* Runs a pattern on a string, paying for it from the budget: PCRE2 meters the work (see
 * apg_regex_search) and stops at what is left of the budget. A pattern that needs more than is
 * left of the floor runs again once the budget is scaled to the instance, which counting the
 * instance's size for every validation that checks a pattern would cost more than.
 *
 * 1, 0, or -1 when the pattern couldn't be run to the end (PCRE2's limits, or bytes that aren't
 * UTF-8). */
static int search(vctx* c, const apg_regex* re, const char* subject, size_t n)
{
    for (;;) {
        uint64_t allow = UINT64_MAX;
        if (c->budget != UINT64_MAX) {
            uint64_t left = c->budget - c->steps;
            allow = left < UINT64_MAX / APG_REGEX_UNITS ? left * APG_REGEX_UNITS : UINT64_MAX;
        }
        /* whether scaling now would leave the budget as it is */
        bool scaled = c->size != 0 && c->widest_fan <= c->scaled_fan;
        uint64_t used = 0;
        int r = apg_regex_search(re, c->st->regex, subject, n, allow, &used);
        /* pay for the work the try did */
        charge(c, (used + APG_REGEX_UNITS - 1) / APG_REGEX_UNITS);
        if (r != APG_REGEX_LIMIT)
            return r;
        if (!scaled) {
            scale_budget(c); /* and try again with the budget scaled */
            continue;
        }
        /* the search needs more than the budget allows */
        c->steps = c->budget + 1;
        over_budget(c);
    }
}

static bool fail(vctx* c, const char* where, const char* keyword, const char* message)
{
    if (c->quiet > 0)
        return false;
    if (c->nerr >= c->st->limits.max_errors && c->st->limits.max_errors)
        return false;
    if (c->nerr == c->errcap) {
        size_t cap = c->errcap ? c->errcap * 2 : 8;
        apg_verr* errs = apg_alloc(c->a, cap * sizeof(apg_verr));
        if (c->nerr)
            memcpy(errs, c->errs, c->nerr * sizeof(apg_verr));
        c->errs = errs;
        c->errcap = cap;
    }
    apg_verr* e = &c->errs[c->nerr++];
    e->where = where;
    e->keyword = keyword;
    e->message = message;
    e->path = NULL;
    e->causes = NULL;
    e->ncauses = 0;
    return false;
}

/* Appends a key to the paths of the errors after `mark`: the keyword that sees a failing member
 * or item adds it while returning, so passing values never build a path. */
static void prefix_key(vctx* c, size_t mark, const apg_value* key)
{
    for (size_t i = mark; i < c->nerr; i++) {
        apg_seg* s = apg_alloc(c->a, sizeof(apg_seg));
        s->s = key->u.s;
        s->len = key->len;
        s->is_index = false;
        s->index = 0;
        s->next = c->errs[i].path;
        c->errs[i].path = s;
    }
}

static void prefix_index(vctx* c, size_t mark, uint32_t index)
{
    for (size_t i = mark; i < c->nerr; i++) {
        apg_seg* s = apg_alloc(c->a, sizeof(apg_seg));
        s->s = NULL;
        s->len = 0;
        s->is_index = true;
        s->index = index;
        s->next = c->errs[i].path;
        c->errs[i].path = s;
    }
}

/* Moves the errors after `mark` out of the list. */
static apg_verr* take(vctx* c, size_t mark, size_t* n)
{
    *n = c->nerr - mark;
    if (!*n)
        return NULL;
    apg_verr* out = apg_alloc(c->a, *n * sizeof(apg_verr));
    memcpy(out, c->errs + mark, *n * sizeof(apg_verr));
    c->nerr = mark;
    return out;
}

static ann* new_ann(vctx* c)
{
    ann* a = apg_alloc(c->a, sizeof(ann));
    memset(a, 0, sizeof *a);
    return a;
}

static void set_bit(vctx* c, uint8_t** bits, uint32_t size, uint32_t i)
{
    if (!*bits) {
        *bits = apg_alloc(c->a, size / 8 + 1);
        memset(*bits, 0, size / 8 + 1);
    }
    (*bits)[i / 8] |= (uint8_t)(1u << (i % 8));
}

static bool get_bit(const uint8_t* bits, uint32_t i)
{
    return bits && (bits[i / 8] >> (i % 8)) & 1;
}

static void merge(vctx* c, const ann* src, ann* dst, const apg_value* inst)
{
    if (src->props) {
        uint32_t bytes = inst->len / 8 + 1;
        if (!dst->props) {
            dst->props = apg_alloc(c->a, bytes);
            memcpy(dst->props, src->props, bytes);
        } else {
            for (uint32_t i = 0; i < bytes; i++)
                dst->props[i] |= src->props[i];
        }
    }
    if (src->all_props)
        dst->all_props = true;
    if (src->items > dst->items)
        dst->items = src->items;
    if (src->all_items)
        dst->all_items = true;
    if (src->contains) {
        uint32_t bytes = inst->len / 8 + 1;
        if (!dst->contains) {
            dst->contains = apg_alloc(c->a, bytes);
            memcpy(dst->contains, src->contains, bytes);
        } else {
            for (uint32_t i = 0; i < bytes; i++)
                dst->contains[i] |= src->contains[i];
        }
    }
}

/* A message that quotes a key of the instance. */
static const char* quoted_key(
    apg_arena* a, const char* before, const apg_value* key, const char* after)
{
    apg_buf b;
    apg_buf_init(&b, a, key->len + 48);
    apg_buf_addz(&b, before);
    apg_buf_add_text(&b, apg_vstr(key));
    apg_buf_addz(&b, after);
    return apg_buf_cstr(&b);
}

static bool eval(vctx* c, const apg_node* node, const apg_value* inst, ann* a);

/* Runs a node for its verdict alone: no error is recorded and the first failure ends it. */
static bool verdict(vctx* c, const apg_node* node, const apg_value* inst, ann* a)
{
    bool all = c->all;
    c->quiet++;
    c->all = false;
    bool ok = eval(c, node, inst, a);
    c->quiet--;
    c->all = all;
    return ok;
}

static bool enter(vctx* c, uint32_t resource)
{
    if (!resource || (c->nscope && c->scope[c->nscope - 1] == resource))
        return false;
    if (c->nscope == c->scope_cap) {
        size_t cap = c->scope_cap ? c->scope_cap * 2 : 16;
        uint32_t* s = apg_alloc(c->a, cap * sizeof(uint32_t));
        if (c->nscope)
            memcpy(s, c->scope, c->nscope * sizeof(uint32_t));
        c->scope = s;
        c->scope_cap = cap;
    }
    c->scope[c->nscope++] = resource;
    return true;
}

static bool follow(vctx* c, const ref_slot* slot, const apg_node* target, uint32_t resource,
    const apg_value* inst, ann* a, const char* kw)
{
    int depth = c->depth + 1;
    if (depth > c->st->limits.max_depth) {
        if (c->quiet > 0)
            return false;
        return fail(c, slot->where, kw,
            apg_printf(c->a, "references nest deeper than %d levels", c->st->limits.max_depth));
    }
    /* a reference that comes back to its own evaluation of the same instance never ends; the
     * scan of the references in progress is paid for like a value's members */
    charge(c, c->nactive / 16);
    for (size_t i = 0; i < c->nactive; i++)
        if (c->active[i].node == target && c->active[i].inst == inst)
            abort_recursion(c, slot->where);
    if (c->nactive == c->active_cap) {
        size_t cap = c->active_cap ? c->active_cap * 2 : 16;
        active* list = apg_alloc(c->a, cap * sizeof(active));
        if (c->nactive)
            memcpy(list, c->active, c->nactive * sizeof(active));
        c->active = list;
        c->active_cap = cap;
    }
    c->active[c->nactive].node = target;
    c->active[c->nactive].inst = inst;
    c->nactive++;
    c->depth = depth;
    bool pushed = enter(c, resource);
    bool ok = eval(c, target, inst, a);
    if (pushed)
        c->nscope--;
    c->depth = depth - 1;
    c->nactive--;
    return ok;
}

static bool type_matches(uint32_t mask, const apg_value* inst)
{
    switch (inst->type) {
    case APG_NULL:
        return mask & T_NULL;
    case APG_TRUE:
    case APG_FALSE:
        return mask & T_BOOLEAN;
    case APG_OBJECT:
        return mask & T_OBJECT;
    case APG_ARRAY:
        return mask & T_ARRAY;
    case APG_STRING:
        return mask & T_STRING;
    case APG_NUMBER:
        return (mask & T_NUMBER) || ((mask & T_INTEGER) && apg_is_integer(inst->u.n));
    default:
        return false;
    }
}

static bool in_enum(apg_arena* a, const apg_value* en, const apg_value* inst)
{
    for (uint32_t i = 0; i < en->len; i++)
        if (apg_value_equal(a, apg_item_at(en, i), inst))
            return true;
    return false;
}

/* A hash of a value that equal values share (members in any order). */
static uint64_t value_hash(const apg_value* v)
{
    switch (v->type) {
    case APG_NUMBER: {
        double n = v->u.n == 0 ? 0 : v->u.n;
        uint64_t bits;
        memcpy(&bits, &n, sizeof bits);
        return apg_hash(&bits, sizeof bits) ^ 0x4EULL;
    }
    case APG_STRING:
        return apg_hash(v->u.s ? v->u.s : "", v->len) ^ 0x51ULL;
    case APG_ARRAY: {
        uint64_t h = 0xA11A7ULL + v->len;
        for (uint32_t i = 0; i < v->len; i++) {
            uint64_t pair[2] = { h, value_hash(apg_item_at(v, i)) };
            h = apg_hash(pair, sizeof pair);
        }
        return h;
    }
    case APG_OBJECT: {
        uint64_t h = 0x0B1EC7ULL + v->len;
        for (uint32_t i = 0; i < v->len; i++) {
            const apg_value* k = apg_key_at(v, i);
            /* a keyed hash of each member, summed so that order doesn't matter: members can't
             * be swapped between objects to make distinct values collide */
            uint64_t pair[2]
                = { apg_hash(k->u.s ? k->u.s : "", k->len), value_hash(apg_member_at(v, i)) };
            h += apg_hash(pair, sizeof pair);
        }
        return h;
    }
    default:
        return (uint64_t)v->type * 0x9E3779B97F4A7C15ULL;
    }
}

static bool unique(vctx* c, const apg_value* inst)
{
    uint32_t n = inst->len;
    if (n < 2)
        return true;
    /* hashing or comparing the items walks all of them: each item is compared with up to 7
     * others, or hashed once */
    charge(c, total_size(inst) * (n <= 8 ? n - 1 : 1));
    if (n <= 8) {
        for (uint32_t i = 0; i < n; i++)
            for (uint32_t j = i + 1; j < n; j++)
                if (apg_value_equal(c->a, apg_item_at(inst, i), apg_item_at(inst, j)))
                    return false;
        return true;
    }
    /* buckets by hash; equal values land in the same one */
    size_t cap = 16;
    while (cap < (size_t)n * 2)
        cap *= 2;
    uint32_t* slots = apg_alloc(c->a, cap * sizeof(uint32_t));
    memset(slots, 0xFF, cap * sizeof(uint32_t));
    uint64_t* hashes = apg_alloc(c->a, n * sizeof(uint64_t));
    for (uint32_t i = 0; i < n; i++) {
        const apg_value* v = apg_item_at(inst, i);
        uint64_t h = value_hash(v);
        hashes[i] = h;
        size_t mask = cap - 1;
        for (size_t s = h & mask;; s = (s + 1) & mask) {
            uint32_t j = slots[s];
            if (j == UINT32_MAX) {
                slots[s] = i;
                break;
            }
            if (hashes[j] == h && apg_value_equal(c->a, apg_item_at(inst, j), v))
                return false;
        }
    }
    return true;
}

static bool multiple_of(double inst, double multiple)
{
    double q = inst / multiple;
    if (isfinite(q)) {
        double r = q - floor(q);
        /* decimal multiples such as 0.0075 / 0.0001 land a hair off an integer */
        if (r < 1e-9 || r > 1 - 1e-9)
            return true;
    } else if (isfinite(inst) && fmod(inst, multiple) == 0) {
        /* the quotient overflowed, but the remainder is exact */
        return true;
    }
    return false;
}

static int b64val(char ch)
{
    if (ch >= 'A' && ch <= 'Z')
        return ch - 'A';
    if (ch >= 'a' && ch <= 'z')
        return ch - 'a' + 26;
    if (ch >= '0' && ch <= '9')
        return ch - '0' + 52;
    if (ch == '+')
        return 62;
    if (ch == '/')
        return 63;
    return -1;
}

static bool check_content(vctx* c, const content_check* cc, const apg_value* inst)
{
    if (inst->type != APG_STRING)
        return true;
    apg_str text = apg_vstr(inst);
    /* decoding and parsing the content reads every byte, more slowly than a scan */
    charge(c, 1 + text.n / 8);
    if (cc->base64) {
        if (!apg_format_base64(text))
            return fail(c, cc->where_e, "contentEncoding",
                "string does not match the required content encoding");
        if (!cc->json)
            return true;
        char* out = apg_alloc(c->a, text.n / 4 * 3 + 1);
        size_t o = 0;
        uint32_t acc = 0;
        int bits = 0;
        for (size_t i = 0; i < text.n && text.p[i] != '='; i++) {
            acc = (acc << 6) | (uint32_t)b64val(text.p[i]);
            bits += 6;
            if (bits >= 8) {
                bits -= 8;
                out[o++] = (char)((acc >> bits) & 0xFF);
            }
        }
        text = (apg_str) { out, o };
    }
    if (cc->json) {
        char err[64];
        apg_json_options jo = { 1000, false };
        if (!apg_json_parse(c->a, c->st->json, text.p, text.n, &jo, err, sizeof err))
            return fail(c, cc->where_m, "contentMediaType",
                "string is not valid content for the media type");
    }
    return true;
}

static bool run_items(vctx* c, const items_check* ic, const apg_value* inst, ann* a)
{
    if (inst->type != APG_ARRAY)
        return true;
    bool ok = true;
    uint32_t n = inst->len;
    uint32_t np = ic->np;
    uint32_t upto = np < n ? np : n;
    for (uint32_t i = 0; i < upto; i++) {
        size_t mark = c->nerr;
        if (!eval(c, ic->prefix[i], apg_item_at(inst, i), NULL)) {
            prefix_index(c, mark, i);
            ok = false;
            if (!c->all)
                return false;
        }
    }
    if (ic->rest) {
        for (uint32_t i = np; i < n; i++) {
            size_t mark = c->nerr;
            if (!eval(c, ic->rest, apg_item_at(inst, i), NULL)) {
                prefix_index(c, mark, i);
                ok = false;
                if (!c->all)
                    return false;
            }
        }
    }
    if (ok && a) {
        if (ic->rest)
            a->all_items = true;
        else if (np > a->items)
            a->items = upto;
    }
    return ok;
}

static bool run_contains(vctx* c, const check* k, const apg_value* inst, ann* a)
{
    if (inst->type != APG_ARRAY)
        return true;
    const contains_check* cc = k->u.p;
    double count = 0;
    uint8_t* matched = NULL;
    for (uint32_t i = 0; i < inst->len; i++) {
        if (verdict(c, cc->node, apg_item_at(inst, i), NULL)) {
            count++;
            if (a && cc->evaluates)
                set_bit(c, &matched, inst->len, i);
        }
    }
    if (count < cc->min_c) {
        if (cc->min_c == 1 && cc->min_default)
            return fail(c, k->where, "contains", "array does not contain a matching item");
        return fail(c, cc->where_min, "minContains", "array contains too few matching items");
    }
    if (cc->has_max && count > cc->max_c)
        return fail(c, cc->where_max, "maxContains", "array contains too many matching items");
    if (matched) {
        if (!a->contains) {
            a->contains = matched;
        } else {
            for (uint32_t i = 0; i < inst->len / 8 + 1; i++)
                a->contains[i] |= matched[i];
        }
    }
    return true;
}

static bool run_required(vctx* c, const check* k, const apg_value* inst)
{
    if (inst->type != APG_OBJECT)
        return true;
    const names_check* nc = k->u.p;
    bool ok = true;
    for (uint32_t i = 0; i < nc->n; i++) {
        if (!apg_get_s(inst, nc->names[i])) {
            if (c->quiet > 0)
                return false;
            ok = fail(c, k->where, "required",
                apg_printf(c->a, "required property '%.*s' is missing", (int)nc->names[i].n,
                    nc->names[i].p));
            if (!c->all)
                return false;
        }
    }
    return ok;
}

static bool run_props(vctx* c, const check* k, const apg_value* inst, ann* a)
{
    if (inst->type != APG_OBJECT)
        return true;
    const props_check* pc = k->u.p;
    bool ok = true;
    for (uint32_t i = 0; i < inst->len; i++) {
        const apg_value* key = apg_key_at(inst, i);
        const apg_value* v = apg_member_at(inst, i);
        bool matched = false;
        if (pc->has_props) {
            const apg_node* fn = apg_map_get(&pc->props, key->len ? key->u.s : "", key->len);
            if (fn) {
                matched = true;
                size_t mark = c->nerr;
                if (eval(c, fn, v, NULL)) {
                    if (a)
                        set_bit(c, &a->props, inst->len, i);
                } else {
                    prefix_key(c, mark, key);
                    ok = false;
                    if (!c->all)
                        return false;
                }
            }
        }
        for (uint32_t p = 0; p < pc->npat; p++) {
            int found = search(c, pc->patterns[p].re, key->u.s, key->len);
            if (found < 0) {
                /* a name the pattern couldn't be run on fails, rather than passing unchecked */
                matched = true;
                size_t mark = c->nerr;
                fail(c, pc->patterns[p].where, "patternProperties",
                    "property name is too costly to match against pattern");
                prefix_key(c, mark, key);
                ok = false;
                if (!c->all)
                    return false;
                continue;
            }
            if (found == 1) {
                matched = true;
                size_t mark = c->nerr;
                if (eval(c, pc->patterns[p].node, v, NULL)) {
                    if (a)
                        set_bit(c, &a->props, inst->len, i);
                } else {
                    prefix_key(c, mark, key);
                    ok = false;
                    if (!c->all)
                        return false;
                }
            }
        }
        if (!matched && pc->additional) {
            size_t mark = c->nerr;
            if (eval(c, pc->additional, v, NULL)) {
                if (a)
                    set_bit(c, &a->props, inst->len, i);
            } else {
                if (pc->additional_false) {
                    /* name the property at the object, not as a false schema below it */
                    size_t dropped;
                    take(c, mark, &dropped);
                    if (c->quiet == 0)
                        fail(c, k->where, "additionalProperties",
                            quoted_key(c->a, "property '", key, "' is not allowed"));
                } else {
                    prefix_key(c, mark, key);
                }
                ok = false;
                if (!c->all)
                    return false;
            }
        }
    }
    return ok;
}

static bool run_deps(vctx* c, const check* k, const apg_value* inst, ann* a)
{
    if (inst->type != APG_OBJECT)
        return true;
    const deps_check* dc = k->u.p;
    bool ok = true;
    for (uint32_t i = 0; i < dc->nreq; i++) {
        const dep_required* d = &dc->req[i];
        if (!apg_get_s(inst, d->name))
            continue;
        for (uint32_t j = 0; j < d->n; j++) {
            if (!apg_get_s(inst, d->names[j])) {
                if (c->quiet > 0)
                    return false;
                ok = fail(c, d->where, d->kw,
                    apg_printf(c->a, "dependent property '%.*s' is missing", (int)d->names[j].n,
                        d->names[j].p));
                if (!c->all)
                    return false;
            }
        }
    }
    for (uint32_t i = 0; i < dc->nsch; i++) {
        const dep_schema* d = &dc->sch[i];
        if (apg_get_s(inst, d->name) && !eval(c, d->node, inst, a)) {
            ok = false;
            if (!c->all)
                return false;
        }
    }
    return ok;
}

static bool run_all_of(vctx* c, const check* k, const apg_value* inst, ann* a)
{
    bool ok = true;
    for (uint32_t i = 0; i < k->n; i++) {
        if (!eval(c, k->u.nodes[i], inst, a)) {
            ok = false;
            if (!c->all)
                return false;
        }
    }
    return ok;
}

static bool run_any_of(vctx* c, const check* k, const apg_value* inst, ann* a)
{
    bool ok = false;
    for (uint32_t i = 0; i < k->n; i++) {
        ann* branch = a ? new_ann(c) : NULL;
        if (verdict(c, k->u.nodes[i], inst, branch)) {
            ok = true;
            if (branch)
                merge(c, branch, a, inst);
            else
                break;
        }
    }
    if (ok)
        return true;
    if (c->quiet > 0)
        return false;
    /* no branch passes: run them again for their errors */
    size_t mark = c->nerr;
    for (uint32_t i = 0; i < k->n; i++)
        eval(c, k->u.nodes[i], inst, NULL);
    size_t ncauses;
    apg_verr* causes = take(c, mark, &ncauses);
    fail(c, k->where, "anyOf", "value does not match any anyOf subschema");
    if (c->nerr > mark) {
        c->errs[c->nerr - 1].causes = causes;
        c->errs[c->nerr - 1].ncauses = ncauses;
    }
    return false;
}

static bool run_one_of(vctx* c, const check* k, const apg_value* inst, ann* a)
{
    int passed = 0;
    ann* passed_ann = NULL;
    for (uint32_t i = 0; i < k->n; i++) {
        ann* branch = a ? new_ann(c) : NULL;
        if (verdict(c, k->u.nodes[i], inst, branch)) {
            passed++;
            passed_ann = branch;
            if (passed > 1)
                break;
        }
    }
    apg_verr* causes = NULL;
    size_t ncauses = 0;
    if (passed == 0 && c->quiet == 0) {
        size_t mark = c->nerr;
        for (uint32_t i = 0; i < k->n; i++)
            eval(c, k->u.nodes[i], inst, NULL);
        causes = take(c, mark, &ncauses);
    }
    if (passed == 1) {
        if (passed_ann)
            merge(c, passed_ann, a, inst);
        return true;
    }
    if (c->quiet > 0)
        return false;
    if (passed == 0) {
        size_t mark = c->nerr;
        fail(c, k->where, "oneOf", "value does not match any oneOf subschema");
        if (c->nerr > mark) {
            c->errs[c->nerr - 1].causes = causes;
            c->errs[c->nerr - 1].ncauses = ncauses;
        }
    } else {
        fail(c, k->where, "oneOf", "value matches more than one oneOf subschema");
    }
    return false;
}

static bool run_uneval_items(vctx* c, const check* k, const apg_value* inst, ann* a)
{
    if (inst->type != APG_ARRAY || a->all_items)
        return true;
    bool ok = true;
    for (uint32_t i = a->items; i < inst->len; i++) {
        if (get_bit(a->contains, i))
            continue;
        size_t mark = c->nerr;
        if (!eval(c, k->u.node, apg_item_at(inst, i), NULL)) {
            if (k->flag) {
                size_t dropped;
                take(c, mark, &dropped);
                fail(c, k->where, "unevaluatedItems", "item was not successfully evaluated");
            }
            prefix_index(c, mark, i);
            ok = false;
            if (!c->all)
                return false;
        }
    }
    if (ok)
        a->all_items = true;
    return ok;
}

static bool run_uneval_props(vctx* c, const check* k, const apg_value* inst, ann* a)
{
    if (inst->type != APG_OBJECT || a->all_props)
        return true;
    bool ok = true;
    for (uint32_t i = 0; i < inst->len; i++) {
        if (get_bit(a->props, i))
            continue;
        const apg_value* key = apg_key_at(inst, i);
        size_t mark = c->nerr;
        if (eval(c, k->u.node, apg_member_at(inst, i), NULL)) {
            set_bit(c, &a->props, inst->len, i);
        } else {
            if (k->flag) {
                size_t dropped;
                take(c, mark, &dropped);
                if (c->quiet == 0)
                    fail(c, k->where, "unevaluatedProperties",
                        quoted_key(c->a, "property '", key, "' was not successfully evaluated"));
            } else {
                prefix_key(c, mark, key);
            }
            ok = false;
            if (!c->all)
                return false;
        }
    }
    return ok;
}

static bool run(vctx* c, const check* k, const apg_value* inst, ann* a)
{
    switch ((check_kind)k->kind) {
    case CK_FALSE:
        return fail(c, k->where, "false", "value is rejected by a false schema");
    case CK_TYPE:
        if (type_matches(k->u.types, inst))
            return true;
        if (c->quiet > 0)
            return false;
        return fail(c, k->where, "type",
            apg_printf(c->a, "expected type %s, found %s", k->text, apg_type_name(inst)));
    case CK_ENUM:
        return in_enum(c->a, k->u.value, inst) || fail(c, k->where, "enum", "value is not in enum");
    case CK_CONST:
        return apg_value_equal(c->a, inst, k->u.value)
            || fail(c, k->where, "const", "value does not equal const");
    case CK_MINIMUM:
        if (inst->type != APG_NUMBER)
            return true;
        if (k->flag)
            return inst->u.n > k->u.num
                || fail(c, k->where, "exclusiveMinimum",
                    "number is not greater than exclusive minimum");
        return inst->u.n >= k->u.num || fail(c, k->where, "minimum", "number is less than minimum");
    case CK_MAXIMUM:
        if (inst->type != APG_NUMBER)
            return true;
        if (k->flag)
            return inst->u.n < k->u.num
                || fail(
                    c, k->where, "exclusiveMaximum", "number is not less than exclusive maximum");
        return inst->u.n <= k->u.num
            || fail(c, k->where, "maximum", "number is greater than maximum");
    case CK_XMIN:
        return inst->type != APG_NUMBER || inst->u.n > k->u.num
            || fail(
                c, k->where, "exclusiveMinimum", "number is not greater than exclusive minimum");
    case CK_XMAX:
        return inst->type != APG_NUMBER || inst->u.n < k->u.num
            || fail(c, k->where, "exclusiveMaximum", "number is not less than exclusive maximum");
    case CK_MULTIPLE:
        return inst->type != APG_NUMBER || multiple_of(inst->u.n, k->u.num)
            || fail(c, k->where, "multipleOf", "number is not a multiple of the required value");
    case CK_MINLEN:
        return inst->type != APG_STRING
            || ((double)inst->len >= k->u.num
                && (double)apg_utf8_length(inst->u.s, inst->len) >= k->u.num)
            || fail(c, k->where, "minLength", "string is shorter than minLength");
    case CK_MAXLEN:
        return inst->type != APG_STRING || (double)inst->len <= k->u.num
            || (double)apg_utf8_length(inst->u.s, inst->len) <= k->u.num
            || fail(c, k->where, "maxLength", "string is longer than maxLength");
    case CK_PATTERN: {
        if (inst->type != APG_STRING)
            return true;
        int r = search(c, k->u.re, inst->u.s, inst->len);
        if (r == 1)
            return true;
        if (r < 0)
            return fail(c, k->where, "pattern", "string is too costly to match against pattern");
        return fail(c, k->where, "pattern", "string does not match pattern");
    }
    case CK_FORMAT:
        if (k->u.fmt == APG_FMT_REGEX && inst->type == APG_STRING) {
            /* compiling costs about 8 times scanning the pattern, and a step per 16 bytes of the
             * code it makes ("(?:ab){6000}" is 14 bytes and 60 KB of code); PCRE2 caps the code,
             * so the charge after compiling overshoots by one compile at most */
            size_t size = apg_format_regex_size(apg_vstr(inst));
            charge(c, 8 + inst->len / 8 + size / 16);
            return size != 0
                || fail(c, k->where, "format", "string does not match the required format");
        }
        return apg_format_check((apg_format_kind)k->u.fmt, inst)
            || fail(c, k->where, "format",
                inst->type == APG_STRING ? "string does not match the required format"
                                         : "value does not match the required format");
    case CK_CONTENT:
        return check_content(c, k->u.p, inst);
    case CK_MINITEMS:
        return inst->type != APG_ARRAY || (double)inst->len >= k->u.num
            || fail(c, k->where, "minItems", "array has too few items");
    case CK_MAXITEMS:
        return inst->type != APG_ARRAY || (double)inst->len <= k->u.num
            || fail(c, k->where, "maxItems", "array has too many items");
    case CK_UNIQUE:
        return inst->type != APG_ARRAY || unique(c, inst)
            || fail(c, k->where, "uniqueItems", "array items are not unique");
    case CK_ITEMS:
        return run_items(c, k->u.p, inst, a);
    case CK_CONTAINS:
        return run_contains(c, k, inst, a);
    case CK_REQUIRED:
        return run_required(c, k, inst);
    case CK_PROPCOUNT: {
        if (inst->type != APG_OBJECT)
            return true;
        const count_check* cc = k->u.p;
        if (cc->has_min && (double)inst->len < cc->min)
            return fail(c, cc->where_min, "minProperties", "object has too few properties");
        if (cc->has_max && (double)inst->len > cc->max)
            return fail(c, cc->where_max, "maxProperties", "object has too many properties");
        return true;
    }
    case CK_PROPS:
        return run_props(c, k, inst, a);
    case CK_PROPNAMES:
        if (inst->type != APG_OBJECT)
            return true;
        for (uint32_t i = 0; i < inst->len; i++) {
            const apg_value* key = apg_key_at(inst, i);
            size_t mark = c->nerr;
            if (!eval(c, k->u.node, key, NULL)) {
                prefix_key(c, mark, key);
                return false;
            }
        }
        return true;
    case CK_DEPS:
        return run_deps(c, k, inst, a);
    case CK_ALLOF:
    case CK_ANYOF:
    case CK_ONEOF: {
        uint64_t fan = widen(c, k->n);
        bool ok = k->kind == CK_ALLOF ? run_all_of(c, k, inst, a)
            : k->kind == CK_ANYOF     ? run_any_of(c, k, inst, a)
                                      : run_one_of(c, k, inst, a);
        c->fan = fan;
        return ok;
    }
    case CK_NOT:
        if (verdict(c, k->u.node, inst, NULL))
            return fail(c, k->where, "not", "value matches the disallowed subschema");
        return true;
    case CK_IF: {
        const if_check* ic = k->u.p;
        ann* branch = a ? new_ann(c) : NULL;
        if (verdict(c, ic->if_node, inst, branch)) {
            if (branch)
                merge(c, branch, a, inst);
            return !ic->then_node || eval(c, ic->then_node, inst, a);
        }
        return !ic->else_node || eval(c, ic->else_node, inst, a);
    }
    case CK_IF_ALONE: {
        const if_check* ic = k->u.p;
        if (a) {
            ann* branch = new_ann(c);
            if (verdict(c, ic->if_node, inst, branch))
                merge(c, branch, a, inst);
        }
        return true;
    }
    case CK_REF: {
        const ref_slot* slot = k->u.p;
        return follow(c, slot, slot->target, slot->resource, inst, a, "$ref");
    }
    case CK_DYNREF: {
        const ref_slot* slot = k->u.p;
        const apg_node* target = slot->target;
        uint32_t resource = slot->resource;
        if (slot->dynamic) {
            const apg_vec* dyn = &c->st->compiled->dynamic;
            charge(c, c->nscope * dyn->n / 16);
            bool found = false;
            for (size_t i = 0; i < c->nscope && !found; i++) {
                for (size_t j = 0; j < dyn->n; j++) {
                    const dyn_anchor* an = dyn->items[j];
                    if (an->resource == c->scope[i] && apg_str_eq(an->name, slot->name)
                        && an->node[slot->usage]) {
                        target = an->node[slot->usage];
                        resource = c->scope[i];
                        found = true;
                        break;
                    }
                }
            }
        }
        return follow(c, slot, target, resource, inst, a, "$dynamicRef");
    }
    case CK_RECREF: {
        /* $recursiveRef: when its target is a root with `"$recursiveAnchor": true`, the outermost
           resource of the dynamic scope reached from the innermost one through roots that all
           have it */
        const ref_slot* slot = k->u.p;
        const apg_node* target = slot->target;
        uint32_t resource = slot->resource;
        if (slot->recursive) {
            const apg_vec* rec = &c->st->compiled->recursive;
            charge(c, c->nscope * rec->n / 16);
            for (size_t i = c->nscope; i-- > 0;) {
                const apg_node* root = NULL;
                for (size_t j = 0; j < rec->n && !root; j++) {
                    const dyn_anchor* an = rec->items[j];
                    if (an->resource == c->scope[i])
                        root = an->node[slot->usage];
                }
                if (!root)
                    break;
                target = root;
                resource = c->scope[i];
            }
        }
        return follow(c, slot, target, resource, inst, a, "$recursiveRef");
    }
    case CK_UNEVAL_ITEMS:
        return run_uneval_items(c, k, inst, a);
    case CK_UNEVAL_PROPS:
        return run_uneval_props(c, k, inst, a);
    default:
        return true;
    }
}

/* How many levels of arrays and objects a value nests: `[]` none, `[1]` and `{"a": {}}` one. Each
 * value is measured once per validation, so that nested limits (a recursive schema with a limit at
 * each level) cost no more than one. */
static double nesting(vctx* c, const apg_value* v)
{
    if (v->len == 0)
        return 0;
    if (!c->depths) {
        c->depths = apg_alloc(c->a, sizeof(apg_map));
        apg_map_init(c->depths, true);
    }
    uintptr_t known = (uintptr_t)apg_pmap_get(c->depths, v);
    if (known)
        return (double)(known - 1);
    uint32_t deepest = 0;
    bool object = v->type == APG_OBJECT;
    for (uint32_t i = 0; i < v->len; i++) {
        const apg_value* m = object ? apg_member_at(v, i) : apg_item_at(v, i);
        if (m->type == APG_ARRAY || m->type == APG_OBJECT) {
            uint32_t d = (uint32_t)nesting(c, m);
            if (d > deepest)
                deepest = d;
        }
    }
    apg_pmap_put(c->depths, c->a, v, (void*)(uintptr_t)(deepest + 2));
    return (double)deepest + 1;
}

static bool eval(vctx* c, const apg_node* node, const apg_value* inst, ann* a)
{
    /* the budget pays for the work, not the calls: a value costs its own size every time a
     * branch revisits it */
    charge(c, 1 + own_size(inst));
    if (node->max_depth && (inst->type == APG_ARRAY || inst->type == APG_OBJECT)
        && nesting(c, inst) > node->max_depth->levels)
        return fail(c, node->max_depth->where, MAX_DEPTH, node->max_depth->message);
    uint32_t n = node->n;
    if (n == 0)
        return true;
    const check* list = node->checks;
    if (!node->unevaluated && !node->resource) {
        bool ok = true;
        for (uint32_t i = 0; i < n; i++) {
            if (!run(c, &list[i], inst, a)) {
                ok = false;
                if (!c->all)
                    break;
            }
        }
        return ok;
    }
    bool pushed = enter(c, node->resource);
    ann* own = node->unevaluated ? new_ann(c) : a;
    bool ok = true;
    for (uint32_t i = 0; i < n; i++) {
        if (!run(c, &list[i], inst, own)) {
            ok = false;
            if (!c->all)
                break;
        }
    }
    if (ok && a && own != a)
        merge(c, own, a, inst);
    if (pushed)
        c->nscope--;
    return ok;
}

/* The result of a validation that stopped: one error saying why. */
static bool aborted(apg_vstate* st, int why, const char* where)
{
    apg_verr* e = apg_alloc(st->scratch, sizeof(apg_verr));
    memset(e, 0, sizeof *e);
    if (why == ABORT_STEPS) {
        st->too_costly = true;
        e->keyword = "too-costly";
        e->message = "the value takes more steps to validate than the validator allows";
    } else {
        st->recursion = true;
        e->where = where;
        e->keyword = "$ref";
        e->message = "a reference leads back to its own evaluation of the same instance";
    }
    st->errors = e;
    st->nerrors = 1;
    return false;
}

bool apg_validate(
    apg_vstate* st, const apg_node* node, uint32_t root_resource, const apg_value* inst)
{
    vctx* c = apg_alloc(st->scratch, sizeof(vctx));
    memset(c, 0, sizeof *c);
    c->st = st;
    c->a = st->scratch;
    c->all = st->all;
    st->errors = NULL;
    st->nerrors = 0;
    st->recursion = false;
    st->too_costly = false;
    c->root = inst;
    c->budget = st->limits.steps_per_value ? STEPS_FLOOR : UINT64_MAX;
    switch (setjmp(c->abort)) {
    case 0:
        break;
    case ABORT_STEPS:
        return aborted(st, ABORT_STEPS, NULL);
    default:
        return aborted(st, ABORT_RECURSION, c->abort_where);
    }
    /* the validation starts in the scope of the root's resource */
    enter(c, root_resource);
    bool ok = eval(c, node, inst, NULL);
    st->errors = c->errs;
    st->nerrors = c->nerr;
    return ok;
}

void apg_verr_path(apg_buf* b, const apg_verr* e)
{
    for (const apg_seg* s = e->path; s; s = s->next) {
        apg_buf_addc(b, '/');
        if (s->is_index)
            apg_buf_printf(b, "%u", s->index);
        else
            apg_pointer_escape(b, apg_quote(b->arena, (apg_str) { s->s, s->len }));
    }
}
