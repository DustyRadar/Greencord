#ifndef GREENCORD_FFI_H
#define GREENCORD_FFI_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct GreencordSession GreencordSession;
typedef struct GreencordCancelToken GreencordCancelToken;

typedef void (*GreencordProgressFn)(uint64_t done_bytes, uint64_t total_bytes, void *ctx);

/* Memory helpers */
void gc_free_string(char *ptr);
void gc_free_bytes(uint8_t *ptr, size_t len);

/* Diagnostics (returns JSON string; caller frees with gc_free_string) */
char *gc_diagnose_json(void);

/* Session lifecycle */
GreencordSession *gc_session_connect(const char *serial_or_null, char **out_error_json);
void gc_session_close(GreencordSession *session);
char *gc_session_info_json(GreencordSession *session);
char *gc_session_storages_json(GreencordSession *session, char **out_error);

/* Listing & metadata */
char *gc_list_directory_json(GreencordSession *session,
                             uint32_t storage_id,
                             uint32_t parent_handle,
                             const GreencordCancelToken *cancel_token,
                             char **out_error);

/* Thumbnails & zero-copy range reads */
uint8_t *gc_get_thumbnail(GreencordSession *session,
                          uint32_t object_handle,
                          size_t *out_len,
                          char **out_error);
uint8_t *gc_read_range(GreencordSession *session,
                       uint32_t object_handle,
                       uint64_t offset,
                       uint32_t max_bytes,
                       size_t *out_len,
                       char **out_error);

/* Cancel tokens for long transfers */
GreencordCancelToken *gc_cancel_token_new(void);
void gc_cancel_token_cancel(GreencordCancelToken *token);
void gc_cancel_token_free(GreencordCancelToken *token);

/* File transfers */
int32_t gc_download_file(GreencordSession *session,
                         uint32_t object_handle,
                         uint64_t expected_size,
                         const char *dest_path,
                         const GreencordCancelToken *cancel_token,
                         GreencordProgressFn progress_cb,
                         void *progress_ctx,
                         char **out_error);

uint32_t gc_upload_file(GreencordSession *session,
                        uint32_t storage_id,
                        uint32_t parent_handle,
                        const char *filename,
                        const char *src_path,
                        const GreencordCancelToken *cancel_token,
                        GreencordProgressFn progress_cb,
                        void *progress_ctx,
                        char **out_error);

/* File mutations */
uint32_t gc_create_folder(GreencordSession *session,
                          uint32_t storage_id,
                          uint32_t parent_handle,
                          const char *name,
                          char **out_error);
int32_t gc_rename_object(GreencordSession *session,
                         uint32_t object_handle,
                         const char *new_name,
                         char **out_error);
int32_t gc_move_object(GreencordSession *session,
                       uint32_t object_handle,
                       uint32_t storage_id,
                       uint32_t new_parent_handle,
                       char **out_error);
int32_t gc_delete_object(GreencordSession *session,
                         uint32_t object_handle,
                         char **out_error);
int32_t gc_edit_object_inplace(GreencordSession *session,
                               uint32_t object_handle,
                               const char *src_path,
                               char **out_error);

#ifdef __cplusplus
}
#endif

#endif /* GREENCORD_FFI_H */
