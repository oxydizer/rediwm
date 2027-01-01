#ifndef REDIDROP_INTERNAL_H
#define REDIDROP_INTERNAL_H
#ifndef _GNU_SOURCE
#define _GNU_SOURCE 1
#endif
#include "../c/drop.h"
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <gnutls/gnutls.h>
#include <gnutls/crypto.h>
#include <gnutls/x509.h>
#include <microhttpd.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

#define RD_MAX_SIZE (UINT64_C(4) * 1024 * 1024 * 1024)
#define RD_TLS "NORMAL:-VERS-ALL:+VERS-TLS1.3:+VERS-TLS1.2"
#define RD_ENCODED_LEN (3 * RD_NAME_LEN + 1)

struct source {
    rd_item item;
    int fd;
    struct timespec modified;
};
struct rd_engine {
    int state, inbox, wake;
    gnutls_datum_t certificate, key;
    char fingerprint[RD_PIN_LEN + 1];
    rd_network network;
    const char *page;
    struct MHD_Daemon *server;
    pthread_mutex_t mutex;
    /* The following state is shared with the HTTP workers. */
    char token[RD_PIN_LEN + 1];
    int64_t expires;
    struct source queue[RD_MAX_ITEMS];
    size_t count;
    rd_item pending[RD_MAX_ITEMS];
    size_t pending_start, pending_count;
    int sending;
    bool cancel;
};

/* Implemented in Zig using platform.clock, platform.wake and platform.fs. */
extern int64_t rd_now(void);
extern void rd_signal(int fd);
extern bool rd_write(int fd, const void *bytes, size_t length);
extern bool rd_utf8(const void *bytes, size_t length);
bool rd_identity(rd_engine *engine);
bool rd_peer(gnutls_session_t session, char pin[RD_PIN_LEN + 1]);
bool rd_random(char token[RD_PIN_LEN + 1]);
bool rd_on_network(const rd_network *network, struct in_addr address);
bool rd_valid_name(const char *name);
void rd_encode(const char *name, char output[RD_ENCODED_LEN]);
ssize_t rd_read_chunk(const struct source *source, void *buffer, size_t count, uint64_t offset);
bool rd_unchanged(const struct source *source);
#endif
