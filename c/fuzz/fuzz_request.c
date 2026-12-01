/* libFuzzer target: validating requests and responses against a spec that uses every parameter
 * style, media types and bodies. The input is split at NUL bytes into the method, the path, the
 * query, a Content-Type, a header line ("name: value") and the body; the first byte picks the
 * options. */

#include <stdlib.h>
#include <string.h>

#include "apigenie_openapi.h"

int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size);

static const char SPEC[]
    = "{\"openapi\":\"3.1.0\",\"servers\":[{\"url\":\"/v1\"}],\"paths\":{"
      "\"/pets/"
      "{id}\":{\"parameters\":[{\"name\":\"id\",\"in\":\"path\",\"required\":true,\"schema\":{"
      "\"type\":\"integer\"}}],"
      "\"get\":{\"parameters\":["
      "{\"name\":\"tags\",\"in\":\"query\",\"style\":\"pipeDelimited\",\"schema\":{\"type\":"
      "\"array\",\"items\":{\"type\":\"integer\"}}},"
      "{\"name\":\"filter\",\"in\":\"query\",\"style\":\"deepObject\",\"schema\":{\"type\":"
      "\"object\",\"properties\":{\"a\":{\"type\":\"number\"}}}},"
      "{\"name\":\"q\",\"in\":\"query\",\"content\":{\"application/"
      "json\":{\"schema\":{\"type\":\"object\"}}}},"
      "{\"name\":\"X-Ids\",\"in\":\"header\",\"schema\":{\"type\":\"array\",\"items\":{\"type\":"
      "\"string\",\"pattern\":\"^(a|b)+$\"}}},"
      "{\"name\":\"s\",\"in\":\"cookie\",\"schema\":{\"type\":\"string\",\"format\":\"uuid\"}}],"
      "\"responses\":{\"200\":{\"description\":\"x\",\"headers\":{\"X-Rate\":{\"schema\":{\"type\":"
      "\"integer\"}}},"
      "\"content\":{\"application/json\":{\"schema\":{\"$ref\":\"#/components/schemas/Pet\"}}}},"
      "\"4XX\":{\"description\":\"x\"}}},"
      "\"post\":{\"requestBody\":{\"required\":true,\"content\":{"
      "\"application/json\":{\"schema\":{\"$ref\":\"#/components/schemas/Pet\"}},"
      "\"application/"
      "x-www-form-urlencoded\":{\"schema\":{\"type\":\"object\",\"properties\":{\"n\":{\"type\":"
      "\"integer\"},"
      "\"l\":{\"type\":\"array\",\"items\":{\"type\":\"boolean\"}}}}},"
      "\"multipart/"
      "form-data\":{\"schema\":{\"type\":\"object\",\"properties\":{\"meta\":{\"type\":\"object\"},"
      "\"file\":{\"type\":\"string\",\"contentMediaType\":\"image/png\"}}}},"
      "\"text/*\":{\"schema\":{\"type\":\"string\",\"maxLength\":10}}}},"
      "\"responses\":{\"default\":{\"description\":\"x\"}}}},"
      "\"/files/"
      "{name}.{ext}\":{\"get\":{\"parameters\":[{\"name\":\"name\",\"in\":\"path\",\"required\":"
      "true,"
      "\"style\":\"matrix\",\"explode\":true,\"schema\":{\"type\":\"object\"}},{\"name\":\"ext\","
      "\"in\":\"path\",\"required\":true,"
      "\"style\":\"label\",\"schema\":{\"type\":\"array\"}}],\"responses\":{\"200\":{"
      "\"description\":\"x\"}}}}},"
      "\"components\":{\"schemas\":{\"Pet\":{\"type\":\"object\",\"required\":[\"name\"],"
      "\"properties\":{"
      "\"name\":{\"type\":\"string\",\"minLength\":1},\"kids\":{\"type\":\"array\",\"items\":{\"$"
      "ref\":\"#/components/schemas/Pet\"}},"
      "\"born\":{\"type\":\"string\",\"format\":\"date-time\"}},\"unevaluatedProperties\":false}}}"
      "}";

static apg_spec* specs[2];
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
        for (int i = 0; i < 2; i++) {
            apg_spec_options o;
            apg_spec_options_init(&o);
            o.all_errors = i;
            o.reject_unknown_query = i;
            specs[i] = apg_spec_compile(SPEC, sizeof SPEC - 1, &o, NULL);
            if (!specs[i])
                abort();
        }
    }
    if (size < 1)
        return 0;
    const apg_spec* spec = specs[data[0] & 1];
    const char* p = (const char*)data + 1;
    const char* end = (const char*)data + size;
    apg_request req;
    memset(&req, 0, sizeof req);
    req.method = next(&p, end, &req.method_len);
    req.path = next(&p, end, &req.path_len);
    req.query = next(&p, end, &req.query_len);
    req.has_query = (data[0] >> 1) & 1;
    apg_header h[3];
    h[0].name = "Content-Type";
    h[0].name_len = 12;
    h[0].value = next(&p, end, &h[0].value_len);
    size_t line_len;
    const char* line = next(&p, end, &line_len);
    const char* colon = memchr(line, ':', line_len);
    h[1].name = line;
    h[1].name_len = colon ? (size_t)(colon - line) : line_len;
    h[1].value = colon ? colon + 1 : "";
    h[1].value_len = colon ? line_len - h[1].name_len - 1 : 0;
    h[2] = h[1];
    req.headers = h;
    req.header_count = 1 + ((data[0] >> 2) & 3) % 3;
    req.body = p;
    req.body_len = (size_t)(end - p);
    req.has_body = req.body_len > 0;
    apg_result r;
    apg_validate_request(spec, ctx, &req, &r);
    int op = r.operation;
    apg_response res = { 100 + data[0] % 500, h, req.header_count, req.body, req.body_len };
    apg_validate_response(spec, ctx, (data[0] >> 4) & 1 ? op : -1, req.method, req.method_len,
        req.path, req.path_len, &res, &r);
    return 0;
}
