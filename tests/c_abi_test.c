/* Embeds libharness from C: open a kernel, run a (mock) turn, stream events. */
#include <stdio.h>
#include <string.h>
#include "../include/oi.h"

static int n_text, n_tool;
static void on_event(void *user, int kind, const char *sid, const char *text, const char *tool, int is_error) {
    (void)user; (void)sid; (void)is_error;
    if (kind == OI_TEXT) n_text++;
    if (kind == OI_TOOL_CALL) { n_tool++; printf("  tool_call %s\n", tool); }
}

int main(int argc, char **argv) {
    if (argc < 3) { fprintf(stderr, "usage: %s <cwd> <db>\n", argv[0]); return 2; }
    char *err = NULL;
    oi_kernel *k = oi_open(argv[1], argv[2], "{\"permission_mode\":\"auto\"}", &err);
    if (!k) { fprintf(stderr, "oi_open: %s\n", err); oi_free(err); return 1; }
    printf("libharness %s\n", oi_version());
    char *sid = oi_session_new(k);
    char *res = oi_prompt(k, sid, "say hi", on_event, NULL);
    printf("result: %s\ntext chunks: %d, tool calls: %d\n", res, n_text, n_tool);
    char *cp = oi_checkpoint_export(k, sid);
    printf("checkpoint bytes: %zu\n", cp ? strlen(cp) : 0);
    int ok = res && strstr(res, "\"end_turn\"") && n_tool == 1;
    oi_free(res); oi_free(cp); oi_free(sid);
    oi_close(k);
    puts(ok ? "C ABI OK" : "C ABI FAILED");
    return ok ? 0 : 1;
}
