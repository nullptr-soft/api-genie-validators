/* libFuzzer target: the JSON reader. Whatever the bytes, it returns a value or an error within
 * its depth limit, and a value it returns is written back as JSON it reads the same way. */

#include <stdlib.h>
#include <string.h>

#include "internal.h"

int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size);

int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size)
{
    apg_arena a;
    apg_arena_init(&a, 4096, (size_t)64 << 20);
    apg_json_stack stack = { NULL, 0, 0 };
    jmp_buf fail;
    if (setjmp(fail)) {
        apg_json_stack_free(&stack);
        apg_arena_free(&a);
        return 0;
    }
    a.fail = &fail;
    apg_json_options jo = { 64, false };
    char err[160];
    apg_value* v = apg_json_parse(&a, &stack, (const char*)data, size, &jo, err, sizeof err);
    if (v) {
        apg_buf b;
        apg_buf_init(&b, &a, 64);
        apg_json_write(&b, v);
        apg_value* again = apg_json_parse(&a, &stack, b.p, b.n, &jo, err, sizeof err);
        if (!again)
            abort();
        apg_buf b2;
        apg_buf_init(&b2, &a, 64);
        apg_json_write(&b2, again);
        if (b.n != b2.n || memcmp(b.p, b2.p, b.n) != 0)
            abort();
    }
    apg_json_stack_free(&stack);
    apg_arena_free(&a);
    return 0;
}
