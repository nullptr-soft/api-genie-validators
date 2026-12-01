/* What the parts of the library share: arenas, growable buffers, hash maps, the JSON value
 * model and its parser, UTF-8 helpers. Nothing here is public. */

#ifndef APG_INTERNAL_H
#define APG_INTERNAL_H

#include <setjmp.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#if defined(__GNUC__) || defined(__clang__)
#define APG_NORETURN __attribute__((noreturn))
#define APG_PRINTF(f, a) __attribute__((format(printf, f, a)))
#define APG_UNLIKELY(x) __builtin_expect(!!(x), 0)
#else
#define APG_NORETURN
#define APG_PRINTF(f, a)
#define APG_UNLIKELY(x) (x)
#endif

/* Arenas ---------------------------------------------------------------------------------- */

/* Memory that is freed all at once. An allocation never returns NULL: when malloc fails or the
 * arena would grow past `limit` (0 for none), it jumps to `*fail`, which every entry point of the
 * library sets before it allocates. Everything an entry point allocates lives in an arena, or is
 * registered where the jump target frees it, so the jump leaks nothing. */
typedef struct apg_block apg_block;
typedef struct apg_arena {
    apg_block* head; /* the block allocations come from; older blocks follow */
    apg_block* spare; /* a block apg_arena_release gave back, for the next one needed */
    size_t total; /* bytes of every block, the spare one too */
    size_t limit; /* the most `total` may reach, 0 for no limit */
    size_t first_size; /* the size of the first block */
    jmp_buf* fail; /* where to jump when memory runs out */
} apg_arena;

void apg_arena_init(apg_arena* a, size_t first_size, size_t limit);
void apg_arena_free(apg_arena* a);
/* Frees what was allocated, keeping one block for what follows. */
void apg_arena_reset(apg_arena* a);
/* Where an arena is, to give back what is allocated after it: apg_arena_release frees the blocks
 * added since, but for the largest, which it keeps for the next block needed, and rewinds the one
 * that was the newest. Nothing allocated after the mark may be used
 * after the release. */
typedef struct apg_arena_mark {
    apg_block* head;
    size_t used;
} apg_arena_mark;
apg_arena_mark apg_arena_mark_of(const apg_arena* a);
void apg_arena_release(apg_arena* a, apg_arena_mark m);
void* apg_alloc(apg_arena* a, size_t size); /* aligned for any type, not zeroed */
void* apg_calloc(apg_arena* a, size_t n, size_t size); /* zeroed, n * size checked */
char* apg_strndup(apg_arena* a, const char* s, size_t n); /* NUL-terminated copy */
char* apg_strdup(apg_arena* a, const char* s);
APG_NORETURN void apg_arena_fail(apg_arena* a);

/* Strings --------------------------------------------------------------------------------- */

typedef struct apg_str {
    const char* p;
    size_t n;
} apg_str;

#define APG_LIT(s) ((apg_str) { (s), sizeof(s) - 1 })

static inline apg_str apg_str_of(const char* s) { return (apg_str) { s, s ? strlen(s) : 0 }; }
static inline bool apg_str_eq(apg_str a, apg_str b)
{
    return a.n == b.n && (a.n == 0 || memcmp(a.p, b.p, a.n) == 0);
}
static inline bool apg_str_eqz(apg_str a, const char* z) { return apg_str_eq(a, apg_str_of(z)); }
static inline bool apg_starts(apg_str a, const char* z)
{
    size_t n = strlen(z);
    return a.n >= n && memcmp(a.p, z, n) == 0;
}
static inline bool apg_ends(apg_str a, const char* z)
{
    size_t n = strlen(z);
    return a.n >= n && memcmp(a.p + a.n - n, z, n) == 0;
}
static inline apg_str apg_sub(apg_str s, size_t from, size_t to) /* [from, to) */
{
    if (to > s.n)
        to = s.n;
    if (from > to)
        from = to;
    return (apg_str) { s.p + from, to - from };
}
/* The first index of `c` at or after `from`, or SIZE_MAX. */
size_t apg_find_char(apg_str s, char c, size_t from);
/* The first index of `needle` at or after `from`, or SIZE_MAX. */
size_t apg_find(apg_str s, apg_str needle, size_t from);
apg_str apg_trim_ws(apg_str s); /* spaces and tabs at both ends */
char apg_lower_char(char c);
bool apg_str_ieq(apg_str a, apg_str b);

