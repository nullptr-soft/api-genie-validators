/* Arenas, buffers, hash maps and the small helpers the rest of the library shares. */

#include "internal.h"

#include <math.h>
#include <sched.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

#if defined(__linux__)
#include <sys/random.h>
#endif
#if defined(__APPLE__) || defined(__FreeBSD__) || defined(__OpenBSD__)
#include <stdlib.h> /* arc4random_buf */
#endif

/* Arenas ---------------------------------------------------------------------------------- */

struct apg_block {
    apg_block* next;
    size_t size, used;
    max_align_t data[];
};

#define APG_ALIGN (sizeof(max_align_t))

void apg_arena_init(apg_arena* a, size_t first_size, size_t limit)
{
    a->head = NULL;
    a->spare = NULL;
    a->total = 0;
    a->limit = limit;
    a->first_size = first_size ? first_size : 4096;
    a->fail = NULL;
}

void apg_arena_free(apg_arena* a)
{
    apg_block* b = a->head;
    while (b) {
        apg_block* next = b->next;
        free(b);
        b = next;
    }
    free(a->spare);
    a->head = NULL;
    a->spare = NULL;
    a->total = 0;
}

void apg_arena_reset(apg_arena* a)
{
    apg_block* b = a->head;
    if (!b)
        return;
    /* keep the newest block, the one allocations go to now */
    apg_block* rest = b->next;
    b->next = NULL;
    b->used = 0;
    a->total = b->size;
    free(a->spare);
    a->spare = NULL;
    while (rest) {
        apg_block* next = rest->next;
        free(rest);
        rest = next;
    }
}

apg_arena_mark apg_arena_mark_of(const apg_arena* a)
{
    return (apg_arena_mark) { a->head, a->head ? a->head->used : 0 };
}

static void drop_block(apg_arena* a, apg_block* b)
{
    a->total -= b->size;
    free(b);
}

void apg_arena_release(apg_arena* a, apg_arena_mark m)
{
    /* keep the largest block added since the mark as the spare, so that a comparison repeated
     * many times doesn't allocate and free a block each time */
    while (a->head && a->head != m.head) {
        apg_block* b = a->head;
        a->head = b->next;
        if (!a->spare || a->spare->size < b->size) {
            if (a->spare)
                drop_block(a, a->spare);
            a->spare = b;
        } else {
            drop_block(a, b);
        }
    }
    if (a->head)
        a->head->used = m.used;
}

void apg_arena_fail(apg_arena* a)
{
    if (a->fail)
        longjmp(*a->fail, 1);
    abort(); /* an entry point that allocates without a jump target is a bug */
}

void* apg_alloc(apg_arena* a, size_t size)
{
    size_t rounded = (size + APG_ALIGN - 1) & ~(APG_ALIGN - 1);
    if (rounded < size)
        apg_arena_fail(a);
    apg_block* b = a->head;
    if (b && b->size - b->used >= rounded) {
        void* p = (char*)b->data + b->used;
        b->used += rounded;
        return p;
    }
    if (a->spare && a->spare->size >= rounded) {
        apg_block* nb = a->spare;
        a->spare = NULL;
        nb->used = rounded;
        nb->next = b;
        a->head = nb;
        return nb->data;
    }
    if (a->spare)
        drop_block(a, a->spare); /* too small: make room under the limit */
    a->spare = NULL;
    size_t want = b ? b->size * 2 : a->first_size;
    if (want < rounded)
        want = rounded;
    if (want > (size_t)1 << 26 && rounded < want / 4)
        want = rounded > ((size_t)1 << 26) ? rounded : (size_t)1 << 26; /* grow by 64 MiB at most */
    if (a->limit && (a->total + want > a->limit || a->total + want < a->total)) {
        if (a->limit - a->total < rounded || a->total > a->limit)
            apg_arena_fail(a);
        want = a->limit - a->total;
        if (want < rounded)
            apg_arena_fail(a);
    }
    if (want > SIZE_MAX - sizeof(apg_block))
        apg_arena_fail(a);
    apg_block* nb = malloc(sizeof(apg_block) + want);
    if (!nb)
        apg_arena_fail(a);
    nb->size = want;
    nb->used = rounded;
    nb->next = b;
    a->head = nb;
    a->total += want;
    return nb->data;
}

