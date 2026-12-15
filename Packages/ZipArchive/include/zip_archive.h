#ifndef NG_ZIP_ARCHIVE_H
#define NG_ZIP_ARCHIVE_H
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef int (*ng_cancel_check)(void *context);
/// Stable results. Values are part of the C interface, independent of locale.
typedef enum ng_zip_status {
    NG_ZIP_OK = 0,
    NG_ZIP_CANCELLED = 1,
    NG_ZIP_CENTRAL_NAME_RANGE = 2,
    NG_ZIP_CENTRAL_ENTRY = 3,
    NG_ZIP_CENTRAL_RANGE = 4,
    NG_ZIP_UNSUPPORTED_METHOD = 5,
    NG_ZIP_UNSAFE_PATH = 6,
    NG_ZIP_SYMLINK = 7,
    NG_ZIP_FILE_LIMIT = 8,
    NG_ZIP_DEFLATE_TRAILING = 9,
    NG_ZIP_DEFLATE_DATA = 10,
    NG_ZIP_DEFLATE_TRUNCATED = 11,
    NG_ZIP_COMPRESSION_RATIO = 12,
    NG_ZIP_STORED_SIZE = 13,
    NG_ZIP_DATA_RANGE = 14,
    NG_ZIP_TRUNCATED = 15,
    NG_ZIP_FILE_COUNT = 16,
    NG_ZIP_ARCHIVE_SIZE = 17,
    NG_ZIP_LOCAL_HEADER = 18,
    NG_ZIP_ENTRY_OFFSET = 19,
    NG_ZIP_ENTRY_SIZE = 20,
    NG_ZIP_CRC = 21,
    NG_ZIP_ENTRY_LIMIT = 22,
    NG_ZIP_ENTRY_COUNT = 23,
    NG_ZIP_TOTAL_LIMIT = 24,
    NG_ZIP_ZIP64_DIRECTORY = 25,
    NG_ZIP_ZIP64_LOCATOR = 26,
    NG_ZIP_ENCRYPTED = 27,
    NG_ZIP_CLOSE = 28,
    NG_ZIP_NO_MEMORY = 29,
    NG_ZIP_WRITE = 30,
    NG_ZIP_MISSING_DIRECTORY = 31,
    NG_ZIP_CREATE_DIRECTORY = 32,
    NG_ZIP_CREATE_PARENT = 33,
    NG_ZIP_INFLATE_INIT = 34,
    NG_ZIP_MAP = 35,
    NG_ZIP_OPEN = 36,
    NG_ZIP_MISSING_PATH = 37,
    NG_ZIP_DUPLICATE_PATH = 38,
    NG_ZIP_CREATE_FILE = 39,
} ng_zip_status;

/// The callback and context are borrowed only during this synchronous call.
ng_zip_status ng_unzip_status(const char *zip_path, const char *destination, unsigned long long max_bytes,
                              ng_cancel_check cancelled, void *context);

/// Compatibility entry points return zero or an ng_zip_status error code.
/// Optional diagnostic text is malloc'd. The caller frees it.
int ng_unzip_cancellable(const char *zip_path, const char *destination, unsigned long long max_bytes,
                         ng_cancel_check cancelled, void *context, char **error_message);

int ng_unzip(const char *zip_path, const char *destination, unsigned long long max_bytes, char **error_message);

#ifdef __cplusplus
}
#endif
#endif
