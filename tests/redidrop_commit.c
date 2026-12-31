/* Standalone fixture. Stop the worker at the two I/O boundaries without
 * adding hooks to the installed server or relying on scheduling delays. */
#include "../src/drop/internal.h"
#include <assert.h>

static pthread_barrier_t barrier;
static rd_engine engine = {.mutex = PTHREAD_MUTEX_INITIALIZER, .wake = -1};
static struct download *request;
static const char token[] = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

static void pause_worker(void) {
    pthread_barrier_wait(&barrier);
    pthread_barrier_wait(&barrier);
}

static ssize_t paused_read(int fd, void *buffer, size_t count, off_t offset) {
    pause_worker();
    return pread(fd, buffer, count, offset);
}

static int checked_link(int from, const char *temp, int to, const char *name, int flags) {
    assert(pthread_mutex_trylock(&engine.mutex) == EBUSY);
    return linkat(from, temp, to, name, flags);
}

#define pread paused_read
#include "../src/drop/queue.c"
#undef pread
#define linkat checked_link
#include "../src/drop/server.c"
#undef linkat

int64_t rd_now(void) { return 1; }
void rd_signal(int fd) { (void)fd; abort(); }
bool rd_utf8(const void *bytes, size_t length) { (void)bytes; (void)length; return true; }
bool rd_write(int fd, const void *bytes, size_t length) { return write(fd, bytes, length) == (ssize_t)length; }

static struct upload staged = {.temp = ".stage", .item = {.name = "final", .size = 4}};
static unsigned status;
static ssize_t returned;

static void *upload_worker(void *unused) {
    (void)unused;
    pause_worker();
    status = publish(&engine, &staged, token);
    return NULL;
}

static void *download_worker(void *unused) {
    (void)unused;
    char bytes[4];
    returned = stream(request, 0, bytes, sizeof(bytes));
    return NULL;
}

static void race(void *(*worker)(void *), bool change_file) {
    strcpy(engine.token, token);
    engine.expires = 2;
    pthread_t thread;
    assert(!pthread_create(&thread, NULL, worker, NULL));
    pthread_barrier_wait(&barrier);
    if (change_file) {
        assert(pwrite(request->source.fd, "late", 4, 0) == 4);
        struct timespec times[2] = {request->source.modified, request->source.modified};
        times[1].tv_sec++;
        assert(!futimens(request->source.fd, times));
    } else rd_stop_share(&engine);
    pthread_barrier_wait(&barrier);
    assert(!pthread_join(thread, NULL));
}

int main(void) {
    alarm(10);
    assert(!pthread_barrier_init(&barrier, NULL, 2));
    engine.inbox = open(".", O_DIRECTORY | O_RDONLY);
    assert(engine.inbox >= 0);
    int fd = open(staged.temp, O_RDWR | O_CREAT | O_EXCL, 0600);
    assert(fd >= 0 && write(fd, "test", 4) == 4);
    race(upload_worker, false);
    assert(status == 403 && !engine.pending_count);
    assert(access("final", F_OK) < 0 && errno == ENOENT);
    struct stat info;
    assert(!fstat(fd, &info));
    struct download item = {.engine = &engine, .source = {.fd = fd, .item.size = 4, .modified = info.st_mtim}};
    strcpy(item.token, token);
    request = &item;
    race(download_worker, false);
    assert(returned == MHD_CONTENT_READER_END_WITH_ERROR);
    race(download_worker, true);
    assert(returned == MHD_CONTENT_READER_END_WITH_ERROR);
    assert(publish(&engine, &staged, token) == 201);
    assert(engine.pending_count == 1 && !strcmp(engine.pending[0].name, "final"));
    close(fd);
    close(engine.inbox);
    pthread_barrier_destroy(&barrier);
}
