#ifndef LIBHAY_H
#define LIBHAY_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct hay_engine hay_engine;
typedef struct hay_index hay_index;
typedef struct hay_session hay_session;

typedef enum {
    HAY_OK,
    HAY_INVALID_ARGUMENT,
    HAY_INVALID_QUERY,
    HAY_OUT_OF_MEMORY,
    HAY_CANCELED,
    HAY_IO_ERROR,
    HAY_BUSY
} hay_status;

typedef enum { HAY_LITERAL, HAY_REGEX, HAY_FUZZY } hay_mode;
typedef enum { HAY_TEXT, HAY_PATH, HAY_HISTORY } hay_ranking;

typedef struct {
    const char *ptr;
    size_t len;
} hay_bytes;

typedef struct {
    hay_bytes query;
    size_t limit;
    size_t max_file_size;
    int mode;
    int ranking;
    int ignore_case;
    int hidden;
    int no_ignore;
} hay_options;

typedef struct {
    hay_bytes path;
    hay_bytes text;
    uint64_t id;
    uint64_t line;
    size_t column;
    uint32_t score;
    size_t start;
    size_t end;
    const uint32_t *positions;
    size_t positions_len;
} hay_hit;

typedef int (*hay_visitor)(void *context, const hay_hit *hit);

hay_status hay_engine_create(size_t threads, hay_engine **out);
hay_status hay_engine_destroy(hay_engine *engine);
void hay_engine_cancel(hay_engine *engine);
void hay_engine_reset(hay_engine *engine);
hay_status hay_find_files(hay_engine *engine, hay_bytes root, const hay_options *options, hay_visitor visit, void *context);
hay_status hay_grep(hay_engine *engine, hay_bytes root, const hay_options *options, hay_visitor visit, void *context);

hay_status hay_index_create(hay_engine *engine, hay_index **out);
hay_status hay_index_destroy(hay_index *index);
hay_status hay_index_add(hay_index *index, uint64_t id, hay_bytes text);
hay_status hay_index_search(hay_index *index, const hay_options *options, hay_visitor visit, void *context);
hay_status hay_session_create(hay_index *index, hay_session **out);
void hay_session_destroy(hay_session *session);
hay_status hay_session_search(hay_session *session, const hay_options *options, hay_visitor visit, void *context);

#ifdef __cplusplus
}
#endif

#endif
