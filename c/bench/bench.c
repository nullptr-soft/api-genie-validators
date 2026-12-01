/* Times the C validator on a workload of packages/lua/bench/make-workload.lua, without Lua: the
 * C library's own cost, for comparison with what the FFI module adds.
 *
 *   apg_bench <document.json> <workload.json> [seconds]
 *
 * Prints the mean time of one check per scenario, the compile time and the spec's memory. */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "apigenie_openapi.h"
#include "internal.h"

static char* read_file(const char* path, size_t* len)
{
    FILE* f = fopen(path, "rb");
    if (!f)
        return NULL;
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    char* buf = malloc((size_t)n + 1);
    if (!buf || fread(buf, 1, (size_t)n, f) != (size_t)n) {
        fclose(f);
        free(buf);
        return NULL;
    }
    fclose(f);
    buf[n] = 0;
    *len = (size_t)n;
    return buf;
}

static double now_ns(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1e9 + (double)ts.tv_nsec;
}

typedef struct bcase {
    const char* scenario;
    apg_request req;
    apg_header* headers;
    int has_response;
    apg_response res;
    double total;
    long runs;
} bcase;

static const char* cstr(apg_arena* a, const apg_value* v)
{
    return v && v->type == APG_STRING ? apg_strndup(a, v->u.s, v->len) : "";
}

static apg_header* headers_of(apg_arena* a, const apg_value* list, size_t* n)
{
    *n = apg_is_array(list) ? list->len : 0;
    apg_header* h = apg_calloc(a, *n ? *n : 1, sizeof(apg_header));
    for (size_t i = 0; i < *n; i++) {
        const apg_value* pair = apg_item_at(list, i);
        h[i].name = cstr(a, apg_item_at(pair, 0));
        h[i].name_len = strlen(h[i].name);
        h[i].value = cstr(a, apg_item_at(pair, 1));
        h[i].value_len = strlen(h[i].value);
    }
    return h;
}

int main(int argc, char** argv)
{
    if (argc < 3) {
        fprintf(stderr, "usage: apg_bench <document.json> <workload.json> [seconds]\n");
        return 2;
    }
    double seconds = argc > 3 ? atof(argv[3]) : 1.0;
    size_t dlen, wlen;
    char* doc = read_file(argv[1], &dlen);
    char* wl = read_file(argv[2], &wlen);
    if (!doc || !wl) {
        fprintf(stderr, "can't read the files\n");
        return 2;
    }
    double best = 1e30;
    apg_spec* spec = NULL;
    for (int i = 0; i < 3; i++) {
        double t0 = now_ns();
        char* err = NULL;
        apg_spec* s = apg_spec_compile(doc, dlen, NULL, &err);
        double t = now_ns() - t0;
        if (!s) {
            fprintf(stderr, "compile: %s\n", err);
            return 1;
        }
        if (t < best)
            best = t;
        apg_spec_free(spec);
        spec = s;
    }
    printf("compile %.2f ms\n", best / 1e6);

    apg_arena a;
    apg_arena_init(&a, 1 << 20, 0);
    jmp_buf fail;
    if (setjmp(fail))
        return 3;
    a.fail = &fail;
    apg_json_stack stack = { NULL, 0, 0 };
    apg_json_options jo = { 1000, true };
    char perr[200];
    apg_value* w = apg_json_parse(&a, &stack, wl, wlen, &jo, perr, sizeof perr);
    if (!w) {
        fprintf(stderr, "workload: %s\n", perr);
        return 2;
    }
    const apg_value* list = apg_get(w, "cases");
    size_t n = list->len;
    bcase* cases = apg_calloc(&a, n, sizeof(bcase));
    for (size_t i = 0; i < n; i++) {
        const apg_value* c = apg_item_at(list, i);
        bcase* b = &cases[i];
        b->scenario = cstr(&a, apg_get(c, "scenario"));
        const apg_value* r = apg_get(c, "request");
        b->req.method = cstr(&a, apg_get(r, "method"));
        b->req.method_len = strlen(b->req.method);
        b->req.path = cstr(&a, apg_get(r, "path"));
        b->req.path_len = strlen(b->req.path);
        b->req.query = cstr(&a, apg_get(r, "query"));
        b->req.query_len = strlen(b->req.query);
        b->req.has_query = 1;
        b->req.headers = headers_of(&a, apg_get(r, "headers"), &b->req.header_count);
        b->req.body = cstr(&a, apg_get(r, "body"));
        b->req.body_len = strlen(b->req.body);
        b->req.has_body = b->req.body_len > 0;
        const apg_value* res = apg_get(c, "response");
        if (res) {
            b->has_response = 1;
            b->res.status = (int)apg_get(res, "status")->u.n;
            b->res.headers = headers_of(&a, apg_get(res, "headers"), &b->res.header_count);
            b->res.body = cstr(&a, apg_get(res, "body"));
            b->res.body_len = strlen(b->res.body);
        }
    }
    apg_context* ctx = apg_context_new(NULL);
    apg_result result;
    double start = now_ns();
    long rounds = 0;
    int warm = 1;
    while (1) {
        double elapsed = now_ns() - start;
        if (warm && elapsed > seconds * 0.25e9) {
            warm = 0;
            start = now_ns();
            for (size_t i = 0; i < n; i++)
                cases[i].total = 0, cases[i].runs = 0;
            rounds = 0;
            continue;
        }
        if (!warm && elapsed > seconds * 1e9)
            break;
        for (size_t i = 0; i < n; i++) {
            bcase* b = &cases[i];
            double t0 = now_ns();
            int ok = apg_validate_request(spec, ctx, &b->req, &result);
            if (ok && b->has_response)
                apg_validate_response(spec, ctx, result.operation, b->req.method, b->req.method_len,
                    b->req.path, b->req.path_len, &b->res, &result);
            b->total += now_ns() - t0;
            b->runs++;
        }
        rounds++;
    }
    const char* scenarios[] = { "request-valid", "request-invalid", "request-unrouted",
        "response-valid", "response-invalid" };
    double all = 0;
    long all_n = 0;
    for (size_t s = 0; s < 5; s++) {
        double sum = 0;
        long count = 0;
        for (size_t i = 0; i < n; i++) {
            if (strcmp(cases[i].scenario, scenarios[s]) == 0 && cases[i].runs) {
                sum += cases[i].total / (double)cases[i].runs;
                count++;
            }
        }
        if (count) {
            printf("%-18s %5ld cases, mean %8.0f ns\n", scenarios[s], count, sum / (double)count);
            all += sum;
            all_n += count;
        }
    }
    printf("all                %5ld cases, mean %8.0f ns (%ld rounds)\n", all_n,
        all / (double)(all_n ? all_n : 1), rounds);
    apg_context_free(ctx);
    apg_spec_free(spec);
    apg_json_stack_free(&stack);
    apg_arena_free(&a);
    free(doc);
    free(wl);
    return 0;
}