void* apg_calloc(apg_arena* a, size_t n, size_t size)
{
    if (size && n > SIZE_MAX / size)
        apg_arena_fail(a);
    size_t total = n * size;
    void* p = apg_alloc(a, total ? total : 1);
    memset(p, 0, total);
    return p;
}

char* apg_strndup(apg_arena* a, const char* s, size_t n)
{
    if (n == SIZE_MAX)
        apg_arena_fail(a);
    char* p = apg_alloc(a, n + 1);
    if (n)
        memcpy(p, s, n);
    p[n] = 0;
    return p;
}

char* apg_strdup(apg_arena* a, const char* s) { return apg_strndup(a, s, strlen(s)); }

/* Strings --------------------------------------------------------------------------------- */

size_t apg_find_char(apg_str s, char c, size_t from)
{
    if (from >= s.n)
        return SIZE_MAX;
    const char* at = memchr(s.p + from, c, s.n - from);
    return at ? (size_t)(at - s.p) : SIZE_MAX;
}

size_t apg_find(apg_str s, apg_str needle, size_t from)
{
    if (needle.n == 0)
        return from <= s.n ? from : SIZE_MAX;
    if (from >= s.n || s.n - from < needle.n)
        return SIZE_MAX;
    /* memmem is linear in glibc, musl and the BSDs (two-way), where a naive scan costs the body
     * times the needle on an attacker's multipart boundary */
    const char* at = memmem(s.p + from, s.n - from, needle.p, needle.n);
    return at ? (size_t)(at - s.p) : SIZE_MAX;
}

apg_str apg_trim_ws(apg_str s)
{
    while (s.n && (s.p[0] == ' ' || s.p[0] == '\t')) {
        s.p++;
        s.n--;
    }
    while (s.n && (s.p[s.n - 1] == ' ' || s.p[s.n - 1] == '\t'))
        s.n--;
    return s;
}

char apg_lower_char(char c) { return (c >= 'A' && c <= 'Z') ? (char)(c + 32) : c; }

bool apg_str_ieq(apg_str a, apg_str b)
{
    if (a.n != b.n)
        return false;
    for (size_t i = 0; i < a.n; i++)
        if (apg_lower_char(a.p[i]) != apg_lower_char(b.p[i]))
            return false;
    return true;
}

void apg_buf_init(apg_buf* b, apg_arena* a, size_t cap)
{
    b->arena = a;
    b->n = 0;
    b->cap = cap ? cap : 64;
    b->p = apg_alloc(a, b->cap);
}

static void buf_reserve(apg_buf* b, size_t extra)
{
    if (b->cap - b->n > extra)
        return;
    size_t want = b->cap * 2;
    if (want < b->n + extra + 1)
        want = b->n + extra + 1;
    if (want < b->cap || b->n + extra + 1 < b->n)
        apg_arena_fail(b->arena);
    char* p = apg_alloc(b->arena, want);
    memcpy(p, b->p, b->n);
    b->p = p;
    b->cap = want;
}

void apg_buf_add(apg_buf* b, const char* s, size_t n)
{
    if (!n)
        return;
    buf_reserve(b, n);
    memcpy(b->p + b->n, s, n);
    b->n += n;
}

void apg_buf_addc(apg_buf* b, char c)
{
    buf_reserve(b, 1);
    b->p[b->n++] = c;
}

static void buf_vprintf(apg_buf* b, const char* fmt, va_list ap) APG_PRINTF(2, 0);

static void buf_vprintf(apg_buf* b, const char* fmt, va_list ap)
{
    va_list copy;
    va_copy(copy, ap);
    char small[256];
    int n = vsnprintf(small, sizeof small, fmt, copy);
    va_end(copy);
    if (n < 0)
        return;
    if ((size_t)n < sizeof small) {
        apg_buf_add(b, small, (size_t)n);
        return;
    }
    buf_reserve(b, (size_t)n + 1);
    vsnprintf(b->p + b->n, (size_t)n + 1, fmt, ap);
    b->n += (size_t)n;
}