/* Growable byte buffers, in an arena: the old storage stays in the arena when they grow. */
typedef struct apg_buf {
    char* p;
    size_t n, cap;
    apg_arena* arena;
} apg_buf;

void apg_buf_init(apg_buf* b, apg_arena* a, size_t cap);
void apg_buf_add(apg_buf* b, const char* s, size_t n);
static inline void apg_buf_adds(apg_buf* b, apg_str s) { apg_buf_add(b, s.p, s.n); }
static inline void apg_buf_addz(apg_buf* b, const char* z) { apg_buf_add(b, z, strlen(z)); }
void apg_buf_addc(apg_buf* b, char c);
void apg_buf_printf(apg_buf* b, const char* fmt, ...) APG_PRINTF(2, 3);
/* The contents, NUL-terminated (the NUL isn't counted). */
const char* apg_buf_cstr(apg_buf* b);
static inline apg_str apg_buf_str(apg_buf* b) { return (apg_str) { b->p, b->n }; }
char* apg_printf(apg_arena* a, const char* fmt, ...) APG_PRINTF(2, 3);

/* Growable arrays of pointers, in an arena. */
typedef struct apg_vec {
    void** items;
    size_t n, cap;
} apg_vec;

void apg_vec_push(apg_vec* v, apg_arena* a, void* item);

/* Hashing --------------------------------------------------------------------------------- */

/* SipHash-1-3 with a per-process random key: the keys of request bodies are chosen by clients,
 * so tables keyed by them must not be floodable. */
uint64_t apg_hash(const void* data, size_t n);
uint64_t apg_hash_ptr(const void* p);

/* Open-addressing maps, in an arena. Keys are strings (compared by bytes, not copied) or
 * pointers. */
typedef struct apg_map_entry {
    const void* key; /* NULL for an empty slot */
    size_t key_len; /* for string keys */
    uint64_t hash;
    void* value;
} apg_map_entry;

typedef struct apg_map {
    apg_map_entry* slots;
    size_t cap, count;
    bool by_pointer;
} apg_map;

void apg_map_init(apg_map* m, bool by_pointer);
void* apg_map_get(const apg_map* m, const void* key, size_t key_len);
/* The slot of the key, NULL when absent */
apg_map_entry* apg_map_find(const apg_map* m, const void* key, size_t key_len);
/* Sets the value; returns the slot. */
apg_map_entry* apg_map_put(apg_map* m, apg_arena* a, const void* key, size_t key_len, void* value);
static inline void* apg_smap_get(const apg_map* m, apg_str k)
{
    return apg_map_get(m, k.p ? k.p : "", k.n);
}
static inline void* apg_pmap_get(const apg_map* m, const void* k) { return apg_map_get(m, k, 0); }
static inline void apg_smap_put(apg_map* m, apg_arena* a, apg_str k, void* v)
{
    apg_map_put(m, a, k.p ? k.p : "", k.n, v);
}
static inline void apg_pmap_put(apg_map* m, apg_arena* a, const void* k, void* v)
{
    apg_map_put(m, a, k, 0, v);
}

/* JSON values ----------------------------------------------------------------------------- */

typedef enum apg_type {
    APG_NULL,
    APG_FALSE,
    APG_TRUE,
    APG_NUMBER,
    APG_STRING,
    APG_ARRAY,
    APG_OBJECT,
} apg_type;

/* A JSON value: 16 bytes. An array's items, and an object's members as key, value, key, value,
 * are contiguous. An object holds each key once: a repeated key keeps the first one's place and
 * the last one's value, as lua-cjson decodes it. */
typedef struct apg_value {
    uint8_t type;
    uint32_t len; /* string bytes, array items, object members */
    union {
        double n;
        const char* s;
        struct apg_value* items; /* arrays: len; objects: 2 * len */
    } u;
} apg_value;

