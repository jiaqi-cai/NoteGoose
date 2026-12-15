#include "zip_archive.h"
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>

#define NG_BUFFER_SIZE (256U * 1024U)
#define NG_MAX_ENTRIES 20000
#define NG_MAX_NAME 1024
#define NG_MAX_DEPTH 64
#define NG_MAX_FILE (4ULL * 1024 * 1024 * 1024)
#define NG_MAX_TOTAL (16ULL * 1024 * 1024 * 1024)

static uint16_t rd16(const uint8_t *p) { return (uint16_t)(p[0] | ((uint16_t)p[1] << 8)); }
static uint32_t rd32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}
static uint64_t rd64(const uint8_t *p) { return (uint64_t)rd32(p) | ((uint64_t)rd32(p + 4) << 32); }

static int valid_utf8(const uint8_t *s, size_t n) {
    size_t i = 0;
    while (i < n) {
        uint8_t c = s[i++];
        if (c < 0x80) continue;
        int extra = 0;
        uint32_t v = 0, min = 0;
        if ((c & 0xE0) == 0xC0) { extra = 1; v = c & 0x1F; min = 0x80; }
        else if ((c & 0xF0) == 0xE0) { extra = 2; v = c & 0x0F; min = 0x800; }
        else if ((c & 0xF8) == 0xF0) { extra = 3; v = c & 0x07; min = 0x10000; }
        else return 0;
        if (i + (size_t)extra > n) return 0;
        for (int k = 0; k < extra; k++) {
            uint8_t t = s[i++];
            if ((t & 0xC0) != 0x80) return 0;
            v = (v << 6) | (t & 0x3F);
        }
        if (v < min || v > 0x10FFFF || (v >= 0xD800 && v <= 0xDFFF)) return 0;
    }
    return 1;
}

/* Return 0 for unsafe or empty components, 1 for a valid relative path. */
static int safe_name(const uint8_t *name, size_t len, char *out, size_t cap) {
    if (len == 0 || len > NG_MAX_NAME || cap < len + 1) return 0;
    if (len > 1 && name[len - 1] == '/') len--;
    if (name[0] == '/' || name[0] == '\\') return 0;
    if (!valid_utf8(name, len)) return 0;
    for (size_t i = 0; i < len; i++) {
        if (name[i] < 0x20 || name[i] == 0x7F) return 0;
    }
    size_t start = 0, depth = 0;
    for (size_t i = 0; i <= len; i++) {
        if (i == len || name[i] == '/') {
            size_t n = i - start;
            if (n == 0) return 0;
            if ((n == 1 && name[start] == '.') || (n == 2 && name[start] == '.' && name[start + 1] == '.')) return 0;
            if (++depth > NG_MAX_DEPTH) return 0;
            start = i + 1;
        } else if (name[i] == '\\') return 0;
    }
    memcpy(out, name, len);
    out[len] = 0;
    return 1;
}

static int skipped_entry(const char *name) {
    if (strncmp(name, "__MACOSX/", 9) == 0) return 1;
    const char *leaf = strrchr(name, '/');
    leaf = leaf ? leaf + 1 : name;
    if (strcmp(leaf, ".DS_Store") == 0) return 1;
    if (strncmp(leaf, "._", 2) == 0) return 1;
    return 0;
}

static int make_parents(char *path) {
    char *slash = strchr(path + 1, '/');
    while (slash) {
        *slash = 0;
        if (mkdir(path, 0755) != 0 && errno != EEXIST) return -1;
        *slash = '/';
        slash = strchr(slash + 1, '/');
    }
    return 0;
}

static int ensure_directory(char *path) {
    if (make_parents(path) != 0) return -1;
    if (mkdir(path, 0755) != 0 && errno != EEXIST) return -1;
    struct stat st;
    return stat(path, &st) == 0 && S_ISDIR(st.st_mode) ? 0 : -1;
}

static int write_all(int fd, const uint8_t *data, size_t n) {
    while (n) {
        ssize_t wrote = write(fd, data, n);
        if (wrote < 0) { if (errno == EINTR) continue; return -1; }
        data += wrote; n -= (size_t)wrote;
    }
    return 0;
}

typedef struct {
    uint64_t total;
    uint64_t max_total;
    int count;
} limiter;

