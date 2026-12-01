/* libFuzzer target: compiling a schema and validating a value with it, in every dialect and with
 * all_errors on and off. The input is the schema's JSON, a NUL byte and the value's JSON. */

#include <string.h>

#include "apigenie_openapi.h"

int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size);

static const char* const DIALECTS[] = { "draft4", "draft7", "2020-12", "oas30", "oas31" };

static apg_context* ctx;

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
    const char* text = (const char*)data + 1;
    size--;
    const char* nul = memchr(text, 0, size);
    size_t slen = nul ? (size_t)(nul - text) : size;
    const char* value = nul ? nul + 1 : "null";
    size_t vlen = nul ? size - slen - 1 : 4;
    apg_schema_options o;
    apg_schema_options_init(&o);
    o.dialect = DIALECTS[data[0] % 5];
    o.all_errors = (data[0] >> 3) & 1;
    o.usage = (data[0] >> 4) % 3;
    o.formats = (data[0] >> 6) % 3;
    char* err = NULL;
    apg_schema* s = apg_schema_compile(text, slen, &o, &err);
    apg_free(err);
    if (s) {
        apg_result r;
        apg_schema_validate(s, ctx, value, vlen, &r);
        for (size_t i = 0; i < r.error_count; i++) {
            if (!r.errors[i].location || !r.errors[i].code || !r.errors[i].message)
                __builtin_trap();
            (void)strlen(r.errors[i].message);
        }
        apg_schema_free(s);
    }
    return 0;
}
