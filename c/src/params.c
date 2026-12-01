/* Parameters, form bodies and typing text by schema (params.lua). */

#include <math.h>
#include <stdlib.h>

#include "apigenie_openapi.h"
#include "params.h"

#include "ids.h"

/* allOf, anyOf and oneOf are looked into this deep at most (a cycle of references) */
#define MAX_DEPTH 16

const apg_facts apg_facts_none
    = { APG_SHAPE_PRIMITIVE, 0, NULL, { NULL, 0, 0, false }, NULL, false };

/* Schema shapes ------------------------------------------------------------------------------ */

enum {
    T_ARRAY = 1,
    T_OBJECT = 2,
    T_INTEGER = 4,
    T_NUMBER = 8,
    T_BOOLEAN = 16,
    T_NULL = 32,
    T_ALL = 63
};

struct apg_facts_builder {
    apg_arena* out;
    apg_arena* temp;
    const apg_value* root;
    apg_map masks, items, additional, has_props, facts; /* by (schema, depth) */
    apg_ids* ids; /* the root's $ids and anchors, made on the first reference that names one */
};

/* what a memo holds for "nothing" */
static const apg_value NOTHING = { APG_NULL, 0, { 0 } };

apg_facts_builder* apg_facts_builder_new(apg_arena* out, apg_arena* temp, const apg_value* root)
{
    apg_facts_builder* b = apg_calloc(temp, 1, sizeof(apg_facts_builder));
    b->out = out;
    b->temp = temp;
    b->root = root;
    apg_map_init(&b->masks, false);
    apg_map_init(&b->items, false);
    apg_map_init(&b->additional, false);
    apg_map_init(&b->has_props, false);
    apg_map_init(&b->facts, false);
    return b;
}

typedef struct memo_key {
    const void* p;
    uint32_t depth;
} memo_key;

static apg_map_entry* memo_find(apg_map* m, const void* p, uint32_t depth)
{
    memo_key k;
    memset(&k, 0, sizeof k);
    k.p = p;
    k.depth = depth;
    return apg_map_find(m, &k, sizeof k);
}

static void memo_put(apg_facts_builder* b, apg_map* m, const void* p, uint32_t depth, void* v)
{
    memo_key* k = apg_calloc(b->temp, 1, sizeof(memo_key));
    k->p = p;
    k->depth = depth;
    apg_map_put(m, b->temp, k, sizeof *k, v);
}

/* The schema a `$ref` chain ends at, or NULL (a dangling or external reference). A reference that
 * isn't a fragment names a schema by its `$id` (OpenAPI 3.1). */
const apg_value* apg_facts_resolve(apg_facts_builder* b, const apg_value* schema)
{
    int hops = 0;
    while (apg_is_object(schema)) {
        const apg_value* ref = apg_get(schema, "$ref");
        if (!apg_is_string(ref))
            break;
        apg_str r = apg_vstr(ref);
        if (hops > 32)
            return NULL;
        if (r.n && r.p[0] == '#') {
            apg_str ptr = apg_percent_decode(b->temp, apg_sub(r, 1, r.n), false);
            schema = apg_pointer_get(b->root, ptr);
        } else {
            if (!b->ids) {
                b->ids = apg_calloc(b->temp, 1, sizeof(apg_ids));
                apg_ids_index(b->ids, b->temp, b->root, "");
            }
            schema = apg_ids_find(b->ids, b->temp, r);
        }
        hops++;
    }
    return schema;
}

static const char* const MEMBERS[] = { "allOf", "anyOf", "oneOf" };

static uint32_t type_bit(apg_str name)
{
    if (apg_str_eqz(name, "array"))
        return T_ARRAY;
    if (apg_str_eqz(name, "object"))
        return T_OBJECT;
    if (apg_str_eqz(name, "integer"))
        return T_INTEGER;
    if (apg_str_eqz(name, "number"))
        return T_NUMBER;
    if (apg_str_eqz(name, "boolean"))
        return T_BOOLEAN;
    if (apg_str_eqz(name, "null"))
        return T_NULL;
    return 0;
}

/* The types the schema says, each as Lua's has_type answers for it. */
static uint32_t mask_of(apg_facts_builder* b, const apg_value* schema, uint32_t depth)
{
    apg_map_entry* e = memo_find(&b->masks, schema, depth);
    if (e)
        return (uint32_t)(uintptr_t)e->value;
    uint32_t mask = 0;
    const apg_value* s = apg_facts_resolve(b, schema);
    if (s && s->type == APG_TRUE) {
        mask = T_ALL;
    } else if (apg_is_object(s) && depth <= MAX_DEPTH) {
        const apg_value* t = apg_get(s, "type");
        if (apg_is_string(t)) {
            mask = type_bit(apg_vstr(t));
        } else if (apg_is_array(t) && t->len > 0) {
            for (uint32_t i = 0; i < t->len; i++)
                if (apg_is_string(apg_item_at(t, i)))
                    mask |= type_bit(apg_vstr(apg_item_at(t, i)));
        } else {
            for (size_t k = 0; k < 3; k++) {
                const apg_value* list = apg_get(s, MEMBERS[k]);
                if (apg_is_array(list))
                    for (uint32_t i = 0; i < list->len; i++)
                        mask |= mask_of(b, apg_item_at(list, i), depth + 1);
            }
        }
    }
    memo_put(b, &b->masks, schema, depth, (void*)(uintptr_t)mask);
    return mask;
}

