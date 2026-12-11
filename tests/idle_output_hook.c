// The next enable commit for HEADLESS-1 fails once when the fixture arms it.
#define _GNU_SOURCE
#define WLR_USE_UNSTABLE
#include <assert.h>
#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <wlr/types/wlr_output.h>

bool wlr_output_commit_state(struct wlr_output *output, const struct wlr_output_state *state) {
    const char *marker = getenv("REDIWM_TEST_REJECT_WAKE");
    if ((state->committed & WLR_OUTPUT_STATE_ENABLED) && state->enabled &&
        strcmp(output->name, "HEADLESS-1") == 0 && marker && unlink(marker) == 0)
        return false;
    bool (*commit)(struct wlr_output *, const struct wlr_output_state *) = dlsym(RTLD_NEXT, "wlr_output_commit_state");
    assert(commit);
    return commit(output, state);
}
