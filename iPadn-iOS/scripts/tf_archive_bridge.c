/* iPadn's historical TFSINF ABI, implemented against the pinned libzip headers.
 * Handles and returned member names are owned by libzip; read buffers by caller.
 * No account, network or filesystem extraction is performed here. */
#include <zip.h>
#include <stdint.h>
#include <limits.h>
#include <stdlib.h>
#include <stdio.h>

static _Thread_local char tf_error[512];
static int32_t fail(const char *message) {
    snprintf(tf_error, sizeof(tf_error), "%s", message ? message : "ZIP operation failed");
    return 0;
}
static void open_error(int code) {
    zip_error_t error;
    zip_error_init_with_code(&error, code);
    fail(zip_error_strerror(&error));
    zip_error_fini(&error);
}
const char *tf_last_error(void) { return tf_error; }
void tf_free(void *buffer) { free(buffer); }

void *tf_zip_open_read(const char *path) {
    tf_error[0] = 0;
    if (!path) { fail("Missing archive path"); return NULL; }
    int code = 0;
    zip_t *archive = zip_open(path, ZIP_RDONLY | ZIP_CHECKCONS, &code);
    if (!archive) { open_error(code); return NULL; }
    zip_int64_t count = zip_get_num_entries(archive, 0);
    if (count < 0 || count > INT32_MAX) {
        fail("ZIP member count exceeds TFSINF ABI");
        zip_discard(archive);
        return NULL;
    }
    return archive;
}
void tf_zip_close_read(void *handle) { if (handle) zip_discard(handle); }
int32_t tf_zip_count(void *handle) {
    if (!handle) { fail("Missing ZIP handle"); return -1; }
    zip_int64_t count = zip_get_num_entries(handle, 0);
    if (count < 0 || count > INT32_MAX) { fail("Invalid ZIP member count"); return -1; }
    return (int32_t)count;
}
const char *tf_zip_name(void *handle, uint32_t index) {
    if (!handle) { fail("Missing ZIP handle"); return NULL; }
    const char *name = zip_get_name(handle, index, 0);
    if (!name) fail(zip_strerror(handle));
    return name;
}
int32_t tf_zip_read(void *handle, const char *entry, uint8_t **data, uint32_t *size) {
    if (data) *data = NULL;
    if (size) *size = 0;
    tf_error[0] = 0;
    if (!handle || !entry || !data || !size) return fail("Missing ZIP read argument");
    zip_stat_t stat;
    zip_stat_init(&stat);
    if (zip_stat(handle, entry, 0, &stat) != 0) return fail(zip_strerror(handle));
    if (!(stat.valid & ZIP_STAT_SIZE) || stat.size > UINT32_MAX || stat.size > SIZE_MAX)
        return fail("ZIP member size exceeds TFSINF ABI");
    zip_file_t *file = zip_fopen(handle, entry, 0);
    if (!file) return fail(zip_strerror(handle));
    uint8_t *buffer = malloc(stat.size ? (size_t)stat.size : 1);
    if (!buffer) { zip_fclose(file); return fail("ZIP read allocation failed"); }
    zip_uint64_t offset = 0;
    while (offset < stat.size) {
        zip_int64_t count = zip_fread(file, buffer + (size_t)offset, stat.size - offset);
        if (count <= 0) {
            fail(count < 0 ? zip_file_strerror(file) : "Truncated ZIP member");
            zip_fclose(file); free(buffer); return 0;
        }
        offset += (zip_uint64_t)count;
    }
    /* Read through EOF so CRC/decompression errors cannot be hidden at the end. */
    uint8_t extra;
    zip_int64_t count = zip_fread(file, &extra, 1);
    if (count != 0) {
        fail(count < 0 ? zip_file_strerror(file) : "ZIP member exceeds declared size");
        zip_fclose(file); free(buffer); return 0;
    }
    if (zip_fclose(file) != 0) { free(buffer); return fail("ZIP member close failed"); }
    *data = buffer;
    *size = (uint32_t)stat.size;
    return 1;
}
int32_t tf_add_sinf(const char *path, const char *entry, const uint8_t *data, uint32_t size) {
    tf_error[0] = 0;
    if (!path || !entry || !data || !size) return fail("Missing SINF write argument");
    int code = 0;
    zip_t *archive = zip_open(path, ZIP_CHECKCONS, &code);
    if (!archive) { open_error(code); return 0; }
    zip_source_t *source = zip_source_buffer(archive, data, size, 0);
    if (!source) { fail(zip_strerror(archive)); zip_discard(archive); return 0; }
    zip_int64_t index = zip_name_locate(archive, entry, 0);
    int result = index >= 0
        ? zip_file_replace(archive, (zip_uint64_t)index, source, 0)
        : (zip_file_add(archive, entry, source, ZIP_FL_ENC_UTF_8) < 0 ? -1 : 0);
    if (result < 0) {
        fail(zip_strerror(archive)); zip_source_free(source); zip_discard(archive); return 0;
    }
    /* libzip keeps the source until this synchronous commit has finished. On
     * failure discard releases it; the Swift caller still owns the input bytes. */
    if (zip_close(archive) != 0) {
        fail(zip_strerror(archive)); zip_discard(archive); return 0;
    }
    return 1;
}