/* Lua's any_member takes the first answer that is truthy: not nil, not false. */
static bool truthy(const apg_value* v) { return v && v->type != APG_FALSE; }

typedef const apg_value* (*own_fn)(const apg_value* s, const void* arg);

/* The first of the schema's own answer (any value) and its members' truthy answers, as Lua's
 * item_schema, additional_properties and declared_property look. */
static const apg_value* lookup(apg_facts_builder* b, apg_map* memo, const apg_value* schema,
    uint32_t depth, own_fn own, const void* arg)
{
    apg_map_entry* e = memo_find(memo, schema, depth);
    if (e)
        return e->value == &NOTHING ? NULL : e->value;
    const apg_value* found = NULL;
    const apg_value* s = apg_facts_resolve(b, schema);
    if (apg_is_object(s) && depth <= MAX_DEPTH) {
        found = own(s, arg);
        for (size_t k = 0; k < 3 && !found; k++) {
            const apg_value* list = apg_get(s, MEMBERS[k]);
            if (!apg_is_array(list))
                continue;
            for (uint32_t i = 0; i < list->len; i++) {
                const apg_value* v = lookup(b, memo, apg_item_at(list, i), depth + 1, own, arg);
                if (truthy(v)) {
                    found = v;
                    break;
                }
            }
        }
    }
    memo_put(b, memo, schema, depth, found ? (void*)found : (void*)&NOTHING);
    return found;
}

static const apg_value* own_items(const apg_value* s, const void* arg)
{
    (void)arg;
    const apg_value* items = apg_get(s, "items");
    if (items && (items->type == APG_OBJECT || items->type == APG_TRUE || items->type == APG_FALSE))
        return items;
    if (apg_is_array(items) && items->len > 0)
        return apg_item_at(items, 0);
    return NULL;
}

static const apg_value* own_additional(const apg_value* s, const void* arg)
{
    (void)arg;
    return apg_get(s, "additionalProperties");
}

static const apg_value* own_property(const apg_value* s, const void* arg)
{
    const apg_value* props = apg_get(s, "properties");
    return apg_is_object(props) ? apg_get_s(props, *(const apg_str*)arg) : NULL;
}

static const apg_value* own_has_props(const apg_value* s, const void* arg)
{
    (void)arg;
    const apg_value* props = apg_get(s, "properties");
    static const apg_value yes = { APG_TRUE, 0, { 0 } };
    return apg_is_object(props) && props->len > 0 ? &yes : NULL;
}

/* Every property name the schema and its members declare, once each. */
static void collect_names(apg_facts_builder* b, apg_map* seen, apg_map* names, apg_vec* list,
    const apg_value* schema, uint32_t depth)
{
    apg_map_entry* e = apg_map_find(seen, schema, 0);
    if (e && (uint32_t)(uintptr_t)e->value <= depth)
        return;
    apg_pmap_put(seen, b->temp, schema, (void*)(uintptr_t)depth);
    const apg_value* s = apg_facts_resolve(b, schema);
    if (!apg_is_object(s) || depth > MAX_DEPTH)
        return;
    const apg_value* props = apg_get(s, "properties");
    if (apg_is_object(props)) {
        for (uint32_t i = 0; i < props->len; i++) {
            apg_str k = apg_vstr(apg_key_at(props, i));
            if (!apg_map_find(names, k.p ? k.p : "", k.n)) {
                apg_smap_put(names, b->temp, k, (void*)1);
                apg_str* copy = apg_alloc(b->temp, sizeof(apg_str));
                *copy = k;
                apg_vec_push(list, b->temp, copy);
            }
        }
    }
    for (size_t k = 0; k < 3; k++) {
        const apg_value* list_v = apg_get(s, MEMBERS[k]);
        if (apg_is_array(list_v))
            for (uint32_t i = 0; i < list_v->len; i++)
                collect_names(b, seen, names, list, apg_item_at(list_v, i), depth + 1);
    }
}

static apg_str keep(apg_arena* a, apg_str s)
{
    return (apg_str) { apg_strndup(a, s.p ? s.p : "", s.n), s.n };
}