void apg_buf_printf(apg_buf* b, const char* fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    buf_vprintf(b, fmt, ap);
    va_end(ap);
}

const char* apg_buf_cstr(apg_buf* b)
{
    buf_reserve(b, 1);
    b->p[b->n] = 0;
    return b->p;
}

char* apg_printf(apg_arena* a, const char* fmt, ...)
{
    apg_buf b;
    apg_buf_init(&b, a, 128);
    va_list ap;
    va_start(ap, fmt);
    buf_vprintf(&b, fmt, ap);
    va_end(ap);
    return (char*)apg_buf_cstr(&b);
}

void apg_vec_push(apg_vec* v, apg_arena* a, void* item)
{
    if (v->n == v->cap) {
        size_t cap = v->cap ? v->cap * 2 : 8;
        if (cap > SIZE_MAX / sizeof(void*))
            apg_arena_fail(a);
        void** items = apg_alloc(a, cap * sizeof(void*));
        if (v->n)
            memcpy(items, v->items, v->n * sizeof(void*));
        v->items = items;
        v->cap = cap;
    }
    v->items[v->n++] = item;
}

/* Hashing --------------------------------------------------------------------------------- */

static uint64_t sip_k0, sip_k1;
/* 0: no key yet, 1: a thread is making it, 2: ready. The first thread to move it from 0 to 1
 * writes the key and publishes it with a release store; the others wait for 2, so every map in
 * the process hashes with the same key. */
static atomic_int sip_state;

static void sip_make_key(void)
{
    uint64_t k[2] = { 0, 0 };
    bool got = false;
#if defined(__linux__)
    got = getrandom(k, sizeof k, GRND_NONBLOCK) == (ssize_t)sizeof k;
#elif defined(__APPLE__) || defined(__FreeBSD__) || defined(__OpenBSD__)
    arc4random_buf(k, sizeof k);
    got = true;
#endif
    if (!got) {
        k[0] = (uint64_t)(uintptr_t)&sip_k0 ^ (uint64_t)time(NULL) * 0x9E3779B97F4A7C15ULL;
        k[1] = (uint64_t)clock() ^ 0xC2B2AE3D27D4EB4FULL ^ (uint64_t)(uintptr_t)&k;
    }
    sip_k0 = k[0];
    sip_k1 = k[1];
}

static void sip_init(void)
{
    int expected = 0;
    if (atomic_compare_exchange_strong_explicit(
            &sip_state, &expected, 1, memory_order_acq_rel, memory_order_acquire)) {
        sip_make_key();
        atomic_store_explicit(&sip_state, 2, memory_order_release);
        return;
    }
    while (atomic_load_explicit(&sip_state, memory_order_acquire) != 2)
        sched_yield();
}

#define ROTL(x, b) (uint64_t)(((x) << (b)) | ((x) >> (64 - (b))))
#define SIPROUND                                                                                   \
    do {                                                                                           \
        v0 += v1;                                                                                  \
        v1 = ROTL(v1, 13);                                                                         \
        v1 ^= v0;                                                                                  \
        v0 = ROTL(v0, 32);                                                                         \
        v2 += v3;                                                                                  \
        v3 = ROTL(v3, 16);                                                                         \
        v3 ^= v2;                                                                                  \
        v0 += v3;                                                                                  \
        v3 = ROTL(v3, 21);                                                                         \
        v3 ^= v0;                                                                                  \
        v2 += v1;                                                                                  \
        v1 = ROTL(v1, 17);                                                                         \
        v1 ^= v2;                                                                                  \
        v2 = ROTL(v2, 32);                                                                         \
    } while (0)

