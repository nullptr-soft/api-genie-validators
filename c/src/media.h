/* Media types: parsing a Content-Type and picking the declared media type a body is read with. A
 * port of the Lua library's media.lua. */

#ifndef APG_MEDIA_H
#define APG_MEDIA_H

#include "internal.h"

typedef struct apg_media_param {
    apg_str name; /* in lower case */
    apg_str value;
} apg_media_param;

typedef struct apg_media {
    apg_str type, subtype; /* in lower case */
    apg_media_param* params;
    size_t nparams;
} apg_media;

/* Parses `text` ("type/subtype; name=value") into *out, in the arena; false when it isn't
 * `type/subtype`. A parameter named twice keeps its last value. */
bool apg_media_parse(apg_arena* a, apg_str text, apg_media* out);
/* A parameter's value, or a NULL string. */
apg_str apg_media_param_get(const apg_media* m, const char* name);

bool apg_media_is_json(const apg_media* m);
bool apg_media_is_xml(const apg_media* m);
bool apg_media_is_form(const apg_media* m);
bool apg_media_is_multipart_form(const apg_media* m);

/* The index of the declared media type (each NULL when it can't be parsed) that a body of the
 * media type `actual` (NULL when the message has none) is read with: an exact match, else the
 * first range (`type/` and a star), else the first star range; or -1. */
long apg_media_match(const apg_media* const* declared, size_t n, const apg_media* actual);

#endif
