/* Runs the JSON Schema Test Suite against the C validator.
 *
 *   apg_test_suite <suite dir> <meta-schemas dir> <skips file> [--verbose]
 *
 * Runs drafts 4, 6, 7, 2019-09 and 2020-12 with their `optional` directories: draft 4 and 7 are
 * what OpenAPI 3.0 and Swagger 2.0 build on, 2020-12 is OpenAPI 3.1's, and 3.1's
 * `jsonSchemaDialect` may name any of them. The remotes are served as http://localhost:1234/...,
 * the meta-schemas from the directory given (jv_schema's resources). The skips file lists the cases
 * skipped, one
 * "<dir>/<file> | <group>[ | <test>]" per line (a "*" at the end matches every key it starts),
 * each after a "# reason" line; a skip that matches nothing fails the run, so the list can't go
 * stale. Exits 1 on any failure. */

#include <dirent.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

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

static int cmp_str(const void* a, const void* b)
{
    return strcmp(*(char* const*)a, *(char* const*)b);
}

/* The names in a directory ending in `suffix` (or the subdirectories when dirs), sorted. */
static size_t list_dir(const char* dir, const char* suffix, int dirs, char*** out)
{
    DIR* d = opendir(dir);
    size_t n = 0, cap = 64;
    char** names = malloc(cap * sizeof(char*));
    if (!d) {
        *out = names;
        return 0;
    }
    struct dirent* e;
    while ((e = readdir(d))) {
        if (e->d_name[0] == '.')
            continue;
        size_t len = strlen(e->d_name);
        if (dirs) {
            if (e->d_type != DT_DIR)
                continue;
        } else if (len < strlen(suffix) || strcmp(e->d_name + len - strlen(suffix), suffix) != 0) {
            continue;
        }
        if (n == cap)
            names = realloc(names, (cap *= 2) * sizeof(char*));
        names[n++] = strdup(e->d_name);
    }
    closedir(d);
    qsort(names, n, sizeof(char*), cmp_str);
    *out = names;
    return n;
}

typedef struct resources {
    apg_resource* items;
    size_t n, cap;
} resources;

static void add_resource(resources* r, const char* uri, const char* path)
{
    size_t len;
    char* text = read_file(path, &len);
    if (!text)
        return;
    if (r->n == r->cap) {
        r->cap = r->cap ? r->cap * 2 : 64;
        r->items = realloc(r->items, r->cap * sizeof(apg_resource));
    }
    r->items[r->n].uri = strdup(uri);
    r->items[r->n].json = text;
    r->items[r->n].len = len;
    r->n++;
}

static void add_remotes(resources* r, const char* dir, const char* rel)
{
    char path[1024];
    snprintf(path, sizeof path, "%s/%s", dir, rel);
    char** files;
    size_t n = list_dir(path, ".json", 0, &files);
    for (size_t i = 0; i < n; i++) {
        char uri[1024], file[1200];
        snprintf(uri, sizeof uri, "http://localhost:1234/%s%s", rel, files[i]);
        snprintf(file, sizeof file, "%s/%s", path, files[i]);
        add_resource(r, uri, file);
        free(files[i]);
    }
    free(files);
    char** subdirs;
    n = list_dir(path, "", 1, &subdirs);
    for (size_t i = 0; i < n; i++) {
        char sub[1024];
        snprintf(sub, sizeof sub, "%s%s/", rel, subdirs[i]);
        add_remotes(r, dir, sub);
        free(subdirs[i]);
    }
    free(subdirs);
}

