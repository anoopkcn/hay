#include <hay.h>
#include <stdio.h>
#include <string.h>

static hay_bytes bytes(const char *text) {
    return (hay_bytes){text, strlen(text)};
}

static int print_match(void *context, const hay_hit *hit) {
    FILE *out = context;
    fwrite(hit->path.ptr, 1, hit->path.len, out);
    fprintf(out, ":%llu:%zu: ", (unsigned long long)hit->line, hit->column);
    fwrite(hit->text.ptr, 1, hit->text.len, out);
    fputc('\n', out);
    return 1;
}

int main(void) {
    hay_engine *engine = NULL;
    if (hay_engine_create(4, &engine) != HAY_OK) return 1;
    hay_options options = {.query = bytes("^pub fn main"), .mode = HAY_REGEX};
    hay_status status = hay_grep(engine, bytes("src"), &options, print_match, stdout);
    hay_engine_destroy(engine);
    return status == HAY_OK ? 0 : 1;
}