static const apg_facts* facts_at(apg_facts_builder* b, const apg_value* schema, uint32_t level)
{
    if (!schema)
        return NULL;
    apg_map_entry* e = memo_find(&b->facts, schema, level);
    if (e)
        return e->value;
    apg_facts* f = apg_calloc(b->out, 1, sizeof(apg_facts));
    apg_map_init(&f->props, false);
    uint32_t mask = mask_of(b, schema, 0);
    const apg_value* item = lookup(b, &b->items, schema, 0, own_items, NULL);
    if (mask & T_ARRAY)
        f->shape = APG_SHAPE_ARRAY;
    else if (mask & T_OBJECT)
        f->shape = APG_SHAPE_OBJECT;
    else if (item)
        f->shape = APG_SHAPE_ARRAY;
    else if (lookup(b, &b->has_props, schema, 0, own_has_props, NULL))
        f->shape = APG_SHAPE_OBJECT;
    else
        f->shape = APG_SHAPE_PRIMITIVE;
    f->kinds = (uint8_t)(((mask & T_INTEGER) ? APG_KIND_INTEGER : 0)
        | ((mask & T_NUMBER) ? APG_KIND_NUMBER : 0) | ((mask & T_BOOLEAN) ? APG_KIND_BOOLEAN : 0)
        | ((mask & T_NULL) ? APG_KIND_NULL : 0));
    memo_put(b, &b->facts, schema, level, f);
    if (level >= 1)
        f->item = facts_at(b, item, level - 1);
    if (level >= 2) {
        apg_map seen, names;
        apg_map_init(&seen, true);
        apg_map_init(&names, false);
        apg_vec list = { NULL, 0, 0 };
        collect_names(b, &seen, &names, &list, schema, 0);
        for (size_t i = 0; i < list.n; i++) {
            apg_str name = *(apg_str*)list.items[i];
            apg_map memo;
            apg_map_init(&memo, false);
            const apg_value* p = lookup(b, &memo, schema, 0, own_property, &name);
            if (p)
                apg_smap_put(
                    &f->props, b->out, keep(b->out, name), (void*)facts_at(b, p, level - 1));
        }
        const apg_value* add = lookup(b, &b->additional, schema, 0, own_additional, NULL);
        if (add) {
            f->has_additional = true;
            f->additional = facts_at(b, add, level - 1);
        }
    }
    return f;
}

const apg_facts* apg_facts_of(apg_facts_builder* b, const apg_value* schema)
{
    return facts_at(b, schema, 2);
}

const apg_facts* apg_facts_property(const apg_facts* f, apg_str name)
{
    if (!f)
        return NULL;
    if (f->props.count) {
        apg_map_entry* e = apg_map_find(&f->props, name.p ? name.p : "", name.n);
        if (e)
            return e->value;
    }
    return f->has_additional ? f->additional : NULL;
}

static bool facts_present(const apg_facts* f, apg_str name)
{
    if (!f)
        return false;
    if (f->props.count && apg_map_find(&f->props, name.p ? name.p : "", name.n))
        return true;
    return f->has_additional;
}

static apg_shape shape_of(const apg_facts* f)
{
    return f ? (apg_shape)f->shape : APG_SHAPE_PRIMITIVE;
}

/* Typing ------------------------------------------------------------------------------------- */

static bool parse_number(apg_str s, double* out)
{
    char buf[64];
    char* heap = NULL;
    char* p = buf;
    if (s.n >= sizeof buf) {
        heap = malloc(s.n + 1);
        if (!heap)
            return false;
        p = heap;
    }
    memcpy(p, s.p, s.n);
    p[s.n] = 0;
    bool ok = apg_parse_double(p, s.n, out);
    free(heap);
    return ok;
}

/* An optional sign and digits. */
static bool to_int(apg_str t, double* out)
{
    size_t i = (t.n && (t.p[0] == '-' || t.p[0] == '+')) ? 1 : 0;
    if (i >= t.n)
        return false;
    for (size_t k = i; k < t.n; k++)
        if (t.p[k] < '0' || t.p[k] > '9')
            return false;
    double n;
    if (!parse_number(t, &n) || isnan(n) || fabs(n) >= 9223372036854775808.0)
        return false;
    *out = n;
    return true;
}

/* Digits with at most one '.', and an exponent. */
static bool to_double(apg_str t, double* out)
{
    size_t i = (t.n && (t.p[0] == '-' || t.p[0] == '+')) ? 1 : 0;
    size_t start = i, digits = 0, dots = 0;
    while (i < t.n && ((t.p[i] >= '0' && t.p[i] <= '9') || t.p[i] == '.')) {
        digits += t.p[i] != '.';
        dots += t.p[i] == '.';
        i++;
    }
    if (i == start || digits == 0 || dots > 1)
        return false;
    if (i < t.n) {
        if (t.p[i] != 'e' && t.p[i] != 'E')
            return false;
        i++;
        if (i < t.n && (t.p[i] == '-' || t.p[i] == '+'))
            i++;
        if (i >= t.n)
            return false;
        for (; i < t.n; i++)
            if (t.p[i] < '0' || t.p[i] > '9')
                return false;
    }
    apg_str num = (t.n && t.p[0] == '+') ? apg_sub(t, 1, t.n) : t;
    double n;
    if (!parse_number(num, &n) || isnan(n) || isinf(n))
        return false;
    *out = n;
    return true;
}

