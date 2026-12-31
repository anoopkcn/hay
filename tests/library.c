#include <hay.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>

#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "Failed at line %d: %s\n", __LINE__, #expr); return 1; } } while (0)

static hay_bytes bytes(const char *text) {
    return (hay_bytes){text, strlen(text)};
}

struct result {
    size_t calls;
    uint64_t id;
    int valid;
};

static int first(void *context, const hay_hit *hit) {
    struct result *r = context;
    r->calls++;
    r->id = hit->id;
    r->valid = hit->text.len && hit->column > 0;
    if (hit->positions_len) {
        r->valid &= hit->score > 0 && hit->positions[0] + 1 == hit->column;
    } else {
        r->valid &= hit->start + 1 == hit->column && hit->end > hit->start;
    }
    return 0;
}

static void handler(int number) {
    (void)number;
}

int main(void) {
    CHECK(signal(SIGPIPE, handler) != SIG_ERR);
    hay_engine *engine = NULL;
    hay_index *index = NULL;
    hay_session *session = NULL;
    hay_options o = {.query = bytes("main.zig")};
    struct result result = {0};
    CHECK(hay_engine_create(3, &engine) == HAY_OK && engine);
    CHECK(signal(SIGPIPE, handler) == handler);
    CHECK(hay_find_files(engine, bytes("src"), &o, first, &result) == HAY_OK);
    CHECK(result.calls == 1 && result.valid);
    o.query = bytes("pub fn [a-z]+");
    o.mode = HAY_REGEX;
    CHECK(hay_grep(engine, bytes("src"), &o, first, &result) == HAY_OK);
    CHECK(result.calls == 2 && result.valid);
    o.query = bytes("(");
    CHECK(hay_grep(engine, bytes("src"), &o, first, &result) == HAY_INVALID_QUERY);
    CHECK(hay_index_create(engine, &index) == HAY_OK && index);
    CHECK(hay_engine_destroy(engine) == HAY_BUSY);
    CHECK(hay_index_add(index, 1, bytes("two\nlines")) == HAY_INVALID_ARGUMENT);
    CHECK(hay_index_add(index, UINT64_MAX, bytes("Open Settings")) == HAY_OK);
    CHECK(hay_index_add(index, 2, bytes("Save Settings")) == HAY_OK);
    o.query = bytes("opst");
    o.mode = HAY_FUZZY;
    CHECK(hay_index_search(index, &o, first, &result) == HAY_OK);
    CHECK(result.calls == 3 && result.valid && result.id == UINT64_MAX);
    CHECK(hay_session_create(index, &session) == HAY_OK && session);
    CHECK(hay_index_destroy(index) == HAY_BUSY);
    CHECK(hay_index_search(index, &o, first, &result) == HAY_BUSY);
    for (size_t i = 0; i < 10; i++) {
        o.query = bytes(i % 2 ? "sav" : "sa");
        CHECK(hay_session_search(session, &o, first, &result) == HAY_OK);
        CHECK(result.calls == i + 4 && result.valid && result.id == 2);
    }
    hay_engine_cancel(engine);
    CHECK(hay_session_search(session, &o, first, &result) == HAY_CANCELED);
    hay_engine_reset(engine);
    o.mode = HAY_LITERAL;
    o.ignore_case = 1;
    CHECK(hay_session_search(session, &o, first, &result) == HAY_OK);
    CHECK(result.calls == 14 && result.valid && result.id == 2);
    o.query = (hay_bytes){NULL, 4};
    CHECK(hay_session_search(session, &o, first, &result) == HAY_INVALID_ARGUMENT);
    hay_session_destroy(session);
    CHECK(hay_index_destroy(index) == HAY_OK);
    CHECK(hay_engine_destroy(engine) == HAY_OK);
    CHECK(signal(SIGPIPE, SIG_DFL) == handler);
    return 0;
}
