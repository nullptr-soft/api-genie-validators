/* The schema resources of an OpenAPI 3.1 document: every object with an `$id`, `$anchor` or
 * `$dynamicAnchor`, by the absolute URI that names it, so that a `$ref` anywhere in the document
 * can name a schema by its `$id` ("https://example.com/schemas/pet") or its anchor
 * (".../pet#tag") rather than by its place ("#/components/schemas/Pet"). A port of the Lua
 * library's ids.lua.
 *
 * The index is made by one pass over the document, the components first: a resource keeps the
 * first object that claims its URI, so a schema in the components wins over an example that
 * happens to hold `$id`. Next to each URI it keeps, by the schema itself, the base URI around the
 * schema, which its own `$id` resolves against. */

#ifndef APG_IDS_H
#define APG_IDS_H

#include "internal.h"

typedef struct apg_ids {
    apg_map by_uri; /* absolute URI -> schema */
    apg_map base_of; /* schema -> the base URI around it */
} apg_ids;

/* Indexes `root`, whose own URI is `base` ("" when it has none). Everything is allocated in `a`,
 * which must outlive the index. */
void apg_ids_index(apg_ids* ids, apg_arena* a, const apg_value* root, const char* base);

/* The schema an absolute URI names exactly (a resource or an anchor), or NULL. */
const apg_value* apg_ids_get(const apg_ids* ids, apg_str absolute);
/* The base URI around a schema the index holds, or NULL. */
const char* apg_ids_base(const apg_ids* ids, const apg_value* schema);
/* The schema `absolute` names, or NULL: a resource, an anchor in one, or a JSON Pointer into one.
 */
const apg_value* apg_ids_find(const apg_ids* ids, apg_arena* a, apg_str absolute);

#endif
