/* apigenie_openapi: OpenAPI 3.x and Swagger 2.0 request and response validation in C.
 *
 * A port of the Lua library api-genie-openapi (packages/lua, ADR-284, ADR-285) with the same rules,
 * error codes and messages, for gateways that load it through an FFI (LuaJIT's in Kong and
 * OpenResty) or link it. Documents are given as JSON text; requests, responses and values are
 * validated without being copied into another representation.
 *
 * Every function is safe to call from several threads on the same compiled spec or schema, each
 * thread with its own context. What a validation returns points into its context and stays valid
 * until the next call with that context.
 *
 *   char* err = NULL;
 *   apg_spec* spec = apg_spec_compile(json, json_len, NULL, &err);
 *   apg_context* ctx = apg_context_new(NULL);
 *   apg_request req = { .method = "GET", .method_len = 3, .path = "/v1/pets", .path_len = 8 };
 *   apg_result result;
 *   if (!apg_validate_request(spec, ctx, &req, &result))
 *       for (size_t i = 0; i < result.error_count; i++)
 *           printf("%s %s: %s\n", result.errors[i].location, result.errors[i].code,
 * result.errors[i].message);
 */

#ifndef APIGENIE_OPENAPI_H
#define APIGENIE_OPENAPI_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define APG_VERSION "0.1.0"

#if defined(APG_BUILDING) && (defined(__GNUC__) || defined(__clang__))
#define APG_API __attribute__((visibility("default")))
#else
#define APG_API
#endif

/* Contexts --------------------------------------------------------------------------------------
 */

/* What one validation may use. apg_limits_init gives the defaults. */
typedef struct apg_limits {
    size_t scratch_bytes; /* memory for one validation: the decoded body, errors (64 MiB) */
    uint32_t max_json_depth; /* nesting of arrays and objects in a body (1000) */
    uint32_t max_ref_depth; /* how deeply references nest in one evaluation (256) */
    uint32_t max_errors; /* errors kept per value, 0 for no limit (1000) */
    uint32_t regex_match_limit; /* PCRE2's match limit per pattern match (1,000,000) */
    uint32_t regex_depth_limit; /* PCRE2's depth limit (10,000) */
    uint32_t regex_heap_limit_kib; /* PCRE2's heap limit, in KiB (20,000) */
    size_t regex_jit_stack; /* bytes of the JIT's stack (256 KiB) */
    /* the work a validation may do, in steps: evaluating a subschema costs one step plus the
     * value's own size (a step per item of an array, per member of an object and per 64 bytes of
     * its keys, per 64 bytes of a string), and patterns pay for the work PCRE2 meters (a step per
     * 8 items tried or 128 bytes read, or that an item may read before it fails). The budget is
     * about a million steps, then this many more (32), and two more for each time nested allOf,
     * anyOf and oneOf evaluate a value (their widths multiplied, up to 128, or the width of the
     * document's widest one), per unit of the instance's size counted the same way; 0 for no limit.
     * It bounds schemas whose oneOf or anyOf branches each walk the same subtree again, which costs
     * time exponential in the instance's depth, and patterns whose time is quadratic or cubic in
     * the string's length. */
    uint32_t max_steps_per_value;
} apg_limits;

APG_API void apg_limits_init(apg_limits* limits);

/* The scratch memory of validations, for one thread. NULL limits for the defaults; NULL when
 * memory runs out. Depths are capped, so that recursion stays well inside a thread's stack:
 * max_json_depth at 2,000 and max_ref_depth at 1,000. */
typedef struct apg_context apg_context;
APG_API apg_context* apg_context_new(const apg_limits* limits);
APG_API void apg_context_free(apg_context* ctx);

/* Results ---------------------------------------------------------------------------------------
 */

typedef struct apg_error {
    const char*
        where; /* "path", "query", "header", "cookie", "body", "response"; NULL for a schema */
    const char* location; /* "query.limit", "body/name", "response.header.X-Rate"; a schema's: the
                             instance path ("" or "/tags/0") */
    const char* code; /* "required", "type", "unknown-path", ...: a JSON Schema keyword or a
                         code of the request rules */
    const char* message;
    const char* schema_path; /* a schema's: where the failing keyword is, or NULL */
} apg_error;

typedef struct apg_result {
    int valid;
    int status; /* an invalid request's: 400, 404, 405, 413, 415 or 422 */
    int operation; /* the index of the operation, or -1 */
    const char* response; /* the declared response a response was checked against ("200", "2XX",
                             "default"), or NULL */
    const char* allowed; /* with 405: the methods the path allows, joined by ", " */
    size_t error_count;
    const apg_error* errors;
    size_t warning_count; /* responses: an undeclared status other than 2xx, an unexpected body */
    const apg_error* warnings;
} apg_result;

/* Frees what the library allocated for the caller (error messages of the compile functions). */
APG_API void apg_free(void* p);

/* Specs -----------------------------------------------------------------------------------------
 */

typedef enum apg_formats {
    APG_FORMATS_BY_DIALECT = 0, /* schemas: draft 4 to 7 and OpenAPI 3.0 assert; specs: assert */
    APG_FORMATS_ASSERTED = 1,
    APG_FORMATS_ANNOTATED = 2, /* `format` isn't checked */
} apg_formats;

