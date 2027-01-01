#include "internal.h"

/* libmicrohttpd owns HTTP parsing, connection limits and the TLS server.
 * Native uploads require a client certificate. The phone invitation grants
 * only the current queue and uploads to a dedicated, private inbox. */
typedef enum MHD_Result Result;
typedef struct MHD_Connection Connection;
typedef struct MHD_Response Response;

static Result allowed(void *context, const struct sockaddr *address, socklen_t size) {
    rd_engine *engine = context;
    if (size < sizeof(struct sockaddr_in) || address->sa_family != AF_INET) return MHD_NO;
    const struct sockaddr_in *peer = (const struct sockaddr_in *)address;
    return rd_on_network(&engine->network, peer->sin_addr) ? MHD_YES : MHD_NO;
}

static Result respond(Connection *connection, unsigned status, Response *response, const char *type) {
    if (!response) return MHD_NO;
    MHD_add_response_header(response, "Content-Type", type);
    MHD_add_response_header(response, "X-Content-Type-Options", "nosniff");
    MHD_add_response_header(response, "Cache-Control", "no-store");
    MHD_add_response_header(response, "Referrer-Policy", "no-referrer");
    MHD_add_response_header(response, "Content-Security-Policy",
        "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; "
        "connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'");
    Result result = MHD_queue_response(connection, status, response);
    MHD_destroy_response(response);
    return result;
}

static Result text(Connection *connection, unsigned status, const char *value) {
    return respond(connection, status,
        MHD_create_response_from_buffer(strlen(value), (void *)value, MHD_RESPMEM_MUST_COPY),
        "text/plain; charset=utf-8");
}

static const char *header(Connection *connection, const char *name) {
    return MHD_lookup_connection_value(connection, MHD_HEADER_KIND, name);
}

/* Caller holds the mutex, including when taking the requested snapshot. */
static bool invited(rd_engine *engine, const char *token) {
    return token && strlen(token) == RD_PIN_LEN && engine->expires > rd_now() &&
           gnutls_memcmp(engine->token, token, RD_PIN_LEN) == 0;
}

static bool number(const char *value, uint64_t *result) {
    if (!value || !*value || strspn(value, "0123456789") != strlen(value)) return false;
    errno = 0;
    *result = strtoull(value, NULL, 10);
    return !errno;
}

static Result list(rd_engine *engine, Connection *connection) {
    char line[RD_MAX_ITEMS * (RD_ENCODED_LEN + 32)];
    size_t used = 0;
    for (size_t i = 0; i < engine->count; ++i) {
        const rd_item *item = &engine->queue[i].item;
        char encoded[RD_ENCODED_LEN];
        rd_encode(item->name, encoded);
        int n = snprintf(line + used, sizeof(line) - used, "%llu\t%s\n", (unsigned long long)item->size, encoded);
        if (n < 0 || (size_t)n >= sizeof(line) - used) return MHD_NO;
        used += (size_t)n;
    }
    return respond(connection, 200, MHD_create_response_from_buffer(used, line, MHD_RESPMEM_MUST_COPY),
                   "text/plain; charset=utf-8");
}

struct download {
    rd_engine *engine;
    struct source source;
    char token[RD_PIN_LEN + 1];
};

static ssize_t stream(void *context, uint64_t position, char *output, size_t size) {
    struct download *download = context;
    rd_engine *engine = download->engine;
    pthread_mutex_lock(&engine->mutex);
    bool active = invited(engine, download->token);
    pthread_mutex_unlock(&engine->mutex);
    if (!active || !rd_unchanged(&download->source)) return MHD_CONTENT_READER_END_WITH_ERROR;
    if (position >= download->source.item.size) return MHD_CONTENT_READER_END_OF_STREAM;
    uint64_t left = download->source.item.size - position;
    ssize_t got = rd_read_chunk(&download->source, output, size < left ? size : (size_t)left, position);
    if (got <= 0) return MHD_CONTENT_READER_END_WITH_ERROR;
    /* Revocation during I/O discards this chunk. Once accepted here it is
     * in flight and may already be buffered by the HTTP or TLS layer. */
    pthread_mutex_lock(&engine->mutex);
    active = invited(engine, download->token);
    pthread_mutex_unlock(&engine->mutex);
    return active ? got : MHD_CONTENT_READER_END_WITH_ERROR;
}

static void finish_download(void *context) {
    struct download *download = context;
    close(download->source.fd);
    gnutls_memset(download->token, 0, sizeof(download->token));
    free(download);
}

