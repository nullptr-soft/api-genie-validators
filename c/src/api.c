/* Contexts, and the schema half of the public API. */

#include <stdlib.h>

#include "context.h"

void apg_limits_init(apg_limits* l)
{
    l->scratch_bytes = (size_t)64 << 20;
    l->max_json_depth = 1000;
    l->max_ref_depth = 256;
    l->max_errors = 1000;
    l->regex_match_limit = 1000000;
    l->regex_depth_limit = 10000;
    l->regex_heap_limit_kib = 20000;
    l->regex_jit_stack = (size_t)256 << 10;
    l->max_steps_per_value = 32;
}

apg_context* apg_context_new(const apg_limits* limits)
{
    apg_context* ctx = calloc(1, sizeof(apg_context));
    if (!ctx)
        return NULL;
    if (limits)
        ctx->limits = *limits;
    else
        apg_limits_init(&ctx->limits);
    if (ctx->limits.max_json_depth == 0)
        ctx->limits.max_json_depth = 1;
    if (ctx->limits.max_json_depth > 2000)
        ctx->limits.max_json_depth = 2000;
    if (ctx->limits.max_ref_depth > 1000)
        ctx->limits.max_ref_depth = 1000;
    if (ctx->limits.scratch_bytes < 65536)
        ctx->limits.scratch_bytes = 65536;
    apg_arena_init(&ctx->scratch, 65536, ctx->limits.scratch_bytes);
    apg_regex_limits rl = { ctx->limits.regex_match_limit, ctx->limits.regex_depth_limit,
        ctx->limits.regex_heap_limit_kib, ctx->limits.regex_jit_stack };
    if (!apg_regex_scratch_init(&ctx->regex, &rl)) {
        free(ctx);
        return NULL;
    }
    return ctx;
}

void apg_context_free(apg_context* ctx)
{
    if (!ctx)
        return;
    apg_arena_free(&ctx->scratch);
    apg_json_stack_free(&ctx->json);
    apg_regex_scratch_free(&ctx->regex);
    free(ctx);
}

/* a context keeps at most this much scratch memory between calls */
#define RETAINED ((size_t)4 << 20)

void apg_context_begin(apg_context* ctx, jmp_buf* fail)
{
    if (ctx->scratch.total > RETAINED)
        apg_arena_free(&ctx->scratch);
    else
        apg_arena_reset(&ctx->scratch);
    ctx->scratch.fail = fail;
    if (ctx->json.cap > 65536)
        apg_json_stack_free(&ctx->json);
    ctx->json.n = 0;
}

void apg_context_end(apg_context* ctx)
{
    ctx->scratch.fail = NULL;
}

void apg_context_vstate(apg_context* ctx, apg_vstate* st, const apg_compiled* compiled, bool all)
{
    memset(st, 0, sizeof *st);
    st->scratch = &ctx->scratch;
    st->regex = &ctx->regex;
    st->json = &ctx->json;
    st->compiled = compiled;
    st->limits.max_depth = (int)ctx->limits.max_ref_depth;
    st->limits.max_errors = ctx->limits.max_errors;
    st->limits.steps_per_value = ctx->limits.max_steps_per_value;
    st->all = all;
}

void apg_errlist_init(apg_errlist* l, apg_arena* a)
{
    l->items = NULL;
    l->n = l->cap = 0;
    l->arena = a;
}

void apg_errlist_add(
    apg_errlist* l, const char* where, const char* location, const char* code, const char* message)
{
    if (l->n == l->cap) {
        size_t cap = l->cap ? l->cap * 2 : 8;
        apg_error* items = apg_alloc(l->arena, cap * sizeof(apg_error));
        if (l->n)
            memcpy(items, l->items, l->n * sizeof(apg_error));
        l->items = items;
        l->cap = cap;
    }
    apg_error* e = &l->items[l->n++];
    e->where = where;
    e->location = location;
    e->code = code;
    e->message = message;
    e->schema_path = NULL;
}

static const apg_error TOO_LARGE = { "body", "body", "too-large",
    "validating the message needs more memory than the validator may use", NULL };
static const apg_error TOO_LARGE_RESPONSE = { "response", "response.body", "too-large",
    "validating the message needs more memory than the validator may use", NULL };

void apg_result_too_large(apg_result* r, bool response)
{
    memset(r, 0, sizeof *r);
    r->operation = -1;
    r->status = 413;
    r->error_count = 1;
    r->errors = response ? &TOO_LARGE_RESPONSE : &TOO_LARGE;
}

void apg_free(void* p) { free(p); }

/* Copies a message to memory the caller frees. */
static char* own_message(const char* s)
{
    size_t n = strlen(s);
    char* out = malloc(n + 1);
    if (out)
        memcpy(out, s, n + 1);
    return out;
}

/* Schemas ---------------------------------------------------------------------------------------
 */

struct apg_schema {
    apg_arena arena;
    apg_compiled compiled;
    apg_node* node;
    uint32_t root_resource;
    bool all_errors;
};

void apg_schema_options_init(apg_schema_options* o)
{
    memset(o, 0, sizeof *o);
    o->schema_paths = 1;
}

void apg_schema_free(apg_schema* s)
{
    if (!s)
        return;
    apg_compiled_free(&s->compiled);
    apg_arena_free(&s->arena);
    free(s);
}