static apg_value* new_value(apg_arena* a, apg_type type)
{
    apg_value* v = apg_alloc(a, sizeof(apg_value));
    memset(v, 0, sizeof *v);
    v->type = (uint8_t)type;
    return v;
}

static const apg_value* string_value(apg_arena* a, apg_str s)
{
    if (s.n > UINT32_MAX)
        apg_arena_fail(a);
    apg_value* v = new_value(a, APG_STRING);
    v->len = (uint32_t)s.n;
    v->u.s = s.p ? s.p : "";
    return v;
}

const apg_value* apg_typed(apg_arena* a, const apg_facts* f, apg_str text)
{
    uint8_t k = f ? f->kinds : 0;
    if (!k)
        return string_value(a, text);
    double n;
    if ((k & (APG_KIND_INTEGER | APG_KIND_NUMBER)) && to_int(text, &n)) {
        apg_value* v = new_value(a, APG_NUMBER);
        v->u.n = n;
        return v;
    }
    if ((k & APG_KIND_NUMBER) && to_double(text, &n)) {
        apg_value* v = new_value(a, APG_NUMBER);
        v->u.n = n;
        return v;
    }
    if ((k & APG_KIND_BOOLEAN) && (apg_str_eqz(text, "true") || apg_str_eqz(text, "false")))
        return new_value(a, apg_str_eqz(text, "true") ? APG_TRUE : APG_FALSE);
    if ((k & APG_KIND_NULL) && (apg_str_eqz(text, "null") || text.n == 0))
        return new_value(a, APG_NULL);
    return string_value(a, text);
}

/* Building values ------------------------------------------------------------------------------ */

typedef struct list {
    apg_str* items;
    size_t n, cap;
} list;

static void list_add(apg_arena* a, list* l, apg_str s)
{
    if (l->n == l->cap) {
        size_t cap = l->cap ? l->cap * 2 : 8;
        apg_str* items = apg_alloc(a, cap * sizeof(apg_str));
        if (l->n)
            memcpy(items, l->items, l->n * sizeof(apg_str));
        l->items = items;
        l->cap = cap;
    }
    l->items[l->n++] = s;
}

static list split(apg_arena* a, apg_str text, char sep)
{
    list out = { NULL, 0, 0 };
    if (text.n == 0)
        return out;
    size_t pos = 0;
    for (;;) {
        size_t at = apg_find_char(text, sep, pos);
        if (at == SIZE_MAX) {
            list_add(a, &out, apg_sub(text, pos, text.n));
            return out;
        }
        list_add(a, &out, apg_sub(text, pos, at));
        pos = at + 1;
    }
}

/* Objects whose keys come from a request: a map finds a repeated key. */
typedef struct objb {
    apg_value* items; /* key, value, ... */
    size_t n, cap;
    apg_map index; /* key -> 1 + position */
    bool first_wins;
} objb;

static void objb_init(objb* o, bool first_wins)
{
    memset(o, 0, sizeof *o);
    apg_map_init(&o->index, false);
    o->first_wins = first_wins;
}

static bool objb_has(const objb* o, apg_str key)
{
    return apg_map_find(&o->index, key.p ? key.p : "", key.n) != NULL;
}

static void objb_set(apg_arena* a, objb* o, apg_str key, const apg_value* v)
{
    apg_map_entry* e = apg_map_find(&o->index, key.p ? key.p : "", key.n);
    if (e) {
        if (!o->first_wins)
            o->items[2 * ((size_t)(uintptr_t)e->value - 1) + 1] = *v;
        return;
    }
    if (o->n == o->cap) {
        size_t cap = o->cap ? o->cap * 2 : 8;
        apg_value* items = apg_alloc(a, 2 * cap * sizeof(apg_value));
        if (o->n)
            memcpy(items, o->items, 2 * o->n * sizeof(apg_value));
        o->items = items;
        o->cap = cap;
    }
    o->items[2 * o->n] = *string_value(a, key);
    o->items[2 * o->n + 1] = *v;
    o->n++;
    apg_smap_put(&o->index, a, key, (void*)(uintptr_t)o->n);
}

static const apg_value* objb_done(apg_arena* a, objb* o)
{
    apg_value* v = new_value(a, APG_OBJECT);
    v->len = (uint32_t)o->n;
    v->u.items = o->items;
    return v;
}

