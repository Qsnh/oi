/* libharness — embed the oi agent kernel over a C ABI.
 *
 * All returned strings are malloc'd; release them with oi_free().
 * oi_prompt() blocks for the whole turn; call oi_cancel() from another
 * thread to stop it. A handle must be used from one thread at a time.
 *
 * Shell and MCP children run under the OS sandbox only when the kernel can
 * re-execute an oi binary as its sandbox helper: set OI_SANDBOX_HELPER to the
 * path of `oi`. With sandbox "require" and no helper, shell calls are denied.
 */
#ifndef OI_H
#define OI_H
#ifdef __cplusplus
extern "C" {
#endif

typedef void oi_kernel;

enum oi_event_kind {
    OI_TEXT = 0, OI_THINKING = 1, OI_TOOL_CALL = 2, OI_TOOL_RESULT = 3,
    OI_NOTICE = 4, OI_ERROR = 5, OI_TURN_END = 6,
};

typedef void (*oi_event_cb)(void *user, int kind, const char *session_id,
                            const char *text, const char *tool_name, int is_error);

const char *oi_version(void);
/* options_json: same keys as .oi/config.json, e.g. {"permission_mode":"auto"} */
oi_kernel *oi_open(const char *cwd, const char *db_path, const char *options_json, char **err);
void  oi_close(oi_kernel *k);
void  oi_free(void *p);
char *oi_session_new(oi_kernel *k);
/* -> {"stop_reason":"end_turn","steps":2,"error":null} */
char *oi_prompt(oi_kernel *k, const char *session_id, const char *text, oi_event_cb cb, void *user);
void  oi_cancel(oi_kernel *k);
char *oi_tree(oi_kernel *k, const char *session_id);
char *oi_checkpoint_export(oi_kernel *k, const char *session_id);
char *oi_checkpoint_import(oi_kernel *k, const char *checkpoint_json);

#ifdef __cplusplus
}
#endif
#endif
