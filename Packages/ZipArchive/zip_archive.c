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

static void set_error(char **out, const char *message) {
    if (out) *out = strdup(message ? message : "ZIP extraction failed");
}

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

static int extract_entry(const uint8_t *file, uint64_t file_size, const uint8_t *central,
                         size_t name_len, size_t extra_len, uint32_t flags, uint16_t method,
                         uint64_t compressed, uint64_t uncompressed, uint64_t local_offset,
                         uint32_t expected_crc, const char *name, const char *destination, char **err,
                         uint8_t *out, ng_cancel_check cancelled, void *context) {
    if (local_offset > file_size || file_size - local_offset < 30) { set_error(err, "ZIP 条目偏移无效"); return -1; }
    const uint8_t *local = file + local_offset;
    if (rd32(local) != 0x04034b50) { set_error(err, "ZIP 本地头损坏"); return -1; }
    size_t local_name = rd16(local + 26), local_extra = rd16(local + 28);
    uint64_t data_offset = local_offset + 30 + local_name + local_extra;
    if (data_offset > file_size || compressed > file_size - data_offset) { set_error(err, "ZIP 数据范围无效"); return -1; }

    size_t dlen = strlen(destination), nlen = strlen(name);
    char *path = malloc(dlen + nlen + 2);
    if (!path) { set_error(err, "内存不足"); return -1; }
    memcpy(path, destination, dlen); path[dlen] = '/'; memcpy(path + dlen + 1, name, nlen + 1);
    if (make_parents(path) != 0) { free(path); set_error(err, "无法创建 ZIP 目标目录"); return -1; }
    int fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0644);
    if (fd < 0) { free(path); set_error(err, errno == EEXIST ? "ZIP 包含重复路径" : "无法写入 ZIP 文件"); return -1; }

    const uint8_t *input = file + data_offset;
    uint64_t produced = 0;
    uLong crc = crc32(0L, Z_NULL, 0);
    int result = 0;


    if (method == 0) {
        if (compressed != uncompressed) { set_error(err, "ZIP 存储条目大小不符"); result = -1; }
        uint64_t offset = 0;
        while (result == 0 && offset < compressed) {
            if (cancelled && cancelled(context)) { result = -1; break; }
            size_t chunk = (size_t)((compressed - offset) > NG_BUFFER_SIZE ? NG_BUFFER_SIZE : (compressed - offset));
            memcpy(out, input + offset, chunk);
            crc = crc32(crc, out, (uInt)chunk);
            if (write_all(fd, out, chunk) != 0) { set_error(err, "写入 ZIP 文件失败"); result = -1; }
            offset += chunk; produced += chunk;
        }
    } else if (method == 8) {
        z_stream zs;
        memset(&zs, 0, sizeof(zs));
        if (inflateInit2(&zs, -MAX_WBITS) != Z_OK) { set_error(err, "无法初始化解压器"); result = -1; }
        uint64_t offset = 0;
        int done = 0;
        while (result == 0 && !done) {
            if (cancelled && cancelled(context)) { result = -1; break; }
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
                if (write_all(fd, out, made) != 0) { set_error(err, "写入 ZIP 文件失败"); result = -1; break; }
                produced += made;
                if (produced > uncompressed || produced > NG_MAX_FILE) { set_error(err, "ZIP 条目解压后过大"); result = -1; break; }
            }
            if (ret == Z_STREAM_END) { done = 1; break; }
            if (ret != Z_OK) { set_error(err, "ZIP 压缩数据损坏"); result = -1; break; }
            if (made == 0 && before == zs.avail_in && offset >= compressed) { set_error(err, "ZIP 压缩数据提前结束"); result = -1; break; }
        }
        if (result == 0 && (zs.avail_in != 0 || offset < compressed)) { set_error(err, "ZIP 压缩数据含有尾随字节"); result = -1; }
        inflateEnd(&zs);
    } else {
        set_error(err, "ZIP 使用了不支持的压缩方式");
        result = -1;
    }

    if (result == 0 && produced != uncompressed) { set_error(err, "ZIP 条目大小校验失败"); result = -1; }
    if (result == 0 && (uint32_t)crc != expected_crc) { set_error(err, "ZIP 条目校验失败"); result = -1; }
    if (close(fd) != 0 && result == 0) { set_error(err, "关闭 ZIP 文件失败"); result = -1; }
    if (result != 0) unlink(path);
    free(path);
    return result;
}

int ng_unzip(const char *zip_path, const char *destination, unsigned long long max_bytes, char **error_message) {
    return ng_unzip_cancellable(zip_path, destination, max_bytes, NULL, NULL, error_message);
}

