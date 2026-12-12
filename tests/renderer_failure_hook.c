// Noninstalled fixture. Leave the Vulkan startup probe and GLES2 recovery
// alone. Reject either the initial modeset or a real desktop buffer.
#define _GNU_SOURCE
#define WLR_USE_UNSTABLE
#include <assert.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wlr/render/gles2.h>
#include <wlr/types/wlr_output.h>

bool wlr_output_commit_state(struct wlr_output *output, const struct wlr_output_state *state) {
    static __typeof__(&wlr_output_commit_state) commit;
    if (!commit) commit = dlsym(RTLD_NEXT, "wlr_output_commit_state");
    assert(commit);
    const char *failure = getenv("REDIWM_TEST_OUTPUT_FAILURE");
    // This fixture starts one of the two Vulkan renderers. The recovery
    // renderer is always wlroots GLES2, even with an environment override.
    if (failure && strcmp(output->name, "HEADLESS-1") == 0 && output->renderer && !wlr_renderer_is_gles2(output->renderer)) {
        static unsigned rejected;
        bool modeset = (state->committed & WLR_OUTPUT_STATE_ENABLED) && state->enabled;
        bool scene = (state->committed & WLR_OUTPUT_STATE_BUFFER) && !modeset;
        if (strcmp(failure, "invisible") == 0) {
            // Accept the submission but never deliver presentation feedback.
            if (scene) {
                if (!rejected++) fputs("fixture: withheld presentation\n", stderr);
                return true;
            }
        } else if (strcmp(failure, "modeset") == 0 ? modeset : scene && (!rejected || strcmp(failure, "once") != 0)) {
            fprintf(stderr, "fixture: rejected Vulkan commit %u\n", ++rejected);
            assert(rejected <= 20); // Stop an unpaced retry loop before it fills the log.
            return false;
        }
    }
    return commit(output, state);
}