static Result download(rd_engine *engine, Connection *connection, uint64_t index) {
    if (index >= engine->count) return text(connection, 404, "No such file");
    const struct source *source = &engine->queue[index];
    if (!rd_unchanged(source)) return text(connection, 409, "File changed, add it again");
    struct download *item = calloc(1, sizeof(*item));
    if (!item) return MHD_NO;
    item->engine = engine;
    item->source = *source;
    strcpy(item->token, engine->token);
    item->source.fd = fcntl(source->fd, F_DUPFD_CLOEXEC, 0);
    if (item->source.fd < 0) {
        free(item);
        return MHD_NO;
    }
    Response *response = MHD_create_response_from_callback(source->item.size, 65536, stream, item, finish_download);
    if (!response) {
        finish_download(item);
        return MHD_NO;
    }
    char encoded[RD_ENCODED_LEN], disposition[RD_ENCODED_LEN + 48];
    rd_encode(source->item.name, encoded);
    snprintf(disposition, sizeof(disposition), "attachment; filename*=UTF-8''%s", encoded);
    MHD_add_response_header(response, "Content-Disposition", disposition);
    return respond(connection, 200, response, "application/octet-stream");
}

static Result get(rd_engine *engine, Connection *connection, const char *path) {
    if (!strcmp(path, "/")) {
        return respond(connection, 200, MHD_create_response_from_buffer(strlen(engine->page),
                       (void *)engine->page, MHD_RESPMEM_PERSISTENT), "text/html; charset=utf-8");
    }
    const char *token = header(connection, "X-RediDrop-Key");
    Result result;
    uint64_t index;
    pthread_mutex_lock(&engine->mutex);
    if (!invited(engine, token)) result = text(connection, 403, "Scan a current QR code");
    else if (!strcmp(path, "/files")) result = list(engine, connection);
    else if (!strncmp(path, "/file/", 6) && number(path + 6, &index)) result = download(engine, connection, index);
    else result = text(connection, 404, "Not found");
    pthread_mutex_unlock(&engine->mutex);
    return result;
}

struct upload {
    int fd;
    char temp[RD_PIN_LEN + 2];
    rd_item item;
    char pin[RD_PIN_LEN + 1];
    uint64_t expected;
    bool native, failed;
};

static void completed(void *context, Connection *connection, void **request, enum MHD_RequestTerminationCode reason) {
    (void)connection;
    (void)reason;
    rd_engine *engine = context;
    struct upload *upload = *request;
    if (!upload) return;
    if (upload->fd >= 0) {
        close(upload->fd);
        unlinkat(engine->inbox, upload->temp, 0);
    }
    free(upload);
    *request = NULL;
}

static int digit(char ch) {
    if (ch >= '0' && ch <= '9') return ch - '0';
    if (ch >= 'a' && ch <= 'f') return ch - 'a' + 10;
    if (ch >= 'A' && ch <= 'F') return ch - 'A' + 10;
    return -1;
}

static bool decode(const char *encoded, char *name) {
    if (!encoded) return false;
    size_t length = 0;
    while (*encoded) {
        if (length == RD_NAME_LEN) return false;
        unsigned char ch = *encoded++;
        if (ch == '%') {
            int high = digit(encoded[0]);
            if (high < 0) return false;
            int low = digit(encoded[1]);
            if (low < 0) return false;
            ch = (unsigned char)((high << 4) | low);
            encoded += 2;
        }
        if (!ch) return false;
        name[length++] = ch;
    }
    name[length] = 0;
    return rd_valid_name(name);
}

static bool authorized(rd_engine *engine, Connection *connection, const struct upload *upload) {
    if (upload->native) return rd_trusted(engine, upload->pin);
    pthread_mutex_lock(&engine->mutex);
    bool active = invited(engine, header(connection, "X-RediDrop-Key"));
    pthread_mutex_unlock(&engine->mutex);
    return active;
}

static Result begin_upload(rd_engine *engine, Connection *connection, bool native, void **request) {
    struct upload *upload = calloc(1, sizeof(*upload));
    if (!upload) return MHD_NO;
    upload->fd = -1;
    upload->native = native;
    *request = upload;
    if (native) {
        const union MHD_ConnectionInfo *info = MHD_get_connection_info(connection, MHD_CONNECTION_INFO_GNUTLS_SESSION);
        if (!info || !info->tls_session || !rd_peer(info->tls_session, upload->pin))
            return text(connection, 403, "Pair this computer first");
    }
    if (!authorized(engine, connection, upload)) return text(connection, 403, "Not paired or invitation expired");
    if (!decode(header(connection, "X-RediDrop-Name"), upload->item.name)) return text(connection, 400, "Invalid filename");
    if (header(connection, "Transfer-Encoding") || !number(header(connection, "Content-Length"), &upload->expected))
        return text(connection, 411, "File size required");
    if (upload->expected > RD_MAX_SIZE) return text(connection, 413, "File too large");
    upload->temp[0] = '.';
    if (!rd_random(upload->temp + 1)) return MHD_NO;
    upload->fd = openat(engine->inbox, upload->temp, O_CREAT | O_EXCL | O_CLOEXEC | O_WRONLY, 0600);
    return upload->fd < 0 ? text(connection, 507, "Inbox unavailable") : MHD_YES;
}

