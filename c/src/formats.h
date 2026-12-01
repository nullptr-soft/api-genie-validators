#ifndef APG_FORMATS_H
#define APG_FORMATS_H

#include "internal.h"

typedef enum apg_format_kind {
    APG_FMT_NONE,
    APG_FMT_DATE,
    APG_FMT_TIME,
    APG_FMT_DATE_TIME,
    APG_FMT_DURATION,
    APG_FMT_HTTP_DATE,
    APG_FMT_EMAIL,
    APG_FMT_HOSTNAME,
    APG_FMT_IPV4,
    APG_FMT_IPV6,
    APG_FMT_URI,
    APG_FMT_URI_REFERENCE,
    APG_FMT_URI_TEMPLATE,
    APG_FMT_UUID,
    APG_FMT_JSON_POINTER,
    APG_FMT_RELATIVE_JSON_POINTER,
    APG_FMT_REGEX,
    APG_FMT_BYTE,
    APG_FMT_INT32,
    APG_FMT_INT64,
} apg_format_kind;

/* The format of a name, or APG_FMT_NONE for one this library doesn't know (which passes). */
apg_format_kind apg_format_lookup(apg_str name);
/* Whether the value conforms; values of a type the format doesn't name pass. */
bool apg_format_check(apg_format_kind kind, const apg_value* v);
/* Format "regex": the size of the pattern's compiled code, which is what compiling it cost, or 0
 * when it isn't a pattern. */
size_t apg_format_regex_size(apg_str s);
bool apg_format_base64(apg_str s);

#endif