static const apg_value* array_of(apg_arena* a, const list* items, const apg_facts* item)
{
    apg_value* v = new_value(a, APG_ARRAY);
    v->len = (uint32_t)items->n;
    v->u.items = items->n ? apg_alloc(a, items->n * sizeof(apg_value)) : NULL;
    for (size_t i = 0; i < items->n; i++)
        v->u.items[i] = *apg_typed(a, item, items->items[i]);
    return v;
}

/* Items of a delimited value as an array, as name,value pairs (an object) or as one value. */
static const apg_value* from_items(
    apg_arena* a, const list* items, apg_shape shape, const apg_facts* f, const char** err)
{
    if (shape == APG_SHAPE_ARRAY)
        return array_of(a, items, f ? f->item : NULL);
    if (shape == APG_SHAPE_OBJECT) {
        if (items->n % 2 != 0)
            *err = "an object needs name,value pairs";
        objb o;
        objb_init(&o, false);
        for (size_t i = 0; i + 1 < items->n; i += 2)
            objb_set(a, &o, items->items[i],
                apg_typed(a, apg_facts_property(f, items->items[i]), items->items[i + 1]));
        return objb_done(a, &o);
    }
    return apg_typed(a, f, items->n ? items->items[0] : (apg_str) { "", 0 });
}

/* name=value pairs (exploded objects) as an object; a repeated name keeps its first value */
static const apg_value* from_pairs(
    apg_arena* a, const list* names, const list* values, const apg_facts* f)
{
    objb o;
    objb_init(&o, true);
    for (size_t i = 0; i < names->n; i++)
        if (!objb_has(&o, names->items[i]))
            objb_set(a, &o, names->items[i],
                apg_typed(a, apg_facts_property(f, names->items[i]), values->items[i]));
    return objb_done(a, &o);
}

static list decode_all(apg_arena* a, const list* parts, bool plus)
{
    list out = { NULL, 0, 0 };
    for (size_t i = 0; i < parts->n; i++)
        list_add(a, &out, apg_percent_decode(a, parts->items[i], plus));
    return out;
}

static void named_items(apg_arena* a, const list* items, bool plus, list* names, list* values)
{
    for (size_t i = 0; i < items->n; i++) {
        apg_str item = items->items[i];
        size_t eq = apg_find_char(item, '=', 0);
        if (eq != SIZE_MAX) {
            list_add(a, names, apg_percent_decode(a, apg_sub(item, 0, eq), plus));
            list_add(a, values, apg_percent_decode(a, apg_sub(item, eq + 1, item.n), plus));
        } else {
            list_add(a, names, apg_percent_decode(a, item, plus));
            list_add(a, values, (apg_str) { "", 0 });
        }
    }
}

/* simple and label styles, and the delimited query styles */
static const apg_value* delimited(apg_arena* a, apg_str raw, char sep, bool explode,
    apg_shape shape, const apg_facts* f, bool plus, const char** err)
{
    if (shape == APG_SHAPE_PRIMITIVE)
        return apg_typed(a, f, apg_percent_decode(a, raw, plus));
    list parts = split(a, raw, sep);
    if (shape == APG_SHAPE_OBJECT && explode) {
        list names = { NULL, 0, 0 }, values = { NULL, 0, 0 };
        named_items(a, &parts, plus, &names, &values);
        return from_pairs(a, &names, &values, f);
    }
    list decoded = decode_all(a, &parts, plus);
    return from_items(a, &decoded, shape, f, err);
}

static const apg_value* decode_path(
    apg_arena* a, const apg_param_rules* p, apg_str raw, const char** err)
{
    const apg_facts* f = p->facts;
    apg_shape shape = shape_of(f);
    if (p->style == APG_STYLE_LABEL) {
        if (raw.n == 0 || raw.p[0] != '.') {
            *err = "a label-style value starts with '.'";
            return NULL;
        }
        return delimited(
            a, apg_sub(raw, 1, raw.n), p->explode ? '.' : ',', p->explode, shape, f, false, err);
    }
    if (p->style == APG_STYLE_MATRIX) {
        if (raw.n == 0 || raw.p[0] != ';') {
            *err = "a matrix-style value starts with ';'";
            return NULL;
        }
        list items = split(a, apg_sub(raw, 1, raw.n), ';');
        list names = { NULL, 0, 0 }, values = { NULL, 0, 0 };
        named_items(a, &items, false, &names, &values);
        if (shape == APG_SHAPE_OBJECT && p->explode)
            return from_pairs(a, &names, &values, f);
        list out = { NULL, 0, 0 };
        for (size_t i = 0; i < names.n; i++) {
            if (!apg_str_eq(names.items[i], p->name)) {
                apg_str quoted = apg_quote(a, names.items[i]);
                *err = apg_printf(a, "a matrix-style value names '%.*s'", (int)quoted.n, quoted.p);
                return NULL;
            }
            if (shape == APG_SHAPE_PRIMITIVE || p->explode) {
                list_add(a, &out, values.items[i]);
            } else {
                list parts = split(a, values.items[i], ',');
                for (size_t k = 0; k < parts.n; k++)
                    list_add(a, &out, parts.items[k]);
            }
        }
        return from_items(a, &out, shape, f, err);
    }
    return delimited(a, raw, ',', p->explode, shape, f, false, err);
}

