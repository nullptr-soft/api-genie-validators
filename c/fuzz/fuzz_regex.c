/* libFuzzer target: translating ECMA-262 patterns to PCRE2 and matching them within the limits.
 * The input is a pattern, a NUL byte and a subject. */

#include <string.h>

#include "regex.h"

int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size);

static apg_regex_scratch scratch;
static int ready;

int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size)
{
    if (!ready) {
        apg_regex_limits l = { 100000, 1000, 2000, (size_t)64 << 10 };
        if (!apg_regex_scratch_init(&scratch, &l))
            return 0;
        ready = 1;
    }
    const char* text = (const char*)data;
    const char* nul = memchr(text, 0, size);
    size_t plen = nul ? (size_t)(nul - text) : size;
    const char* subject = nul ? nul + 1 : "";
    size_t slen = nul ? size - plen - 1 : 0;
    apg_arena a;
    apg_arena_init(&a, 4096, (size_t)16 << 20);
    jmp_buf fail;
    if (setjmp(fail)) {
        apg_arena_free(&a);
        return 0;
    }
    a.fail = &fail;
    apg_vec owned = { NULL, 0, 0 }; /* every pattern is freed below */
    const char* err = NULL;
    apg_regex* re = apg_regex_compile(&a, &owned, (apg_str) { text, plen }, &err);
    if (re) {
        /* the pattern's first byte picks the allowance, so that the meter's stop is reached too */
        uint64_t allow = plen && (text[0] & 1) ? (uint64_t)(unsigned char)text[0] * 64 : UINT64_MAX;
        uint64_t used = 0;
        int r = apg_regex_search(re, &scratch, subject, slen, allow, &used);
        /* stopped while within the allowance, but for a search refused up front because the
         * allowance can't pay for its entry (see apg_regex_search) */
        if (r == APG_REGEX_LIMIT && used <= allow && APG_REGEX_ENTRY + (uint64_t)slen / 16 <= allow)
            __builtin_trap();
        apg_regex_free(re);
    }
    apg_arena_free(&a);
    return 0;
}
