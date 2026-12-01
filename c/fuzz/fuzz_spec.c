/* libFuzzer target: compiling an OpenAPI or Swagger document and validating a request and a
 * response against it. The input is the document's JSON, a NUL byte, then the method, the path
 * and the body separated by NUL bytes; the first byte picks the options. */

#include <string.h>

#include "apigenie_openapi.h"

int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size);

static apg_context* ctx;

static const char* next(const char** p, const char* end, size_t* len)
{
    const char* start = *p;
    const char* nul = memchr(start, 0, (size_t)(end - start));
    const char* stop = nul ? nul : end;
    *len = (size_t)(stop - start);
    *p = nul ? nul + 1 : end;
    return start;
}

int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size)
{
    if (!ctx) {
        apg_limits l;
        apg_limits_init(&l);
        l.scratch_bytes = (size_t)8 << 20;
        l.regex_match_limit = 100000;
        ctx = apg_context_new(&l);
        if (!ctx)
            return 0;
    }
    if (size < 1)
        return 0;
    const char* p = (const char*)data + 1;
    const char* end = (const char*)data + size;
    size_t doc_len;
    const char* doc = next(&p, end, &doc_len);
    apg_spec_options o;
    apg_spec_options_init(&o);
    o.all_errors = data[0] & 1;
    o.reject_unknown_query = (data[0] >> 1) & 1;
    o.strict_base_path = (data[0] >> 2) & 1;
    o.strict = (data[0] >> 3) & 1;
    o.formats = (data[0] >> 4) % 3;
    char* err = NULL;
    apg_spec* spec = apg_spec_compile(doc, doc_len, &o, &err);
    apg_free(err);
    if (!spec)
        return 0;
    for (size_t i = 0; i < apg_spec_operation_count(spec); i++) {
        apg_operation_info info;
        apg_spec_operation(spec, i, &info);
    }
    apg_request req;
    memset(&req, 0, sizeof req);
    req.method = next(&p, end, &req.method_len);
    req.path = next(&p, end, &req.path_len);
    req.body = p;
    req.body_len = (size_t)(end - p);
    req.has_body = req.body_len > 0;
    apg_header h = { "content-type", 12, "application/json", 16 };
    req.headers = &h;
    req.header_count = 1;
    apg_result r;
    apg_validate_request(spec, ctx, &req, &r);
    apg_response res = { 200, &h, 1, req.body, req.body_len };
    apg_validate_response(
        spec, ctx, r.operation, req.method, req.method_len, req.path, req.path_len, &res, &r);
    apg_spec_free(spec);
    return 0;
}
