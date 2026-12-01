/* JSON Schema compiled into a graph of nodes, each a list of checks, and validated over the JSON
 * values of internal.h. A port of the Lua library's schema.lua: the same dialects, keywords,
 * verdicts, error keywords and messages. */

#ifndef APG_SCHEMA_H
#define APG_SCHEMA_H

#include "internal.h"
#include "regex.h"

typedef enum apg_dialect_id {
    APG_DRAFT4,
    APG_DRAFT6,
    APG_DRAFT7,
    APG_2019_09,
    APG_2020_12,
    APG_OAS30,
    APG_OAS31,
    APG_SWAGGER20,
    APG_DIALECT_COUNT
} apg_dialect_id;

typedef enum apg_usage { APG_USAGE_NONE, APG_USAGE_REQUEST, APG_USAGE_RESPONSE } apg_usage;
typedef enum apg_formats_mode {
    APG_FORMATS_DEFAULT,
    APG_FORMATS_ASSERT,
    APG_FORMATS_ANNOTATE
} apg_formats_mode;

bool apg_dialect_by_name(const char* name, apg_dialect_id* out);
/* Whether a dialect is 2019-09's or later (OpenAPI 3.1's among them). */
bool apg_dialect_is_modern(apg_dialect_id d);
/* The dialect a `$schema` or `jsonSchemaDialect` URI names, or false. */
bool apg_dialect_from_uri(apg_str uri, apg_dialect_id* out);

typedef struct apg_node apg_node;

/* What compiled schemas own: the nodes and their data live in `arena`; the compiled patterns are
 * freed with apg_compiled_free. */
typedef struct apg_compiled {
    apg_arena* arena;
    apg_vec regexes; /* apg_regex*, freed with the schemas */
    apg_vec dynamic; /* dyn_anchor*: the dynamic anchors by resource, for $dynamicRef */
    apg_vec recursive; /* dyn_anchor*: the resource roots with `"$recursiveAnchor": true` */
    uint32_t resources; /* how many resources were numbered */
    uint32_t widest; /* the most subschemas an allOf, anyOf or oneOf lists */
} apg_compiled;

void apg_compiled_free(apg_compiled* c);

typedef struct apg_resource_doc {
    const char* uri;
    const apg_value* doc;
} apg_resource_doc;

typedef struct apg_compile_options {
    apg_dialect_id dialect;
    const char* base_uri;
    apg_formats_mode formats;
    bool schema_paths; /* keep where each check is, for the errors */
    bool content; /* contentEncoding and contentMediaType assert where the dialect says so */
    const apg_resource_doc* resources; /* other documents references may name, and custom
                                          meta-schemas a `$schema` may name */
    size_t resource_count;
    /* the OpenAPI 3.1 document the root is part of, where a reference may name a schema by the
       `$id` or anchor it has anywhere in the document (ids.h); NULL for none */
    const apg_value* document;
} apg_compile_options;

typedef struct apg_compiler apg_compiler;

/* A compiler for many schemas of one document: what they share is compiled once. The document
 * must outlive the compiler, not the compiled schemas. Returns NULL when memory runs out. */
apg_compiler* apg_compiler_new(
    apg_compiled* out, const apg_value* root, const apg_compile_options* opt);
/* The node of the schema at `pointer`, compiled for `usage`, and the resource a validation of it
 * starts in; NULL and the compile errors (joined by newlines, in the compiled arena) in *err. */
apg_node* apg_compiler_compile(
    apg_compiler* c, apg_str pointer, apg_usage usage, uint32_t* root_resource, const char** err);
void apg_compiler_free(apg_compiler* c);

/* Validating ------------------------------------------------------------------------------- */

typedef struct apg_seg apg_seg;

typedef struct apg_verr {
    const char* where; /* the schema location, or NULL */
    const char* keyword;
    const char* message;
    apg_seg* path; /* the instance path, outermost first */
    struct apg_verr* causes;
    size_t ncauses;
} apg_verr;

typedef struct apg_vlimits {
    int max_depth; /* how deeply references may nest in one evaluation */
    size_t max_errors;
    uint32_t steps_per_value; /* evaluations allowed per value beyond STEPS_FLOOR; 0: no limit */
} apg_vlimits;

/* The state of one validation: kept by the caller between validations, used by one at a time. */
typedef struct apg_vstate {
    apg_arena* scratch;
    apg_regex_scratch* regex;
    apg_json_stack* json; /* for contentMediaType */
    const apg_compiled* compiled;
    apg_vlimits limits;
    bool all;
    /* filled by apg_validate */
    apg_verr* errors;
    size_t nerrors;
    bool recursion; /* a reference led back to its own evaluation of the same instance */
    bool too_costly; /* the validation ran out of steps (the single error says so) */
} apg_vstate;

/* Validates; true when the value is valid. On false, `errors` holds the failures (with
 * `recursion` set when the schema is undefined for the value). Jumps to the scratch arena's
 * `fail` when memory runs out. */
bool apg_validate(
    apg_vstate* st, const apg_node* node, uint32_t root_resource, const apg_value* inst);

/* Writes an error's instance path ("" for the root, "/a/0"). */
void apg_verr_path(apg_buf* b, const apg_verr* e);

#endif
