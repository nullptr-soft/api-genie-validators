/* The `$id`s and anchors of an OpenAPI 3.1 document (ids.h). */

#include "ids.h"

#include "uri.h"

static void scan(apg_ids* ids, apg_arena* a, apg_map* seen, const apg_value* node, const char* base)
{
    if (apg_pmap_get(seen, node))
        return;
    apg_pmap_put(seen, a, node, (void*)1);
    if (apg_is_object(node)) {
        const apg_value* id = apg_get(node, "$id");
        if (apg_is_string(id)) {
            const char* absolute = apg_uri_resolve(a, base, apg_vstr(id));
            apg_str abs = apg_str_of(absolute);
            apg_str frag;
            apg_uri_fragment(abs, &frag);
            if (frag.n == 0) {
                apg_str doc = apg_uri_doc(abs);
                const char* docz = apg_strndup(a, doc.p, doc.n);
                if (!apg_smap_get(&ids->by_uri, doc)) {
                    apg_smap_put(&ids->by_uri, a, apg_str_of(docz), (void*)node);
                    apg_pmap_put(&ids->base_of, a, node, (void*)base);
                }
                base = docz;
            }
        }
        static const char* const ANCHORS[] = { "$anchor", "$dynamicAnchor" };
        for (size_t k = 0; k < 2; k++) {
            const apg_value* name = apg_get(node, ANCHORS[k]);
            if (!apg_is_string(name))
                continue;
            const char* uri = apg_printf(a, "%s#%.*s", base, (int)name->len, name->u.s);
            if (apg_smap_get(&ids->by_uri, apg_str_of(uri)))
                continue;
            apg_smap_put(&ids->by_uri, a, apg_str_of(uri), (void*)node);
            if (!apg_pmap_get(&ids->base_of, node))
                apg_pmap_put(&ids->base_of, a, node, (void*)base);
        }
        for (uint32_t i = 0; i < node->len; i++) {
            const apg_value* v = apg_member_at(node, i);
            if (apg_is_object(v) || apg_is_array(v))
                scan(ids, a, seen, v, base);
        }
    } else if (apg_is_array(node)) {
        for (uint32_t i = 0; i < node->len; i++) {
            const apg_value* v = apg_item_at(node, i);
            if (apg_is_object(v) || apg_is_array(v))
                scan(ids, a, seen, v, base);
        }
    }
}

void apg_ids_index(apg_ids* ids, apg_arena* a, const apg_value* root, const char* base)
{
    apg_map_init(&ids->by_uri, false);
    apg_map_init(&ids->base_of, true);
    apg_map seen;
    apg_map_init(&seen, true);
    base = base ? base : "";
    const apg_value* components = apg_get(root, "components");
    if (apg_is_object(components))
        scan(ids, a, &seen, components, base);
    if (apg_is_object(root) || apg_is_array(root))
        scan(ids, a, &seen, root, base);
}

const apg_value* apg_ids_get(const apg_ids* ids, apg_str absolute)
{
    return apg_smap_get(&ids->by_uri, absolute);
}

const char* apg_ids_base(const apg_ids* ids, const apg_value* schema)
{
    return apg_pmap_get(&ids->base_of, schema);
}

const apg_value* apg_ids_find(const apg_ids* ids, apg_arena* a, apg_str absolute)
{
    const apg_value* found = apg_ids_get(ids, absolute);
    if (found)
        return found;
    const apg_value* resource = apg_ids_get(ids, apg_uri_doc(absolute));
    if (!resource)
        return NULL;
    apg_str frag;
    apg_uri_fragment(absolute, &frag);
    if (frag.n == 0)
        return resource;
    if (frag.p[0] == '/')
        return apg_pointer_get(resource, apg_percent_decode(a, frag, false));
    return NULL;
}