static const char* const META[][2] = {
    { "http://json-schema.org/draft-04/schema", "draft4.meta-schema.json" },
    { "http://json-schema.org/draft-06/schema", "draft6.meta-schema.json" },
    { "http://json-schema.org/draft-07/schema", "draft7.meta-schema.json" },
    { "https://json-schema.org/draft/2019-09/schema", "draft2019-09.meta-schema.json" },
    { "https://json-schema.org/draft/2019-09/meta/core", "draft2019-09.vocab-core.json" },
    { "https://json-schema.org/draft/2019-09/meta/applicator",
        "draft2019-09.vocab-applicator.json" },
    { "https://json-schema.org/draft/2019-09/meta/validation",
        "draft2019-09.vocab-validation.json" },
    { "https://json-schema.org/draft/2019-09/meta/meta-data", "draft2019-09.vocab-meta-data.json" },
    { "https://json-schema.org/draft/2019-09/meta/format", "draft2019-09.vocab-format.json" },
    { "https://json-schema.org/draft/2019-09/meta/content", "draft2019-09.vocab-content.json" },
    { "https://json-schema.org/draft/2020-12/schema", "draft2020-12.meta-schema.json" },
    { "https://json-schema.org/draft/2020-12/meta/core", "draft2020-12.vocab-core.json" },
    { "https://json-schema.org/draft/2020-12/meta/applicator",
        "draft2020-12.vocab-applicator.json" },
    { "https://json-schema.org/draft/2020-12/meta/unevaluated",
        "draft2020-12.vocab-unevaluated.json" },
    { "https://json-schema.org/draft/2020-12/meta/validation",
        "draft2020-12.vocab-validation.json" },
    { "https://json-schema.org/draft/2020-12/meta/meta-data", "draft2020-12.vocab-meta-data.json" },
    { "https://json-schema.org/draft/2020-12/meta/format-annotation",
        "draft2020-12.vocab-format-annotation.json" },
    { "https://json-schema.org/draft/2020-12/meta/content", "draft2020-12.vocab-content.json" },
};

typedef struct skip {
    char* key;
    int used;
} skip;

static skip* skips;
static size_t nskips;
static char* skips_text;

static void read_skips(const char* path)
{
    size_t len;
    char* text = read_file(path, &len);
    if (!text) {
        fprintf(stderr, "can't read %s\n", path);
        exit(2);
    }
    skips_text = text;
    size_t cap = 64;
    skips = malloc(cap * sizeof(skip));
    for (char* line = strtok(text, "\n"); line; line = strtok(NULL, "\n")) {
        if (!line[0] || line[0] == '#')
            continue;
        if (nskips == cap)
            skips = realloc(skips, (cap *= 2) * sizeof(skip));
        skips[nskips].key = line;
        skips[nskips].used = 0;
        nskips++;
    }
}

static int skipped(const char* key)
{
    for (size_t i = 0; i < nskips; i++) {
        size_t n = strlen(skips[i].key);
        if (strcmp(key, skips[i].key) == 0
            || (n && skips[i].key[n - 1] == '*' && strncmp(key, skips[i].key, n - 1) == 0)) {
            skips[i].used = 1;
            return 1;
        }
    }
    return 0;
}

typedef struct run {
    const char* dir;
    const char* dialect;
    int formats;
} run;

static const run RUNS[] = {
    { "draft4", "draft4", 0 },
    { "draft4/optional", "draft4", 0 },
    { "draft4/optional/format", "draft4", APG_FORMATS_ASSERTED },
    { "draft6", "draft6", 0 },
    { "draft6/optional", "draft6", 0 },
    { "draft6/optional/format", "draft6", APG_FORMATS_ASSERTED },
    { "draft7", "draft7", 0 },
    { "draft7/optional", "draft7", 0 },
    { "draft7/optional/format", "draft7", APG_FORMATS_ASSERTED },
    { "draft2019-09", "2019-09", 0 },
    { "draft2019-09/optional", "2019-09", 0 },
    { "draft2019-09/optional/format", "2019-09", APG_FORMATS_ASSERTED },
    { "draft2020-12", "2020-12", 0 },
    { "draft2020-12/optional", "2020-12", 0 },
    { "draft2020-12/optional/format", "2020-12", APG_FORMATS_ASSERTED },
};

