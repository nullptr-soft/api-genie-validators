/* Path templates (`/pets/{petId}`, `/reports/{year}-{month}.json`) and the router that finds the
 * operation of a method and a path. A port of the Lua library's router.lua, with the same
 * answers.
 *
 * A parameter matches a non-empty run of characters other than '/', the longest one that lets the
 * rest of its segment match. A trailing slash is ignored on both sides. Among the templates a path
 * matches, the most specific wins: literal segments beat segments with parameters, from the left;
 * then more segments; then fewer parameters; then document order. */

#ifndef APG_ROUTER_H
#define APG_ROUTER_H

#include "internal.h"

typedef struct apg_template apg_template;
typedef struct apg_router apg_router;
typedef struct apg_route apg_route;

/* Parses a template into the arena; NULL and a message ("unbalanced braces", ...) in *err. */
apg_template* apg_template_parse(apg_arena* a, apg_str text, const char** err);
size_t apg_template_param_count(const apg_template* t);
apg_str apg_template_param(const apg_template* t, size_t i);

apg_router* apg_router_new(apg_arena* a);
/* Adds `op` (an operation index) for `method` (upper case) on the template. */
void apg_router_add(apg_router* r, apg_template* t, apg_str method, int op);
/* Ranks the routes; call once every route is added. */
void apg_router_seal(apg_router* r);
size_t apg_router_max_params(const apg_router* r);

typedef enum apg_route_status {
    APG_ROUTE_FOUND,
    APG_ROUTE_METHOD_NOT_ALLOWED,
    APG_ROUTE_NOT_FOUND
} apg_route_status;

typedef struct apg_route_match {
    apg_route_status status;
    int op; /* FOUND: the operation */
    const apg_route* route; /* FOUND: its route; METHOD_NOT_ALLOWED: the most specific route */
    size_t ncaps; /* FOUND: the raw captures, in the template's order */
    apg_str* caps; /* room for apg_router_max_params, the caller's */
} apg_route_match;

/* Routes `path` (the part of a request's path below a base path; a leading slash may be missing,
 * one trailing slash is ignored). Segments are split into the scratch arena. */
void apg_router_search(
    const apg_router* r, apg_arena* scratch, apg_str method, apg_str path, apg_route_match* m);

/* The methods a route allows, joined by ", ". */
const char* apg_route_allowed(const apg_route* route);

#endif