uint64_t apg_hash(const void* data, size_t n)
{
    if (atomic_load_explicit(&sip_state, memory_order_acquire) != 2)
        sip_init();
    const unsigned char* in = data;
    uint64_t v0 = 0x736f6d6570736575ULL ^ sip_k0;
    uint64_t v1 = 0x646f72616e646f6dULL ^ sip_k1;
    uint64_t v2 = 0x6c7967656e657261ULL ^ sip_k0;
    uint64_t v3 = 0x7465646279746573ULL ^ sip_k1;
    uint64_t b = ((uint64_t)n) << 56;
    size_t left = n & 7;
    const unsigned char* end = in + n - left;
    for (; in != end; in += 8) {
        uint64_t m;
        memcpy(&m, in, 8);
        v3 ^= m;
        SIPROUND;
        v0 ^= m;
    }
    switch (left) {
    case 7:
        b |= ((uint64_t)in[6]) << 48; /* fall through */
    case 6:
        b |= ((uint64_t)in[5]) << 40; /* fall through */
    case 5:
        b |= ((uint64_t)in[4]) << 32; /* fall through */
    case 4:
        b |= ((uint64_t)in[3]) << 24; /* fall through */
    case 3:
        b |= ((uint64_t)in[2]) << 16; /* fall through */
    case 2:
        b |= ((uint64_t)in[1]) << 8; /* fall through */
    case 1:
        b |= ((uint64_t)in[0]);
        break;
    default:
        break;
    }
    v3 ^= b;
    SIPROUND;
    v0 ^= b;
    v2 ^= 0xff;
    SIPROUND;
    SIPROUND;
    SIPROUND;
    return v0 ^ v1 ^ v2 ^ v3;
}

uint64_t apg_hash_ptr(const void* p)
{
    uint64_t x = (uint64_t)(uintptr_t)p;
    x ^= x >> 33;
    x *= 0xff51afd7ed558ccdULL;
    x ^= x >> 33;
    x *= 0xc4ceb9fe1a85ec53ULL;
    x ^= x >> 33;
    return x;
}

void apg_map_init(apg_map* m, bool by_pointer)
{
    m->slots = NULL;
    m->cap = 0;
    m->count = 0;
    m->by_pointer = by_pointer;
}

static uint64_t map_hash(const apg_map* m, const void* key, size_t key_len)
{
    return m->by_pointer ? apg_hash_ptr(key) : apg_hash(key, key_len);
}

static bool map_same(
    const apg_map* m, const apg_map_entry* e, const void* key, size_t key_len, uint64_t h)
{
    if (m->by_pointer)
        return e->key == key;
    return e->hash == h && e->key_len == key_len
        && (key_len == 0 || memcmp(e->key, key, key_len) == 0);
}

apg_map_entry* apg_map_find(const apg_map* m, const void* key, size_t key_len)
{
    if (!m->count)
        return NULL;
    uint64_t h = map_hash(m, key, key_len);
    size_t mask = m->cap - 1;
    for (size_t i = h & mask;; i = (i + 1) & mask) {
        apg_map_entry* e = &m->slots[i];
        if (!e->key)
            return NULL;
        if (map_same(m, e, key, key_len, h))
            return e;
    }
}

void* apg_map_get(const apg_map* m, const void* key, size_t key_len)
{
    apg_map_entry* e = apg_map_find(m, key, key_len);
    return e ? e->value : NULL;
}

static void map_grow(apg_map* m, apg_arena* a)
{
    size_t cap = m->cap ? m->cap * 2 : 8;
    if (cap > SIZE_MAX / sizeof(apg_map_entry))
        apg_arena_fail(a);
    apg_map_entry* slots = apg_calloc(a, cap, sizeof(apg_map_entry));
    size_t mask = cap - 1;
    for (size_t i = 0; i < m->cap; i++) {
        apg_map_entry* e = &m->slots[i];
        if (!e->key)
            continue;
        size_t j = e->hash & mask;
        while (slots[j].key)
            j = (j + 1) & mask;
        slots[j] = *e;
    }
    m->slots = slots;
    m->cap = cap;
}

apg_map_entry* apg_map_put(apg_map* m, apg_arena* a, const void* key, size_t key_len, void* value)
{
    if ((m->count + 1) * 4 > m->cap * 3)
        map_grow(m, a);
    uint64_t h = map_hash(m, key, key_len);
    size_t mask = m->cap - 1;
    for (size_t i = h & mask;; i = (i + 1) & mask) {
        apg_map_entry* e = &m->slots[i];
        if (!e->key) {
            e->key = key;
            e->key_len = key_len;
            e->hash = h;
            e->value = value;
            m->count++;
            return e;
        }
        if (map_same(m, e, key, key_len, h)) {
            e->value = value;
            return e;
        }
    }
}