int main(int argc, char** argv)
{
    if (argc < 4) {
        fprintf(stderr,
            "usage: apg_test_suite <suite dir> <meta-schemas dir> <skips file> [--verbose]\n");
        return 2;
    }
    int verbose = argc > 4 && strcmp(argv[4], "--verbose") == 0;
    read_skips(argv[3]);
    resources res = { NULL, 0, 0 };
    char path[2048];
    snprintf(path, sizeof path, "%s/remotes", argv[1]);
    add_remotes(&res, path, "");
    for (size_t i = 0; i < sizeof META / sizeof META[0]; i++) {
        snprintf(path, sizeof path, "%s/%s", argv[2], META[i][1]);
        add_resource(&res, META[i][0], path);
    }
    apg_context* ctx = apg_context_new(NULL);
    apg_arena arena;
    apg_arena_init(&arena, 1 << 20, 0);
    apg_json_stack stack = { NULL, 0, 0 };
    jmp_buf fail;
    if (setjmp(fail)) {
        fprintf(stderr, "out of memory\n");
        return 2;
    }
    arena.fail = &fail;
    apg_json_options jo = { 10000, true };
    long total_pass = 0, total_fail = 0, total_skip = 0, shown = 0;
    for (size_t r = 0; r < sizeof RUNS / sizeof RUNS[0]; r++) {
        long pass = 0, failed = 0, skip_n = 0;
        snprintf(path, sizeof path, "%s/tests/%s", argv[1], RUNS[r].dir);
        char** files;
        size_t nfiles = list_dir(path, ".json", 0, &files);
        for (size_t f = 0; f < nfiles; f++) {
            char file[4096];
            snprintf(file, sizeof file, "%s/%s", path, files[f]);
            size_t len;
            char* text = read_file(file, &len);
            char err[200];
            apg_value* groups
                = text ? apg_json_parse(&arena, &stack, text, len, &jo, err, sizeof err) : NULL;
            if (!groups) {
                fprintf(stderr, "%s: %s\n", file, text ? err : "can't read");
                return 2;
            }
            for (uint32_t g = 0; g < groups->len; g++) {
                const apg_value* group = apg_item_at(groups, g);
                apg_str desc = apg_get_str(group, "description");
                char group_key[2048];
                snprintf(group_key, sizeof group_key, "%s/%s | %.*s", RUNS[r].dir, files[f],
                    (int)desc.n, desc.p);
                int group_skip = skipped(group_key);
                apg_schema* schema = NULL;
                char* compile_err = NULL;
                if (!group_skip) {
                    apg_buf sb;
                    apg_buf_init(&sb, &arena, 256);
                    apg_json_write(&sb, apg_get(group, "schema"));
                    apg_schema_options o;
                    apg_schema_options_init(&o);
                    o.dialect = RUNS[r].dialect;
                    o.formats = RUNS[r].formats;
                    o.resources = res.items;
                    o.resource_count = res.n;
                    schema = apg_schema_compile(sb.p, sb.n, &o, &compile_err);
                }
                const apg_value* tests = apg_get(group, "tests");
                for (uint32_t t = 0; t < tests->len; t++) {
                    const apg_value* test = apg_item_at(tests, t);
                    apg_str td = apg_get_str(test, "description");
                    char key[4096];
                    snprintf(key, sizeof key, "%s | %.*s", group_key, (int)td.n, td.p);
                    if (group_skip || skipped(key)) {
                        skip_n++;
                        continue;
                    }
                    int expected = apg_get_true(test, "valid");
                    int got = -1;
                    if (schema) {
                        apg_buf db;
                        apg_buf_init(&db, &arena, 128);
                        apg_json_write(&db, apg_get(test, "data"));
                        apg_result result;
                        got = apg_schema_validate(schema, ctx, db.p, db.n, &result);
                    }
                    if (got == expected) {
                        pass++;
                    } else {
                        failed++;
                        if (verbose || shown < 60) {
                            shown++;
                            printf("FAIL %s\n    expected %s, got %s%s%s\n", key,
                                expected ? "valid" : "invalid",
                                got < 0 ? "compile error: " : (got ? "valid" : "invalid"),
                                got < 0 ? compile_err : "", "");
                        }
                    }
                }
                apg_schema_free(schema);
                apg_free(compile_err);
            }
            free(text);
            free(files[f]);
            apg_arena_reset(&arena);
        }
        free(files);
        printf("%-32s %5ld passed %4ld failed %4ld skipped\n", RUNS[r].dir, pass, failed, skip_n);
        total_pass += pass;
        total_fail += failed;
        total_skip += skip_n;
    }
    printf("%-32s %5ld passed %4ld failed %4ld skipped\n", "total", total_pass, total_fail,
        total_skip);
    int stale = 0;
    for (size_t i = 0; i < nskips; i++) {
        if (!skips[i].used) {
            printf("stale skip: %s\n", skips[i].key);
            stale = 1;
        }
    }
    apg_json_stack_free(&stack);
    apg_arena_free(&arena);
    apg_context_free(ctx);
    for (size_t i = 0; i < res.n; i++) {
        free((char*)res.items[i].uri);
        free((char*)res.items[i].json);
    }
    free(res.items);
    free(skips_text);
    free(skips);
    return (total_fail || stale) ? 1 : 0;
}