static inline bool apg_is_object(const apg_value* v) { return v && v->type == APG_OBJECT; }
static inline bool apg_is_array(const apg_value* v) { return v && v->type == APG_ARRAY; }
static inline bool apg_is_string(const apg_value* v) { return v && v->type == APG_STRING; }
static inline bool apg_is_number(const apg_value* v) { return v && v->type == APG_NUMBER; }
static inline bool apg_is_bool(const apg_value* v)
{
    return v && (v->type == APG_TRUE || v->type == APG_FALSE);
}
static inline apg_str apg_vstr(const apg_value* v) { return (apg_str) { v->u.s, v->len }; }
static inline const apg_value* apg_key_at(const apg_value* o, size_t i)
{
    return &o->u.items[2 * i];
}
static inline const apg_value* apg_member_at(const apg_value* o, size_t i)
{
    return &o->u.items[2 * i + 1];
}
static inline const apg_value* apg_item_at(const apg_value* a, size_t i) { return &a->u.items[i]; }

/* The member `name` of an object, or NULL (also for a value that isn't an object). */
const apg_value* apg_get(const apg_value* o, const char* name);
const apg_value* apg_get_s(const apg_value* o, apg_str name);
/* The member as a string, or a NULL string */
apg_str apg_get_str(const apg_value* o, const char* name);
bool apg_get_true(const apg_value* o, const char* name);
/* JSON equality (members in any order); `scratch` holds an index of keys for large objects whose
 * members come in different orders. */
bool apg_value_equal(apg_arena* scratch, const apg_value* a, const apg_value* b);
apg_value* apg_value_copy(apg_arena* a, const apg_value* v);
/* "null", "boolean", "object", "array", "number", "string" */
const char* apg_type_name(const apg_value* v);
bool apg_is_integer(double n);

typedef struct apg_json_options {
    int max_depth; /* nesting of arrays and objects, at most */
    bool copy_strings; /* copy every string into the arena; otherwise unescaped strings point into
                          the text, which must then outlive the values */
} apg_json_options;

/* Parses JSON text (RFC 8259, one value, surrounding white space allowed). Returns the value, or
 * NULL and a message in `err` (NUL-terminated, at most errn bytes). `stack` is a scratch vector
 * the parser keeps its open containers' members in; it may be reused between calls. */
typedef struct apg_json_stack {
    apg_value* items;
    size_t n, cap;
} apg_json_stack;

apg_value* apg_json_parse(apg_arena* a, apg_json_stack* stack, const char* text, size_t n,
    const apg_json_options* opt, char* err, size_t errn);
void apg_json_stack_free(apg_json_stack* stack);

/* An arena and a JSON stack that a call needs only while it runs, on the heap so that a call
 * that jumps back from a failed allocation can free them: locals changed after setjmp are
 * indeterminate after the jump. Hold it in a `apg_temp* volatile`. NULL when out of memory. */
typedef struct apg_temp {
    apg_arena arena;
    apg_json_stack stack;
} apg_temp;

apg_temp* apg_temp_new(size_t block);
void apg_temp_free(apg_temp* t);
/* Writes a value as JSON (for messages, signatures and tests). */
void apg_json_write(apg_buf* b, const apg_value* v);

/* UTF-8 ----------------------------------------------------------------------------------- */

/* The number of code points: every byte that doesn't continue a sequence (as the Lua library
 * counts). */
size_t apg_utf8_length(const char* s, size_t n);
/* Reads the UTF-8 character at s[*i]; returns its code point and moves *i, or -1. */
int32_t apg_utf8_read(const char* s, size_t n, size_t* i);
void apg_utf8_write(apg_buf* b, uint32_t cp);

/* Misc ------------------------------------------------------------------------------------ */

/* %XX decoding, and '+' as a space when `plus`. Malformed escapes stay as they are. Returns `s`
 * itself when there is nothing to decode. */
apg_str apg_percent_decode(apg_arena* a, apg_str s, bool plus);
/* Text from a message or request quoted in an error message: results are C strings, so a NUL
 * byte is written as the two characters "\0". apg_quote returns `s` itself when it has none. */
void apg_buf_add_text(apg_buf* b, apg_str s);
apg_str apg_quote(apg_arena* a, apg_str s);
/* RFC 6901 escaping of a reference token */
void apg_pointer_escape(apg_buf* b, apg_str token);
/* The value a JSON Pointer names (unescaped, "" for the root), or NULL */
const apg_value* apg_pointer_get(const apg_value* root, apg_str pointer);
bool apg_parse_double(const char* s, size_t n, double* out);

#endif
