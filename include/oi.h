/* libharness — embed the oi agent kernel over a C ABI.
 *
 * All returned strings are malloc'd; release them with oi_free().
 * oi_prompt() blocks for the whole turn (and for any background sub-agents
 * it started, whose reports the session then reacts to); call oi_cancel()
 * from another thread to stop it. A handle must be used from one thread at
 * a time.
 *
 * Sub-agents: the model may delegate work through the `agent` tool. Their
 * events reach the callback with depth > 0 and the lineage fields set;
 * their transcripts are ordinary sessions (oi_session_children).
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
    OI_AGENT_START = 7,  /* a sub-agent started (text: its description) */
    OI_AGENT_END = 8,    /* a sub-agent finished (text: stop reason) */
    OI_AGENT_STATUS = 9, /* a sub-agent progress line */
    OI_TURN_START = 10,  /* a root turn started */
    OI_TITLE = 11,       /* a root session was named (text: the title) */
};

/* One event. Strings are valid for the duration of the callback; empty
 * strings, never NULL. */
struct oi_update {
    int kind;                       /* enum oi_event_kind */
    const char *session_id;
    const char *text;
    const char *tool_id;            /* tool_use id (tool_call / tool_result) */
    const char *tool_name;
    int is_error;
    const char *parent_session_id;  /* sub-agents: the spawning session */
    const char *parent_tool_id;     /* sub-agents: the parent's `agent` call */
    const char *root_session_id;    /* the root agent's session */
    const char *agent;              /* sub-agents: profile name */
    int depth;                      /* 0 = root agent */
    long long tokens_in, tokens_out;/* turn_end / agent_end */
    double cost_usd;                /* turn_end / agent_end */
    const char *message_id;         /* text / thinking: the model message */
};

typedef void (*oi_event_cb)(void *user, const struct oi_update *u);

/* An approval request (permission_mode "ask"). */
struct oi_ask {
    const char *session_id;
    const char *agent;              /* "" for the root agent */
    const char *tool;
    const char *summary;
    const char *diff;               /* unified diff of a write / edit, else "" */
    const char *rules;              /* rules OI_ALLOW_ALWAYS saves, comma-separated ("" = none fits) */
};
enum oi_answer { OI_DENY = 0, OI_ALLOW = 1, OI_ALLOW_ALWAYS = 2 };
/* Called on the oi_prompt thread; return an enum oi_answer. Without one,
 * calls that need approval are denied. */
typedef int (*oi_approval_cb)(void *user, const struct oi_ask *ask);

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
void  oi_set_approval(oi_kernel *k, oi_approval_cb cb, void *user);
/* -> {"parent_session":"","spawn_event":"","agent":""} (empty for a root) or NULL */
char *oi_session_info(oi_kernel *k, const char *session_id);
/* -> [{"id","agent","title","events"}...]: the sub-agents a session started */
char *oi_session_children(oi_kernel *k, const char *session_id);

#ifdef __cplusplus
}
#endif
#endif
