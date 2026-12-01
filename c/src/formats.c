/* The formats `format` checks when it asserts: JSON Schema's and OpenAPI's, as the Lua library's
 * formats.lua checks them. Each string checker reads the bytes once and allocates nothing; a
 * format applies only to the JSON type it names, and other instances pass. */

#include "formats.h"

#include <math.h>

#include "regex.h"

typedef apg_str str;

static bool dig(char c) { return c >= '0' && c <= '9'; }
static bool alpha(char c) { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'); }
static bool alnum(char c) { return dig(c) || alpha(c); }
static bool xdig(char c) { return dig(c) || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F'); }

/* The number of the digits s[from, from + n), or -1 when one isn't a digit. */
static long digits(str s, size_t from, size_t n)
{
    if (from + n > s.n)
        return -1;
    long v = 0;
    for (size_t i = from; i < from + n; i++) {
        if (!dig(s.p[i]))
            return -1;
        v = v * 10 + (s.p[i] - '0');
    }
    return v;
}

static bool leap(long y) { return (y % 4 == 0 && y % 100 != 0) || y % 400 == 0; }
static const int DAYS[] = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };

static bool day_ok(long y, long m, long d)
{
    if (m < 1 || m > 12 || d < 1)
        return false;
    long max = DAYS[m - 1];
    if (m == 2 && leap(y))
        max = 29;
    return d <= max;
}

static bool f_date(str s)
{
    if (s.n != 10 || s.p[4] != '-' || s.p[7] != '-')
        return false;
    long y = digits(s, 0, 4), m = digits(s, 5, 2), d = digits(s, 8, 2);
    if (y < 0 || m < 0 || d < 0)
        return false;
    return day_ok(y, m, d);
}

/* RFC 3339 full-time; a leap second must fall at 23:59:60 UTC. */
static bool f_time(str s)
{
    if (s.n < 8 || s.p[2] != ':' || s.p[5] != ':')
        return false;
    long h = digits(s, 0, 2), mi = digits(s, 3, 2), sec = digits(s, 6, 2);
    if (h < 0 || mi < 0 || sec < 0)
        return false;
    size_t i = 8;
    if (i < s.n && s.p[i] == '.') {
        size_t j = i + 1;
        while (j < s.n && dig(s.p[j]))
            j++;
        if (j > i + 1)
            i = j;
    }
    str offset = apg_sub(s, i, s.n);
    long oh = 0, om = 0;
    if (!(offset.n == 1 && (offset.p[0] == 'z' || offset.p[0] == 'Z'))) {
        if (offset.n != 6 || (offset.p[0] != '+' && offset.p[0] != '-') || offset.p[3] != ':')
            return false;
        long a = digits(offset, 1, 2), b = digits(offset, 4, 2);
        if (a < 0 || b < 0 || a > 23 || b > 59)
            return false;
        oh = a;
        om = b;
        if (offset.p[0] == '+') {
            oh = -oh;
            om = -om;
        }
    }
    if (h > 23 || mi > 59 || sec > 60)
        return false;
    if (sec == 60) {
        long minutes = (h * 60 + mi + oh * 60 + om) % 1440;
        if (minutes < 0)
            minutes += 1440;
        return minutes == 23 * 60 + 59;
    }
    return true;
}

static bool f_date_time(str s)
{
    if (s.n < 12 || (s.p[10] != 'T' && s.p[10] != 't'))
        return false;
    /* the date part is four digits, '-', two, '-', two */
    str d = apg_sub(s, 0, 10);
    for (size_t i = 0; i < 10; i++)
        if (i == 4 || i == 7 ? d.p[i] != '-' : !dig(d.p[i]))
            return false;
    return f_date(d) && f_time(apg_sub(s, 11, s.n));
}

/* RFC 3339, appendix A: "P" then a week, or date components in the order Y M D with none skipped
 * in between, then optionally "T" and time components H M S, likewise. Returns the number of
 * components, or -1. */
static int components(str part, const char* units)
{
    int last = 0, count = 0;
    size_t pos = 0;
    while (pos < part.n) {
        size_t start = pos;
        while (pos < part.n && dig(part.p[pos]))
            pos++;
        if (pos == start || pos >= part.n || !alpha(part.p[pos]))
            return -1;
        const char* at = strchr(units, part.p[pos]);
        if (!at || !*at)
            return -1;
        int rank = (int)(at - units) + 1;
        if (count > 0 && rank != last + 1)
            return -1;
        last = rank;
        count++;
        pos++;
    }
    return count;
}

static bool f_duration(str s)
{
    if (s.n < 2 || s.p[0] != 'P')
        return false;
    str body = apg_sub(s, 1, s.n);
    if (body.n >= 2 && body.p[body.n - 1] == 'W') {
        bool all = true;
        for (size_t i = 0; i + 1 < body.n; i++)
            all = all && dig(body.p[i]);
        if (all)
            return true;
    }
    size_t t = apg_find_char(body, 'T', 0);
    str dpart = t == SIZE_MAX ? body : apg_sub(body, 0, t);
    int dcount = components(dpart, "YMD");
    if (dcount < 0)
        return false;
    if (t != SIZE_MAX) {
        int tcount = components(apg_sub(body, t + 1, body.n), "HMS");
        return tcount > 0;
    }
    return dcount > 0;
}

static bool f_ipv4(str s)
{
    size_t pos = 0;
    for (int part = 0; part < 4; part++) {
        size_t start = pos;
        while (pos < s.n && dig(s.p[pos]))
            pos++;
        size_t len = pos - start;
        if (len == 0)
            return false;
        if (len > 3 || (len > 1 && s.p[start] == '0'))
            return false;
        if (digits(s, start, len) > 255)
            return false;
        if (part < 3) {
            if (pos >= s.n || s.p[pos] != '.')
                return false;
            pos++;
        }
    }
    return pos == s.n;
}

/* Counts the groups of one side of "::"; false when one is malformed. */
static bool v6_count(str part, bool last_part, int* groups)
{
    if (part.n == 0)
        return true;
    size_t pos = 0;
    for (;;) {
        size_t colon = apg_find_char(part, ':', pos);
        str piece = apg_sub(part, pos, colon == SIZE_MAX ? part.n : colon);
        bool is_last = colon == SIZE_MAX;
        if (last_part && is_last && apg_find_char(piece, '.', 0) != SIZE_MAX) {
            if (!f_ipv4(piece))
                return false;
            *groups += 2;
        } else {
            if (piece.n < 1 || piece.n > 4)
                return false;
            for (size_t i = 0; i < piece.n; i++)
                if (!xdig(piece.p[i]))
                    return false;
            *groups += 1;
        }
        if (is_last)
            return true;
        pos = colon + 1;
    }
}

static bool f_ipv6(str s)
{
    for (size_t i = 0; i < s.n; i++)
        if (!xdig(s.p[i]) && s.p[i] != ':' && s.p[i] != '.')
            return false;
    size_t dc = apg_find(s, APG_LIT("::"), 0);
    int groups = 0;
    if (dc != SIZE_MAX) {
        if (apg_find(s, APG_LIT("::"), dc + 1) != SIZE_MAX)
            return false;
        if (!v6_count(apg_sub(s, 0, dc), false, &groups)
            || !v6_count(apg_sub(s, dc + 2, s.n), true, &groups))
            return false;
        return groups <= 7;
    }
    if (!v6_count(s, true, &groups))
        return false;
    return groups == 8;
}

static bool f_hostname(str s)
{
    if (s.n == 0 || s.n > 253)
        return false;
    size_t pos = 0;
    for (;;) {
        size_t dot = apg_find_char(s, '.', pos);
        str label = apg_sub(s, pos, dot == SIZE_MAX ? s.n : dot);
        if (label.n == 0 || label.n > 63 || label.p[0] == '-' || label.p[label.n - 1] == '-')
            return false;
        for (size_t i = 0; i < label.n; i++)
            if (!alnum(label.p[i]) && label.p[i] != '-')
                return false;
        if (dot == SIZE_MAX)
            return true;
        pos = dot + 1;
    }
}

static bool f_email(str s)
{
    size_t at = SIZE_MAX;
    for (size_t i = 0; i < s.n; i++)
        if (s.p[i] == '@')
            at = i;
    if (at == SIZE_MAX)
        return false;
    str local = apg_sub(s, 0, at), domain = apg_sub(s, at + 1, s.n);
    if (local.n == 0 || local.n > 64)
        return false;
    if (local.n >= 2 && local.p[0] == '"' && local.p[local.n - 1] == '"') {
        /* a quoted string of printable ASCII, where a backslash quotes the next character */
        str inner = apg_sub(local, 1, local.n - 1);
        for (size_t i = 0; i < inner.n; i++) {
            unsigned char b = (unsigned char)inner.p[i];
            if (b < 0x20 || b > 0x7E || b == 0x22)
                return false;
            if (b == 0x5C) {
                if (i + 1 >= inner.n)
                    return false;
                unsigned char q = (unsigned char)inner.p[i + 1];
                if (q < 0x20 || q > 0x7E)
                    return false;
                i++;
            }
        }
    } else {
        if (local.p[0] == '.' || local.p[local.n - 1] == '.'
            || apg_find(local, APG_LIT(".."), 0) != SIZE_MAX)
            return false;
        for (size_t i = 0; i < local.n; i++)
            if (!alnum(local.p[i]) && !strchr("!#$%&'*+/=?^_`{|}~-.", local.p[i]))
                return false;
    }
    if (domain.n >= 2 && domain.p[0] == '[' && domain.p[domain.n - 1] == ']') {
        str literal = apg_sub(domain, 1, domain.n - 1);
        if (literal.n >= 5 && alpha(literal.p[0]) && alpha(literal.p[1]) && alpha(literal.p[2])
            && dig(literal.p[3]) && literal.p[4] == ':'
            && apg_str_ieq(apg_sub(literal, 0, 4), APG_LIT("ipv6")))
            return f_ipv6(apg_sub(literal, 5, literal.n));
        return f_ipv4(literal);
    }
    return f_hostname(domain);
}

/* RFC 3986's grammar, checked part by part. */

/* unreserved and sub-delims: %w - . _ ~ ! $ & ' ( ) * + , ; = */
static bool unreserved_sub(char c) { return alnum(c) || (c && strchr("-._~!$&'()*+,;=", c)); }

/* Whether `s` holds only the unreserved and sub-delims characters, `extra` and %XX escapes. */
static bool chars(str s, const char* extra)
{
    for (size_t i = 0; i < s.n; i++) {
        char c = s.p[i];
        if (c == '%') {
            if (i + 2 >= s.n)
                return false;
            if (!xdig(s.p[i + 1]) || !xdig(s.p[i + 2]))
                return false;
            i += 2;
        } else if (!unreserved_sub(c) && !(c && strchr(extra, c))) {
            return false;
        }
    }
    return true;
}

static bool authority_ok(str a)
{
    size_t at = SIZE_MAX;
    for (size_t i = 0; i < a.n; i++)
        if (a.p[i] == '@')
            at = i;
    str hostport = a;
    if (at != SIZE_MAX) {
        str userinfo = apg_sub(a, 0, at);
        if (apg_find_char(userinfo, '@', 0) != SIZE_MAX || !chars(userinfo, ":"))
            return false;
        hostport = apg_sub(a, at + 1, a.n);
    }
    str port;
    if (hostport.n && hostport.p[0] == '[') {
        size_t close = apg_find_char(hostport, ']', 1);
        if (close == SIZE_MAX)
            return false;
        str literal = apg_sub(hostport, 1, close);
        bool ok = f_ipv6(literal);
        if (!ok && literal.n >= 3 && (literal.p[0] == 'v' || literal.p[0] == 'V')) {
            size_t i = 1;
            while (i < literal.n && xdig(literal.p[i]))
                i++;
            if (i > 1 && i < literal.n && literal.p[i] == '.' && i + 1 < literal.n) {
                ok = true;
                for (size_t k = i + 1; k < literal.n; k++)
                    ok = ok && (unreserved_sub(literal.p[k]) || literal.p[k] == ':');
            }
        }
        if (!ok)
            return false;
        port = apg_sub(hostport, close + 1, hostport.n);
        if (port.n) {
            if (port.p[0] != ':')
                return false;
            port = apg_sub(port, 1, port.n);
        }
    } else {
        size_t colon = apg_find_char(hostport, ':', 0);
        str host = colon == SIZE_MAX ? hostport : apg_sub(hostport, 0, colon);
        port = colon == SIZE_MAX ? apg_sub(hostport, hostport.n, hostport.n)
                                 : apg_sub(hostport, colon + 1, hostport.n);
        if (!chars(host, ""))
            return false;
    }
    for (size_t i = 0; i < port.n; i++)
        if (!dig(port.p[i]))
            return false;
    return true;
}

static bool path_query_fragment_ok(str rest, str* path_out)
{
    str path = rest;
    str query = { NULL, 0 }, fragment = { NULL, 0 };
    bool has_query = false, has_fragment = false;
    size_t hash = apg_find_char(path, '#', 0);
    if (hash != SIZE_MAX) {
        fragment = apg_sub(path, hash + 1, path.n);
        path = apg_sub(path, 0, hash);
        has_fragment = true;
    }
    size_t q = apg_find_char(path, '?', 0);
    if (q != SIZE_MAX) {
        query = apg_sub(path, q + 1, path.n);
        path = apg_sub(path, 0, q);
        has_query = true;
    }
    *path_out = path;
    if (!chars(path, ":@/"))
        return false;
    if (has_query && !chars(query, ":@/?"))
        return false;
    if (has_fragment && !chars(fragment, ":@/?"))
        return false;
    return true;
}

static bool hier_ok(str rest, bool relative)
{
    if (rest.n >= 2 && rest.p[0] == '/' && rest.p[1] == '/') {
        size_t end = 2;
        while (end < rest.n && rest.p[end] != '/' && rest.p[end] != '?' && rest.p[end] != '#')
            end++;
        if (!authority_ok(apg_sub(rest, 2, end)))
            return false;
        str path;
        bool ok = path_query_fragment_ok(apg_sub(rest, end, rest.n), &path);
        return ok && (path.n == 0 || path.p[0] == '/');
    }
    str path;
    if (!path_query_fragment_ok(rest, &path))
        return false;
    /* a relative path's first segment can't hold a colon: it would read as a scheme */
    if (relative && !(path.n && path.p[0] == '/')) {
        size_t slash = apg_find_char(path, '/', 0);
        str first = apg_sub(path, 0, slash == SIZE_MAX ? path.n : slash);
        if (apg_find_char(first, ':', 0) != SIZE_MAX)
            return false;
    }
    return true;
}

static bool path_byte(char c) { return unreserved_sub(c) || c == ':' || c == '@' || c == '/'; }
static bool query_byte(char c) { return path_byte(c) || c == '?'; }

/* The common shape, `scheme://host[:port][/path][?query][#fragment]` with a plain host, in one
 * pass. Anything else answers false and goes through the grammar above, so this never decides
 * that a string is not a URI. */
static bool plain_uri(str s)
{
    size_t n = s.n, i = 1;
    if (!n || !alpha(s.p[0]))
        return false;
    for (;; i++) {
        if (i >= n)
            return false;
        char b = s.p[i];
        if (b == ':')
            break;
        if (!(alnum(b) || b == '+' || b == '-' || b == '.'))
            return false;
    }
    if (i + 2 >= n)
        return false;
    if (s.p[i + 1] != '/' || s.p[i + 2] != '/')
        return false;
    i += 3;
    char b = 0;
    while (i < n) {
        b = s.p[i];
        if (b == ':' || b == '/' || b == '?' || b == '#')
            break;
        if (!unreserved_sub(b))
            return false;
        i++;
    }
    if (i < n && b == ':') {
        i++;
        while (i < n) {
            b = s.p[i];
            if (b == '/' || b == '?' || b == '#')
                break;
            if (!dig(b))
                return false;
            i++;
        }
    }
    int part = 1;
    while (i < n) {
        b = s.p[i];
        if (b == '%') {
            if (!(i + 2 < n) || !xdig(s.p[i + 1]) || !xdig(s.p[i + 2]))
                return false;
            i += 3;
        } else if (b == '#' && part < 3) {
            part = 3;
            i++;
        } else if (b == '?' && part == 1) {
            part = 2;
            i++;
        } else if (part == 1 ? path_byte(b) : query_byte(b)) {
            i++;
        } else {
            return false;
        }
    }
    return true;
}

/* The length of a scheme followed by ':' at the start, or 0. */
static size_t scheme_len(str s)
{
    if (!s.n || !alpha(s.p[0]))
        return 0;
    size_t i = 1;
    while (i < s.n && (alnum(s.p[i]) || s.p[i] == '+' || s.p[i] == '.' || s.p[i] == '-'))
        i++;
    return (i < s.n && s.p[i] == ':') ? i : 0;
}

static bool f_uri(str s)
{
    if (plain_uri(s))
        return true;
    size_t k = scheme_len(s);
    return k > 0 && hier_ok(apg_sub(s, k + 1, s.n), false);
}

static bool f_uri_reference(str s)
{
    if (plain_uri(s))
        return true;
    size_t k = scheme_len(s);
    if (k > 0)
        return hier_ok(apg_sub(s, k + 1, s.n), false);
    return hier_ok(s, true);
}

static bool f_uuid(str s)
{
    if (s.n != 36)
        return false;
    for (size_t i = 0; i < 36; i++) {
        if (i == 8 || i == 13 || i == 18 || i == 23) {
            if (s.p[i] != '-')
                return false;
        } else if (!xdig(s.p[i])) {
            return false;
        }
    }
    return true;
}

static bool f_json_pointer(str s)
{
    if (s.n && s.p[0] != '/')
        return false;
    for (size_t i = 0; i < s.n; i++)
        if (s.p[i] == '~' && (i + 1 >= s.n || (s.p[i + 1] != '0' && s.p[i + 1] != '1')))
            return false;
    return true;
}

static bool f_relative_json_pointer(str s)
{
    size_t i = 0;
    while (i < s.n && dig(s.p[i]))
        i++;
    if (i == 0 || (i > 1 && s.p[0] == '0'))
        return false;
    str rest = apg_sub(s, i, s.n);
    return apg_str_eqz(rest, "#") || f_json_pointer(rest);
}

static bool word(char c) { return alnum(c) || c == '_'; }

/* RFC 6570, level 4. */
static bool varspec_ok(str v)
{
    size_t i = 0;
    while (i < v.n && v.p[i] != ':' && v.p[i] != '*')
        i++;
    str name = apg_sub(v, 0, i), modifier = apg_sub(v, i, v.n);
    if (name.n == 0 || !chars(name, ""))
        return false;
    /* the name with each %XX as one letter */
    bool first = true, prev_dot = false;
    for (size_t k = 0; k < name.n; k++) {
        char c = name.p[k];
        if (c == '%' && k + 2 < name.n && xdig(name.p[k + 1]) && xdig(name.p[k + 2])) {
            c = 'a';
            k += 2;
        }
        if (first) {
            if (!word(c))
                return false;
            first = false;
        } else if (!word(c) && c != '.') {
            return false;
        }
        if (c == '.' && prev_dot)
            return false;
        prev_dot = c == '.';
    }
    if (prev_dot)
        return false;
    if (modifier.n == 0 || apg_str_eqz(modifier, "*"))
        return true;
    if (modifier.n < 2 || modifier.n > 5 || modifier.p[0] != ':' || modifier.p[1] < '1'
        || modifier.p[1] > '9')
        return false;
    for (size_t k = 2; k < modifier.n; k++)
        if (!dig(modifier.p[k]))
            return false;
    return true;
}

static bool f_uri_template(str s)
{
    size_t pos = 0;
    while (pos < s.n) {
        size_t open = apg_find_char(s, '{', pos);
        str literal = apg_sub(s, pos, open == SIZE_MAX ? s.n : open);
        for (size_t i = 0; i < literal.n; i++) {
            unsigned char c = (unsigned char)literal.p[i];
            if (c == '}' || c < 0x20 || c == 0x7F || (c && strchr(" \"<>\\^`|", (char)c)))
                return false;
            if (c == '%') {
                if (!(i + 2 < literal.n) || !xdig(literal.p[i + 1]) || !xdig(literal.p[i + 2]))
                    return false;
                i += 2;
            }
        }
        if (open == SIZE_MAX)
            return true;
        size_t close = apg_find_char(s, '}', open + 1);
        if (close == SIZE_MAX)
            return false;
        str expr = apg_sub(s, open + 1, close);
        if (expr.n && strchr("+#./;?&", expr.p[0]))
            expr = apg_sub(expr, 1, expr.n);
        else if (expr.n && strchr("=,!@|", expr.p[0]))
            return false;
        if (expr.n == 0)
            return false;
        size_t p = 0;
        for (;;) {
            size_t comma = apg_find_char(expr, ',', p);
            if (!varspec_ok(apg_sub(expr, p, comma == SIZE_MAX ? expr.n : comma)))
                return false;
            if (comma == SIZE_MAX)
                break;
            p = comma + 1;
        }
        pos = close + 1;
    }
    return true;
}

/* RFC 9110 HTTP-date: IMF-fixdate, rfc850-date or asctime-date, names case-sensitive. The day
 * name isn't checked against the date. */
static int month_of(str m)
{
    static const char* const MONTHS[]
        = { "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    for (int i = 0; i < 12; i++)
        if (apg_str_eqz(m, MONTHS[i]))
            return i + 1;
    return 0;
}

static bool day_name(str d)
{
    static const char* const NAMES[] = { "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" };
    for (int i = 0; i < 7; i++)
        if (apg_str_eqz(d, NAMES[i]))
            return true;
    return false;
}

static bool long_day_name(str d)
{
    static const char* const NAMES[]
        = { "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" };
    for (int i = 0; i < 7; i++)
        if (apg_str_eqz(d, NAMES[i]))
            return true;
    return false;
}

static bool http_day_ok(long y, int m, long d, long hh, long mm, long ss)
{
    if (!m || y < 0 || d < 0 || hh < 0 || mm < 0 || ss < 0)
        return false;
    long max = DAYS[m - 1];
    if (m == 2 && leap(y))
        max = 29;
    return d >= 1 && d <= max && hh <= 23 && mm <= 59 && ss <= 60;
}

/* "hh:mm:ss" at s[i]: the three numbers, or false */
static bool clock_at(str s, size_t i, long* hh, long* mm, long* ss)
{
    if (i + 8 > s.n || s.p[i + 2] != ':' || s.p[i + 5] != ':')
        return false;
    *hh = digits(s, i, 2);
    *mm = digits(s, i + 3, 2);
    *ss = digits(s, i + 6, 2);
    return *hh >= 0 && *mm >= 0 && *ss >= 0;
}

static bool all_alpha(str s)
{
    for (size_t i = 0; i < s.n; i++)
        if (!alpha(s.p[i]))
            return false;
    return s.n > 0;
}

static bool f_http_date(str s)
{
    long hh, mm, ss;
    /* Sun, 06 Nov 1994 08:49:37 GMT */
    if (s.n == 29 && s.p[3] == ',' && s.p[4] == ' ' && s.p[7] == ' ' && s.p[11] == ' '
        && s.p[16] == ' ' && apg_str_eqz(apg_sub(s, 25, 29), " GMT") && all_alpha(apg_sub(s, 0, 3))
        && all_alpha(apg_sub(s, 8, 11))) {
        long d = digits(s, 5, 2), y = digits(s, 12, 4);
        if (d >= 0 && y >= 0 && clock_at(s, 17, &hh, &mm, &ss))
            return day_name(apg_sub(s, 0, 3))
                && http_day_ok(y, month_of(apg_sub(s, 8, 11)), d, hh, mm, ss);
    }
    /* Sunday, 06-Nov-94 08:49:37 GMT */
    size_t comma = apg_find_char(s, ',', 0);
    if (comma != SIZE_MAX && comma > 0 && all_alpha(apg_sub(s, 0, comma))) {
        str r = apg_sub(s, comma, s.n);
        if (r.n == 24 && r.p[1] == ' ' && r.p[4] == '-' && r.p[8] == '-' && r.p[11] == ' '
            && apg_str_eqz(apg_sub(r, 20, 24), " GMT") && all_alpha(apg_sub(r, 5, 8))) {
            long d = digits(r, 2, 2), y = digits(r, 9, 2);
            if (d >= 0 && y >= 0 && clock_at(r, 12, &hh, &mm, &ss)) {
                y = y < 70 ? 2000 + y : 1900 + y;
                return long_day_name(apg_sub(s, 0, comma))
                    && http_day_ok(y, month_of(apg_sub(r, 5, 8)), d, hh, mm, ss);
            }
        }
    }
    /* Sun Nov  6 08:49:37 1994 */
    if (s.n == 24 && s.p[3] == ' ' && s.p[7] == ' ' && s.p[10] == ' ' && s.p[19] == ' '
        && all_alpha(apg_sub(s, 0, 3)) && all_alpha(apg_sub(s, 4, 7))
        && (s.p[8] == ' ' || dig(s.p[8])) && dig(s.p[9])) {
        long y = digits(s, 20, 4);
        long d = (s.p[8] == ' ' ? 0 : (s.p[8] - '0') * 10) + (s.p[9] - '0');
        if (y >= 0 && clock_at(s, 11, &hh, &mm, &ss))
            return day_name(apg_sub(s, 0, 3))
                && http_day_ok(y, month_of(apg_sub(s, 4, 7)), d, hh, mm, ss);
    }
    return false;
}

bool apg_format_base64(str s)
{
    if (s.n % 4 != 0)
        return false;
    size_t i = 0;
    while (i < s.n && (alnum(s.p[i]) || s.p[i] == '+' || s.p[i] == '/'))
        i++;
    size_t pads = s.n - i;
    if (pads > 2)
        return false;
    for (; i < s.n; i++)
        if (s.p[i] != '=')
            return false;
    return true;
}

size_t apg_format_regex_size(apg_str s)
{
    /* on the heap: the arena changes after setjmp and is freed after the jump */
    apg_temp* volatile t = apg_temp_new(1024);
    if (!t)
        return 0;
    jmp_buf jb;
    if (setjmp(jb)) {
        apg_temp_free(t);
        return 0;
    }
    t->arena.fail = &jb;
    size_t size = apg_regex_valid(&t->arena, s);
    apg_temp_free(t);
    return size;
}

static bool f_regex(str s) { return apg_format_regex_size(s) != 0; }

typedef struct format_entry {
    const char* name;
    apg_format_kind kind;
} format_entry;

static const format_entry FORMATS[] = {
    { "date", APG_FMT_DATE },
    { "time", APG_FMT_TIME },
    { "date-time", APG_FMT_DATE_TIME },
    { "duration", APG_FMT_DURATION },
    { "http-date", APG_FMT_HTTP_DATE },
    { "email", APG_FMT_EMAIL },
    { "hostname", APG_FMT_HOSTNAME },
    { "ipv4", APG_FMT_IPV4 },
    { "ipv6", APG_FMT_IPV6 },
    { "uri", APG_FMT_URI },
    { "uri-reference", APG_FMT_URI_REFERENCE },
    { "uri-template", APG_FMT_URI_TEMPLATE },
    { "uuid", APG_FMT_UUID },
    { "json-pointer", APG_FMT_JSON_POINTER },
    { "relative-json-pointer", APG_FMT_RELATIVE_JSON_POINTER },
    { "regex", APG_FMT_REGEX },
    { "byte", APG_FMT_BYTE },
    { "int32", APG_FMT_INT32 },
    { "int64", APG_FMT_INT64 },
};

apg_format_kind apg_format_lookup(apg_str name)
{
    for (size_t i = 0; i < sizeof FORMATS / sizeof FORMATS[0]; i++)
        if (apg_str_eqz(name, FORMATS[i].name))
            return FORMATS[i].kind;
    return APG_FMT_NONE;
}

bool apg_format_check(apg_format_kind kind, const apg_value* v)
{
    if (kind == APG_FMT_INT32 || kind == APG_FMT_INT64) {
        if (v->type != APG_NUMBER)
            return true;
        double n = v->u.n;
        if (!apg_is_integer(n))
            return false;
        if (kind == APG_FMT_INT32)
            return n >= -2147483648.0 && n <= 2147483647.0;
        return n >= -9223372036854775808.0 && n <= 9223372036854775807.0;
    }
    if (v->type != APG_STRING)
        return true;
    str s = apg_vstr(v);
    switch (kind) {
    case APG_FMT_DATE:
        return f_date(s);
    case APG_FMT_TIME:
        return f_time(s);
    case APG_FMT_DATE_TIME:
        return f_date_time(s);
    case APG_FMT_DURATION:
        return f_duration(s);
    case APG_FMT_HTTP_DATE:
        return f_http_date(s);
    case APG_FMT_EMAIL:
        return f_email(s);
    case APG_FMT_HOSTNAME:
        return f_hostname(s);
    case APG_FMT_IPV4:
        return f_ipv4(s);
    case APG_FMT_IPV6:
        return f_ipv6(s);
    case APG_FMT_URI:
        return f_uri(s);
    case APG_FMT_URI_REFERENCE:
        return f_uri_reference(s);
    case APG_FMT_URI_TEMPLATE:
        return f_uri_template(s);
    case APG_FMT_UUID:
        return f_uuid(s);
    case APG_FMT_JSON_POINTER:
        return f_json_pointer(s);
    case APG_FMT_RELATIVE_JSON_POINTER:
        return f_relative_json_pointer(s);
    case APG_FMT_REGEX:
        return f_regex(s);
    case APG_FMT_BYTE:
        return apg_format_base64(s);
    default:
        return true;
    }
}
