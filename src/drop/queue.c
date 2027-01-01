#include "internal.h"

rd_engine *rd_open(const char *state, const char *inbox, int wake) {
    rd_engine *engine = calloc(1, sizeof(*engine));
    if (!engine) return NULL;
    if (pthread_mutex_init(&engine->mutex, NULL) != 0) {
        free(engine);
        return NULL;
    }
    engine->wake = wake;
    engine->sending = -1;
    engine->state = open(state, O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    engine->inbox = inbox ? open(inbox, O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW) : -1;
    struct stat info;
    if (engine->state < 0 || fstat(engine->state, &info) || info.st_uid != getuid() ||
        (info.st_mode & 0077) || (inbox && (engine->inbox < 0 || fstat(engine->inbox, &info) ||
         info.st_uid != getuid() || (info.st_mode & 0022))) || !rd_identity(engine)) {
        rd_close(engine);
        return NULL;
    }
    return engine;
}

void rd_close(rd_engine *engine) {
    if (engine->server) MHD_stop_daemon(engine->server);
    if (engine->state >= 0) close(engine->state);
    if (engine->inbox >= 0) close(engine->inbox);
    if (engine->key.data) gnutls_memset(engine->key.data, 0, engine->key.size);
    gnutls_free(engine->key.data);
    gnutls_free(engine->certificate.data);
    rd_truncate(engine, 0);
    pthread_mutex_destroy(&engine->mutex);
    free(engine);
}

bool rd_valid_name(const char *name) {
    size_t length = strlen(name);
    if (!length || length > RD_NAME_LEN || !strcmp(name, ".") || !strcmp(name, "..") ||
        !rd_utf8(name, length)) return false;
    for (size_t i = 0; i < length; ++i) {
        unsigned char ch = name[i];
        if (ch < 32 || ch == 127 || ch == '/' || ch == '\\') return false;
    }
    return true;
}

void rd_encode(const char *name, char output[RD_ENCODED_LEN]) {
    static const char digits[] = "0123456789ABCDEF";
    for (; *name; ++name) {
        unsigned char ch = *name;
        if ((ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') ||
            (ch >= '0' && ch <= '9') || ch == '.' || ch == '-' || ch == '_') {
            *output++ = ch;
        } else {
            *output++ = '%';
            *output++ = digits[ch >> 4];
            *output++ = digits[ch & 15];
        }
    }
    *output = 0;
}

/* Changing the queue revokes the previous invitation. Sharing a new file
 * with a computer must never silently add it to an old browser session. */
static void revoke_invitation(rd_engine *engine) {
    gnutls_memset(engine->token, 0, sizeof(engine->token));
    engine->expires = 0;
}

void rd_stop_share(rd_engine *engine) {
    pthread_mutex_lock(&engine->mutex);
    revoke_invitation(engine);
    pthread_mutex_unlock(&engine->mutex);
}

bool rd_share(rd_engine *engine, char *token) {
    pthread_mutex_lock(&engine->mutex);
    revoke_invitation(engine);
    bool ok = engine->server && rd_random(engine->token);
    if (ok) {
        strcpy(token, engine->token);
        engine->expires = rd_now() + RD_PHONE_SECONDS * 1000;
    }
    pthread_mutex_unlock(&engine->mutex);
    return ok;
}

bool rd_unchanged(const struct source *source) {
    struct stat info;
    return fstat(source->fd, &info) == 0 && (uint64_t)info.st_size == source->item.size &&
           info.st_mtim.tv_sec == source->modified.tv_sec && info.st_mtim.tv_nsec == source->modified.tv_nsec;
}

/* Both transports discard a chunk if the queued file changed during I/O. */
ssize_t rd_read_chunk(const struct source *source, void *buffer, size_t count, uint64_t offset) {
    ssize_t got;
    do got = pread(source->fd, buffer, count, (off_t)offset);
    while (got < 0 && errno == EINTR);
    return got > 0 && rd_unchanged(source) ? got : -1;
}

static rd_result enqueue(rd_engine *engine, const char *name, int fd, const char *link, size_t length) {
    rd_result result = RD_OK;
    struct stat info;
    if (!rd_valid_name(name)) result = RD_BAD_NAME;
    else if (fd < 0 || fstat(fd, &info) || !S_ISREG(info.st_mode)) result = RD_NO_FILE;
    else if ((uint64_t)info.st_size > RD_MAX_SIZE) result = RD_TOO_LARGE;
    pthread_mutex_lock(&engine->mutex);
    if (engine->count == RD_MAX_ITEMS) result = RD_FULL;
    if (result == RD_OK) {
        struct source *source = &engine->queue[engine->count++];
        strcpy(source->item.name, name);
        source->item.size = info.st_size;
        memset(source->item.link, 0, sizeof(source->item.link));
        if (link) {
            size_t shown = length < RD_NAME_LEN ? length : RD_NAME_LEN;
            while (shown && shown < length && ((unsigned char)link[shown] & 0xc0) == 0x80) --shown;
            if (rd_utf8(link, shown)) memcpy(source->item.link, link, shown);
        }
        source->modified = info.st_mtim;
        source->fd = fd;
        revoke_invitation(engine);
    } else if (fd >= 0) close(fd);
    pthread_mutex_unlock(&engine->mutex);
    return result;
}

rd_result rd_add_file(rd_engine *engine, const char *path) {
    const char *slash = strrchr(path, '/');
    return enqueue(engine, slash ? slash + 1 : path, open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK), NULL, 0);
}

rd_result rd_add_bytes(rd_engine *engine, const char *name, const void *bytes, size_t length) {
    char temp[RD_PIN_LEN + 1];
    if (!rd_random(temp)) return RD_IO;
    int fd = openat(engine->state, temp, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0600);
    if (fd < 0) return RD_IO;
    if (unlinkat(engine->state, temp, 0) || !rd_write(fd, bytes, length) || lseek(fd, 0, SEEK_SET) < 0) {
        close(fd);
        return RD_IO;
    }
    return enqueue(engine, name, fd, !strcmp(name, "Link.txt") ? bytes : NULL, length);
}

void rd_truncate(rd_engine *engine, size_t count) {
    pthread_mutex_lock(&engine->mutex);
    if (count < engine->count) revoke_invitation(engine);
    while (engine->count > count) close(engine->queue[--engine->count].fd);
    pthread_mutex_unlock(&engine->mutex);
}

void rd_remove(rd_engine *engine, size_t index) {
    pthread_mutex_lock(&engine->mutex);
    if (index < engine->count) {
        revoke_invitation(engine);
        close(engine->queue[index].fd);
        engine->count--;
        memmove(&engine->queue[index], &engine->queue[index + 1],
                (engine->count - index) * sizeof(engine->queue[0]));
        memset(&engine->queue[engine->count], 0, sizeof(engine->queue[0]));
    }
    pthread_mutex_unlock(&engine->mutex);
}

size_t rd_items(rd_engine *engine, rd_item *items) {
    pthread_mutex_lock(&engine->mutex);
    size_t count = engine->count;
    for (size_t i = 0; i < count; ++i) items[i] = engine->queue[i].item;
    pthread_mutex_unlock(&engine->mutex);
    return count;
}

bool rd_received(rd_engine *engine, rd_item *item) {
    pthread_mutex_lock(&engine->mutex);
    bool received = engine->pending_count > 0;
    if (received) {
        *item = engine->pending[engine->pending_start];
        engine->pending_start = (engine->pending_start + 1) % RD_MAX_ITEMS;
        --engine->pending_count;
    }
    pthread_mutex_unlock(&engine->mutex);
    return received;
}