/* Values ---------------------------------------------------------------------------------- */

const apg_value* apg_get_s(const apg_value* o, apg_str name)
{
    if (!apg_is_object(o))
        return NULL;
    for (uint32_t i = 0; i < o->len; i++) {
        const apg_value* k = apg_key_at(o, i);
        if (k->len == name.n && (name.n == 0 || memcmp(k->u.s, name.p, name.n) == 0))
            return apg_member_at(o, i);
    }
    return NULL;
}

const apg_value* apg_get(const apg_value* o, const char* name)
{
    return apg_get_s(o, apg_str_of(name));
}

apg_str apg_get_str(const apg_value* o, const char* name)
{
    const apg_value* v = apg_get(o, name);
    if (apg_is_string(v))
        return apg_vstr(v);
    return (apg_str) { NULL, 0 };
}

bool apg_get_true(const apg_value* o, const char* name)
{
    const apg_value* v = apg_get(o, name);
    return v && v->type == APG_TRUE;
}

/* Two objects with the same number of members, compared member by member: in place while their
 * keys come in the same order, then through an index of b's keys, so that the comparison stays
 * linear whatever order an attacker writes the members in (keys are unique, the parser keeps one
 * member per key). */
static bool objects_equal(apg_arena* scratch, const apg_value* a, const apg_value* b)
{
    uint32_t i = 0;
    for (; i < a->len; i++) {
        const apg_value* ka = apg_key_at(a, i);
        const apg_value* kb = apg_key_at(b, i);
        if (ka->len != kb->len || (ka->len && memcmp(ka->u.s, kb->u.s, ka->len) != 0))
            break;
        if (!apg_value_equal(scratch, apg_member_at(a, i), apg_member_at(b, i)))
            return false;
    }
    if (i == a->len)
        return true;
    /* distinct key sets unless the remaining keys' bytes add up the same; this also caps the
     * bytes hashed below at the other side's, which for const and enum is the schema's */
    uint64_t la = 0, lb = 0;
    for (uint32_t j = i; j < a->len; j++) {
        la += apg_key_at(a, j)->len;
        lb += apg_key_at(b, j)->len;
    }
    if (la != lb)
        return false;
    if (a->len - i <= 8) {
        for (; i < a->len; i++) {
            const apg_value* w = apg_get_s(b, apg_vstr(apg_key_at(a, i)));
            if (!w || !apg_value_equal(scratch, apg_member_at(a, i), w))
                return false;
        }
        return true;
    }
    /* the index is given back after the comparison, so that comparing many objects (an array
     * against enum) uses no more memory than comparing one */
    apg_arena_mark mark = apg_arena_mark_of(scratch);
    apg_map index;
    apg_map_init(&index, false);
    for (uint32_t j = i; j < b->len; j++) {
        const apg_value* k = apg_key_at(b, j);
        apg_map_put(&index, scratch, k->len ? k->u.s : "", k->len, (void*)apg_member_at(b, j));
    }
    bool equal = true;
    for (; i < a->len && equal; i++) {
        const apg_value* k = apg_key_at(a, i);
        apg_map_entry* e = apg_map_find(&index, k->len ? k->u.s : "", k->len);
        equal = e && apg_value_equal(scratch, apg_member_at(a, i), e->value);
    }
    apg_arena_release(scratch, mark);
    return equal;
}

bool apg_value_equal(apg_arena* scratch, const apg_value* a, const apg_value* b)
{
    if (a == b)
        return true;
    if (a->type != b->type)
        return false;
    switch (a->type) {
    case APG_NULL:
    case APG_TRUE:
    case APG_FALSE:
        return true;
    case APG_NUMBER:
        return a->u.n == b->u.n;
    case APG_STRING:
        return a->len == b->len && (a->len == 0 || memcmp(a->u.s, b->u.s, a->len) == 0);
    case APG_ARRAY:
        if (a->len != b->len)
            return false;
        for (uint32_t i = 0; i < a->len; i++)
            if (!apg_value_equal(scratch, &a->u.items[i], &b->u.items[i]))
                return false;
        return true;
    case APG_OBJECT:
        return a->len == b->len && objects_equal(scratch, a, b);
    default:
        return false;
    }
}

