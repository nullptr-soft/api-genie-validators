/* Reading parameters and form bodies from their text in the styles of OpenAPI 3.x (4.8.12.4), and
 * typing text values by what their schema allows. A port of the Lua library's params.lua.
 *
 * What a schema says about a value's shape is looked up through local references and into allOf,
 * then anyOf and oneOf. It is worked out when the spec is compiled, into facts that outlive the
 * document: the shape, the types a text may be read as, the facts of the items and of each
 * property. */

#ifndef APG_PARAMS_H
#define APG_PARAMS_H

#include "internal.h"

typedef enum apg_shape { APG_SHAPE_PRIMITIVE, APG_SHAPE_ARRAY, APG_SHAPE_OBJECT } apg_shape;

enum { APG_KIND_INTEGER = 1, APG_KIND_NUMBER = 2, APG_KIND_BOOLEAN = 4, APG_KIND_NULL = 8 };

typedef struct apg_facts apg_facts;
struct apg_facts {
    uint8_t shape; /* apg_shape */
    uint8_t kinds; /* what a text may be read as */
    const apg_facts* item; /* the items' schema, or NULL when none is said */
    apg_map props; /* the declared properties: name -> apg_facts* */
    const apg_facts* additional; /* additionalProperties, when has_additional */
    bool has_additional;
};

/* The facts of a schema that isn't there: a primitive read as text. */
extern const apg_facts apg_facts_none;

typedef struct apg_facts_builder apg_facts_builder;
/* Facts are kept in `out`; `root` (the document references resolve in) must outlive the builder. */
apg_facts_builder* apg_facts_builder_new(apg_arena* out, apg_arena* temp, const apg_value* root);
/* The facts of a schema (NULL for none), worked out two levels deep: items and properties, and
 * their items. */
const apg_facts* apg_facts_of(apg_facts_builder* b, const apg_value* schema);
/* The schema a `$ref` chain ends at, or NULL: a fragment is a JSON Pointer into the root, another
 * reference names a schema by its `$id` or anchor (OpenAPI 3.1). */
const apg_value* apg_facts_resolve(apg_facts_builder* b, const apg_value* schema);

/* A property's facts: declared, else additionalProperties; NULL when neither is said. */
const apg_facts* apg_facts_property(const apg_facts* f, apg_str name);

/* Values ----------------------------------------------------------------------------------- */

typedef enum apg_param_in { APG_IN_PATH, APG_IN_QUERY, APG_IN_HEADER, APG_IN_COOKIE } apg_param_in;
typedef enum apg_style {
    APG_STYLE_SIMPLE,
    APG_STYLE_FORM,
    APG_STYLE_LABEL,
    APG_STYLE_MATRIX,
    APG_STYLE_DEEP_OBJECT,
    APG_STYLE_SPACE_DELIMITED,
    APG_STYLE_PIPE_DELIMITED,
    APG_STYLE_OTHER,
} apg_style;

apg_style apg_style_of(apg_str name);

/* What reading a parameter needs. */
typedef struct apg_param_rules {
    apg_str name;
    uint8_t in; /* apg_param_in */
    uint8_t style; /* apg_style */
    bool explode;
    bool content; /* `content` instead of `schema` */
    bool content_json;
    const apg_facts* facts; /* of the schema; NULL without one */
    bool plain; /* one primitive value written as it is */
} apg_param_rules;

void apg_param_rules_finish(apg_param_rules* p);

/* The query's pairs: names decoded, values still encoded. */
typedef struct apg_query {
    apg_str* names;
    apg_str* values;
    size_t n;
} apg_query;

void apg_query_scan(apg_arena* a, apg_str query, apg_query* out);

/* A request's headers, looked up by name in any case. */
typedef struct apg_headers {
    const void* items; /* apg_header */
    size_t n;
} apg_headers;

/* The cookies of the Cookie headers as pairs. */
typedef struct apg_cookies {
    apg_str* names;
    apg_str* values;
    size_t n;
} apg_cookies;

void apg_cookies_scan(apg_arena* a, const apg_headers* h, apg_cookies* out);

/* The first value of a header, or false. */
bool apg_header_first(const apg_headers* h, apg_str name, apg_str* out);

typedef struct apg_read_env {
    apg_arena* scratch;
    apg_json_stack* json;
    int max_json_depth;
} apg_read_env;

typedef struct apg_read {
    bool present;
    const apg_value* value; /* NULL when there is none to check */
    const char* error; /* a value that can't be read in its style */
} apg_read;

/* Reads a path parameter from what its template captured (raw), or not present when `raw` is
 * NULL. */
void apg_read_path(
    const apg_read_env* env, const apg_param_rules* p, const apg_str* raw, apg_read* out);
/* Reads a query, header or cookie parameter; `query` and `cookies` need only be scanned for
 * parameters of theirs. */
void apg_read_parameter(const apg_read_env* env, const apg_param_rules* p, const apg_query* query,
    const apg_cookies* cookies, const apg_headers* headers, apg_read* out);

/* The text typed by the facts. */
const apg_value* apg_typed(apg_arena* a, const apg_facts* f, apg_str text);

/* application/x-www-form-urlencoded fields as an object typed by the schema's properties. */
const apg_value* apg_decode_form(apg_arena* a, apg_str body, const apg_facts* f);
/* multipart/form-data parts as an object, or NULL when the body isn't a multipart body with that
 * boundary. */
const apg_value* apg_decode_multipart(
    apg_arena* a, apg_str body, apg_str boundary, const apg_facts* f);

#endif