static void decode_query(apg_arena* a, const apg_param_rules* p, const apg_query* q, apg_read* out)
{
    const apg_facts* f = p->facts;
    apg_shape shape = shape_of(f);
    apg_str name = p->name;
    if (p->style == APG_STYLE_DEEP_OBJECT) {
        list names = { NULL, 0, 0 }, values = { NULL, 0, 0 };
        for (size_t i = 0; i < q->n; i++) {
            apg_str key = q->names[i];
            if (key.n > name.n + 2 && memcmp(key.p, name.p, name.n) == 0 && key.p[name.n] == '['
                && key.p[key.n - 1] == ']') {
                list_add(a, &names, apg_sub(key, name.n + 1, key.n - 1));
                list_add(a, &values, apg_percent_decode(a, q->values[i], true));
            }
        }
        if (names.n == 0)
            return;
        out->present = true;
        out->value = from_pairs(a, &names, &values, f);
        return;
    }
    if (p->style == APG_STYLE_FORM && shape == APG_SHAPE_OBJECT && p->explode) {
        /* the object's properties are parameters of their own */
        list names = { NULL, 0, 0 }, values = { NULL, 0, 0 };
        for (size_t i = 0; i < q->n; i++) {
            if (facts_present(f, q->names[i])) {
                list_add(a, &names, q->names[i]);
                list_add(a, &values, apg_percent_decode(a, q->values[i], true));
            }
        }
        if (names.n == 0)
            return;
        out->present = true;
        out->value = from_pairs(a, &names, &values, f);
        return;
    }
    size_t first = SIZE_MAX;
    for (size_t i = 0; i < q->n && first == SIZE_MAX; i++)
        if (apg_str_eq(q->names[i], name))
            first = i;
    if (first == SIZE_MAX)
        return;
    out->present = true;
    if (shape == APG_SHAPE_ARRAY && p->explode && p->style == APG_STYLE_FORM) {
        list values = { NULL, 0, 0 };
        for (size_t i = 0; i < q->n; i++)
            if (apg_str_eq(q->names[i], name))
                list_add(a, &values, apg_percent_decode(a, q->values[i], true));
        out->value = from_items(a, &values, shape, f, &out->error);
        return;
    }
    char sep = p->style == APG_STYLE_SPACE_DELIMITED ? ' '
        : p->style == APG_STYLE_PIPE_DELIMITED       ? '|'
                                                     : ',';
    apg_str decoded = apg_percent_decode(a, q->values[first], true);
    if (shape == APG_SHAPE_PRIMITIVE) {
        out->value = apg_typed(a, f, decoded);
        return;
    }
    /* decoded first: %20 and + are the space of spaceDelimited */
    list parts = split(a, decoded, sep);
    out->value = from_items(a, &parts, shape, f, &out->error);
}

/* Reading -------------------------------------------------------------------------------------- */

apg_style apg_style_of(apg_str s)
{
    static const char* const NAMES[]
        = { "simple", "form", "label", "matrix", "deepObject", "spaceDelimited", "pipeDelimited" };
    for (size_t i = 0; i < sizeof NAMES / sizeof NAMES[0]; i++)
        if (apg_str_eqz(s, NAMES[i]))
            return (apg_style)i;
    return APG_STYLE_OTHER;
}

void apg_param_rules_finish(apg_param_rules* p)
{
    p->plain = !p->content && shape_of(p->facts) == APG_SHAPE_PRIMITIVE
        && !(p->in == APG_IN_PATH && p->style != APG_STYLE_SIMPLE)
        && !(p->in == APG_IN_QUERY && p->style == APG_STYLE_DEEP_OBJECT);
}

void apg_query_scan(apg_arena* a, apg_str query, apg_query* out)
{
    size_t count = 1;
    for (size_t i = 0; i < query.n; i++)
        count += query.p[i] == '&';
    out->names = apg_alloc(a, count * sizeof(apg_str));
    out->values = apg_alloc(a, count * sizeof(apg_str));
    out->n = 0;
    size_t pos = 0;
    while (pos < query.n) {
        size_t amp = apg_find_char(query, '&', pos);
        if (amp == SIZE_MAX)
            amp = query.n;
        if (amp > pos) {
            apg_str item = apg_sub(query, pos, amp);
            size_t eq = apg_find_char(item, '=', 0);
            if (eq != SIZE_MAX) {
                out->names[out->n] = apg_percent_decode(a, apg_sub(item, 0, eq), true);
                out->values[out->n] = apg_sub(item, eq + 1, item.n);
            } else {
                out->names[out->n] = apg_percent_decode(a, item, true);
                out->values[out->n] = (apg_str) { "", 0 };
            }
            out->n++;
        }
        pos = amp + 1;
    }
}