apg_value* apg_value_copy(apg_arena* a, const apg_value* v)
{
    apg_value* out = apg_alloc(a, sizeof(apg_value));
    *out = *v;
    if (v->type == APG_STRING) {
        out->u.s = apg_strndup(a, v->u.s, v->len);
    } else if (v->type == APG_ARRAY || v->type == APG_OBJECT) {
        size_t n = v->type == APG_OBJECT ? 2 * (size_t)v->len : v->len;
        apg_value* items = n ? apg_alloc(a, n * sizeof(apg_value)) : NULL;
        for (size_t i = 0; i < n; i++) {
            apg_value* c = apg_value_copy(a, &v->u.items[i]);
            items[i] = *c;
        }
        out->u.items = items;
    }
    return out;
}

const char* apg_type_name(const apg_value* v)
{
    switch (v->type) {
    case APG_NULL:
        return "null";
    case APG_TRUE:
    case APG_FALSE:
        return "boolean";
    case APG_NUMBER:
        return "number";
    case APG_STRING:
        return "string";
    case APG_ARRAY:
        return "array";
    case APG_OBJECT:
        return "object";
    default:
        return "unknown";
    }
}

bool apg_is_integer(double n) { return isfinite(n) && floor(n) == n; }

/* UTF-8 ----------------------------------------------------------------------------------- */

size_t apg_utf8_length(const char* s, size_t n)
{
    size_t count = 0;
    for (size_t i = 0; i < n; i++) {
        unsigned char b = (unsigned char)s[i];
        if (b < 0x80 || b >= 0xC0)
            count++;
    }
    return count;
}

int32_t apg_utf8_read(const char* s, size_t n, size_t* i)
{
    if (*i >= n)
        return -1;
    unsigned char b = (unsigned char)s[*i];
    int extra;
    int32_t cp;
    if (b < 0x80) {
        (*i)++;
        return b;
    } else if (b >= 0xC2 && b <= 0xDF) {
        extra = 1;
        cp = b - 0xC0;
    } else if (b >= 0xE0 && b <= 0xEF) {
        extra = 2;
        cp = b - 0xE0;
    } else if (b >= 0xF0 && b <= 0xF4) {
        extra = 3;
        cp = b - 0xF0;
    } else {
        return -1;
    }
    if (*i + (size_t)extra >= n)
        return -1;
    for (int k = 1; k <= extra; k++) {
        unsigned char c = (unsigned char)s[*i + (size_t)k];
        if (c < 0x80 || c > 0xBF)
            return -1;
        cp = cp * 0x40 + (c - 0x80);
    }
    *i += (size_t)extra + 1;
    return cp;
}

void apg_utf8_write(apg_buf* b, uint32_t cp)
{
    char out[4];
    size_t n;
    if (cp < 0x80) {
        out[0] = (char)cp;
        n = 1;
    } else if (cp < 0x800) {
        out[0] = (char)(0xC0 | (cp >> 6));
        out[1] = (char)(0x80 | (cp & 0x3F));
        n = 2;
    } else if (cp < 0x10000) {
        out[0] = (char)(0xE0 | (cp >> 12));
        out[1] = (char)(0x80 | ((cp >> 6) & 0x3F));
        out[2] = (char)(0x80 | (cp & 0x3F));
        n = 3;
    } else {
        out[0] = (char)(0xF0 | (cp >> 18));
        out[1] = (char)(0x80 | ((cp >> 12) & 0x3F));
        out[2] = (char)(0x80 | ((cp >> 6) & 0x3F));
        out[3] = (char)(0x80 | (cp & 0x3F));
        n = 4;
    }
    apg_buf_add(b, out, n);
}

/* Misc ------------------------------------------------------------------------------------ */