int ng_unzip_cancellable(const char *zip_path, const char *destination, unsigned long long max_bytes,
                         ng_cancel_check cancelled, void *context, char **error_message) {
    if (error_message) *error_message = NULL;
    if (cancelled && cancelled(context)) return -1;
    if (!zip_path || !destination) { set_error(error_message, "缺少 ZIP 路径"); return -1; }
    int fd = open(zip_path, O_RDONLY);
    if (fd < 0) { set_error(error_message, "无法读取 ZIP"); return -1; }
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < 22) { close(fd); set_error(error_message, "ZIP 文件不完整"); return -1; }
    uint64_t file_size = (uint64_t)st.st_size;
    if (file_size > (uint64_t)SIZE_MAX) { close(fd); set_error(error_message, "ZIP 文件过大"); return -1; }
    const uint8_t *file = mmap(NULL, (size_t)file_size, PROT_READ, MAP_PRIVATE, fd, 0);
    if (file == MAP_FAILED) { close(fd); set_error(error_message, "无法映射 ZIP 文件"); return -1; }

    int result = 0;
    uint8_t *out = malloc(NG_BUFFER_SIZE);
    if (!out) { set_error(error_message, "内存不足"); result = -1; goto done; }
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
    if (eocd < 0) { result = -1; set_error(error_message, "找不到 ZIP 中央目录"); goto done; }
    count = rd16(tailp + eocd + 10);
    cd_size = rd32(tailp + eocd + 12);
    cd_offset = rd32(tailp + eocd + 16);
    if (count == 0xFFFF || cd_size == 0xFFFFFFFF || cd_offset == 0xFFFFFFFF) {
        uint64_t eocd_abs = file_size - tail + (uint64_t)eocd;
        if (eocd_abs < 20 || rd32(file + eocd_abs - 20) != 0x07064b50) { result = -1; set_error(error_message, "ZIP64 定位器缺失"); goto done; }
        uint64_t zoff = rd64(file + eocd_abs - 20 + 8);
        if (zoff > file_size || file_size - zoff < 56 || rd32(file + zoff) != 0x06064b50) {
            result = -1; set_error(error_message, "ZIP64 中央目录损坏"); goto done;
        }
        count = rd64(file + zoff + 32);
        cd_size = rd64(file + zoff + 40);
        cd_offset = rd64(file + zoff + 48);
    }
    if (count > NG_MAX_ENTRIES) { result = -1; set_error(error_message, "ZIP 条目过多"); goto done; }
    if (cd_offset > file_size || cd_size > file_size - cd_offset) { result = -1; set_error(error_message, "ZIP 中央目录范围无效"); goto done; }

    limiter lim = { 0, max_bytes < NG_MAX_TOTAL ? max_bytes : NG_MAX_TOTAL, 0 };
    uint64_t cursor = cd_offset, end = cd_offset + cd_size;
    for (uint64_t index = 0; index < count; index++) {
        if (cancelled && cancelled(context)) { result = -1; break; }
        if (cursor > end || end - cursor < 46 || rd32(file + cursor) != 0x02014b50) { result = -1; set_error(error_message, "ZIP 中央目录条目损坏"); break; }
        const uint8_t *c = file + cursor;
        uint32_t flags = rd16(c + 8), method = rd16(c + 10), crc = rd32(c + 16);
        uint64_t compressed = rd32(c + 20), uncompressed = rd32(c + 24);
        size_t name_len = rd16(c + 28), extra_len = rd16(c + 30), comment_len = rd16(c + 32);
        uint64_t external = rd32(c + 38), local_offset = rd32(c + 42);
        if (cursor + 46 + name_len + extra_len > end) { result = -1; set_error(error_message, "ZIP 中央目录名称越界"); break; }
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
        if (!name) { result = -1; set_error(error_message, "内存不足"); break; }
        memcpy(name, c + 46, name_len); name[name_len] = 0;
        if (skipped_entry(name)) { free(name); cursor += 46 + name_len + extra_len + comment_len; continue; }
        char clean[NG_MAX_NAME + 1];
        if (!safe_name((const uint8_t *)name, name_len, clean, sizeof(clean))) {
            free(name); result = -1; set_error(error_message, "ZIP 包含不安全的路径或文件名"); break;
        }
        free(name);
        if (flags & 0x0001) { result = -1; set_error(error_message, "不支持加密 ZIP"); break; }
        int is_dir = name_len > 0 && c[46 + name_len - 1] == '/';
        if (is_dir) {
            size_t capacity = strlen(destination) + strlen(clean) + 2;
            char *path = malloc(capacity);
            if (!path) { result = -1; set_error(error_message, "内存不足"); break; }
            int written = snprintf(path, capacity, "%s/%s", destination, clean);
            if (written < 0 || (size_t)written >= capacity) {
                free(path); result = -1; set_error(error_message, "无法创建 ZIP 目录"); break;
            }
            size_t plen = (size_t)written;
            while (plen > 0 && path[plen - 1] == '/') path[--plen] = 0;
            if (ensure_directory(path) != 0) { free(path); result = -1; set_error(error_message, "无法创建 ZIP 目录"); break; }
            free(path);
        } else {
            if ((external >> 16) & 0xF000) {
                uint32_t mode = (uint32_t)(external >> 16);
                if ((mode & 0xF000) == 0xA000) { result = -1; set_error(error_message, "ZIP 包含符号链接"); break; }
            }
            if (uncompressed > NG_MAX_FILE) { result = -1; set_error(error_message, "ZIP 单个文件过大"); break; }
            if (uncompressed > (64ULL << 20) && compressed > 0 && uncompressed / compressed > 200) {
                result = -1; set_error(error_message, "ZIP 压缩比异常"); break;
            }
            lim.total += uncompressed;
            if (lim.total > lim.max_total) { result = -1; set_error(error_message, "ZIP 解压总量超过限制"); break; }
            if (++lim.count > NG_MAX_ENTRIES) { result = -1; set_error(error_message, "ZIP 文件过多"); break; }
            if (extract_entry(file, file_size, c, name_len, extra_len, flags, (uint16_t)method,
                              compressed, uncompressed, local_offset, crc, clean, destination, error_message, out, cancelled, context) != 0) {
                result = -1; break;
            }
        }
        cursor += 46 + name_len + extra_len + comment_len;
    }
done:
    free(out);
    munmap((void *)file, (size_t)file_size);
    close(fd);
    return result;
}