static apg_str header_name(const apg_header* h)
{
    return (apg_str) { h->name ? h->name : "", h->name ? h->name_len : 0 };
}
static apg_str header_value(const apg_header* h)
{
    return (apg_str) { h->value ? h->value : "", h->value ? h->value_len : 0 };
}

bool apg_header_first(const apg_headers* hs, apg_str name, apg_str* out)
{
    const apg_header* items = hs->items;
    for (size_t i = 0; i < hs->n; i++) {
        if (apg_str_ieq(header_name(&items[i]), name)) {
            *out = header_value(&items[i]);
            return true;
        }
    }
    return false;
}

void apg_cookies_scan(apg_arena* a, const apg_headers* hs, apg_cookies* out)
{
    list names = { NULL, 0, 0 }, values = { NULL, 0, 0 };
    const apg_header* items = hs->items;
    for (size_t i = 0; i < hs->n; i++) {
        if (!apg_str_ieq(header_name(&items[i]), APG_LIT("cookie")))
            continue;
        list parts = split(a, header_value(&items[i]), ';');
        for (size_t k = 0; k < parts.n; k++) {
            apg_str t = apg_trim_ws(parts.items[k]);
            size_t eq = apg_find_char(t, '=', 0);
            if (eq != SIZE_MAX) {
                list_add(a, &names, apg_sub(t, 0, eq));
                list_add(a, &values, apg_sub(t, eq + 1, t.n));
            }
        }
    }
    out->names = names.items;
    out->values = values.items;
    out->n = names.n;
}

/* a parameter with `content` instead of `schema` */
static void decode_content(
    const apg_read_env* env, const apg_param_rules* p, apg_str text, apg_read* out)
{
    if (!p->content_json) {
        out->value = string_value(env->scratch, text);
        return;
    }
    apg_json_options jo = { env->max_json_depth, false };
    char err[160];
    const apg_value* v = apg_json_parse(
        env->scratch, env->json, text.p ? text.p : "", text.n, &jo, err, sizeof err);
    if (!v)
        out->error = "the value is not JSON";
    out->value = v;
}

static void read_plain(
    const apg_read_env* env, const apg_param_rules* p, apg_str text, apg_read* out)
{
    out->value = apg_typed(env->scratch, p->facts, apg_percent_decode(env->scratch, text, false));
}

void apg_read_path(
    const apg_read_env* env, const apg_param_rules* p, const apg_str* raw, apg_read* out)
{
    memset(out, 0, sizeof *out);
    if (!raw)
        return;
    out->present = true;
    apg_arena* a = env->scratch;
    if (p->plain) {
        read_plain(env, p, *raw, out);
    } else if (p->content) {
        decode_content(env, p, apg_percent_decode(a, *raw, false), out);
    } else {
        out->value = decode_path(a, p, *raw, &out->error);
    }
}

void apg_read_parameter(const apg_read_env* env, const apg_param_rules* p, const apg_query* q,
    const apg_cookies* cookies, const apg_headers* hs, apg_read* out)
{
    memset(out, 0, sizeof *out);
    apg_arena* a = env->scratch;
    if (p->in == APG_IN_QUERY) {
        if (p->plain || p->content) {
            for (size_t i = 0; i < q->n; i++) {
                if (apg_str_eq(q->names[i], p->name)) {
                    out->present = true;
                    apg_str text = apg_percent_decode(a, q->values[i], true);
                    if (p->plain)
                        out->value = apg_typed(a, p->facts, text);
                    else
                        decode_content(env, p, text, out);
                    return;
                }
            }
            return;
        }
        decode_query(a, p, q, out);
    } else if (p->in == APG_IN_HEADER) {
        const apg_header* items = hs->items;
        apg_buf joined;
        size_t count = 0;
        apg_str only = { "", 0 };
        for (size_t i = 0; i < hs->n; i++) {
            if (!apg_str_ieq(header_name(&items[i]), p->name))
                continue;
            apg_str v = apg_trim_ws(header_value(&items[i]));
            if (count == 0) {
                only = v;
            } else {
                if (count == 1) {
                    apg_buf_init(&joined, a, only.n + v.n + 16);
                    apg_buf_adds(&joined, only);
                }
                apg_buf_addc(&joined, ',');
                apg_buf_adds(&joined, v);
            }
            count++;
        }
        if (count == 0)
            return;
        out->present = true;
        apg_str text = count == 1 ? only : apg_buf_str(&joined);
        if (p->content)
            decode_content(env, p, text, out);
        else if (p->plain)
            read_plain(env, p, text, out);
        else
            out->value = delimited(
                a, text, ',', p->explode, shape_of(p->facts), p->facts, false, &out->error);
    } else if (p->in == APG_IN_COOKIE) {
        for (size_t i = 0; i < cookies->n; i++) {
            if (!apg_str_eq(cookies->names[i], p->name))
                continue;
            out->present = true;
            apg_str raw = cookies->values[i];
            if (p->content)
                decode_content(env, p, apg_percent_decode(a, raw, false), out);
            else if (p->plain)
                read_plain(env, p, raw, out);
            else
                out->value = delimited(
                    a, raw, ',', false, shape_of(p->facts), p->facts, false, &out->error);
            return;
        }
    }
}

