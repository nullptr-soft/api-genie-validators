/* Media types (media.lua). */

#include "media.h"

static bool is_space(char c)
{
    return c == ' ' || c == '\t' || c == '\n' || c == '\v' || c == '\f' || c == '\r';
}

static apg_str lower_copy(apg_arena* a, apg_str s)
{
    char* out = apg_alloc(a, s.n + 1);
    for (size_t i = 0; i < s.n; i++)
        out[i] = apg_lower_char(s.p[i]);
    out[s.n] = 0;
    return (apg_str) { out, s.n };
}

/* One "name=value" item, as Lua's `^%s*([^=%s]+)%s*=%s*(.-)%s*$` reads it. */
static bool parse_param(apg_str item, apg_str* name, apg_str* value)
{
    size_t i = 0, n = item.n;
    while (i < n && is_space(item.p[i]))
        i++;
    size_t start = i;
    while (i < n && item.p[i] != '=' && !is_space(item.p[i]))
        i++;
    if (i == start)
        return false;
    *name = apg_sub(item, start, i);
    while (i < n && is_space(item.p[i]))
        i++;
    if (i >= n || item.p[i] != '=')
        return false;
    i++;
    while (i < n && is_space(item.p[i]))
        i++;
    size_t end = n;
    while (end > i && is_space(item.p[end - 1]))
        end--;
    *value = apg_sub(item, i, end);
    return true;
}

bool apg_media_parse(apg_arena* a, apg_str text, apg_media* out)
{
    memset(out, 0, sizeof *out);
    size_t semi = apg_find_char(text, ';', 0);
    apg_str essence = apg_trim_ws(apg_sub(text, 0, semi == SIZE_MAX ? text.n : semi));
    size_t slash = apg_find_char(essence, '/', 0);
    if (slash == SIZE_MAX || slash == 0 || slash + 1 >= essence.n)
        return false;
    apg_str t = apg_trim_ws(apg_sub(essence, 0, slash));
    apg_str s = apg_trim_ws(apg_sub(essence, slash + 1, essence.n));
    if (t.n == 0 || s.n == 0 || apg_find_char(t, ' ', 0) != SIZE_MAX
        || apg_find_char(s, ' ', 0) != SIZE_MAX || apg_find_char(s, '/', 0) != SIZE_MAX)
        return false;
    out->type = lower_copy(a, t);
    out->subtype = lower_copy(a, s);
    if (semi == SIZE_MAX)
        return true;
    apg_str rest = apg_sub(text, semi, text.n);
    size_t count = 0;
    for (size_t i = 0; i < rest.n; i++)
        count += rest.p[i] == ';';
    out->params = apg_alloc(a, count * sizeof(apg_media_param));
    size_t pos = 0;
    while (pos < rest.n) {
        /* rest[pos] is a ';' */
        size_t next = apg_find_char(rest, ';', pos + 1);
        apg_str item = apg_sub(rest, pos + 1, next == SIZE_MAX ? rest.n : next);
        apg_str name, value;
        if (parse_param(item, &name, &value)) {
            if (value.n >= 2 && value.p[0] == '"' && value.p[value.n - 1] == '"') {
                /* `^"(.*)"$`, then `\(.)` is the character */
                apg_str q = apg_sub(value, 1, value.n - 1);
                char* u = apg_alloc(a, q.n + 1);
                size_t o = 0;
                for (size_t k = 0; k < q.n; k++) {
                    if (q.p[k] == '\\' && k + 1 < q.n)
                        k++;
                    u[o++] = q.p[k];
                }
                u[o] = 0;
                value = (apg_str) { u, o };
            }
            name = lower_copy(a, name);
            size_t k = 0;
            while (k < out->nparams && !apg_str_eq(out->params[k].name, name))
                k++;
            out->params[k].name = name;
            out->params[k].value = value;
            if (k == out->nparams)
                out->nparams++;
        }
        if (next == SIZE_MAX)
            break;
        pos = next;
    }
    return true;
}

apg_str apg_media_param_get(const apg_media* m, const char* name)
{
    for (size_t i = 0; i < m->nparams; i++)
        if (apg_str_eqz(m->params[i].name, name))
            return m->params[i].value;
    return (apg_str) { NULL, 0 };
}

bool apg_media_is_json(const apg_media* m)
{
    return (apg_str_eqz(m->type, "application") && apg_str_eqz(m->subtype, "json"))
        || apg_ends(m->subtype, "+json");
}

bool apg_media_is_xml(const apg_media* m)
{
    return ((apg_str_eqz(m->type, "application") || apg_str_eqz(m->type, "text"))
               && apg_str_eqz(m->subtype, "xml"))
        || apg_ends(m->subtype, "+xml");
}

bool apg_media_is_form(const apg_media* m)
{
    return apg_str_eqz(m->type, "application") && apg_str_eqz(m->subtype, "x-www-form-urlencoded");
}

bool apg_media_is_multipart_form(const apg_media* m)
{
    return apg_str_eqz(m->type, "multipart") && apg_str_eqz(m->subtype, "form-data");
}

long apg_media_match(const apg_media* const* declared, size_t n, const apg_media* actual)
{
    if (!actual)
        return -1;
    long range = -1, any = -1;
    for (size_t i = 0; i < n; i++) {
        const apg_media* d = declared[i];
        if (!d)
            continue;
        if (apg_str_eq(d->type, actual->type) && apg_str_eq(d->subtype, actual->subtype))
            return (long)i;
        if (range < 0 && apg_str_eqz(d->subtype, "*") && apg_str_eq(d->type, actual->type))
            range = (long)i;
        if (any < 0 && apg_str_eqz(d->type, "*"))
            any = (long)i;
    }
    return range >= 0 ? range : any;
}
