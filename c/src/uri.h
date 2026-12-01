#ifndef APG_URI_H
#define APG_URI_H

#include "internal.h"

/* Resolves `ref` against `base` (RFC 3986, 5.2); the result is NUL-terminated, in the arena. */
const char* apg_uri_resolve(apg_arena* a, const char* base, apg_str ref);
/* The URI without its fragment. */
apg_str apg_uri_doc(apg_str u);
/* Whether the URI has a "#"; *frag is what follows it ("" without one). */
bool apg_uri_fragment(apg_str u, apg_str* frag);

#endif
