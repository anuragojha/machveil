/* Minimal standalone zip.h shim for compiling port/src/romdata.cpp without external libzip.
 * Uncompressed .z64 / .v64 / .n64 ROM files are loaded directly by romdata.cpp without libzip.
 */
#ifndef XG2_SOFT_SHIM_ZIP_H
#define XG2_SOFT_SHIM_ZIP_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef int64_t zip_int64_t;
typedef uint64_t zip_uint64_t;

#define ZIP_RDONLY 1
#define ZIP_STAT_NAME 0x0001u
#define ZIP_STAT_SIZE 0x0004u

typedef struct zip_error { int dummy; } zip_error_t;
typedef struct zip_source { int dummy; } zip_source_t;
typedef struct zip { int dummy; } zip_t;
typedef struct zip_file { int dummy; } zip_file_t;
typedef struct zip_stat {
    uint64_t valid;
    const char* name;
    uint64_t size;
} zip_stat_t;

static inline void zip_error_init(zip_error_t* e) { if (e) e->dummy = 0; }
static inline void zip_error_fini(zip_error_t* e) { (void)e; }
static inline zip_source_t* zip_source_buffer_create(const void* d, size_t l, int f, zip_error_t* e) {
    (void)d; (void)l; (void)f; (void)e; return NULL;
}
static inline void zip_source_free(zip_source_t* s) { (void)s; }
static inline zip_t* zip_open_from_source(zip_source_t* s, int fl, zip_error_t* e) {
    (void)s; (void)fl; (void)e; return NULL;
}
static inline zip_int64_t zip_get_num_entries(zip_t* z, int fl) { (void)z; (void)fl; return 0; }
static inline int zip_stat_index(zip_t* z, zip_uint64_t i, int fl, zip_stat_t* st) {
    (void)z; (void)i; (void)fl; if (st) { st->valid = 0; st->name = NULL; st->size = 0; } return -1;
}
static inline zip_file_t* zip_fopen_index(zip_t* z, zip_uint64_t i, int fl) {
    (void)z; (void)i; (void)fl; return NULL;
}
static inline zip_int64_t zip_fread(zip_file_t* f, void* b, zip_uint64_t n) {
    (void)f; (void)b; (void)n; return -1;
}
static inline int zip_fclose(zip_file_t* f) { (void)f; return 0; }
static inline int zip_close(zip_t* z) { (void)z; return 0; }

#ifdef __cplusplus
}
#endif

#endif /* XG2_SOFT_SHIM_ZIP_H */
