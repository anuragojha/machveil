/* apps/iOS-Duo/NativeBridge/include/zip.h
 * Self-contained PKZIP in-memory reader backed by iOS system <zlib.h> with strict directory,
 * stream-consumption, and IEEE CRC-32 validation so engine/xg2-decomp/port/src/romdata.cpp
 * compiles untouched with zero Homebrew libzip dylib dependency.
 */
#ifndef XG2_IOS_ZIP_SHIM_H
#define XG2_IOS_ZIP_SHIM_H

#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <zlib.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef int64_t zip_int64_t;
typedef uint64_t zip_uint64_t;

#define ZIP_RDONLY 1
#define ZIP_STAT_NAME 0x0001u
#define ZIP_STAT_SIZE 0x0004u

typedef struct zip_error {
    int code;
} zip_error_t;

typedef struct zip_stat {
    uint64_t valid;
    const char* name;
    uint64_t size;
} zip_stat_t;

typedef struct zip_source {
    const uint8_t* data;
    size_t len;
    int freep;
} zip_source_t;

typedef struct xg2_zip_entry {
    uint16_t method;
    uint32_t expected_crc32;
    uint32_t comp_size;
    uint32_t uncomp_size;
    size_t data_offset;
    char* name;
} xg2_zip_entry_t;

typedef struct zip {
    zip_source_t* src;
    xg2_zip_entry_t* entries;
    size_t count;
} zip_t;

static inline void xg2_zip_free_entries(zip_t* z) {
    if (!z || !z->entries) return;
    for (size_t i = 0; i < z->count; i++) {
        free(z->entries[i].name);
    }
    free(z->entries);
    z->entries = NULL;
    z->count = 0;
}

typedef struct zip_file {
    uint8_t* buf;
    size_t size;
    size_t pos;
} zip_file_t;

static inline uint16_t xg2_zip_le16(const uint8_t* p) {
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}

