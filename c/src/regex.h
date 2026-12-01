#ifndef APG_REGEX_H
#define APG_REGEX_H

#include "internal.h"

#define PCRE2_CODE_UNIT_WIDTH 8
#include <pcre2.h>

/* ECMA-262 patterns, as JSON Schema and OpenAPI specify them, translated token by token into
 * PCRE2 patterns for UTF mode without UCP (as the Lua library's regex.lua does) and matched with
 * PCRE2's limits on backtracking, recursion depth and heap, and a meter of the work a match does
 * that stops it at a given allowance. */

/* Translates; returns the PCRE2 pattern (NUL-terminated, in the arena) or NULL with a message. */
const char* apg_regex_translate(apg_arena* a, apg_str pattern, const char** err);

/* What an item of a pattern may read beyond what moving the position shows: a repeat's minimum
 * or a back reference. Only such items are listed, by their position (just after their callout)
 * in the translated pattern. */
typedef struct apg_regex_item {
    size_t at;
    uint32_t min; /* its quantifier's minimum */
    uint32_t group; /* a back reference's group, UINT32_MAX when it is not known; 0 for none */
} apg_regex_item;

/* A compiled pattern, with a callout before each item whose work the meter must see. */
typedef struct apg_regex {
    pcre2_code* code;
    const apg_regex_item* items; /* sorted by `at` */
    size_t item_count;
    uint32_t weight; /* the price of a byte read or a character tested: its costliest class's */
} apg_regex;

/* Translates and compiles; returns NULL and a message (in the arena) when the pattern can't be
 * used. The pattern is added to `owned` before PCRE2 compiles it, so that a failed allocation
 * later on can't leak its code: the owner releases each with apg_regex_free. */
apg_regex* apg_regex_compile(apg_arena* a, apg_vec* owned, apg_str pattern, const char** err);
/* Whether a pattern translates and compiles (format "regex"), compiling without the JIT: the size
 * of its compiled code (what compiling cost), or 0 when it doesn't. */
size_t apg_regex_valid(apg_arena* a, apg_str pattern);
void apg_regex_free(apg_regex* re);

/* The meter's units per step of a validation's budget: 8 items tried or 128 bytes read. */
#define APG_REGEX_UNITS 8
/* The units every search pays before it starts, for the call and its setup, a step (see
 * apg_regex_search). */
#define APG_REGEX_ENTRY APG_REGEX_UNITS

/* What a search has done so far. */
typedef struct apg_regex_meter {
    const apg_regex* re;
    uint64_t used, allow; /* units of work done, and how many are allowed */
    size_t last; /* the position at the last item */
    size_t start; /* where the attempt of the last call started */
    bool started; /* whether the meter was called yet */
} apg_regex_meter;

/* What a match needs, one per thread. */
typedef struct apg_regex_scratch {
    pcre2_match_data* data;
    pcre2_match_context* context;
    pcre2_jit_stack* jit_stack;
    apg_regex_meter meter;
} apg_regex_scratch;

typedef struct apg_regex_limits {
    uint32_t match_limit; /* PCRE2's match limit: steps of backtracking */
    uint32_t depth_limit; /* PCRE2's depth limit (interpreter only) */
    uint32_t heap_limit; /* KiB of heap the interpreter may use for backtracking */
    size_t jit_stack; /* bytes of the JIT stack */
} apg_regex_limits;

bool apg_regex_scratch_init(apg_regex_scratch* s, const apg_regex_limits* limits);
void apg_regex_scratch_free(apg_regex_scratch* s);

/* Searches the subject for a match, metering the work: each item of the pattern tried costs a
 * unit, and a unit per 16 bytes it reads (the position it moves). 1 when the subject contains a
 * match, 0 when not, APG_REGEX_LIMIT when the work went past `allow` units, -1 when the match
 * failed otherwise (PCRE2's limits, or a subject that isn't UTF-8). *used is the work done. */
#define APG_REGEX_LIMIT (-2)
int apg_regex_search(const apg_regex* re, apg_regex_scratch* s, const char* subject, size_t n,
    uint64_t allow, uint64_t* used);

#endif