static ng_zip_status extract_entry(const uint8_t *file, uint64_t file_size, uint16_t method,
                         uint64_t compressed, uint64_t uncompressed, uint64_t local_offset,
                         uint32_t expected_crc, const char *name, const char *destination,
                         uint8_t *out, ng_cancel_check cancelled, void *context) {
    if (local_offset > file_size || file_size - local_offset < 30) { return NG_ZIP_ENTRY_OFFSET; }
    const uint8_t *local = file + local_offset;
    if (rd32(local) != 0x04034b50) { return NG_ZIP_LOCAL_HEADER; }
    size_t local_name = rd16(local + 26), local_extra = rd16(local + 28);
    uint64_t data_offset = local_offset + 30 + local_name + local_extra;
    if (data_offset > file_size || compressed > file_size - data_offset) { return NG_ZIP_DATA_RANGE; }

    size_t dlen = strlen(destination), nlen = strlen(name);
    char *path = malloc(dlen + nlen + 2);
    if (!path) { return NG_ZIP_NO_MEMORY; }
    memcpy(path, destination, dlen); path[dlen] = '/'; memcpy(path + dlen + 1, name, nlen + 1);
    if (make_parents(path) != 0) { free(path); return NG_ZIP_CREATE_PARENT; }
    int fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0644);
    if (fd < 0) { int duplicate = errno == EEXIST; free(path); return duplicate ? NG_ZIP_DUPLICATE_PATH : NG_ZIP_CREATE_FILE; }

    const uint8_t *input = file + data_offset;
    uint64_t produced = 0;
    uLong crc = crc32(0L, Z_NULL, 0);
    ng_zip_status result = NG_ZIP_OK;

    if (method == 0) {
        if (compressed != uncompressed) { result = NG_ZIP_STORED_SIZE; }
        uint64_t offset = 0;
        while (result == NG_ZIP_OK && offset < compressed) {
            if (cancelled && cancelled(context)) { result = NG_ZIP_CANCELLED; break; }
            size_t chunk = (size_t)((compressed - offset) > NG_BUFFER_SIZE ? NG_BUFFER_SIZE : (compressed - offset));
            memcpy(out, input + offset, chunk);
            crc = crc32(crc, out, (uInt)chunk);
            if (write_all(fd, out, chunk) != 0) { result = NG_ZIP_WRITE; }
            offset += chunk; produced += chunk;
        }
    } else if (method == 8) {
        z_stream zs;
        memset(&zs, 0, sizeof(zs));
        if (inflateInit2(&zs, -MAX_WBITS) != Z_OK) { result = NG_ZIP_INFLATE_INIT; }
        uint64_t offset = 0;
        int done = 0;
        while (result == NG_ZIP_OK && !done) {
            if (cancelled && cancelled(context)) { result = NG_ZIP_CANCELLED; break; }
            if (zs.avail_in == 0 && offset < compressed) {
                size_t chunk = (size_t)((compressed - offset) > (1U << 20) ? (1U << 20) : (compressed - offset));
                zs.next_in = (Bytef *)(input + offset);
                zs.avail_in = (uInt)chunk;
                offset += chunk;
            }
            zs.next_out = out;
            zs.avail_out = (uInt)NG_BUFFER_SIZE;
            uInt before = zs.avail_in;
            int ret = inflate(&zs, Z_NO_FLUSH);
            size_t made = NG_BUFFER_SIZE - zs.avail_out;
            if (made) {
                crc = crc32(crc, out, (uInt)made);
                if (write_all(fd, out, made) != 0) { result = NG_ZIP_WRITE; break; }
                produced += made;
                if (produced > uncompressed || produced > NG_MAX_FILE) { result = NG_ZIP_ENTRY_LIMIT; break; }
            }
            if (ret == Z_STREAM_END) { done = 1; break; }
            if (ret != Z_OK) { result = NG_ZIP_DEFLATE_DATA; break; }
            if (made == 0 && before == zs.avail_in && offset >= compressed) { result = NG_ZIP_DEFLATE_TRUNCATED; break; }
        }
        if (result == NG_ZIP_OK && (zs.avail_in != 0 || offset < compressed)) { result = NG_ZIP_DEFLATE_TRAILING; }
        inflateEnd(&zs);
    } else {
        result = NG_ZIP_UNSUPPORTED_METHOD;
    }

    if (result == NG_ZIP_OK && produced != uncompressed) { result = NG_ZIP_ENTRY_SIZE; }
    if (result == NG_ZIP_OK && (uint32_t)crc != expected_crc) { result = NG_ZIP_CRC; }
    if (close(fd) != 0 && result == NG_ZIP_OK) { result = NG_ZIP_CLOSE; }
    if (result != NG_ZIP_OK) unlink(path);
    free(path);
    return result;
}