static int hex_digit(char c)
{
    if (c >= '0' && c <= '9')
        return c - '0';
    if (c >= 'a' && c <= 'f')
        return c - 'a' + 10;
    if (c >= 'A' && c <= 'F')
        return c - 'A' + 10;
    return -1;
}

apg_str apg_percent_decode(apg_arena* a, apg_str s, bool plus)
{
    bool any = memchr(s.p ? s.p : "", '%', s.n) != NULL
        || (plus && memchr(s.p ? s.p : "", '+', s.n) != NULL);
    if (!any)
        return s;
    char* out = apg_alloc(a, s.n + 1);
    size_t o = 0;
    for (size_t i = 0; i < s.n; i++) {
        char c = s.p[i];
        if (c == '+' && plus) {
            out[o++] = ' ';
        } else if (c == '%' && i + 2 < s.n) {
            int h = hex_digit(s.p[i + 1]), l = hex_digit(s.p[i + 2]);
            if (h >= 0 && l >= 0) {
                out[o++] = (char)(h * 16 + l);
                i += 2;
            } else {
                out[o++] = '%';
            }
        } else {
            out[o++] = c;
        }
    }
    out[o] = 0;
    return (apg_str) { out, o };
}

void apg_buf_add_text(apg_buf* b, apg_str s)
{
    size_t start = 0;
    for (size_t i = 0; i < s.n; i++) {
        if (s.p[i] == 0) {
            apg_buf_add(b, s.p + start, i - start);
            apg_buf_add(b, "\\0", 2);
            start = i + 1;
        }
    }
    apg_buf_add(b, s.p + start, s.n - start);
}

apg_str apg_quote(apg_arena* a, apg_str s)
{
    if (!s.n || !memchr(s.p, 0, s.n))
        return s;
    apg_buf b;
    apg_buf_init(&b, a, s.n + 8);
    apg_buf_add_text(&b, s);
    apg_buf_cstr(&b);
    return apg_buf_str(&b);
}

void apg_pointer_escape(apg_buf* b, apg_str token)
{
    for (size_t i = 0; i < token.n; i++) {
        char c = token.p[i];
        if (c == '~')
            apg_buf_add(b, "~0", 2);
        else if (c == '/')
            apg_buf_add(b, "~1", 2);
        else
            apg_buf_addc(b, c);
    }
}

/* Whether `token` (escaped) equals the key `k` once unescaped. */
static bool token_is(apg_str token, apg_str k)
{
    size_t j = 0;
    for (size_t i = 0; i < token.n; i++) {
        char c = token.p[i];
        if (c == '~' && i + 1 < token.n && (token.p[i + 1] == '0' || token.p[i + 1] == '1')) {
            c = token.p[i + 1] == '0' ? '~' : '/';
            i++;
        }
        if (j >= k.n || k.p[j] != c)
            return false;
        j++;
    }
    return j == k.n;
}

const apg_value* apg_pointer_get(const apg_value* root, apg_str pointer)
{
    if (pointer.n == 0)
        return root;
    if (pointer.p[0] != '/')
        return NULL;
    const apg_value* node = root;
    size_t pos = 1;
    for (;;) {
        size_t stop = apg_find_char(pointer, '/', pos);
        apg_str token = apg_sub(pointer, pos, stop == SIZE_MAX ? pointer.n : stop);
        const apg_value* next = NULL;
        if (apg_is_object(node)) {
            for (uint32_t i = 0; i < node->len; i++) {
                if (token_is(token, apg_vstr(apg_key_at(node, i)))) {
                    next = apg_member_at(node, i);
                    break;
                }
            }
        } else if (apg_is_array(node)) {
            if (token.n == 0 || token.n > 10 || (token.n > 1 && token.p[0] == '0'))
                return NULL;
            uint64_t idx = 0;
            for (size_t i = 0; i < token.n; i++) {
                if (token.p[i] < '0' || token.p[i] > '9')
                    return NULL;
                idx = idx * 10 + (uint64_t)(token.p[i] - '0');
            }
            if (idx < node->len)
                next = apg_item_at(node, (size_t)idx);
        }
        if (!next)
            return NULL;
        node = next;
        if (stop == SIZE_MAX)
            return node;
        pos = stop + 1;
    }
}
