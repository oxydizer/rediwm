// Test client. Connect exclusively through the fd from OpenPipeWireRemote.
// One stream, no renegotiation. Check the actual stride and channel order.
#define _GNU_SOURCE
#include <assert.h>
#include <pipewire/pipewire.h>
#include <spa/param/video/format-utils.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

struct consumer {
    struct pw_stream *stream;
    struct spa_video_info_raw format;
    unsigned width, height, left, right, y;
};

static void state_changed(void *data, enum pw_stream_state previous, enum pw_stream_state state,
        const char *error) {
    (void)data;
    (void)previous;
    if (state == PW_STREAM_STATE_ERROR) {
        fprintf(stderr, "PipeWire stream failed: %s\n", error);
        exit(1);
    }
}

static void format_changed(void *data, uint32_t id, const struct spa_pod *param) {
    struct consumer *client = data;
    if (id != SPA_PARAM_Format || !param) return;
    assert(spa_format_video_raw_parse(param, &client->format) >= 0);
    assert(client->format.size.width == client->width && client->format.size.height == client->height);
}

static void frame(void *data) {
    struct consumer *client = data;
    struct pw_buffer *buffer = pw_stream_dequeue_buffer(client->stream);
    if (!buffer) return;
    struct spa_data *plane = &buffer->buffer->datas[0];
    if (plane->chunk->size && !(plane->chunk->flags & SPA_CHUNK_FLAG_CORRUPTED)) {
        const enum spa_video_format format = client->format.format;
        bool bgr = format == SPA_VIDEO_FORMAT_BGRx || format == SPA_VIDEO_FORMAT_BGRA || format == SPA_VIDEO_FORMAT_BGR;
        unsigned bytes = format == SPA_VIDEO_FORMAT_RGB || format == SPA_VIDEO_FORMAT_BGR ? 3 : 4;
        assert(plane->data && plane->chunk->stride >= (int)(client->width * bytes));
        size_t row = (size_t)plane->chunk->stride * client->y;
        size_t end = row + (client->right + 1) * bytes;
        assert(end <= plane->chunk->size && plane->chunk->offset + end <= plane->maxsize);
        const uint8_t *pixels = (const uint8_t *)plane->data + plane->chunk->offset + row;
        const uint8_t *left = pixels + client->left * bytes;
        const uint8_t *right = pixels + client->right * bytes;
        printf("%u %u %u %u %u %u\n", left[bgr ? 2 : 0], left[1], left[bgr ? 0 : 2],
               right[bgr ? 2 : 0], right[1], right[bgr ? 0 : 2]);
    }
    pw_stream_queue_buffer(client->stream, buffer);
}

static const struct pw_stream_events events = {
    .version = PW_VERSION_STREAM_EVENTS,
    .state_changed = state_changed,
    .param_changed = format_changed,
    .process = frame,
};

int main(int argc, char **argv) {
    assert(argc == 9);
    setbuf(stdout, NULL);
    int fd = atoi(argv[1]);
    uint32_t node = atoi(argv[2]);
    bool alpha = atoi(argv[8]);
    struct consumer client = {
        .width = atoi(argv[3]), .height = atoi(argv[4]),
        .left = atoi(argv[5]), .right = atoi(argv[6]), .y = atoi(argv[7]),
    };
    assert(client.left < client.right && client.right < client.width && client.y < client.height);
    pw_init(NULL, NULL);
    struct pw_main_loop *loop = pw_main_loop_new(NULL);
    assert(loop);
    struct pw_context *context = pw_context_new(pw_main_loop_get_loop(loop), NULL, 0);
    assert(context);
    struct pw_core *core = pw_context_connect_fd(context, fd, NULL, 0);
    assert(core);
    client.stream = pw_stream_new(core, "RediWM portal consumer",
        pw_properties_new(PW_KEY_MEDIA_TYPE, "Video", PW_KEY_MEDIA_CATEGORY, "Capture", NULL));
    assert(client.stream);
    struct spa_hook listener;
    pw_stream_add_listener(client.stream, &listener, &events, &client);
    uint8_t storage[1024];
    struct spa_pod_builder builder = SPA_POD_BUILDER_INIT(storage, sizeof(storage));
    // Negotiate alpha for window shares and opaque formats for monitors.
    const struct spa_pod *params[] = {
        alpha ? spa_pod_builder_add_object(&builder, SPA_TYPE_OBJECT_Format, SPA_PARAM_EnumFormat,
            SPA_FORMAT_mediaType, SPA_POD_Id(SPA_MEDIA_TYPE_video),
            SPA_FORMAT_mediaSubtype, SPA_POD_Id(SPA_MEDIA_SUBTYPE_raw),
            SPA_FORMAT_VIDEO_format, SPA_POD_CHOICE_ENUM_Id(3, SPA_VIDEO_FORMAT_BGRA,
                SPA_VIDEO_FORMAT_BGRA, SPA_VIDEO_FORMAT_RGBA)) :
        spa_pod_builder_add_object(&builder, SPA_TYPE_OBJECT_Format, SPA_PARAM_EnumFormat,
            SPA_FORMAT_mediaType, SPA_POD_Id(SPA_MEDIA_TYPE_video),
            SPA_FORMAT_mediaSubtype, SPA_POD_Id(SPA_MEDIA_SUBTYPE_raw),
            SPA_FORMAT_VIDEO_format, SPA_POD_CHOICE_ENUM_Id(5, SPA_VIDEO_FORMAT_BGRx, SPA_VIDEO_FORMAT_BGRx,
                SPA_VIDEO_FORMAT_RGBx,
                SPA_VIDEO_FORMAT_RGB, SPA_VIDEO_FORMAT_BGR)),
    };
    assert(pw_stream_connect(client.stream, PW_DIRECTION_INPUT, node,
        PW_STREAM_FLAG_AUTOCONNECT | PW_STREAM_FLAG_MAP_BUFFERS, params, 1) >= 0);
    return pw_main_loop_run(loop);
}
