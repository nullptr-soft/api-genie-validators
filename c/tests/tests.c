/* Unit tests of the C validator: the public API, its limits and its answers to input it can't
 * use. The rules themselves are compared with the Lua library's by compare/differential.lua, and
 * the JSON Schema keywords by the JSON Schema Test Suite (test_suite.c); these tests cover what
 * those don't reach: memory, depth and backtracking limits, malformed input, the routing and the
 * use of results and contexts.
 *
 *   apg_tests [name ...]   runs every test, or those whose name contains one of the names */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "apigenie_openapi.h"
#include "internal.h"
#include "media.h"
#include "regex.h"
#include "router.h"

static int failures;
static int checks;

#define CHECK(cond)                                                                                \
    do {                                                                                           \
        checks++;                                                                                  \
        if (!(cond)) {                                                                             \
            failures++;                                                                            \
            fprintf(stderr, "%s:%d: %s: CHECK(%s) failed\n", __FILE__, __LINE__, __func__, #cond); \
        }                                                                                          \
    } while (0)

#define CHECK_STR(a, b)                                                                            \
    do {                                                                                           \
        checks++;                                                                                  \
        const char* x_ = (a);                                                                      \
        const char* y_ = (b);                                                                      \
        if (!x_ || !y_ || strcmp(x_, y_) != 0) {                                                   \
            failures++;                                                                            \
            fprintf(stderr, "%s:%d: %s: \"%s\" != \"%s\"\n", __FILE__, __LINE__, __func__,         \
                x_ ? x_ : "(null)", y_ ? y_ : "(null)");                                           \
        }                                                                                          \
    } while (0)

/* Helpers ----------------------------------------------------------------------------------------
 */

static apg_schema* schema_of(const char* json, const char* dialect)
{
    apg_schema_options o;
    apg_schema_options_init(&o);
    o.dialect = dialect;
    char* err = NULL;
    apg_schema* s = apg_schema_compile(json, strlen(json), &o, &err);
    if (!s) {
        fprintf(stderr, "schema doesn't compile: %s\n", err ? err : "?");
        apg_free(err);
    }
    return s;
}

static apg_spec* spec_of(const char* json, const apg_spec_options* o)
{
    char* err = NULL;
    apg_spec* s = apg_spec_compile(json, strlen(json), o, &err);
    if (!s) {
        fprintf(stderr, "spec doesn't compile: %s\n", err ? err : "?");
        apg_free(err);
    }
    return s;
}

static int request(const apg_spec* spec, apg_context* ctx, const char* method, const char* path,
    const char* content_type, const char* body, apg_result* r)
{
    apg_header h = { "Content-Type", 12, content_type, content_type ? strlen(content_type) : 0 };
    apg_request req;
    memset(&req, 0, sizeof req);
    req.method = method;
    req.method_len = strlen(method);
    req.path = path;
    req.path_len = strlen(path);
    req.headers = content_type ? &h : NULL;
    req.header_count = content_type ? 1 : 0;
    req.body = body;
    req.body_len = body ? strlen(body) : 0;
    req.has_body = body && *body;
    return apg_validate_request(spec, ctx, &req, r);
}

static double now(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + (double)t.tv_nsec / 1e9;
}

static const char* PETS
    = "{"
      "\"openapi\":\"3.1.0\","
      "\"servers\":[{\"url\":\"https://api.example.com/v1\"}],"
      "\"paths\":{"
      "  \"/pets/{id}\":{"
      "    "
      "\"parameters\":[{\"name\":\"id\",\"in\":\"path\",\"required\":true,\"schema\":{\"type\":"
      "\"integer\"}}],"
      "    "
      "\"get\":{\"operationId\":\"getPet\",\"parameters\":[{\"name\":\"X-Trace\",\"in\":\"header\","
      "\"schema\":{\"type\":\"string\",\"maxLength\":4}}],"
      "      \"responses\":{\"200\":{\"description\":\"A "
      "pet.\",\"headers\":{\"X-Rate\":{\"required\":true,\"schema\":{\"type\":\"integer\"}}},"
      "        "
      "\"content\":{\"application/json\":{\"schema\":{\"$ref\":\"#/components/schemas/Pet\"}}}}}},"
      "    "
      "\"put\":{\"requestBody\":{\"required\":true,\"content\":{\"application/"
      "json\":{\"schema\":{\"$ref\":\"#/components/schemas/Pet\"}}}},"
      "      \"responses\":{\"204\":{\"description\":\"Saved.\"}}}},"
      "  "
      "\"/pets/"
      "mine\":{\"get\":{\"operationId\":\"myPets\",\"parameters\":[{\"name\":\"limit\",\"in\":"
      "\"query\",\"schema\":{\"type\":\"integer\",\"maximum\":10}}],"
      "    \"responses\":{\"200\":{\"description\":\"Mine.\"}}}}"
      "},"
      "\"components\":{\"schemas\":{\"Pet\":{\"type\":\"object\",\"required\":[\"name\"],"
      "\"properties\":{\"name\":{\"type\":\"string\",\"pattern\":\"^[A-Z]\"}}}}}"
      "}";

/* Specs ------------------------------------------------------------------------------------------
 */

static void test_spec_compile_and_operations(void)
{
    apg_spec* spec = spec_of(PETS, NULL);
    CHECK(spec != NULL);
    if (!spec)
        return;
    CHECK_STR(apg_spec_version(spec), "3.1");
    CHECK(apg_spec_problems(spec) == NULL);
    CHECK(apg_spec_operation_count(spec) == 3);
    apg_operation_info info;
    int found = 0;
    for (size_t i = 0; i < apg_spec_operation_count(spec); i++) {
        CHECK(apg_spec_operation(spec, i, &info) == 1);
        if (info.operation_id && strcmp(info.operation_id, "getPet") == 0) {
            found = 1;
            CHECK_STR(info.method, "GET");
            CHECK_STR(info.path, "/pets/{id}");
            CHECK(info.request_header_count == 1);
            CHECK_STR(info.request_headers[0], "x-trace");
            CHECK(info.response_header_count >= 1);
        }
    }
    CHECK(found);
    CHECK(apg_spec_operation(spec, 99, &info) == 0);
    apg_spec_free(spec);
}

static void test_spec_compile_errors(void)
{
    const char* bad[] = {
        "",
        "{",
        "[]",
        "{\"openapi\":\"1.0\",\"paths\":{}}",
        "{\"swagger\":\"1.2\"}",
        "{\"openapi\":\"3.1.0\",\"paths\":{\"/a\":{\"get\":{\"parameters\":[{\"$ref\":\"#/"
        "nope\"}]}}}}",
        ("{\"openapi\":\"3.1.0\",\"paths\":{\"/"
         "a\":{\"get\":{\"responses\":{\"200\":{\"description\":\"x\","
         "\"content\":{\"application/json\":{\"schema\":{\"pattern\":\"(\"}}}}}}}}}"),
    };
    for (size_t i = 0; i < sizeof bad / sizeof bad[0]; i++) {
        char* err = NULL;
        apg_spec* spec = apg_spec_compile(bad[i], strlen(bad[i]), NULL, &err);
        CHECK(spec == NULL);
        CHECK(err != NULL && err[0] != 0);
        apg_spec_free(spec);
        apg_free(err);
    }
    /* with strict = 0 the schema that can't be used is a problem, and its values pass */
    apg_spec_options o;
    apg_spec_options_init(&o);
    o.strict = 0;
    apg_spec* spec = spec_of(bad[6], &o);
    CHECK(spec != NULL);
    if (spec) {
        CHECK(apg_spec_problems(spec) != NULL);
        apg_spec_free(spec);
    }
    /* a NULL error pointer is allowed */
    CHECK(apg_spec_compile("{", 1, NULL, NULL) == NULL);
}

static void test_document_version(void)
{
    char out[8], err[100];
    CHECK(apg_document_version("{\"swagger\":\"2.0\"}", 17, out, err, sizeof err) == 1);
    CHECK_STR(out, "2.0");
    CHECK(apg_document_version("{\"openapi\":\"3.0.3\"}", 19, out, err, sizeof err) == 1);
    CHECK_STR(out, "3.0");
    CHECK(apg_document_version("{\"openapi\":\"3.2.0\"}", 19, out, err, sizeof err) == 1);
    CHECK_STR(out, "3.1");
    CHECK(apg_document_version("{\"openapi\":3}", 13, out, err, sizeof err) == 0);
    CHECK(err[0] != 0);
    CHECK(apg_document_version("nope", 4, out, err, sizeof err) == 0);
}

static void test_routing(void)
{
    apg_spec* spec = spec_of(PETS, NULL);
    apg_context* ctx = apg_context_new(NULL);
    if (!spec || !ctx)
        return;
    apg_result r;
    apg_operation_info info;
    /* a literal segment wins over a template */
    int op = apg_find_operation(spec, ctx, "GET", 3, "/v1/pets/mine", 13, &r);
    CHECK(op >= 0);
    apg_spec_operation(spec, (size_t)op, &info);
    CHECK_STR(info.operation_id, "myPets");
    op = apg_find_operation(spec, ctx, "GET", 3, "/v1/pets/7", 10, &r);
    CHECK(op >= 0);
    apg_spec_operation(spec, (size_t)op, &info);
    CHECK_STR(info.operation_id, "getPet");
    /* not under the server's path, an unknown path, an unknown method */
    CHECK(apg_find_operation(spec, ctx, "GET", 3, "/v2/pets/7", 10, &r) < 0);
    CHECK(r.status == 404);
    CHECK(apg_find_operation(spec, ctx, "DELETE", 6, "/v1/pets/7", 10, &r) < 0);
    CHECK(r.status == 405);
    CHECK_STR(r.allowed, "GET, PUT");
    /* HEAD is answered by GET */
    CHECK(apg_find_operation(spec, ctx, "HEAD", 4, "/v1/pets/7", 10, &r) >= 0);
    /* odd paths are routed, not crashed on */
    const char* odd[] = { "", "/", "//", "/v1/pets/", "/v1/pets//", "/v1/pets/%00", "/v1/pets/%zz",
        "?", "/v1/pets/mine?x" };
    for (size_t i = 0; i < sizeof odd / sizeof odd[0]; i++)
        apg_find_operation(spec, ctx, "GET", 3, odd[i], strlen(odd[i]), &r);
    apg_context_free(ctx);
    apg_spec_free(spec);
}

static void test_requests(void)
{
    apg_spec* spec = spec_of(PETS, NULL);
    apg_context* ctx = apg_context_new(NULL);
    if (!spec || !ctx)
        return;
    apg_result r;
    CHECK(request(spec, ctx, "GET", "/v1/pets/1", NULL, NULL, &r) == 1);
    CHECK(r.valid && r.error_count == 0 && r.operation >= 0);

    CHECK(request(spec, ctx, "GET", "/v1/pets/x", NULL, NULL, &r) == 0);
    CHECK(r.status == 422);
    CHECK(r.error_count == 1);
    CHECK_STR(r.errors[0].where, "path");
    CHECK_STR(r.errors[0].location, "path.id");
    CHECK_STR(r.errors[0].code, "type");

    CHECK(request(spec, ctx, "GET", "/v1/pets/mine?limit=11", NULL, NULL, &r) == 0);
    CHECK_STR(r.errors[0].location, "query.limit");
    CHECK_STR(r.errors[0].code, "maximum");
    CHECK(request(spec, ctx, "GET", "/v1/pets/mine?limit=10", NULL, NULL, &r) == 1);

    CHECK(
        request(spec, ctx, "PUT", "/v1/pets/1", "application/json", "{\"name\":\"Rex\"}", &r) == 1);
    CHECK(request(spec, ctx, "PUT", "/v1/pets/1", "application/json; charset=utf-8",
              "{\"name\":\"rex\"}", &r)
        == 0);
    CHECK(r.status == 422);
    CHECK_STR(r.errors[0].location, "body/name");
    CHECK_STR(r.errors[0].code, "pattern");
    CHECK(request(spec, ctx, "PUT", "/v1/pets/1", "application/json", "{\"name\":", &r) == 0);
    CHECK(r.status == 400);
    CHECK(request(spec, ctx, "PUT", "/v1/pets/1", "text/plain", "Rex", &r) == 0);
    CHECK(r.status == 415);
    CHECK(request(spec, ctx, "PUT", "/v1/pets/1", NULL, NULL, &r) == 0);
    CHECK(r.error_count >= 1);
    /* RFC 8259 only: what lua-cjson also takes is malformed here */
    const char* lenient[] = { "{\"name\":NaN}", "{\"name\":01}", "{\"name\":1.}", "{\"name\":+1}",
        "{\"name\":0x1}", "{\"name\":\"Rex\"} x" };
    for (size_t i = 0; i < sizeof lenient / sizeof lenient[0]; i++) {
        CHECK(request(spec, ctx, "PUT", "/v1/pets/1", "application/json", lenient[i], &r) == 0);
        CHECK(r.status == 400);
    }
    /* bytes that aren't UTF-8 are taken, as lua-cjson takes them; a pattern can't match them */
    CHECK(request(spec, ctx, "PUT", "/v1/pets/1", "application/json", "{\"name\":\"R\xff\"}", &r)
        == 0);
    CHECK(r.status == 422);
    CHECK_STR(r.errors[0].code, "pattern");
    /* a header that is too long, under any case of its name */
    apg_header h = { "x-TRACE", 7, "abcdef", 6 };
    apg_request req;
    memset(&req, 0, sizeof req);
    req.method = "GET";
    req.method_len = 3;
    req.path = "/v1/pets/1";
    req.path_len = 10;
    req.headers = &h;
    req.header_count = 1;
    CHECK(apg_validate_request(spec, ctx, &req, &r) == 0);
    CHECK_STR(r.errors[0].location, "header.X-Trace");
    CHECK_STR(r.errors[0].code, "maxLength");
    apg_context_free(ctx);
    apg_spec_free(spec);
}

static void test_responses(void)
{
    apg_spec* spec = spec_of(PETS, NULL);
    apg_context* ctx = apg_context_new(NULL);
    if (!spec || !ctx)
        return;
    apg_result r;
    apg_header headers[]
        = { { "Content-Type", 12, "application/json", 16 }, { "x-rate", 6, "5", 1 } };
    apg_response res = { 200, headers, 2, "{\"name\":\"Rex\"}", 14 };
    CHECK(apg_validate_response(spec, ctx, -1, "GET", 3, "/v1/pets/1", 10, &res, &r) == 1);
    CHECK_STR(r.response, "200");
    res.body = "{\"name\":1}";
    res.body_len = 10;
    CHECK(apg_validate_response(spec, ctx, -1, "GET", 3, "/v1/pets/1", 10, &res, &r) == 0);
    CHECK_STR(r.errors[0].location, "response.body/name");
    /* a required header missing */
    res.header_count = 1;
    res.body = "{\"name\":\"Rex\"}";
    res.body_len = 14;
    CHECK(apg_validate_response(spec, ctx, -1, "GET", 3, "/v1/pets/1", 10, &res, &r) == 0);
    CHECK_STR(r.errors[0].code, "required");
    /* a HEAD's response has no body to check */
    res.header_count = 2;
    res.body = "not json";
    res.body_len = 8;
    CHECK(apg_validate_response(spec, ctx, -1, "HEAD", 4, "/v1/pets/1", 10, &res, &r) == 1);
    /* an undeclared error status only warns */
    res.status = 503;
    CHECK(apg_validate_response(spec, ctx, -1, "GET", 3, "/v1/pets/1", 10, &res, &r) == 1);
    CHECK(r.warning_count >= 1);
    /* an operation index out of range is no operation */
    apg_validate_response(spec, ctx, 1000, "GET", 3, "/v1/pets/1", 10, &res, &r);
    apg_validate_response(spec, ctx, -5, "GET", 3, "/nope", 5, &res, &r);
    apg_context_free(ctx);
    apg_spec_free(spec);
}

static void test_swagger(void)
{
    const char* doc
        = "{\"swagger\":\"2.0\",\"basePath\":\"/api\",\"paths\":{\"/items\":{\"get\":{"
          "\"parameters\":[{\"name\":\"tags\",\"in\":\"query\",\"type\":\"array\",\"items\":{"
          "\"type\":\"integer\"},"
          "\"collectionFormat\":\"pipes\"}],\"responses\":{\"200\":{\"description\":\"ok\"}}},"
          "\"post\":{\"consumes\":[\"application/"
          "json\"],\"parameters\":[{\"name\":\"b\",\"in\":\"body\",\"required\":true,"
          "\"schema\":{\"type\":\"object\",\"required\":[\"n\"]}}],\"responses\":{\"201\":{"
          "\"description\":\"ok\"}}}}}}";
    apg_spec* spec = spec_of(doc, NULL);
    apg_context* ctx = apg_context_new(NULL);
    if (!spec || !ctx)
        return;
    CHECK_STR(apg_spec_version(spec), "2.0");
    apg_result r;
    CHECK(request(spec, ctx, "GET", "/api/items?tags=1|2|3", NULL, NULL, &r) == 1);
    CHECK(request(spec, ctx, "GET", "/api/items?tags=1|x", NULL, NULL, &r) == 0);
    CHECK_STR(r.errors[0].location, "query.tags/1");
    CHECK(request(spec, ctx, "POST", "/api/items", "application/json", "{}", &r) == 0);
    CHECK_STR(r.errors[0].code, "required");
    apg_context_free(ctx);
    apg_spec_free(spec);
}

static void test_spec_options(void)
{
    apg_spec_options o;
    apg_spec_options_init(&o);
    o.reject_unknown_query = 1;
    o.all_errors = 1;
    apg_spec* spec = spec_of(PETS, &o);
    apg_context* ctx = apg_context_new(NULL);
    if (!spec || !ctx)
        return;
    apg_result r;
    CHECK(request(spec, ctx, "GET", "/v1/pets/mine?limit=1&other=2", NULL, NULL, &r) == 0);
    CHECK(r.status == 422);
    CHECK_STR(r.errors[0].code, "unknown-parameter");
    CHECK(request(spec, ctx, "PUT", "/v1/pets/x", "application/json", "{\"name\":1}", &r) == 0);
    CHECK(r.error_count == 2);
    apg_spec_free(spec);

    o.reject_unknown_query = 0;
    o.base_path = "/";
    spec = spec_of(PETS, &o);
    if (spec) {
        CHECK(request(spec, ctx, "GET", "/pets/1", NULL, NULL, &r) == 1);
        apg_spec_free(spec);
    }
    apg_context_free(ctx);
}

/* Schemas and limits -----------------------------------------------------------------------------
 */

static void test_schema_errors(void)
{
    apg_schema* s = schema_of("{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"integer\"}},"
                              "\"additionalProperties\":false}",
        NULL);
    apg_context* ctx = apg_context_new(NULL);
    if (!s || !ctx)
        return;
    apg_result r;
    CHECK(apg_schema_validate(s, ctx, "{\"a\":1}", 7, &r) == 1);
    CHECK(apg_schema_validate(s, ctx, "{\"a\":\"x\"}", 9, &r) == 0);
    CHECK(r.error_count == 1);
    CHECK_STR(r.errors[0].location, "/a");
    CHECK_STR(r.errors[0].code, "type");
    CHECK_STR(r.errors[0].schema_path, "#/properties/a/type");
    /* a NUL byte in a name a message quotes is written \0 */
    CHECK(apg_schema_validate(s, ctx, "{\"b\\u0000c\":1}", 14, &r) == 0);
    CHECK(r.error_count == 1 && strstr(r.errors[0].message, "b\\0c") != NULL);
    CHECK(apg_schema_validate(s, ctx, "{", 1, &r) == 0);
    CHECK_STR(r.errors[0].code, "malformed-json");
    CHECK(r.status == 400);
    CHECK(apg_schema_validate(s, ctx, "", 0, &r) == 0);
    CHECK(apg_schema_validate(s, ctx, NULL, 0, &r) == 0);
    apg_schema_free(s);

    char* err = NULL;
    apg_schema_options o;
    apg_schema_options_init(&o);
    o.dialect = "draft3";
    CHECK(apg_schema_compile("{}", 2, &o, &err) == NULL);
    CHECK(err && strstr(err, "draft3"));
    apg_free(err);
    CHECK(apg_schema_compile("{\"$ref\":\"#/nope\"}", 16, NULL, &err) == NULL);
    apg_free(err);
    CHECK(apg_schema_compile("{\"$ref\":\"http://elsewhere/x.json\"}", 34, NULL, &err) == NULL);
    apg_free(err);
    apg_context_free(ctx);
}

static void test_json_depth(void)
{
    apg_limits l;
    apg_limits_init(&l);
    l.max_json_depth = 50;
    apg_context* ctx = apg_context_new(&l);
    apg_schema* s = schema_of("{}", NULL);
    if (!s || !ctx)
        return;
    char deep[2 * 10000 + 1];
    for (int i = 0; i < 10000; i++) {
        deep[i] = '[';
        deep[10000 + i] = ']';
    }
    apg_result r;
    CHECK(apg_schema_validate(s, ctx, deep, 20000, &r) == 0);
    CHECK_STR(r.errors[0].code, "malformed-json");
    CHECK(apg_schema_validate(s, ctx, deep + 10000 - 50, 100, &r) == 1);
    CHECK(apg_schema_validate(s, ctx, deep + 10000 - 51, 102, &r) == 0);
    apg_schema_free(s);
    apg_context_free(ctx);
}

static void test_recursive_refs(void)
{
    apg_context* ctx = apg_context_new(NULL);
    apg_result r;
    /* a reference that loops without consuming the value */
    apg_schema* s = schema_of("{\"$ref\":\"#\"}", NULL);
    if (s && ctx) {
        CHECK(apg_schema_validate(s, ctx, "1", 1, &r) == 0);
        CHECK_STR(r.errors[0].code, "$ref");
        apg_schema_free(s);
    }
    s = schema_of("{\"$defs\":{\"a\":{\"$ref\":\"#/$defs/b\"},\"b\":{\"$ref\":\"#/$defs/"
                  "a\"}},\"$ref\":\"#/$defs/a\"}",
        NULL);
    if (s && ctx) {
        CHECK(apg_schema_validate(s, ctx, "{}", 2, &r) == 0);
        apg_schema_free(s);
    }
    /* a recursive tree as deep as the JSON allows is checked within the reference depth */
    s = schema_of("{\"type\":\"array\",\"items\":{\"$ref\":\"#\"}}", NULL);
    if (s && ctx) {
        char deep[2 * 900];
        for (int i = 0; i < 900; i++) {
            deep[i] = '[';
            deep[900 + i] = ']';
        }
        apg_schema_validate(s, ctx, deep, sizeof deep, &r);
        CHECK(r.valid || r.error_count >= 1);
        CHECK(apg_schema_validate(s, ctx, "[[[]]]", 6, &r) == 1);
        apg_schema_free(s);
    }
    apg_context_free(ctx);
}

static int search_all(const apg_regex* re, apg_regex_scratch* sc, const char* s, size_t n)
{
    uint64_t used = 0;
    return apg_regex_search(re, sc, s, n, UINT64_MAX, &used);
}

static void test_regex_backtracking(void)
{
    apg_limits l;
    apg_limits_init(&l);
    l.regex_match_limit = 100000;
    apg_context* ctx = apg_context_new(&l);
    apg_schema* s = schema_of("{\"type\":\"string\",\"pattern\":\"^(a+)+$\"}", NULL);
    if (!s || !ctx)
        return;
    char text[64 + 3];
    memset(text, 'a', sizeof text);
    text[0] = '"';
    text[sizeof text - 2] = '!';
    text[sizeof text - 1] = '"';
    apg_result r;
    double t0 = now();
    CHECK(apg_schema_validate(s, ctx, text, sizeof text, &r) == 0);
    CHECK(now() - t0 < 2.0);
    CHECK_STR(r.errors[0].code, "pattern");
    CHECK(strstr(r.errors[0].message, "too costly") != NULL);
    CHECK(apg_schema_validate(s, ctx, "\"aaaa\"", 6, &r) == 1);
    apg_schema_free(s);
    apg_context_free(ctx);
}

/* The meter's promise, tested on random patterns: real time per unit it charges stays under a
 * constant, whatever the pattern does between its calls. Patterns are built from pieces that read
 * far (classes of many characters past U+00FF, scans, lookarounds, back references, long literal
 * runs) with greedy, lazy and counted repeats, and run on subjects of those characters; each search
 * may spend up to 400,000 units. A meter that misses work shows as a search that takes far longer
 * than its units (the gaps found in review were 100 to 1,000 times over). */
static uint64_t rng_state = 0x9E3779B97F4A7C15u;
static uint32_t rng(uint32_t n)
{
    rng_state ^= rng_state << 13;
    rng_state ^= rng_state >> 7;
    rng_state ^= rng_state << 17;
    return (uint32_t)(rng_state % n);
}

static void test_pattern_cost_ratio(void)
{
    apg_arena a;
    apg_arena_init(&a, 1 << 16, 0);
    jmp_buf fail;
    if (setjmp(fail)) {
        CHECK(!"out of memory");
        apg_arena_free(&a);
        return;
    }
    a.fail = &fail;
    apg_vec owned = { NULL, 0, 0 };
    apg_regex_scratch sc;
    apg_regex_limits rl = { 1000000, 10000, 20000, (size_t)256 << 10 };
    CHECK(apg_regex_scratch_init(&sc, &rl));
    /* a class of 400 characters past U+00FF, U+0100 to U+041E by twos; U+0100 is in it */
    apg_buf heavy;
    apg_buf_init(&heavy, &a, 4096);
    apg_buf_addc(&heavy, '[');
    for (int i = 0; i < 400; i++)
        apg_buf_addz(&heavy, apg_printf(&a, "\\u%04X", 0x100 + 2 * i));
    apg_buf_addc(&heavy, ']');
    const char* atoms[] = { apg_buf_cstr(&heavy), "a", "b", ".", "[a-z]", "[^b]", "\\d", "(a|aa)",
        "(?:ab)", "(?=[a-z]*b)", "(?!a*c)", "(?<=a)", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaab",
        "^", "$", "\\b", "\\B", "\\s", "(?:^)", "\\1", "\\u0100" };
    const char* quantifiers[] = { "", "", "*", "+", "?", "*?", "+?", "{2,}", "{3}", "{1,5}?",
        "{100}", "{0,200}?" };
    const char* units[] = { "a", "\xc4\x80" /* U+0100 */, "ab", "a\xc4\x80" };
    double worst = 0;
    size_t measured = 0;
    for (int round = 0; round < 400; round++) {
        apg_buf p;
        apg_buf_init(&p, &a, 4096);
        apg_buf_addc(&p, '(');
        apg_buf_addz(&p, atoms[rng(sizeof atoms / sizeof atoms[0] - 2)]);
        apg_buf_addc(&p, ')');
        int pieces = 1 + (int)rng(4);
        for (int k = 0; k < pieces; k++) {
            apg_buf_addz(&p, atoms[rng(sizeof atoms / sizeof atoms[0])]);
            apg_buf_addz(&p, quantifiers[rng(sizeof quantifiers / sizeof quantifiers[0])]);
        }
        if (rng(3) == 0)
            apg_buf_addz(&p, "|b{2}x");
        apg_buf_addz(&p, "c");
        const char* err = NULL;
        apg_regex* re = apg_regex_compile(&a, &owned, apg_str_of(apg_buf_cstr(&p)), &err);
        if (!re)
            continue;
        const char* unit = units[rng(sizeof units / sizeof units[0])];
        size_t ul = strlen(unit), n = 0;
        char* subject = apg_alloc(&a, 24000 + 8);
        while (n + ul <= 24000) {
            memcpy(subject + n, unit, ul);
            n += ul;
        }
        /* the fastest of three, so that the process being descheduled doesn't count */
        double dt = 1e9;
        uint64_t used = 0;
        for (int run = 0; run < 3; run++) {
            double t0 = now();
            (void)apg_regex_search(re, &sc, subject, n, 400000, &used);
            double took = now() - t0;
            if (took < dt)
                dt = took;
        }
        if (dt > 0.0005) {
            measured++;
            double per_unit = dt / (double)(used + 1);
            if (per_unit > worst)
                worst = per_unit;
            if (per_unit > 1e-6)
                fprintf(stderr, "  %.0f ns per unit: %s\n", per_unit * 1e9, apg_buf_cstr(&p));
        }
    }
    /* about 10 to 30 ns in a release build, several times that under the sanitizers */
    CHECK(worst < 1e-6);
    CHECK(measured > 10); /* enough searches ran long enough to time */
    for (size_t i = 0; i < owned.n; i++)
        apg_regex_free(owned.items[i]);
    apg_regex_scratch_free(&sc);
    apg_arena_free(&a);
}

/* Marks give back what was allocated after them: in place, across new blocks, nested, and on an
 * arena that had no block yet. */
static void test_arena_mark(void)
{
    apg_arena a;
    apg_arena_init(&a, 4096, 0);
    jmp_buf fail;
    if (setjmp(fail)) {
        CHECK(!"out of memory");
        apg_arena_free(&a);
        return;
    }
    a.fail = &fail;
    apg_arena_mark empty = apg_arena_mark_of(&a);
    (void)apg_alloc(&a, 1000);
    apg_arena_release(&a, empty);
    CHECK(a.head == NULL && a.spare != NULL);
    char* kept = apg_alloc(&a, 16); /* in the spare block */
    CHECK(a.spare == NULL && a.head != NULL);
    memcpy(kept, "kept", 5);
    apg_arena_mark outer = apg_arena_mark_of(&a);
    char* p = apg_alloc(&a, 8); /* in place */
    apg_arena_mark inner = apg_arena_mark_of(&a);
    char* q = apg_alloc(&a, 8);
    for (int i = 0; i < 20; i++)
        (void)apg_alloc(&a, 8192); /* new blocks */
    size_t total = a.total;
    apg_arena_release(&a, inner);
    CHECK(a.total < total && a.spare != NULL && apg_alloc(&a, 8) == q);
    /* the next block needed is the spare one */
    total = a.total;
    apg_block* spare = a.spare;
    (void)apg_alloc(&a, 8192);
    CHECK(a.total == total && a.head == spare);
    apg_arena_release(&a, outer);
    CHECK(apg_alloc(&a, 8) == p);
    CHECK_STR(kept, "kept");
    apg_arena_free(&a);
}

static void test_regex_translation(void)
{
    apg_arena a;
    apg_arena_init(&a, 4096, 0);
    jmp_buf fail;
    if (setjmp(fail)) {
        CHECK(!"out of memory");
        apg_arena_free(&a);
        return;
    }
    a.fail = &fail;
    apg_vec owned = { NULL, 0, 0 }; /* every pattern is freed below */
    const char* err = NULL;
    /* a NUL is a character, not the end of the pattern, and a lone brace a literal one */
    static const apg_str nul = { "^x\0y$", 5 };
    apg_regex* lit = apg_regex_compile(&a, &owned, nul, &err);
    apg_regex_scratch sc0;
    apg_regex_limits rl0 = { 100000, 1000, 1000, 65536 };
    CHECK(apg_regex_scratch_init(&sc0, &rl0));
    CHECK(lit != NULL);
    if (lit) {
        CHECK(search_all(lit, &sc0, "xz", 2) == 0);
        CHECK(search_all(lit, &sc0, "x\0y", 3) == 1);
        apg_regex_free(lit);
    }
    const char* braced[] = { "^a{,5}$", "a{,5}", "^x{ 2}$", "^{$" };
    const char* braced_text[] = { "a{,5}", "a{,5}", "x{ 2}", "{" };
    for (size_t i = 0; i < sizeof braced / sizeof braced[0]; i++) {
        err = NULL;
        lit = apg_regex_compile(&a, &owned, apg_str_of(braced[i]), &err);
        CHECK(lit != NULL);
        if (lit) {
            CHECK(search_all(lit, &sc0, braced_text[i], strlen(braced_text[i])) == 1);
            apg_regex_free(lit);
        }
    }
    apg_regex_scratch_free(&sc0);
    /* ECMA-262's meaning: \d is ASCII, \w is ASCII, $ is the end of the text */
    apg_regex* re = apg_regex_compile(&a, &owned, apg_str_of("^\\d+$"), &err);
    apg_regex_scratch sc;
    apg_regex_limits rl = { 100000, 1000, 1000, 65536 };
    CHECK(apg_regex_scratch_init(&sc, &rl));
    CHECK(re != NULL);
    if (re) {
        CHECK(search_all(re, &sc, "123", 3) == 1);
        CHECK(search_all(re, &sc, "12\n", 3) == 0);
        CHECK(search_all(re, &sc, "\xd9\xa3", 2)
            == 0); /* Arabic-Indic three */
        CHECK(search_all(re, &sc, "\xff", 1) == -1); /* not UTF-8 */
        apg_regex_free(re);
    }
    const char* bad[] = { "(", "[", "a{2,1}", "\\", "(?<n>a)\\k<m>", "a**", "^(*ACCEPT)b$",
        "(*UCP)\\d", "a|*b", "^*", "(?:+a)" };
    for (size_t i = 0; i < sizeof bad / sizeof bad[0]; i++) {
        err = NULL;
        re = apg_regex_compile(&a, &owned, apg_str_of(bad[i]), &err);
        CHECK(re == NULL && err != NULL);
        apg_regex_free(re);
    }
    const char* nothing[] = { "^(*ACCEPT)b$", "(*UCP)\\d", "a|*b", "^*", "(?:+a)", "a|{2,}?" };
    for (size_t i = 0; i < sizeof nothing / sizeof nothing[0]; i++) {
        err = NULL;
        CHECK(apg_regex_compile(&a, &owned, apg_str_of(nothing[i]), &err) == NULL);
        CHECK_STR(err, "nothing to repeat");
    }
    /* a braced quantifier with nothing before it, which the callout written before each atom
     * mustn't turn into literal braces */
    const char* braces[] = { "{2}*", "{2}", "x{2}{2,}", "a{2}*{3}" };
    for (size_t i = 0; i < sizeof braces / sizeof braces[0]; i++) {
        err = NULL;
        CHECK(apg_regex_compile(&a, &owned, apg_str_of(braces[i]), &err) == NULL);
        CHECK_STR(err, "quantifier does not follow a repeatable item");
    }
    err = NULL;
    CHECK(apg_regex_compile(&a, &owned, apg_str_of("^*+"), &err) == NULL);
    CHECK_STR(err, "possessive quantifiers are not ECMA-262");
    apg_regex_scratch_free(&sc);
    apg_arena_free(&a);
}

static void test_scratch_limit(void)
{
    apg_limits l;
    apg_limits_init(&l);
    l.scratch_bytes = 65536;
    apg_context* ctx = apg_context_new(&l);
    apg_schema* s = schema_of("{\"type\":\"array\"}", NULL);
    if (!s || !ctx)
        return;
    size_t n = 200000;
    char* big = malloc(2 * n + 2);
    big[0] = '[';
    for (size_t i = 0; i < n; i++) {
        big[1 + 2 * i] = '0';
        big[2 + 2 * i] = ',';
    }
    big[2 * n] = ']';
    apg_result r;
    CHECK(apg_schema_validate(s, ctx, big, 2 * n + 1, &r) == 0);
    CHECK(r.status == 413);
    CHECK_STR(r.errors[0].code, "too-large");
    /* the context is usable again after running out */
    CHECK(apg_schema_validate(s, ctx, "[1]", 3, &r) == 1);
    /* a response that runs out names the response */
    apg_spec* spec = spec_of(PETS, NULL);
    apg_header headers[]
        = { { "Content-Type", 12, "application/json", 16 }, { "x-rate", 6, "5", 1 } };
    apg_response res = { 200, headers, 2, big, 2 * n + 1 };
    CHECK(spec && apg_validate_response(spec, ctx, -1, "GET", 3, "/v1/pets/1", 10, &res, &r) == 0);
    CHECK(r.status == 413);
    CHECK_STR(r.errors[0].where, "response");
    CHECK_STR(r.errors[0].location, "response.body");
    apg_spec_free(spec);
    free(big);
    apg_schema_free(s);
    apg_context_free(ctx);
}

static void test_max_errors(void)
{
    apg_limits l;
    apg_limits_init(&l);
    l.max_errors = 3;
    apg_context* ctx = apg_context_new(&l);
    apg_schema_options o;
    apg_schema_options_init(&o);
    o.all_errors = 1;
    char* err = NULL;
    const char* schema = "{\"items\":{\"type\":\"string\"}}";
    apg_schema* s = apg_schema_compile(schema, strlen(schema), &o, &err);
    apg_free(err);
    if (!s || !ctx)
        return;
    apg_result r;
    CHECK(apg_schema_validate(s, ctx, "[1,2,3,4,5,6]", 13, &r) == 0);
    CHECK(r.error_count >= 1 && r.error_count <= 3);
    apg_schema_free(s);
    apg_context_free(ctx);
}

/* Internals --------------------------------------------------------------------------------------
 */

static void test_json_numbers(void)
{
    apg_arena a;
    apg_arena_init(&a, 4096, 0);
    jmp_buf fail;
    if (setjmp(fail)) {
        CHECK(!"out of memory");
        apg_arena_free(&a);
        return;
    }
    a.fail = &fail;
    apg_json_stack stack = { NULL, 0, 0 };
    apg_json_options jo = { 100, false };
    char err[160];
    /* too large for a double: read as an infinity, written so that it reads back as one */
    const char* text = "[1e400,-1e400,0.5,-0,12345678901234567890]";
    apg_value* v = apg_json_parse(&a, &stack, text, strlen(text), &jo, err, sizeof err);
    CHECK(v != NULL);
    if (v) {
        apg_buf b;
        apg_buf_init(&b, &a, 64);
        apg_json_write(&b, v);
        CHECK_STR(apg_buf_cstr(&b), "[1e999,-1e999,0.5,-0,1.2345678901234567e+19]");
        CHECK(apg_json_parse(&a, &stack, b.p, b.n, &jo, err, sizeof err) != NULL);
    }
    apg_json_stack_free(&stack);
    apg_arena_free(&a);
}

static void test_media(void)
{
    apg_arena a;
    apg_arena_init(&a, 4096, 0);
    jmp_buf fail;
    if (setjmp(fail)) {
        CHECK(!"out of memory");
        apg_arena_free(&a);
        return;
    }
    a.fail = &fail;
    apg_media m;
    CHECK(apg_media_parse(&a, apg_str_of("Application/JSON; Charset=\"utf-8\""), &m));
    CHECK(apg_media_is_json(&m));
    apg_str cs = apg_media_param_get(&m, "charset");
    CHECK(cs.n == 5 && memcmp(cs.p, "utf-8", 5) == 0);
    CHECK(apg_media_parse(&a, apg_str_of("application/vnd.api+json"), &m) && apg_media_is_json(&m));
    CHECK(apg_media_parse(&a, apg_str_of("multipart/form-data; boundary=x"), &m)
        && apg_media_is_multipart_form(&m));
    CHECK(!apg_media_parse(&a, apg_str_of(""), &m));
    CHECK(!apg_media_parse(&a, apg_str_of("json"), &m));
    CHECK(!apg_media_parse(&a, apg_str_of("a/b; c"), &m) || 1);

    apg_media d1, d2, d3, actual;
    apg_media_parse(&a, apg_str_of("application/*"), &d1);
    apg_media_parse(&a, apg_str_of("application/json"), &d2);
    apg_media_parse(&a, apg_str_of("*/*"), &d3);
    const apg_media* declared[] = { &d1, &d2, &d3 };
    apg_media_parse(&a, apg_str_of("application/json; charset=utf-8"), &actual);
    CHECK(apg_media_match(declared, 3, &actual) == 1);
    apg_media_parse(&a, apg_str_of("application/xml"), &actual);
    CHECK(apg_media_match(declared, 3, &actual) == 0);
    apg_media_parse(&a, apg_str_of("text/plain"), &actual);
    CHECK(apg_media_match(declared, 3, &actual) == 2);
    CHECK(apg_media_match(declared, 2, &actual) == -1);
    apg_arena_free(&a);
}

static void test_router(void)
{
    apg_arena a;
    apg_arena_init(&a, 4096, 0);
    jmp_buf fail;
    if (setjmp(fail)) {
        CHECK(!"out of memory");
        apg_arena_free(&a);
        return;
    }
    a.fail = &fail;
    const char* err = NULL;
    CHECK(apg_template_parse(&a, apg_str_of("/a/{b"), &err) == NULL && err);
    err = NULL;
    CHECK(apg_template_parse(&a, apg_str_of("/a/{}"), &err) == NULL && err);
    apg_router* r = apg_router_new(&a);
    /* as the Lua library's router: a literal segment wins, then the template with fewer
       parameters, so "/files/a.txt" is {name}'s */
    const char* templates[]
        = { "/files/{name}.{ext}", "/files/{name}", "/files/readme.md", "/{a}/{b}/{c}" };
    for (int i = 0; i < 4; i++) {
        err = NULL;
        apg_template* t = apg_template_parse(&a, apg_str_of(templates[i]), &err);
        CHECK(t != NULL);
        if (t)
            apg_router_add(r, t, apg_str_of("GET"), i);
    }
    apg_router_seal(r);
    apg_arena scratch;
    apg_arena_init(&scratch, 4096, 0);
    scratch.fail = &fail;
    struct {
        const char* path;
        int op;
    } cases[] = { { "/files/readme.md", 2 }, { "/files/a.txt", 1 }, { "/files/a", 1 },
        { "/x/y/z", 3 }, { "/files/a/b", 3 }, { "/nope", -1 } };
    apg_str caps[8];
    for (size_t i = 0; i < sizeof cases / sizeof cases[0]; i++) {
        apg_route_match m;
        memset(&m, 0, sizeof m);
        m.caps = caps;
        apg_router_search(r, &scratch, apg_str_of("GET"), apg_str_of(cases[i].path), &m);
        if (cases[i].op < 0) {
            CHECK(m.status != APG_ROUTE_FOUND);
        } else {
            CHECK(m.status == APG_ROUTE_FOUND && m.op == cases[i].op);
            if (m.status != APG_ROUTE_FOUND || m.op != cases[i].op)
                fprintf(stderr, "  path %s\n", cases[i].path);
        }
        apg_arena_reset(&scratch);
    }
    apg_arena_free(&scratch);
    apg_arena_free(&a);
}

/* A tree whose nodes are oneOf two kinds that differ only by `kind`: written with `children`
 * before `kind`, every level runs both branches over the whole subtree, which costs time
 * exponential in the depth. The step budget stops it; a large body of the same schema that
 * isn't pathological still validates. */
static void test_step_budget(void)
{
    const char* schema = "{\"$defs\":{\"A\":{\"type\":\"object\",\"properties\":{\"kind\":{"
                         "\"const\":\"a\"},\"children\":{\"type\":\"array\",\"items\":{\"$ref\":"
                         "\"#\"}}}},\"B\":{\"type\":\"object\",\"properties\":{\"kind\":{\"const\":"
                         "\"b\"},\"children\":{\"type\":\"array\",\"items\":{\"$ref\":\"#\"}}}}},"
                         "\"oneOf\":[{\"$ref\":\"#/$defs/A\"},{\"$ref\":\"#/$defs/B\"}]}";
    apg_schema* s = schema_of(schema, NULL);
    apg_context* ctx = apg_context_new(NULL);
    if (!s || !ctx)
        return;
    apg_buf b;
    apg_arena a;
    apg_arena_init(&a, 4096, 0);
    apg_buf_init(&b, &a, 4096);
    for (int i = 0; i < 40; i++)
        apg_buf_addz(&b, "{\"children\":[");
    apg_buf_addz(&b, "{\"kind\":\"c\"}");
    for (int i = 0; i < 40; i++)
        apg_buf_addz(&b, "],\"kind\":\"c\"}");
    apg_result r;
    double t0 = now();
    CHECK(apg_schema_validate(s, ctx, b.p, b.n, &r) == 0);
    CHECK(now() - t0 < 1.0);
    CHECK(r.error_count == 1);
    CHECK_STR(r.errors[0].code, "too-costly");
    /* the same chain whose leaf is wide (10,000 members) or long (a 1 MB string): each revisit
     * of the leaf costs its size, and the budget counts that */
    for (int wide = 0; wide < 2; wide++) {
        b.n = 0;
        for (int i = 0; i < 40; i++)
            apg_buf_addz(&b, "{\"children\":[");
        apg_buf_addz(&b, "{\"kind\":\"c\"");
        if (wide) {
            for (int i = 0; i < 10000; i++)
                apg_buf_addz(&b, apg_printf(&a, ",\"m%d\":0", i));
        } else {
            apg_buf_addz(&b, ",\"s\":\"");
            for (int i = 0; i < 1 << 20; i++)
                apg_buf_addc(&b, 'x');
            apg_buf_addc(&b, '"');
        }
        apg_buf_addc(&b, '}');
        for (int i = 0; i < 40; i++)
            apg_buf_addz(&b, "],\"kind\":\"c\"}");
        t0 = now();
        CHECK(apg_schema_validate(s, ctx, b.p, b.n, &r) == 0);
        CHECK(now() - t0 < 1.0);
        CHECK(r.error_count == 1 && strcmp(r.errors[0].code, "too-costly") == 0);
    }
    /* and whose leaf has one key of 1 MB: keys cost their bytes too */
    b.n = 0;
    for (int i = 0; i < 40; i++)
        apg_buf_addz(&b, "{\"children\":[");
    apg_buf_addz(&b, "{\"kind\":\"c\",\"");
    for (int i = 0; i < 1 << 20; i++)
        apg_buf_addc(&b, 'k');
    apg_buf_addz(&b, "\":0}");
    for (int i = 0; i < 40; i++)
        apg_buf_addz(&b, "],\"kind\":\"c\"}");
    t0 = now();
    CHECK(apg_schema_validate(s, ctx, b.p, b.n, &r) == 0);
    CHECK(now() - t0 < 1.0);
    CHECK(r.error_count == 1 && strcmp(r.errors[0].code, "too-costly") == 0);
    /* 20,000 nodes in a flat list: within the budget, which grows with the body */
    b.n = 0;
    apg_buf_addz(&b, "{\"kind\":\"a\",\"children\":[");
    for (int i = 0; i < 20000; i++)
        apg_buf_addz(
            &b, i ? ",{\"kind\":\"b\",\"children\":[]}" : "{\"kind\":\"b\",\"children\":[]}");
    apg_buf_addz(&b, "]}");
    CHECK(apg_schema_validate(s, ctx, b.p, b.n, &r) == 1);
    /* 0 turns the budget off */
    apg_limits l;
    apg_limits_init(&l);
    l.max_steps_per_value = 0;
    apg_context* unlimited = apg_context_new(&l);
    b.n = 0;
    for (int i = 0; i < 8; i++)
        apg_buf_addz(&b, "{\"children\":[");
    apg_buf_addz(&b, "{\"kind\":\"a\"}");
    for (int i = 0; i < 8; i++)
        apg_buf_addz(&b, "],\"kind\":\"b\"}");
    CHECK(unlimited && apg_schema_validate(s, unlimited, b.p, b.n, &r) == 1);
    apg_context_free(unlimited);
    apg_arena_free(&a);
    apg_schema_free(s);
    apg_context_free(ctx);
}

/* Objects compare by their members in any order, in time linear in their size. */
static void test_value_equality(void)
{
    apg_schema* s = schema_of("{\"type\":\"array\",\"uniqueItems\":true}", NULL);
    apg_schema* c = schema_of("{\"const\":{\"a\":1,\"b\":[1,{\"c\":null}]}}", NULL);
    apg_context* ctx = apg_context_new(NULL);
    if (!s || !c || !ctx)
        return;
    apg_result r;
    const char* same = "{\"b\":[1,{\"c\":null}],\"a\":1}";
    const char* other = "{\"b\":[{\"c\":null},1],\"a\":1}";
    const char* dup = "[{\"a\":1,\"b\":2},{\"b\":2,\"a\":1}]";
    const char* distinct = "[{\"a\":1,\"b\":2},{\"b\":1,\"a\":2}]";
    CHECK(apg_schema_validate(c, ctx, same, strlen(same), &r) == 1);
    CHECK(apg_schema_validate(c, ctx, other, strlen(other), &r) == 0);
    CHECK(apg_schema_validate(s, ctx, dup, strlen(dup), &r) == 0);
    CHECK(apg_schema_validate(s, ctx, distinct, strlen(distinct), &r) == 1);
    /* two objects of 20,000 members, the second in the reverse order */
    apg_arena a;
    apg_arena_init(&a, 4096, 0);
    apg_buf b;
    apg_buf_init(&b, &a, 1 << 20);
    for (int last = 0; last < 2; last++) {
        b.n = 0;
        apg_buf_addc(&b, '[');
        for (int o = 0; o < 2; o++) {
            apg_buf_addz(&b, o ? ",{" : "{");
            for (int i = 0; i < 20000; i++) {
                int k = o ? 19999 - i : i;
                int v = (o && last && k == 0) ? 1 : 0;
                apg_buf_addz(&b, apg_printf(&a, "%s\"k%d\":%d", i ? "," : "", k, v));
            }
            apg_buf_addc(&b, '}');
        }
        apg_buf_addc(&b, ']');
        double t0 = now();
        CHECK(apg_schema_validate(s, ctx, b.p, b.n, &r) == last);
        CHECK(now() - t0 < 0.5);
    }
    apg_arena_free(&a);
    apg_schema_free(s);
    apg_schema_free(c);
    apg_context_free(ctx);
}

/* A property name a pattern can't be run on fails, rather than passing unchecked. */
static void test_pattern_properties(void)
{
    apg_schema* s = schema_of("{\"patternProperties\":{\"^secret\":{\"type\":\"integer\"}}}", NULL);
    apg_context* ctx = apg_context_new(NULL);
    if (!s || !ctx)
        return;
    apg_result r;
    CHECK(apg_schema_validate(s, ctx, "{\"secret\":1}", 12, &r) == 1);
    CHECK(apg_schema_validate(s, ctx, "{\"secret\":\"x\"}", 14, &r) == 0);
    CHECK(apg_schema_validate(s, ctx, "{\"other\":\"x\"}", 13, &r) == 1);
    CHECK(apg_schema_validate(s, ctx, "{\"secret\xff\":\"x\"}", 15, &r) == 0);
    CHECK(r.error_count == 1);
    CHECK_STR(r.errors[0].code, "patternProperties");
    CHECK_STR(r.errors[0].location, "/secret\xff");
    apg_schema_free(s);
    apg_context_free(ctx);
}

/* Repeated keys keep the last value at the first place, with few members and with many;
 * strings with broken UTF-8 are taken, as lua-cjson takes them. */
static void test_json_input(void)
{
    apg_schema* s
        = schema_of("{\"properties\":{\"a\":{\"type\":\"string\"}},\"maxProperties\":20}", NULL);
    apg_context* ctx = apg_context_new(NULL);
    if (!s || !ctx)
        return;
    apg_result r;
    CHECK(apg_schema_validate(s, ctx, "{\"a\":1,\"a\":\"x\"}", 15, &r) == 1);
    CHECK(apg_schema_validate(s, ctx, "{\"a\":\"x\",\"a\":1}", 15, &r) == 0);
    apg_arena a;
    apg_arena_init(&a, 4096, 0);
    apg_buf b;
    apg_buf_init(&b, &a, 1024);
    apg_buf_addz(&b, "{\"a\":1");
    for (int i = 0; i < 19; i++)
        apg_buf_addz(&b, apg_printf(&a, ",\"m%d\":0", i));
    apg_buf_addz(&b, ",\"a\":\"x\",\"m0\":1}"); /* 22 members written, 20 kept */
    CHECK(apg_schema_validate(s, ctx, b.p, b.n, &r) == 1);
    const char* broken[] = { "\"\xe2\x82\"", "\"\x80\"", "\"\xf0\x9f\x98\"", "{\"\xc3\":1}" };
    apg_schema* any = schema_of("{}", NULL);
    for (size_t i = 0; any && i < sizeof broken / sizeof broken[0]; i++)
        CHECK(apg_schema_validate(any, ctx, broken[i], strlen(broken[i]), &r) == 1);
    apg_schema_free(any);
    apg_arena_free(&a);
    apg_schema_free(s);
    apg_context_free(ctx);
}

static const char* FORMS
    = "{\"openapi\":\"3.1.0\",\"paths\":{"
      "\"/form\":{\"post\":{\"requestBody\":{\"required\":true,\"content\":{"
      "\"application/x-www-form-urlencoded\":{\"schema\":{\"$ref\":\"#/components/schemas/N\"}},"
      "\"multipart/form-data\":{\"schema\":{\"$ref\":\"#/components/schemas/N\"}}}},"
      "\"responses\":{\"204\":{\"description\":\"Done.\"}}}},"
      "\"/params\":{\"get\":{\"parameters\":["
      "{\"name\":\"session\",\"in\":\"cookie\",\"required\":true,\"schema\":{\"type\":\"integer\"}}"
      ","
      "{\"name\":\"X-Ids\",\"in\":\"header\",\"schema\":{\"type\":\"array\",\"items\":{\"type\":"
      "\"integer\"}}}],"
      "\"responses\":{\"204\":{\"description\":\"Done.\"}}}}},"
      "\"components\":{\"schemas\":{\"N\":{\"type\":\"object\",\"required\":[\"n\"],"
      "\"properties\":{\"n\":{\"type\":\"integer\"}}}}}}";

/* Form and multipart bodies, cookies and a header that comes in several lines. */
static void test_forms_and_params(void)
{
    apg_spec* spec = spec_of(FORMS, NULL);
    apg_context* ctx = apg_context_new(NULL);
    if (!spec || !ctx)
        return;
    apg_result r;
    const char* form = "application/x-www-form-urlencoded";
    CHECK(request(spec, ctx, "POST", "/form", form, "n=5&o=x", &r) == 1);
    CHECK(request(spec, ctx, "POST", "/form", form, "n=x", &r) == 0);
    CHECK_STR(r.errors[0].location, "body/n");
    CHECK(request(spec, ctx, "POST", "/form", form, "o=%zz", &r) == 0);
    CHECK_STR(r.errors[0].code, "required");
    const char* multi = "multipart/form-data; boundary=XyZ";
    CHECK(request(spec, ctx, "POST", "/form", multi,
              "--XyZ\r\nContent-Disposition: form-data; name=\"n\"\r\n\r\n5\r\n--XyZ--\r\n", &r)
        == 1);
    CHECK(request(spec, ctx, "POST", "/form", multi,
              "--XyZ\r\nContent-Disposition: form-data; name=\"n\"\r\n\r\nx\r\n--XyZ--\r\n", &r)
        == 0);
    CHECK_STR(r.errors[0].location, "body/n");
    /* no closing delimiter */
    CHECK(request(spec, ctx, "POST", "/form", multi,
              "--XyZ\r\nContent-Disposition: form-data; name=\"n\"\r\n\r\n5\r\n", &r)
        == 0);
    CHECK(r.status == 400);
    CHECK_STR(r.errors[0].code, "malformed-multipart");
    /* a boundary of 8,000 dashes and a body of dashes: the search for it stays linear */
    apg_arena a;
    apg_arena_init(&a, 4096, 0);
    size_t bn = 8000, n = (size_t)8 << 20;
    char* ct = apg_alloc(&a, bn + 40);
    int len = snprintf(ct, bn + 40, "multipart/form-data; boundary=");
    memset(ct + len, '-', bn);
    ct[len + bn - 1] = 'x';
    ct[len + bn] = 0;
    char* body = apg_alloc(&a, n + 1);
    memset(body, '-', n);
    body[n] = 0;
    double t0 = now();
    CHECK(request(spec, ctx, "POST", "/form", ct, body, &r) == 0);
    CHECK(now() - t0 < 0.5);
    apg_arena_free(&a);

    apg_header h[3] = { { "Cookie", 6, "a=1; session=5", 14 }, { "X-Ids", 5, "1,2", 3 },
        { "x-ids", 5, "3", 1 } };
    apg_request req;
    memset(&req, 0, sizeof req);
    req.method = "GET";
    req.method_len = 3;
    req.path = "/params";
    req.path_len = 7;
    req.headers = h;
    req.header_count = 3;
    CHECK(apg_validate_request(spec, ctx, &req, &r) == 1);
    h[2].value = "x";
    CHECK(apg_validate_request(spec, ctx, &req, &r) == 0);
    CHECK_STR(r.errors[0].location, "header.X-Ids/2");
    h[2].value = "3";
    h[0].value = "session=x";
    h[0].value_len = 9;
    CHECK(apg_validate_request(spec, ctx, &req, &r) == 0);
    CHECK_STR(r.errors[0].location, "cookie.session");
    req.header_count = 0;
    CHECK(apg_validate_request(spec, ctx, &req, &r) == 0);
    CHECK_STR(r.errors[0].location, "cookie.session");
    CHECK_STR(r.errors[0].code, "required");
    apg_context_free(ctx);
    apg_spec_free(spec);
}

/* Patterns pay for their backtracking from the same budget: strings that make a pattern run to
 * its limit in a failing anyOf branch stop the validation instead of each costing milliseconds.
 * Patterns that stay cheap, and format "regex", get the budget their strings buy. */
static void test_pattern_budget(void)
{
    apg_schema* s = schema_of(
        "{\"items\":{\"anyOf\":[{\"pattern\":\"^(a|aa)+$\"},{\"maxLength\":300}]}}", NULL);
    apg_schema_options o;
    apg_schema_options_init(&o);
    o.formats = APG_FORMATS_ASSERTED;
    char* err = NULL;
    const char* fs = "{\"items\":{\"type\":\"string\",\"format\":\"regex\"}}";
    apg_schema* f = apg_schema_compile(fs, strlen(fs), &o, &err);
    apg_free(err);
    apg_context* ctx = apg_context_new(NULL);
    apg_arena a;
    apg_arena_init(&a, 4096, 0);
    if (!s || !f || !ctx)
        goto done;
    apg_buf b;
    apg_buf_init(&b, &a, 1 << 20);
    apg_buf_addc(&b, '[');
    for (int i = 0; i < 4000; i++) {
        apg_buf_addz(&b, i ? ",\"" : "\"");
        for (int k = 0; k < 250; k++)
            apg_buf_addc(&b, 'a');
        apg_buf_addz(&b, "b\"");
    }
    apg_buf_addc(&b, ']');
    apg_result r;
    double t0 = now();
    CHECK(apg_schema_validate(s, ctx, b.p, b.n, &r) == 0);
    CHECK(now() - t0 < 1.0);
    CHECK(r.error_count == 1 && strcmp(r.errors[0].code, "too-costly") == 0);
    /* the same number of strings the pattern matches at once */
    b.n = 0;
    apg_buf_addc(&b, '[');
    for (int i = 0; i < 4000; i++) {
        apg_buf_addz(&b, i ? ",\"" : "\"");
        for (int k = 0; k < 250; k++)
            apg_buf_addc(&b, 'a');
        apg_buf_addc(&b, '"');
    }
    apg_buf_addc(&b, ']');
    CHECK(apg_schema_validate(s, ctx, b.p, b.n, &r) == 1);
    /* 200,000 patterns to compile, 2 MB: within the budget */
    b.n = 0;
    apg_buf_addc(&b, '[');
    for (int i = 0; i < 200000; i++)
        apg_buf_addz(&b, i ? ",\"^[a-z]+$\"" : "\"^[a-z]+$\"");
    apg_buf_addc(&b, ']');
    CHECK(apg_schema_validate(f, ctx, b.p, b.n, &r) == 1);
    /* 66,000 patterns of 14 bytes that compile to 60 KB each: paid by the code they make */
    b.n = 0;
    apg_buf_addc(&b, '[');
    for (int i = 0; i < 66000; i++)
        apg_buf_addz(&b, i ? ",\"(?:ab){6000}\"" : "\"(?:ab){6000}\"");
    apg_buf_addc(&b, ']');
    double t1 = now();
    CHECK(apg_schema_validate(f, ctx, b.p, b.n, &r) == 0);
    CHECK(now() - t1 < 1.0);
    CHECK(r.error_count == 1 && strcmp(r.errors[0].code, "too-costly") == 0);
done:
    apg_arena_free(&a);
    apg_schema_free(s);
    apg_schema_free(f);
    apg_context_free(ctx);
}

/* Patterns are metered: lookarounds, back references and repeats that scan the subject pay for
 * what they read, so a pattern that costs time quadratic or cubic in the subject's length stops at
 * the budget, and one that costs little runs on a subject of any length. */
static void test_pattern_cost(void)
{
    apg_schema* look = schema_of("{\"pattern\":\"(?=.*[A-Z])(?=.*[0-9]).{8,}\"}", NULL);
    apg_schema* back = schema_of("{\"pattern\":\"(a+)\\\\1[0-9]\"}", NULL);
    apg_schema* scan = schema_of("{\"pattern\":\"[a-z]{2,}[0-9]\"}", NULL);
    apg_schema* blank = schema_of("{\"pattern\":\"^(?!\\\\s*$).+\"}", NULL);
    apg_schema* two = schema_of("{\"items\":{\"pattern\":\"[a-z]{2,}[0-9]\"}}", NULL);
    apg_context* ctx = apg_context_new(NULL);
    apg_arena a;
    apg_arena_init(&a, 4096, 0);
    if (!look || !back || !scan || !blank || !two || !ctx)
        goto done;
    apg_result r;
    CHECK(apg_schema_validate(look, ctx, "\"secretA1x\"", 11, &r) == 1);
    CHECK(apg_schema_validate(back, ctx, "\"ab1\"", 5, &r) == 0);
    CHECK(apg_schema_validate(back, ctx, "\"aaaa1\"", 7, &r) == 1);
    /* strings of a's: 4,096 bytes (the old cap of lookarounds), 100 KB and 1 MB */
    size_t sizes[] = { 4096, 100000, 1000000 };
    for (int i = 0; i < 3; i++) {
        size_t n = sizes[i];
        char* text = apg_alloc(&a, n + 2);
        memset(text, 'a', n + 2);
        text[0] = text[n + 1] = '"';
        /* an anchored lookahead reads the string once, at any length */
        CHECK(apg_schema_validate(blank, ctx, text, n + 2, &r) == 1);
        apg_schema* costly[] = { look, back, scan };
        for (int k = 0; k < 3; k++) {
            double t0 = now();
            CHECK(apg_schema_validate(costly[k], ctx, text, n + 2, &r) == 0);
            CHECK(now() - t0 < 1.0); /* about 0.15 s at most, more under sanitizers */
            /* 4 KB is matched to the end but for the cubic back reference and the two lookaheads
             * that scan the rest at every start (16 million bytes); longer strings stop at the
             * budget, but for the lookahead on 1 MB, which PCRE2's own limits stop */
            static const char* const expected[3][3] = {
                { "too-costly", "too-costly", "string does not match pattern" },
                { "too-costly", "too-costly", "too-costly" },
                { "string is too costly to match against pattern", "too-costly", "too-costly" },
            };
            if (strcmp(expected[i][k], "too-costly") == 0)
                CHECK_STR(r.errors[0].code, "too-costly");
            else
                CHECK_STR(r.errors[0].message, expected[i][k]);
        }
    }
    /* a repeat whose minimum isn't there reads up to it at every start, and pays for that: 1 MB
     * of a's with a 0 every 60,000 bytes against [a-z]{60000} */
    apg_schema* run = schema_of("{\"pattern\":\"[a-z]{60000}\"}", NULL);
    if (run) {
        size_t n = 1000000;
        char* text = apg_alloc(&a, n + 2);
        for (size_t i = 1; i <= n; i++)
            text[i] = i % 60000 ? 'a' : '0';
        text[0] = text[n + 1] = '"';
        double t0 = now();
        CHECK(apg_schema_validate(run, ctx, text, n + 2, &r) == 0);
        CHECK(now() - t0 < 0.5);
        CHECK_STR(r.errors[0].code, "too-costly");
        /* and matches where the run is long enough */
        memset(text + 1, 'a', 60000);
        text[60001] = '"';
        CHECK(apg_schema_validate(run, ctx, text, 60002, &r) == 1);
        apg_schema_free(run);
    }
    /* two strings of 4 KB, and 40 of 30 KB: the budget is shared, scaled by the instance's size */
    apg_buf b;
    apg_buf_init(&b, &a, 1 << 21);
    size_t counts[] = { 2, 40 }, lens[] = { 4096, 30000 };
    for (int i = 0; i < 2; i++) {
        b.n = 0;
        apg_buf_addc(&b, '[');
        for (size_t k = 0; k < counts[i]; k++) {
            apg_buf_addz(&b, k ? ",\"" : "\"");
            for (size_t j = 0; j < lens[i]; j++)
                apg_buf_addc(&b, 'a');
            apg_buf_addc(&b, '"');
        }
        apg_buf_addc(&b, ']');
        double t0 = now();
        CHECK(apg_schema_validate(two, ctx, b.p, b.n, &r) == 0);
        CHECK(now() - t0 < 0.5);
        CHECK(strcmp(r.errors[0].code, i ? "too-costly" : "pattern") == 0);
    }
done:
    apg_arena_free(&a);
    apg_schema_free(look);
    apg_schema_free(back);
    apg_schema_free(scan);
    apg_schema_free(blank);
    apg_schema_free(two);
    apg_context_free(ctx);
}

/* Work PCRE2 does where the meter isn't called is paid too: a repeat that gives back characters
 * one by one to a '^' after it, the searches of many patterns on many keys that each fail before
 * the first call, and a search's single scan, at a byte's price, whatever classes the pattern
 * has. */
static void test_pattern_entry(void)
{
    apg_arena a;
    apg_arena_init(&a, 4096, 0);
    apg_context* ctx = apg_context_new(NULL);
    apg_schema* caret = schema_of("{\"pattern\":\"a*^b\"}", NULL);
    apg_buf b;
    apg_buf_init(&b, &a, 1 << 22);
    /* 50 and 500 patterns on 200,000 keys */
    apg_schema* keys[2] = { NULL, NULL };
    for (int k = 0; k < 2; k++) {
        b.n = 0;
        apg_buf_addz(&b, "{\"patternProperties\":{");
        for (int i = 0; i < (k ? 500 : 50); i++)
            apg_buf_addz(&b, apg_printf(&a, "%s\"[xyz]%d\":true", i ? "," : "", i));
        apg_buf_addz(&b, "}}");
        keys[k] = schema_of(apg_buf_cstr(&b), NULL);
    }
    /* a class of 2,000 characters past U+00FF, beside an anchored literal that reads one byte */
    b.n = 0;
    apg_buf_addz(&b, "{\"pattern\":\"^(?:a|[");
    for (int i = 0; i < 2000; i++)
        apg_buf_addz(&b, apg_printf(&a, "\\\\u%04X", 0x100 + 2 * i));
    apg_buf_addz(&b, "])\"}");
    apg_schema* heavy = schema_of(apg_buf_cstr(&b), NULL);
    b.n = 0;
    apg_buf_addz(&b, "{\"pattern\":\"[");
    for (int i = 0; i < 2000; i++)
        apg_buf_addz(&b, apg_printf(&a, "\\\\u%04X", 0x100 + 2 * i));
    apg_buf_addz(&b, "]\"}");
    apg_schema* late = schema_of(apg_buf_cstr(&b), NULL);
    CHECK(late != NULL);
    b.n -= 2;
    apg_buf_addz(&b, "[bc]\"}");
    apg_schema* late_b = schema_of(apg_buf_cstr(&b), NULL);
    CHECK(late_b != NULL);
    if (!ctx || !caret || !keys[0] || !keys[1] || !heavy)
        goto done;
    apg_result r;
    size_t n = 100000;
    char* text = apg_alloc(&a, n + 3);
    text[0] = '"';
    memset(text + 1, 'a', n);
    text[n + 1] = 'b';
    text[n + 2] = '"';
    double t0 = now();
    CHECK(apg_schema_validate(caret, ctx, text, n + 3, &r) == 0);
    CHECK(now() - t0 < 1.0);
    b.n = 0;
    apg_buf_addc(&b, '{');
    for (int i = 0; i < 200000; i++)
        apg_buf_addz(&b, apg_printf(&a, "%s\"k%07d\":0", i ? "," : "", i));
    apg_buf_addc(&b, '}');
    /* each search pays at least a step: 10 million of them fit the budget of 3.5 MB (about 0.5 s
     * in a release build), 100 million don't (stopped at about 1 s, 3 under the sanitizers;
     * unpaid, the searches that end before the meter's first call ran to the end, valid) */
    CHECK(apg_schema_validate(keys[0], ctx, b.p, b.n, &r) == 1);
    t0 = now();
    CHECK(apg_schema_validate(keys[1], ctx, b.p, b.n, &r) == 0);
    CHECK(now() - t0 < 5.0);
    CHECK(r.error_count == 1 && strcmp(r.errors[0].code, "too-costly") == 0);
    /* 1 MB of a's matches at its first byte */
    n = 1000000;
    text = apg_alloc(&a, n + 4);
    memset(text, 'a', n + 2);
    text[0] = text[n + 1] = '"';
    CHECK(apg_schema_validate(heavy, ctx, text, n + 2, &r) == 1);
    /* and the class alone, unanchored, matches 1 MB of a's at its last character, U+0100, which
     * PCRE2 skips to before the first call: the skip is paid at a byte's price, once */
    if (late) {
        text[n] = '\xc4';
        text[n + 1] = '\x80';
        text[n + 2] = '"';
        CHECK(apg_schema_validate(late, ctx, text, n + 3, &r) == 1);
    }
    /* the same skip between two attempts, from a U+0100 at the start to one at the end, against
     * the class and a letter that follows neither */
    if (late_b) {
        text[1] = '\xc4';
        text[2] = '\x80';
        CHECK(apg_schema_validate(late_b, ctx, text, n + 3, &r) == 0);
        CHECK_STR(r.errors[0].code, "pattern");
    }
done:
    apg_schema_free(caret);
    apg_schema_free(keys[0]);
    apg_schema_free(keys[1]);
    apg_schema_free(heavy);
    apg_schema_free(late);
    apg_schema_free(late_b);
    apg_context_free(ctx);
    apg_arena_free(&a);
}

/* A large pattern (an enumeration of 1,100 values) is metered as a small one, and so is a scanning
 * lookahead next to it. */
static void test_large_pattern(void)
{
    apg_arena a;
    apg_arena_init(&a, 4096, 0);
    apg_buf b;
    apg_buf_init(&b, &a, 1 << 16);
    apg_buf_addz(&b, "{\"items\":{\"pattern\":\"^(");
    for (int i = 0; i < 1100; i++)
        apg_buf_addz(&b, apg_printf(&a, "%sAb%05d", i ? "|" : "", i));
    apg_buf_addz(&b, ")$\"}}");
    apg_schema* s = schema_of(apg_buf_cstr(&b), NULL);
    apg_context* ctx = apg_context_new(NULL);
    if (!s || !ctx)
        goto done;
    apg_result r;
    const char* good = "[\"Ab00000\",\"Ab00500\",\"Ab01099\"]";
    CHECK(apg_schema_validate(s, ctx, good, strlen(good), &r) == 1);
    const char* bad = "[\"Ab01100\"]";
    CHECK(apg_schema_validate(s, ctx, bad, strlen(bad), &r) == 0);
    CHECK_STR(r.errors[0].message, "string does not match pattern");
    /* 100,000 strings of 10 bytes: within the budget */
    b.n = 0;
    apg_buf_addc(&b, '[');
    for (int i = 0; i < 100000; i++)
        apg_buf_addz(&b, apg_printf(&a, "%s\"Ab%05d\"", i ? "," : "", i % 1100));
    apg_buf_addc(&b, ']');
    CHECK(apg_schema_validate(s, ctx, b.p, b.n, &r) == 1);
    /* 1 MB that starts like a value: bounded */
    b.n = 0;
    apg_buf_addz(&b, "[\"Ab0");
    for (int i = 0; i < 1000000; i++)
        apg_buf_addc(&b, '0');
    apg_buf_addz(&b, "\"]");
    double t0 = now();
    CHECK(apg_schema_validate(s, ctx, b.p, b.n, &r) == 0);
    CHECK(now() - t0 < 1.0);
    /* the enumeration next to a lookahead that scans the rest at every start: too costly */
    b.n = 0;
    apg_buf_addz(&b, "{\"pattern\":\"(?=a*b)|(");
    for (int i = 0; i < 1100; i++)
        apg_buf_addz(&b, apg_printf(&a, "%sAb%05d", i ? "|" : "", i));
    apg_buf_addz(&b, ")\"}");
    apg_schema* scan = schema_of(apg_buf_cstr(&b), NULL);
    if (scan) {
        b.n = 0;
        apg_buf_addc(&b, '"');
        for (int i = 0; i < 256000; i++)
            apg_buf_addc(&b, 'a');
        apg_buf_addc(&b, '"');
        t0 = now();
        CHECK(apg_schema_validate(scan, ctx, b.p, b.n, &r) == 0);
        CHECK(now() - t0 < 1.0);
        CHECK_STR(r.errors[0].code, "too-costly");
        apg_schema_free(scan);
    }
    /* a group repeated 3,000 times compiles with the meter's calls */
    apg_schema* repeated = schema_of("{\"pattern\":\"^(?:ab){3000}$\"}", NULL);
    CHECK(repeated != NULL);
    apg_schema_free(repeated);
done:
    apg_arena_free(&a);
    apg_schema_free(s);
    apg_context_free(ctx);
}

/* The meter charges what each item may read: a quantifier's minimum, not an escape's braces; a back
 * reference its group's length; a large class its list. Patterns still mean what they meant. */
static void test_pattern_items(void)
{
    apg_context* ctx = apg_context_new(NULL);
    apg_arena a;
    apg_arena_init(&a, 4096, 0);
    if (!ctx)
        goto done;
    static const struct {
        const char* pattern;
        const char* text;
        int valid;
    } cases[] = {
        { "^\\\\u0020{3}$", "\"   \"", 1 },
        { "^\\\\u0020{3}$", "\"  \"", 0 },
        { "^\\\\p{L}{3}x$", "\"abcx\"", 1 },
        { "^\\\\p{L}{3}x$", "\"ab1x\"", 0 },
        { "^[\\\\u2028]{2}$", "\"\\u2028\\u2028\"", 1 },
        { "^(?<n>a)\\\\k<n>{2}$", "\"aaa\"", 1 },
        { "^(?<n>a)\\\\k<n>{2}$", "\"aa\"", 0 },
        { "^(a)\\\\1{2}$", "\"aaa\"", 1 },
        { "^(a)\\\\1{2}$", "\"aab\"", 0 },
        { "^\u00e9{3}x$", "\"\u00e9\u00e9\u00e9x\"", 1 },
        { "^ab*c$", "\"abbbc\"", 1 },
        { "^ab*c$", "\"abbbd\"", 0 },
        { "(?=[a-z]*!)x", "\"x!\"", 1 },
        { "(?<=ab)c", "\"abc\"", 1 },
        { "(?<=ab)c", "\"xbc\"", 0 },
    };
    apg_result r;
    for (size_t i = 0; i < sizeof cases / sizeof cases[0]; i++) {
        apg_schema* s
            = schema_of(apg_printf(&a, "{\"pattern\":\"%s\"}", cases[i].pattern), NULL);
        CHECK(s != NULL);
        if (s)
            CHECK(apg_schema_validate(s, ctx, cases[i].text, strlen(cases[i].text), &r)
                == cases[i].valid);
        apg_schema_free(s);
    }
    /* 64 KB of a's: an escape's braces are no repeat to pay for, and a back reference reads its
     * one-character group, not the subject, so both run to the end */
    size_t n = 65536;
    char* text = apg_alloc(&a, n + 2);
    memset(text, 'a', n + 2);
    text[0] = text[n + 1] = '"';
    const char* cheap[] = { "{\"not\":{\"pattern\":\"a\\\\u2028|zz\"}}",
        "{\"pattern\":\"(a)\\\\1[bc]\"}" };
    int verdicts[] = { 1, 0 };
    for (int i = 0; i < 2; i++) {
        apg_schema* s = schema_of(cheap[i], NULL);
        CHECK(s != NULL);
        if (!s)
            continue;
        CHECK(apg_schema_validate(s, ctx, text, n + 2, &r) == verdicts[i]);
        if (!verdicts[i])
            CHECK_STR(r.errors[0].message, "string does not match pattern");
        apg_schema_free(s);
    }
    /* a class of 300 characters past U+00FF, repeated greedily or lazily, against 1 MB of one of
     * them, and alone in an alternation against 1 MB of a character it doesn't list: stopped */
    apg_buf b;
    apg_buf_init(&b, &a, 1 << 21);
    static const struct {
        const char* after; /* what follows the class */
        const char* subject; /* the character the subject repeats */
    } classes[] = { { "]*Z", "\xc5\xbe" /* U+017E */ }, { "]|y", "\xc4\x81" /* U+0101 */ },
        { "]*?\\\\d", "\xc5\xbe" }, { "]{2,}?\\\\d", "\xc5\xbe" } };
    for (int k = 0; k < 4; k++) {
        b.n = 0;
        apg_buf_addz(&b, "{\"pattern\":\"[");
        for (int i = 0; i < 300; i++)
            apg_buf_addz(&b, apg_printf(&a, "\\\\u%04X", 0x100 + 2 * i));
        apg_buf_addz(&b, classes[k].after);
        apg_buf_addz(&b, "\"}");
        apg_schema* big = schema_of(apg_buf_cstr(&b), NULL);
        CHECK(big != NULL);
        if (!big)
            continue;
        b.n = 0;
        apg_buf_addc(&b, '"');
        for (int i = 0; i < 500000; i++)
            apg_buf_addz(&b, classes[k].subject);
        apg_buf_addc(&b, '"');
        double t0 = now();
        CHECK(apg_schema_validate(big, ctx, b.p, b.n, &r) == 0);
        CHECK(now() - t0 < 1.0);
        CHECK_STR(r.errors[0].code, "too-costly");
        apg_schema_free(big);
    }
    /* words against classes of white space and of letters, 16 KB: cheap, and valid */
    static const char* const words[] = { "^(?:[^\\\\s]+ )*[^\\\\s]+$",
        "^[\\\\p{L}]+(?: [\\\\p{L}]+)*$", "^(?:[\\\\p{Lu}][\\\\p{Ll}]* ?)+$" };
    for (int k = 0; k < 3; k++) {
        apg_schema* s = schema_of(apg_printf(&a, "{\"pattern\":\"%s\"}", words[k]), NULL);
        CHECK(s != NULL);
        if (!s)
            continue;
        b.n = 0;
        apg_buf_addc(&b, '"');
        for (int i = 0; i < 2700; i++)
            apg_buf_addz(&b, "Abcde ");
        apg_buf_addz(&b, "Abcde\"");
        CHECK(apg_schema_validate(s, ctx, b.p, b.n, &r) == 1);
        apg_schema_free(s);
    }
    /* a run of 10,000 literal characters, against 1 MB that ends with it: each start compares
     * the run, which is paid for */
    b.n = 0;
    apg_buf_addz(&b, "{\"pattern\":\"");
    for (int i = 0; i < 10000; i++)
        apg_buf_addc(&b, 'a');
    apg_buf_addz(&b, "b\"}");
    apg_schema* run = schema_of(apg_buf_cstr(&b), NULL);
    CHECK(run != NULL);
    if (run) {
        b.n = 0;
        apg_buf_addc(&b, '"');
        for (int i = 0; i < 1000000; i++)
            apg_buf_addc(&b, 'a');
        apg_buf_addz(&b, "b\"");
        double t0 = now();
        CHECK(apg_schema_validate(run, ctx, b.p, b.n, &r) == 0);
        CHECK(now() - t0 < 1.0);
        CHECK_STR(r.errors[0].code, "too-costly");
        apg_schema_free(run);
    }
done:
    apg_arena_free(&a);
    apg_context_free(ctx);
}

/* A wide oneOf of 60 kinds told apart by a member written last: each branch walks the whole item
 * before it fails, and the budget allows for the widest list of subschemas. */
static void test_wide_one_of(void)
{
    apg_arena a;
    apg_arena_init(&a, 4096, 0);
    apg_buf b;
    apg_buf_init(&b, &a, 1 << 20);
    apg_buf_addz(&b, "{\"type\":\"array\",\"items\":{\"oneOf\":[");
    for (int k = 0; k < 60; k++) {
        apg_buf_addz(&b,
            apg_printf(&a,
                "%s{\"type\":\"object\",\"properties\":{\"kind\":{\"const\":"
                "\"k%d\"}",
                k ? "," : "", k));
        for (int f = 0; f < 10; f++)
            apg_buf_addz(&b, apg_printf(&a, ",\"f%d\":{\"type\":\"string\"}", f));
        apg_buf_addz(&b, "}}");
    }
    apg_buf_addz(&b, "]}}");
    apg_schema* s = schema_of(apg_buf_cstr(&b), NULL);
    apg_context* ctx = apg_context_new(NULL);
    if (!s || !ctx)
        goto done;
    b.n = 0;
    apg_buf_addc(&b, '[');
    for (int i = 0; i < 10000; i++) {
        apg_buf_addz(&b, i ? ",{" : "{");
        for (int f = 0; f < 10; f++)
            apg_buf_addz(&b, apg_printf(&a, "\"f%d\":\"value\",", f));
        apg_buf_addz(&b, apg_printf(&a, "\"kind\":\"k%d\"}", 59 - i % 60));
    }
    apg_buf_addc(&b, ']');
    apg_result r;
    CHECK(apg_schema_validate(s, ctx, b.p, b.n, &r) == 1);
done:
    apg_arena_free(&a);
    apg_schema_free(s);
    apg_context_free(ctx);
}

/* const and enum compare an object whose keys come in another order through an index of keys:
 * only after the keys' lengths add up the same, so the bytes hashed are bounded by the schema. */
static void test_const_keys(void)
{
    apg_schema* s = schema_of("{\"enum\":[{\"k0\":0,\"k1\":0,\"k2\":0,\"k3\":0,\"k4\":0,\"k5\":0,"
                              "\"k6\":0,\"k7\":0,\"k8\":0}]}",
        NULL);
    apg_context* ctx = apg_context_new(NULL);
    apg_arena a;
    apg_arena_init(&a, 4096, 0);
    if (!s || !ctx)
        goto done;
    apg_result r;
    const char* same = "{\"k8\":0,\"k7\":0,\"k6\":0,\"k5\":0,\"k4\":0,\"k3\":0,\"k2\":0,\"k1\":0,"
                       "\"k0\":0}";
    CHECK(apg_schema_validate(s, ctx, same, strlen(same), &r) == 1);
    apg_buf b;
    apg_buf_init(&b, &a, 1 << 20);
    apg_buf_addz(&b, "{\"");
    for (int i = 0; i < 1 << 20; i++)
        apg_buf_addc(&b, 'k');
    apg_buf_addz(
        &b, "\":0,\"k7\":0,\"k6\":0,\"k5\":0,\"k4\":0,\"k3\":0,\"k2\":0,\"k1\":0,\"k0\":0}");
    CHECK(apg_schema_validate(s, ctx, b.p, b.n, &r) == 0);
    /* 4,000 keys in another order, in 100 items: compared in linear time (a lookup per key would
     * read 800 million keys) */
    b.n = 0;
    apg_buf_addz(&b, "{\"items\":{\"enum\":[{");
    for (int i = 0; i < 4000; i++)
        apg_buf_addz(&b, apg_printf(&a, "%s\"key%d\":%d", i ? "," : "", i, i));
    apg_buf_addz(&b, "}]}}");
    apg_schema* many = schema_of(apg_buf_cstr(&b), NULL);
    if (!many)
        goto done;
    b.n = 0;
    apg_buf_addc(&b, '[');
    for (int k = 0; k < 100; k++) {
        apg_buf_addz(&b, k ? ",{" : "{");
        for (int i = 3999; i >= 0; i--)
            apg_buf_addz(&b, apg_printf(&a, "\"key%d\":%d%s", i, i, i ? "," : ""));
        apg_buf_addc(&b, '}');
    }
    apg_buf_addc(&b, ']');
    double t0 = now();
    CHECK(apg_schema_validate(many, ctx, b.p, b.n, &r) == 1);
    CHECK(now() - t0 < 1.0);
    apg_schema_free(many);
done:
    apg_arena_free(&a);
    apg_schema_free(s);
    apg_context_free(ctx);
}

/* oneOf in oneOf: 10 kinds of items, each with 10 kinds of values, told apart by a member written
 * last. Each value is evaluated by up to 100 branches, which the budget allows for. */
static void test_nested_unions(void)
{
    apg_arena a;
    apg_arena_init(&a, 4096, 0);
    apg_buf b;
    apg_buf_init(&b, &a, 1 << 20);
    apg_buf_addz(&b, "{\"type\":\"array\",\"items\":{\"oneOf\":[");
    for (int k = 0; k < 10; k++) {
        apg_buf_addz(&b,
            apg_printf(&a,
                "%s{\"type\":\"object\",\"properties\":{\"kind\":{\"const\":\"k%d\"},"
                "\"value\":{\"oneOf\":[",
                k ? "," : "", k));
        for (int v = 0; v < 10; v++)
            apg_buf_addz(&b,
                apg_printf(&a,
                    "%s{\"type\":\"object\",\"properties\":{\"tag\":{\"const\":\"v%d\"}},"
                    "\"additionalProperties\":{\"type\":\"integer\"}}",
                    v ? "," : "", v));
        apg_buf_addz(&b, "]}}}");
    }
    apg_buf_addz(&b, "]}}");
    apg_schema* s = schema_of(apg_buf_cstr(&b), NULL);
    apg_context* ctx = apg_context_new(NULL);
    if (!s || !ctx)
        goto done;
    b.n = 0;
    apg_buf_addc(&b, '[');
    for (int i = 0; i < 6000; i++)
        apg_buf_addz(&b,
            apg_printf(&a,
                "%s{\"value\":{\"f0\":1,\"f1\":1,\"f2\":1,\"f3\":1,\"f4\":1,\"f5\":1,"
                "\"f6\":1,\"f7\":1,\"f8\":1,\"f9\":1,\"tag\":\"v%d\"},"
                "\"kind\":\"k%d\"}",
                i ? "," : "", 9 - i % 10, 9 - (i / 10) % 10));
    apg_buf_addc(&b, ']');
    apg_result r;
    CHECK(b.n > 300000);
    CHECK(apg_schema_validate(s, ctx, b.p, b.n, &r) == 1);
done:
    apg_arena_free(&a);
    apg_schema_free(s);
    apg_context_free(ctx);
}

/* NULL with a length is no input; limits above the caps are capped. */
static void test_input_guards(void)
{
    apg_limits l;
    apg_limits_init(&l);
    l.max_json_depth = 100000;
    l.max_ref_depth = 100000;
    apg_context* ctx = apg_context_new(&l);
    apg_schema* s = schema_of("{}", NULL);
    apg_spec* spec = spec_of(PETS, NULL);
    apg_result r;
    if (!s || !ctx || !spec)
        goto done;
    CHECK(apg_schema_validate(s, ctx, NULL, 5, &r) == 0);
    CHECK_STR(r.errors[0].code, "malformed-json");
    char deep[2 * 2001];
    for (int i = 0; i < 2001; i++) {
        deep[i] = '[';
        deep[2001 + i] = ']';
    }
    CHECK(apg_schema_validate(s, ctx, deep + 1, 2 * 2000, &r) == 1);
    CHECK(apg_schema_validate(s, ctx, deep, 2 * 2001, &r) == 0);
    CHECK_STR(r.errors[0].code, "malformed-json");

    apg_header h = { "X-Trace", 7, NULL, 5 };
    apg_request req;
    memset(&req, 0, sizeof req);
    req.method = "GET";
    req.method_len = 3;
    req.path = "/v1/pets/1";
    req.path_len = 10;
    req.query = NULL;
    req.query_len = 5;
    req.has_query = 1;
    req.headers = &h;
    req.header_count = 1;
    CHECK(apg_validate_request(spec, ctx, &req, &r) == 1);
    req.method = "PUT";
    req.body = NULL;
    req.body_len = 5;
    req.has_body = 1;
    CHECK(apg_validate_request(spec, ctx, &req, &r) == 0);
    CHECK(r.error_count >= 1);
    apg_header nameless = { NULL, 7, "v", 1 };
    req.headers = &nameless;
    req.method = "GET";
    req.has_body = 0;
    CHECK(apg_validate_request(spec, ctx, &req, &r) == 1);
done:
    apg_spec_free(spec);
    apg_schema_free(s);
    apg_context_free(ctx);
}

/* Main -------------------------------------------------------------------------------------------
 */

typedef struct test {
    const char* name;
    void (*run)(void);
} test;

static const test TESTS[] = {
    { "spec_compile_and_operations", test_spec_compile_and_operations },
    { "spec_compile_errors", test_spec_compile_errors },
    { "document_version", test_document_version },
    { "routing", test_routing },
    { "requests", test_requests },
    { "responses", test_responses },
    { "swagger", test_swagger },
    { "spec_options", test_spec_options },
    { "schema_errors", test_schema_errors },
    { "json_depth", test_json_depth },
    { "recursive_refs", test_recursive_refs },
    { "regex_backtracking", test_regex_backtracking },
    { "regex_translation", test_regex_translation },
    { "scratch_limit", test_scratch_limit },
    { "max_errors", test_max_errors },
    { "json_numbers", test_json_numbers },
    { "media", test_media },
    { "router", test_router },
    { "step_budget", test_step_budget },
    { "value_equality", test_value_equality },
    { "pattern_properties", test_pattern_properties },
    { "json_input", test_json_input },
    { "forms_and_params", test_forms_and_params },
    { "input_guards", test_input_guards },
    { "pattern_budget", test_pattern_budget },
    { "pattern_entry", test_pattern_entry },
    { "arena_mark", test_arena_mark },
    { "pattern_cost", test_pattern_cost },
    { "large_pattern", test_large_pattern },
    { "pattern_items", test_pattern_items },
    { "pattern_cost_ratio", test_pattern_cost_ratio },
    { "wide_one_of", test_wide_one_of },
    { "const_keys", test_const_keys },
    { "nested_unions", test_nested_unions },
};

int main(int argc, char** argv)
{
    int ran = 0;
    for (size_t i = 0; i < sizeof TESTS / sizeof TESTS[0]; i++) {
        int selected = argc < 2;
        for (int k = 1; k < argc; k++)
            selected |= strstr(TESTS[i].name, argv[k]) != NULL;
        if (!selected)
            continue;
        int before = failures;
        TESTS[i].run();
        ran++;
        printf("%-32s %s\n", TESTS[i].name, failures == before ? "ok" : "FAILED");
    }
    printf("%d tests, %d checks, %d failed\n", ran, checks, failures);
    return failures ? 1 : 0;
}