typedef struct apg_spec_options {
    int formats; /* apg_formats */
    int reject_unknown_query; /* a query parameter the operation doesn't declare is an error */
    int strict_base_path; /* paths must start with a server's path (Swagger's basePath) */
    int all_errors; /* every failure of a value, not only the first */
    int strict; /* a schema or parameter that can't be used fails the compile (1);
                   with 0 it is listed in the problems and left unchecked */
    const char* base_path; /* replaces the servers' paths; "/" ignores them; NULL by default */
} apg_spec_options;

APG_API void apg_spec_options_init(apg_spec_options* options);

typedef struct apg_spec apg_spec;

/* Compiles an OpenAPI 3.0, 3.1 or 3.2 or Swagger 2.0 document (JSON text, bundled: no external
 * `$ref`). Returns the spec, or NULL and a message naming every problem in *error (free it with
 * apg_free). NULL options for the defaults. */
APG_API apg_spec* apg_spec_compile(
    const char* json, size_t len, const apg_spec_options* options, char** error);
APG_API void apg_spec_free(apg_spec* spec);
/* "2.0", "3.0" or "3.1" (3.2 reads as 3.1) */
APG_API const char* apg_spec_version(const apg_spec* spec);
/* With strict = 0: the problems found, joined by newlines, or NULL. */
APG_API const char* apg_spec_problems(const apg_spec* spec);

typedef struct apg_operation_info {
    const char* method; /* in upper case */
    const char* path; /* the path template */
    const char* operation_id; /* or NULL */
    int deprecated;
    const char* pointer; /* JSON Pointer of the Operation Object */
    const char* const* request_headers; /* the headers a request is read from, in lower case */
    size_t request_header_count;
    const char* const* response_headers; /* the headers a response is read from, in lower case */
    size_t response_header_count;
} apg_operation_info;

APG_API size_t apg_spec_operation_count(const apg_spec* spec);
/* 1 and the operation's description, or 0 for an index out of range. */
APG_API int apg_spec_operation(const apg_spec* spec, size_t index, apg_operation_info* out);

/* Tells the version of a document without compiling it: writes "2.0", "3.0" or "3.1" to out (at
 * least 4 bytes) and returns 1, or returns 0 with a message in err. */
APG_API int apg_document_version(
    const char* json, size_t len, char* out, char* err, size_t err_len);

typedef struct apg_header {
    const char* name; /* any case */
    size_t name_len;
    const char* value;
    size_t value_len;
} apg_header;

typedef struct apg_request {
    const char* method;
    size_t method_len;
    const char* path; /* without the query when `has_query`; otherwise what follows a '?' is it */
    size_t path_len;
    const char* query; /* the raw query string, without '?' */
    size_t query_len;
    int has_query;
    const apg_header* headers; /* a header may appear several times */
    size_t header_count;
    const char* body;
    size_t body_len;
    int has_body; /* 0: no body (an empty one is no body either) */
} apg_request;

/* Validates a request. Returns 1 when it is valid; result.status says how a gateway answers an
 * invalid one. */
APG_API int apg_validate_request(
    const apg_spec* spec, apg_context* ctx, const apg_request* request, apg_result* result);

typedef struct apg_response {
    int status;
    const apg_header* headers;
    size_t header_count;
    const char* body;
    size_t body_len;
} apg_response;

/* Validates the response to a request for `operation` (an index, or -1 to find it from the
 * method and `path`). `method` is the request's (a HEAD's response has no body). Returns 1 when
 * the response has no errors; warnings don't count. */
APG_API int apg_validate_response(const apg_spec* spec, apg_context* ctx, int operation,
    const char* method, size_t method_len, const char* path, size_t path_len,
    const apg_response* response, apg_result* result);

/* Routes a method and a path: returns the index of the operation, or -1 with result.status 404
 * or 405 (and result.allowed). */
APG_API int apg_find_operation(const apg_spec* spec, apg_context* ctx, const char* method,
    size_t method_len, const char* path, size_t path_len, apg_result* result);

/* Schemas ---------------------------------------------------------------------------------------
 */

typedef struct apg_resource {
    const char* uri; /* the absolute URI references name it by, without a fragment */
    const char* json;
    size_t len;
} apg_resource;

typedef struct apg_schema_options {
    const char* dialect; /* "draft4", "draft6", "draft7", "2020-12", "oas30", "oas31", "swagger20";
                            NULL for "2020-12": the dialect of schemas without `$schema` */
    const char* pointer; /* a JSON Pointer to the schema inside the document; NULL for the root */
    const char* base_uri; /* the document's URI, which references resolve against */
    int formats; /* apg_formats */
    int usage; /* 1 "request": readOnly properties aren't required; 2 "response":
                  writeOnly ones; 0 neither */
    int all_errors;
    int schema_paths; /* errors say where in the schema they are (1) */
    const apg_resource* resources; /* other documents references may name */
    size_t resource_count;
} apg_schema_options;

APG_API void apg_schema_options_init(apg_schema_options* options);

typedef struct apg_schema apg_schema;

APG_API apg_schema* apg_schema_compile(
    const char* json, size_t len, const apg_schema_options* options, char** error);
APG_API void apg_schema_free(apg_schema* schema);
/* Validates a JSON value. Returns 1 when it is valid; an invalid value gives its errors, JSON that
 * can't be read one error with the code "malformed-json". A schema that recursion makes undefined
 * for the value gives one error with the code "$ref". */
APG_API int apg_schema_validate(
    const apg_schema* schema, apg_context* ctx, const char* json, size_t len, apg_result* result);

#ifdef __cplusplus
}
#endif

#endif