/* A hard link publishes the complete file without replacing an existing
 * name, including symlinks. The request cleanup always unlinks the staging
 * name on abort, successful publication, and server shutdown. */
static unsigned publish(rd_engine *engine, struct upload *upload, const char *token) {
    char name[RD_NAME_LEN + 1];
    strcpy(name, upload->item.name);
    for (unsigned duplicate = 0; duplicate <= 999; ++duplicate) {
        /* Commit one name at a time. Revocation either wins before the
         * link or observes both the published file and its pending record.
         * Never hold the lock across fsync, retries or the HTTP response. */
        pthread_mutex_lock(&engine->mutex);
        if (!(upload->native ? rd_trusted(engine, upload->pin) : invited(engine, token))) {
            pthread_mutex_unlock(&engine->mutex);
            return 403;
        }
        if (linkat(engine->inbox, upload->temp, engine->inbox, name, 0) == 0) {
            /* One wakeup can cover a batch of completed transfers. */
            size_t next = (engine->pending_start + engine->pending_count) % RD_MAX_ITEMS;
            engine->pending[next] = upload->item;
            strcpy(engine->pending[next].name, name);
            if (engine->pending_count < RD_MAX_ITEMS) ++engine->pending_count;
            else engine->pending_start = (engine->pending_start + 1) % RD_MAX_ITEMS;
            pthread_mutex_unlock(&engine->mutex);
            if (engine->wake >= 0) rd_signal(engine->wake);
            return 201;
        }
        int failure = errno;
        pthread_mutex_unlock(&engine->mutex);
        if (failure != EEXIST) return 507;
        int prefix = snprintf(name, sizeof(name), "%u-", duplicate + 1);
        const char *tail = upload->item.name;
        size_t length = strlen(tail);
        if (length + (size_t)prefix > RD_NAME_LEN) {
            tail += length + (size_t)prefix - RD_NAME_LEN;
            while (((unsigned char)*tail & 0xc0) == 0x80) ++tail;
        }
        strcpy(name + prefix, tail);
    }
    return 507;
}

static Result handle(void *context, Connection *connection, const char *path, const char *method,
                     const char *version, const char *data, size_t *length, void **request) {
    (void)version;
    rd_engine *engine = context;
    if (!strcmp(method, "GET")) return get(engine, connection, path);
    if (strcmp(method, "POST") || (strcmp(path, "/upload") && strcmp(path, "/native")))
        return text(connection, 404, "Not found");
    if (!*request) return begin_upload(engine, connection, !strcmp(path, "/native"), request);
    struct upload *upload = *request;
    if (*length) {
        if (upload->failed || *length > upload->expected - upload->item.size ||
            !authorized(engine, connection, upload) || !rd_write(upload->fd, data, *length)) {
            upload->failed = true;
            return MHD_NO;
        }
        upload->item.size += *length;
        *length = 0;
        return MHD_YES;
    }
    if (upload->failed || upload->item.size != upload->expected) return text(connection, 400, "Incomplete upload");
    if (fsync(upload->fd) < 0) return text(connection, 507, "Cannot save file");
    unsigned status = publish(engine, upload, header(connection, "X-RediDrop-Key"));
    return text(connection, status, status == 201 ? "Received" : status == 403 ? "Access revoked" : "Cannot save file");
}

uint16_t rd_listen(rd_engine *engine, const rd_network *network, uint16_t port, const char *page) {
    if (engine->server || engine->inbox < 0) return 0;
    engine->network = *network;
    engine->page = page;
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_port = htons(port)};
    if (inet_pton(AF_INET, network->address, &address.sin_addr) != 1) return 0;
    /* A trust store makes GnuTLS ask for a client certificate. Authentication
     * is by local fingerprint pin, never by the untrusted beacon name. */
    engine->server = MHD_start_daemon(MHD_USE_INTERNAL_POLLING_THREAD | MHD_USE_TLS,
        port, allowed, engine, handle, engine,
        MHD_OPTION_SOCK_ADDR, (struct sockaddr *)&address,
        MHD_OPTION_HTTPS_MEM_KEY, engine->key.data,
        MHD_OPTION_HTTPS_MEM_CERT, engine->certificate.data,
        MHD_OPTION_HTTPS_MEM_TRUST, engine->certificate.data,
        MHD_OPTION_HTTPS_PRIORITIES, RD_TLS,
        MHD_OPTION_CONNECTION_TIMEOUT, 30u,
        MHD_OPTION_CONNECTION_LIMIT, 16u,
        MHD_OPTION_PER_IP_CONNECTION_LIMIT, 6u,
        MHD_OPTION_THREAD_POOL_SIZE, 3u,
        MHD_OPTION_NOTIFY_COMPLETED, completed, engine,
        MHD_OPTION_END);
    if (!engine->server) return 0;
    const union MHD_DaemonInfo *info = MHD_get_daemon_info(engine->server, MHD_DAEMON_INFO_BIND_PORT);
    return info ? info->port : 0;
}