/* Bodies -----------------------------------------------------------------------------------------
 */

const apg_value* apg_decode_form(apg_arena* a, apg_str body, const apg_facts* f)
{
    apg_query q;
    apg_query_scan(a, body, &q);
    objb o;
    objb_init(&o, true);
    for (size_t i = 0; i < q.n; i++) {
        apg_str name = q.names[i];
        if (objb_has(&o, name))
            continue;
        const apg_facts* prop = apg_facts_property(f, name);
        if (shape_of(prop) == APG_SHAPE_ARRAY) {
            list values = { NULL, 0, 0 };
            for (size_t k = i; k < q.n; k++) {
                if (!apg_str_eq(q.names[k], name))
                    continue;
                list parts = split(a, apg_percent_decode(a, q.values[k], true), ',');
                for (size_t j = 0; j < parts.n; j++)
                    list_add(a, &values, parts.items[j]);
            }
            objb_set(a, &o, name, array_of(a, &values, prop ? prop->item : NULL));
        } else {
            objb_set(a, &o, name, apg_typed(a, prop, apg_percent_decode(a, q.values[i], true)));
        }
    }
    return objb_done(a, &o);
}

static char lower_char(char c) { return apg_lower_char(c); }

/* where `needle` (lower case) is in `hay` ignoring case, at or after `from`, or SIZE_MAX */
static size_t find_ci(apg_str hay, const char* needle, size_t from)
{
    size_t n = strlen(needle);
    for (size_t i = from; i + n <= hay.n; i++) {
        size_t k = 0;
        while (k < n && lower_char(hay.p[i + k]) == needle[k])
            k++;
        if (k == n)
            return i;
    }
    return SIZE_MAX;
}

const apg_value* apg_decode_multipart(
    apg_arena* a, apg_str body, apg_str boundary, const apg_facts* f)
{
    if (boundary.n == 0)
        return NULL;
    apg_buf db;
    apg_buf_init(&db, a, boundary.n + 3);
    apg_buf_add(&db, "--", 2);
    apg_buf_adds(&db, boundary);
    apg_str delim = apg_buf_str(&db);
    size_t position = apg_find(body, delim, 0);
    if (position == SIZE_MAX)
        return NULL;
    list names = { NULL, 0, 0 }, contents = { NULL, 0, 0 };
    for (;;) {
        position += delim.n;
        if (position + 2 <= body.n && body.p[position] == '-' && body.p[position + 1] == '-')
            break;
        size_t next = apg_find(body, delim, position);
        if (next == SIZE_MAX)
            return NULL;
        apg_str part = apg_sub(body, position, next);
        if (apg_starts(part, "\r\n"))
            part = apg_sub(part, 2, part.n);
        if (apg_ends(part, "\r\n"))
            part = apg_sub(part, 0, part.n - 2);
        size_t headers_end = apg_find(part, APG_LIT("\r\n\r\n"), 0);
        apg_str head = headers_end != SIZE_MAX ? apg_sub(part, 0, headers_end) : part;
        apg_str content = headers_end != SIZE_MAX ? apg_sub(part, headers_end + 4, part.n)
                                                  : (apg_str) { "", 0 };
        size_t from = 0;
        for (;;) {
            size_t at = find_ci(head, "name=\"", from);
            if (at == SIZE_MAX)
                break;
            /* not the end of "filename=" */
            if (at == 0 || head.p[at - 1] == ' ' || head.p[at - 1] == ';') {
                apg_str rest = apg_sub(head, at + 6, head.n);
                size_t quote = apg_find_char(rest, '"', 0);
                if (quote != SIZE_MAX) {
                    list_add(a, &names, apg_sub(rest, 0, quote));
                    list_add(a, &contents, content);
                }
                break;
            }
            from = at + 1;
        }
        position = next;
    }
    objb o;
    objb_init(&o, true);
    for (size_t i = 0; i < names.n; i++)
        if (!objb_has(&o, names.items[i]))
            objb_set(a, &o, names.items[i],
                apg_typed(a, apg_facts_property(f, names.items[i]), contents.items[i]));
    return objb_done(a, &o);
}