ng_zip_status ng_unzip_status(const char *zip_path, const char *destination, unsigned long long max_bytes,
                              ng_cancel_check cancelled, void *context) {
    if (cancelled && cancelled(context)) return NG_ZIP_CANCELLED;
    if (!zip_path || !destination) { return NG_ZIP_MISSING_PATH; }
    int fd = open(zip_path, O_RDONLY);
    if (fd < 0) { return NG_ZIP_OPEN; }
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < 22) { close(fd); return NG_ZIP_TRUNCATED; }
    uint64_t file_size = (uint64_t)st.st_size;
    if (file_size > (uint64_t)SIZE_MAX) { close(fd); return NG_ZIP_ARCHIVE_SIZE; }
    const uint8_t *file = mmap(NULL, (size_t)file_size, PROT_READ, MAP_PRIVATE, fd, 0);
    if (file == MAP_FAILED) { close(fd); return NG_ZIP_MAP; }

    ng_zip_status result = NG_ZIP_OK;
    uint8_t *out = malloc(NG_BUFFER_SIZE);
    if (!out) { result = NG_ZIP_NO_MEMORY; goto done; }
    uint64_t cd_offset = 0, cd_size = 0, count = 0;
    size_t tail = (size_t)(file_size > 65557 ? 65557 : file_size);
    const uint8_t *tailp = file + file_size - tail;
    ssize_t eocd = -1;
    for (ssize_t i = (ssize_t)tail - 22; i >= 0; i--) {
        if (rd32(tailp + i) == 0x06054b50) {
            uint16_t comment = rd16(tailp + i + 20);
            if ((size_t)i + 22 + comment == tail) { eocd = i; break; }
        }
    }
    if (eocd < 0) { result = NG_ZIP_MISSING_DIRECTORY; goto done; }
    count = rd16(tailp + eocd + 10);
    cd_size = rd32(tailp + eocd + 12);
    cd_offset = rd32(tailp + eocd + 16);
    if (count == 0xFFFF || cd_size == 0xFFFFFFFF || cd_offset == 0xFFFFFFFF) {
        uint64_t eocd_abs = file_size - tail + (uint64_t)eocd;
        if (eocd_abs < 20 || rd32(file + eocd_abs - 20) != 0x07064b50) { result = NG_ZIP_ZIP64_LOCATOR; goto done; }
        uint64_t zoff = rd64(file + eocd_abs - 20 + 8);
        if (zoff > file_size || file_size - zoff < 56 || rd32(file + zoff) != 0x06064b50) {
            result = NG_ZIP_ZIP64_DIRECTORY; goto done;
        }
        count = rd64(file + zoff + 32);
        cd_size = rd64(file + zoff + 40);
        cd_offset = rd64(file + zoff + 48);
    }
    if (count > NG_MAX_ENTRIES) { result = NG_ZIP_ENTRY_COUNT; goto done; }
    if (cd_offset > file_size || cd_size > file_size - cd_offset) { result = NG_ZIP_CENTRAL_RANGE; goto done; }

    limiter lim = { 0, max_bytes < NG_MAX_TOTAL ? max_bytes : NG_MAX_TOTAL, 0 };
    uint64_t cursor = cd_offset, end = cd_offset + cd_size;
    for (uint64_t index = 0; index < count; index++) {
        if (cancelled && cancelled(context)) { result = NG_ZIP_CANCELLED; break; }
        if (cursor > end || end - cursor < 46 || rd32(file + cursor) != 0x02014b50) { result = NG_ZIP_CENTRAL_ENTRY; break; }
        const uint8_t *c = file + cursor;
        uint32_t flags = rd16(c + 8), method = rd16(c + 10), crc = rd32(c + 16);
        uint64_t compressed = rd32(c + 20), uncompressed = rd32(c + 24);
        size_t name_len = rd16(c + 28), extra_len = rd16(c + 30), comment_len = rd16(c + 32);
        uint64_t external = rd32(c + 38), local_offset = rd32(c + 42);
        if (cursor + 46 + name_len + extra_len > end) { result = NG_ZIP_CENTRAL_NAME_RANGE; break; }
        const uint8_t *extra = c + 46 + name_len;
        size_t left = extra_len;
        while (left >= 4) {
            uint16_t id = rd16(extra), size = rd16(extra + 2);
            if ((size_t)size + 4 > left) break;
            if (id == 0x0001) {
                size_t zleft = size, zoff = 0;
                if (uncompressed == 0xFFFFFFFF && zleft >= 8) { uncompressed = rd64(extra + 4 + zoff); zoff += 8; zleft -= 8; }
                if (compressed == 0xFFFFFFFF && zleft >= 8) { compressed = rd64(extra + 4 + zoff); zoff += 8; zleft -= 8; }
                if (local_offset == 0xFFFFFFFF && zleft >= 8) { local_offset = rd64(extra + 4 + zoff); zoff += 8; zleft -= 8; }
            }
            extra += size + 4; left -= size + 4;
        }
        size_t raw_name_len = name_len + 1;
        char *name = malloc(raw_name_len);
        if (!name) { result = NG_ZIP_NO_MEMORY; break; }
        memcpy(name, c + 46, name_len); name[name_len] = 0;
        if (skipped_entry(name)) { free(name); cursor += 46 + name_len + extra_len + comment_len; continue; }
        char clean[NG_MAX_NAME + 1];
        if (!safe_name((const uint8_t *)name, name_len, clean, sizeof(clean))) {
            free(name); result = NG_ZIP_UNSAFE_PATH; break;
        }
        free(name);
        if (flags & 0x0001) { result = NG_ZIP_ENCRYPTED; break; }
        int is_dir = name_len > 0 && c[46 + name_len - 1] == '/';
        if (is_dir) {
            size_t capacity = strlen(destination) + strlen(clean) + 2;
            char *path = malloc(capacity);
            if (!path) { result = NG_ZIP_NO_MEMORY; break; }
            int written = snprintf(path, capacity, "%s/%s", destination, clean);
            if (written < 0 || (size_t)written >= capacity) {
                free(path); result = NG_ZIP_CREATE_DIRECTORY; break;
            }
            size_t plen = (size_t)written;
            while (plen > 0 && path[plen - 1] == '/') path[--plen] = 0;
            if (ensure_directory(path) != 0) { free(path); result = NG_ZIP_CREATE_DIRECTORY; break; }
            free(path);
        } else {
            if ((external >> 16) & 0xF000) {
                uint32_t mode = (uint32_t)(external >> 16);
                if ((mode & 0xF000) == 0xA000) { result = NG_ZIP_SYMLINK; break; }
            }
            if (uncompressed > NG_MAX_FILE) { result = NG_ZIP_FILE_LIMIT; break; }
            if (uncompressed > (64ULL << 20) && compressed > 0 && uncompressed / compressed > 200) {
                result = NG_ZIP_COMPRESSION_RATIO; break;
            }
            lim.total += uncompressed;
            if (lim.total > lim.max_total) { result = NG_ZIP_TOTAL_LIMIT; break; }
            if (++lim.count > NG_MAX_ENTRIES) { result = NG_ZIP_FILE_COUNT; break; }
            result = extract_entry(file, file_size, (uint16_t)method, compressed, uncompressed,
                                   local_offset, crc, clean, destination, out, cancelled, context);
            if (result != NG_ZIP_OK) break;
        }
        cursor += 46 + name_len + extra_len + comment_len;
    }
done:
    free(out);
    munmap((void *)file, (size_t)file_size);
    close(fd);
    return result;
}

int ng_unzip_cancellable(const char *zip_path, const char *destination, unsigned long long max_bytes,
                         ng_cancel_check cancelled, void *context, char **error_message) {
    ng_zip_status status = ng_unzip_status(zip_path, destination, max_bytes, cancelled, context);
    if (error_message) {
        *error_message = NULL;
        if (status != NG_ZIP_OK && status != NG_ZIP_CANCELLED) {
            char message[64];
            snprintf(message, sizeof(message), "ZIP extraction failed (code %d)", (int)status);
            *error_message = strdup(message);
        }
    }
    return (int)status;
}

int ng_unzip(const char *zip_path, const char *destination, unsigned long long max_bytes, char **error_message) {
    return ng_unzip_cancellable(zip_path, destination, max_bytes, NULL, NULL, error_message);
}
