#ifndef APG_CONTEXT_H
#define APG_CONTEXT_H

#include "apigenie_openapi.h"
#include "internal.h"
#include "regex.h"
#include "schema.h"

struct apg_context {
    apg_limits limits;
    apg_arena scratch;
    apg_json_stack json;
    apg_regex_scratch regex;
};

/* Starts a call with the context: resets the scratch arena, which jumps to `fail` when it runs
 * out. */
void apg_context_begin(apg_context* ctx, jmp_buf* fail);
void apg_context_end(apg_context* ctx);

/* The validation state of one value with this context. */
void apg_context_vstate(apg_context* ctx, apg_vstate* st, const apg_compiled* compiled, bool all);

/* Errors as results keep them: a growable list in the scratch arena. */
typedef struct apg_errlist {
    apg_error* items;
    size_t n, cap;
    apg_arena* arena;
} apg_errlist;

void apg_errlist_init(apg_errlist* l, apg_arena* a);
void apg_errlist_add(
    apg_errlist* l, const char* where, const char* location, const char* code, const char* message);

/* The result of a call that ran out of scratch memory, a request's or a response's. */
void apg_result_too_large(apg_result* r, bool response);

#endif