apg_schema* apg_schema_compile(
    const char* json, size_t len, const apg_schema_options* given, char** error)
{
    /* a copy: a pointer kept in a register may not survive the jump of a failed allocation */
    apg_schema_options opts;
    if (given)
        opts = *given;
    else
        apg_schema_options_init(&opts);
    const apg_schema_options* const options = &opts;
    if (error)
        *error = NULL;
    /* volatile: it is read after the jump of a failed allocation */
    apg_schema* volatile s = calloc(1, sizeof(apg_schema));
    if (!s) {
        if (error)
            *error = own_message("out of memory");
        return NULL;
    }
    apg_arena_init(&s->arena, 1 << 14, 0);
    s->compiled.arena = &s->arena;
    apg_temp* volatile t = apg_temp_new(1 << 16);
    if (!t) {
        apg_schema_free(s);
        if (error)
            *error = own_message("out of memory");
        return NULL;
    }
    apg_compiler* volatile compiler = NULL;
    jmp_buf fail;
    if (setjmp(fail)) {
        apg_compiler_free(compiler);
        apg_temp_free(t);
        apg_schema_free(s);
        if (error)
            *error = own_message("out of memory");
        return NULL;
    }
    s->arena.fail = &fail;
    t->arena.fail = &fail;
    const char* message = NULL;
    apg_dialect_id dialect = APG_2020_12;
    if (options->dialect && !apg_dialect_by_name(options->dialect, &dialect)) {
        message = apg_printf(&t->arena, "unknown dialect '%s'", options->dialect);
    }
    apg_json_options jo = { 1000, false };
    char err[160];
    apg_value* root = NULL;
    if (!message) {
        root = apg_json_parse(&t->arena, &t->stack, json, len, &jo, err, sizeof err);
        if (!root)
            message = apg_printf(&t->arena, "invalid JSON: %s", err);
    }
    apg_resource_doc* resources = NULL;
    if (!message && options->resource_count) {
        resources = apg_calloc(&t->arena, options->resource_count, sizeof(apg_resource_doc));
        for (size_t i = 0; i < options->resource_count && !message; i++) {
            const apg_resource* r = &options->resources[i];
            resources[i].uri = r->uri ? r->uri : "";
            resources[i].doc
                = apg_json_parse(&t->arena, &t->stack, r->json, r->len, &jo, err, sizeof err);
            if (!resources[i].doc)
                message = apg_printf(&t->arena, "invalid JSON in %s: %s", resources[i].uri, err);
        }
    }
    if (!message) {
        apg_compile_options co;
        memset(&co, 0, sizeof co);
        co.dialect = dialect;
        co.base_uri = options->base_uri ? options->base_uri : "";
        co.formats = options->formats == APG_FORMATS_ASSERTED ? APG_FORMATS_ASSERT
            : options->formats == APG_FORMATS_ANNOTATED       ? APG_FORMATS_ANNOTATE
                                                              : APG_FORMATS_DEFAULT;
        co.schema_paths = options->schema_paths != 0;
        co.content = true;
        co.resources = resources;
        co.resource_count = resources ? options->resource_count : 0;
        /* a reference may name a schema by its `$id` or anchor, wherever it is in the document */
        if (apg_dialect_is_modern(dialect))
            co.document = root;
        compiler = apg_compiler_new(&s->compiled, root, &co);
        const char* pointer = options->pointer ? options->pointer : "";
        apg_usage usage = options->usage == 1 ? APG_USAGE_REQUEST
            : options->usage == 2             ? APG_USAGE_RESPONSE
                                              : APG_USAGE_NONE;
        s->node = apg_compiler_compile(
            compiler, apg_str_of(pointer), usage, &s->root_resource, &message);
    }
    apg_compiler_free(compiler);
    if (message || !s->node) {
        if (error)
            *error = own_message(message ? message : "the schema can't be compiled");
        apg_temp_free(t);
        s->arena.fail = NULL;
        apg_schema_free(s);
        return NULL;
    }
    apg_temp_free(t);
    s->arena.fail = NULL;
    s->all_errors = options->all_errors != 0;
    return s;
}

static void flatten(apg_errlist* out, apg_arena* a, const apg_verr* errs, size_t n)
{
    for (size_t i = 0; i < n; i++) {
        const apg_verr* e = &errs[i];
        apg_buf path;
        apg_buf_init(&path, a, 32);
        apg_verr_path(&path, e);
        apg_errlist_add(out, NULL, apg_buf_cstr(&path), e->keyword, e->message);
        out->items[out->n - 1].schema_path = e->where;
    }
}

int apg_schema_validate(
    const apg_schema* s, apg_context* ctx, const char* json, size_t len, apg_result* result)
{
    jmp_buf fail;
    if (setjmp(fail)) {
        apg_context_end(ctx);
        apg_result_too_large(result, false);
        return 0;
    }
    apg_context_begin(ctx, &fail);
    memset(result, 0, sizeof *result);
    result->operation = -1;
    apg_errlist errs;
    apg_errlist_init(&errs, &ctx->scratch);
    apg_json_options jo = { (int)ctx->limits.max_json_depth, false };
    char err[160];
    apg_value* v = apg_json_parse(&ctx->scratch, &ctx->json, json, len, &jo, err, sizeof err);
    if (!v) {
        apg_errlist_add(&errs, NULL, "", "malformed-json", apg_strdup(&ctx->scratch, err));
        result->status = 400;
    } else {
        apg_vstate st;
        apg_context_vstate(ctx, &st, &s->compiled, s->all_errors);
        if (!apg_validate(&st, s->node, s->root_resource, v)) {
            flatten(&errs, &ctx->scratch, st.errors, st.nerrors);
            if (errs.n == 0)
                apg_errlist_add(&errs, NULL, "", "schema", "does not match the schema");
            result->status = 422;
        }
    }
    result->valid = errs.n == 0;
    result->errors = errs.items;
    result->error_count = errs.n;
    apg_context_end(ctx);
    return result->valid;
}