static inline uint32_t xg2_zip_le32(const uint8_t* p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static inline void zip_error_init(zip_error_t* err) {
    if (err) err->code = 0;
}

static inline void zip_error_fini(zip_error_t* err) {
    if (err) err->code = 0;
}

static inline zip_source_t* zip_source_buffer_create(const void* data, zip_uint64_t len, int freep, zip_error_t* err) {
    (void)err;
    if (!data || len == 0 || len > (zip_uint64_t)SIZE_MAX) return NULL;
    zip_source_t* s = (zip_source_t*)calloc(1, sizeof(zip_source_t));
    if (!s) return NULL;
    s->data = (const uint8_t*)data;
    s->len = (size_t)len;
    s->freep = freep;
    return s;
}

static inline void zip_source_free(zip_source_t* src) {
    if (!src) return;
    if (src->freep && src->data) {
        free((void*)src->data);
    }
    free(src);
}

static inline zip_t* zip_open_from_source(zip_source_t* src, int flags, zip_error_t* err) {
    (void)flags;
    (void)err;
    if (!src || !src->data || src->len < 22) return NULL;

    /* Locate End of Central Directory (EOCD: PK\x05\x06) near end of buffer */
    const uint8_t* d = src->data;
    const size_t len = src->len;
    const size_t minOff = (len > 65557u) ? (len - 65557u) : 0u;
    size_t eocdOff = (size_t)-1;
    for (size_t pos = len - 22; ; pos--) {
        if (d[pos] == 0x50 && d[pos + 1] == 0x4B && d[pos + 2] == 0x05 && d[pos + 3] == 0x06) {
            const uint16_t commentLen = xg2_zip_le16(d + pos + 20);
            if (pos + 22u + (size_t)commentLen == len) {
                eocdOff = pos;
                break;
            }
        }
        if (pos == minOff) break;
    }
    if (eocdOff == (size_t)-1) return NULL;

    const uint16_t diskNo = xg2_zip_le16(d + eocdOff + 4);
    const uint16_t cdDiskNo = xg2_zip_le16(d + eocdOff + 6);
    const uint16_t diskEntries = xg2_zip_le16(d + eocdOff + 8);
    const uint16_t numEntries = xg2_zip_le16(d + eocdOff + 10);
    const uint32_t cdSize = xg2_zip_le32(d + eocdOff + 12);
    const uint32_t cdOff = xg2_zip_le32(d + eocdOff + 16);
    if (diskNo != 0 || cdDiskNo != 0 || diskEntries != numEntries || numEntries > 512u) return NULL;
    if ((uint64_t)cdOff + (uint64_t)cdSize > (uint64_t)eocdOff) return NULL;

    zip_t* z = (zip_t*)calloc(1, sizeof(zip_t));
    if (!z) return NULL;
    z->src = src;
    if (numEntries > 0) {
        z->entries = (xg2_zip_entry_t*)calloc(numEntries, sizeof(xg2_zip_entry_t));
        if (!z->entries) {
            free(z);
            return NULL;
        }
    }

    const size_t cdEnd = (size_t)cdOff + (size_t)cdSize;
    size_t cur = cdOff;
    size_t parsed = 0;
    while (parsed < numEntries) {
        if (cur + 46u > cdEnd || xg2_zip_le32(d + cur) != 0x02014B50u) {
            xg2_zip_free_entries(z);
            free(z);
            return NULL;
        }
        const uint16_t gpFlags = xg2_zip_le16(d + cur + 8);
        const uint16_t method = xg2_zip_le16(d + cur + 10);
        const uint32_t expectedCrc = xg2_zip_le32(d + cur + 16);
        const uint32_t csize = xg2_zip_le32(d + cur + 20);
        const uint32_t usize = xg2_zip_le32(d + cur + 24);
        const uint16_t fnLen = xg2_zip_le16(d + cur + 28);
        const uint16_t exLen = xg2_zip_le16(d + cur + 30);
        const uint16_t cmLen = xg2_zip_le16(d + cur + 32);
        const uint32_t lfhOff = xg2_zip_le32(d + cur + 42);
        const size_t entryAdvance = 46u + (size_t)fnLen + (size_t)exLen + (size_t)cmLen;
        if ((gpFlags & 0x0001u) != 0 || cur + entryAdvance > cdEnd) {
            xg2_zip_free_entries(z);
            free(z);
            return NULL;
        }
        char* entryName = (char*)malloc((size_t)fnLen + 1u);
        if (!entryName) {
            xg2_zip_free_entries(z);
            free(z);
            return NULL;
        }
        if (fnLen > 0) memcpy(entryName, d + cur + 46u, fnLen);
        entryName[fnLen] = '\0';
        cur += entryAdvance;

        if ((uint64_t)lfhOff + 30u > (uint64_t)cdOff || xg2_zip_le32(d + lfhOff) != 0x04034B50u) {
            free(entryName);
            xg2_zip_free_entries(z);
            free(z);
            return NULL;
        }
        const uint16_t lFnLen = xg2_zip_le16(d + lfhOff + 26);
        const uint16_t lExLen = xg2_zip_le16(d + lfhOff + 28);
        const uint64_t dataOff64 = (uint64_t)lfhOff + 30ull + (uint64_t)lFnLen + (uint64_t)lExLen;
        if (dataOff64 + (uint64_t)csize > (uint64_t)cdOff) {
            free(entryName);
            xg2_zip_free_entries(z);
            free(z);
            return NULL;
        }

        z->entries[z->count].method = method;
        z->entries[z->count].expected_crc32 = expectedCrc;
        z->entries[z->count].comp_size = csize;
        z->entries[z->count].uncomp_size = usize;
        z->entries[z->count].data_offset = (size_t)dataOff64;
        z->entries[z->count].name = entryName;
        z->count++;
        parsed++;
    }

    if (cur != cdEnd) {
        xg2_zip_free_entries(z);
        free(z);
        return NULL;
    }
    return z;
}

static inline zip_int64_t zip_get_num_entries(zip_t* z, int flags) {
    (void)flags;
    return z ? (zip_int64_t)z->count : 0;
}

static inline int zip_stat_index(zip_t* z, zip_uint64_t idx, int flags, zip_stat_t* st) {
    (void)flags;
    if (!z || !st || idx >= z->count) return -1;
    st->valid = ZIP_STAT_NAME | ZIP_STAT_SIZE;
    st->name = z->entries[idx].name;
    st->size = z->entries[idx].uncomp_size;
    return 0;
}

static inline zip_file_t* zip_fopen_index(zip_t* z, zip_uint64_t idx, int flags) {
    (void)flags;
    if (!z || idx >= z->count) return NULL;
    const xg2_zip_entry_t* e = &z->entries[idx];
    if (e->uncomp_size == 0 || e->uncomp_size > 32u * 1024u * 1024u) return NULL;

    uint8_t* out = (uint8_t*)malloc(e->uncomp_size);
    if (!out) return NULL;

    const uint8_t* srcBytes = z->src->data + e->data_offset;
    if (e->method == 0) {
        if (e->comp_size != e->uncomp_size) {
            free(out);
            return NULL;
        }
        memcpy(out, srcBytes, e->uncomp_size);
    } else if (e->method == 8) {
        if (e->comp_size == 0) {
            free(out);
            return NULL;
        }
        z_stream strm;
        memset(&strm, 0, sizeof(strm));
        strm.next_in = (Bytef*)srcBytes;
        strm.avail_in = (uInt)e->comp_size;
        strm.next_out = (Bytef*)out;
        strm.avail_out = (uInt)e->uncomp_size;
        if (inflateInit2(&strm, -MAX_WBITS) != Z_OK) {
            free(out);
            return NULL;
        }
        const int rc = inflate(&strm, Z_FINISH);
        inflateEnd(&strm);
        if (rc != Z_STREAM_END || strm.avail_in != 0 || strm.avail_out != 0) {
            free(out);
            return NULL;
        }
    } else {
        free(out);
        return NULL;
    }

    const uLong actualCrc = crc32(0L, (const Bytef*)out, (uInt)e->uncomp_size);
    if ((uint32_t)actualCrc != e->expected_crc32) {
        free(out);
        return NULL;
    }

    zip_file_t* f = (zip_file_t*)calloc(1, sizeof(zip_file_t));
    if (!f) {
        free(out);
        return NULL;
    }
    f->buf = out;
    f->size = e->uncomp_size;
    f->pos = 0;
    return f;
}

static inline zip_int64_t zip_fread(zip_file_t* f, void* dst, zip_uint64_t nbytes) {
    if (!f || !dst) return -1;
    const size_t avail = (f->pos < f->size) ? (f->size - f->pos) : 0;
    const size_t toCopy = (nbytes < avail) ? (size_t)nbytes : avail;
    if (toCopy > 0) {
        memcpy(dst, f->buf + f->pos, toCopy);
        f->pos += toCopy;
    }
    return (zip_int64_t)toCopy;
}

static inline int zip_fclose(zip_file_t* f) {
    if (!f) return -1;
    free(f->buf);
    free(f);
    return 0;
}

static inline int zip_close(zip_t* z) {
    if (!z) return -1;
    xg2_zip_free_entries(z);
    zip_source_free(z->src);
    free(z);
    return 0;
}

#ifdef __cplusplus
}
#endif

#endif /* XG2_IOS_ZIP_SHIM_H */
