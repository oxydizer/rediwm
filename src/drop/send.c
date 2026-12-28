#include "internal.h"
#include <poll.h>

/* Connect only to the selected LAN and only to the numeric address from the
 * beacon. No proxies, DNS lookup, redirects, or fallback to cleartext. */
static int connect_peer(rd_engine *engine, const rd_network *network, const char *address, uint16_t port) {
    struct sockaddr_in peer = {.sin_family = AF_INET, .sin_port = htons(port)};
    struct sockaddr_in local = {.sin_family = AF_INET};
    if (inet_pton(AF_INET, network->address, &local.sin_addr) != 1 ||
        inet_pton(AF_INET, address, &peer.sin_addr) != 1 ||
        !rd_on_network(network, peer.sin_addr) || !port) return -1;
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    pthread_mutex_lock(&engine->mutex);
    engine->sending = fd;
    const bool cancel = engine->cancel;
    pthread_mutex_unlock(&engine->mutex);
    if (cancel || bind(fd, (struct sockaddr *)&local, sizeof(local)) != 0) goto fail;
    if (connect(fd, (struct sockaddr *)&peer, sizeof(peer)) < 0) {
        if (errno != EINPROGRESS) goto fail;
        struct pollfd poll_fd = {.fd = fd, .events = POLLOUT};
        int error = 0;
        socklen_t size = sizeof(error);
        if (poll(&poll_fd, 1, 5000) < 1 || getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) < 0 || error) goto fail;
    }
    const struct timeval timeout = {.tv_sec = 15};
    if (fcntl(fd, F_SETFL, 0) || setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) ||
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout))) goto fail;
    return fd;
fail:
    pthread_mutex_lock(&engine->mutex);
    engine->sending = -1;
    pthread_mutex_unlock(&engine->mutex);
    close(fd);
    return -1;
}

static bool send_all(gnutls_session_t session, const void *data, size_t length) {
    const unsigned char *bytes = data;
    while (length) {
        ssize_t sent = gnutls_record_send(session, bytes, length);
        if (sent == GNUTLS_E_INTERRUPTED) continue;
        if (sent <= 0) return false;
        length -= sent;
        bytes += sent;
    }
    return true;
}

static rd_result transfer(gnutls_session_t session, const struct source *source,
                          const char *address, uint16_t port) {
    if (!rd_unchanged(source)) return RD_CHANGED;
    char encoded[RD_ENCODED_LEN], header[1536];
    rd_encode(source->item.name, encoded);
    int length = snprintf(header, sizeof(header),
        "POST /native HTTP/1.1\r\nHost: %s:%u\r\nConnection: close\r\n"
        "X-RediDrop-Name: %s\r\nContent-Type: application/octet-stream\r\n"
        "Content-Length: %llu\r\n\r\n", address, (unsigned)port, encoded,
        (unsigned long long)source->item.size);
    if (length <= 0 || (size_t)length >= sizeof(header) || !send_all(session, header, (size_t)length))
        return RD_FAILED;
    unsigned char buffer[65536];
    uint64_t offset = 0;
    while (offset < source->item.size) {
        uint64_t left = source->item.size - offset;
        size_t count = left > sizeof(buffer) ? sizeof(buffer) : (size_t)left;
        ssize_t got = pread(source->fd, buffer, count, (off_t)offset);
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0 || !rd_unchanged(source)) return RD_CHANGED;
        if (!send_all(session, buffer, (size_t)got)) return RD_FAILED;
        offset += got;
    }
    size_t used = 0;
    while (used < sizeof(header) - 1) {
        ssize_t got = gnutls_record_recv(session, header + used, sizeof(header) - 1 - used);
        if (got == GNUTLS_E_INTERRUPTED) continue;
        if (got <= 0) return RD_FAILED;
        used += got;
        header[used] = 0;
        if (strstr(header, "\r\n")) {
            if (!strncmp(header, "HTTP/1.1 201 ", 13)) return RD_OK;
            if (!strncmp(header, "HTTP/1.1 403 ", 13)) return RD_REFUSED;
            return RD_FAILED;
        }
    }
    return RD_FAILED;
}

static rd_result send_one(rd_engine *engine, gnutls_certificate_credentials_t credentials,
                          const rd_network *network, const char *address, uint16_t port, const char *pin,
                          const struct source *source) {
    rd_result result = RD_OFFLINE;
    int fd = connect_peer(engine, network, address, port);
    if (fd < 0) return result;
    gnutls_session_t session = NULL;
    if (gnutls_init(&session, GNUTLS_CLIENT | GNUTLS_FORCE_CLIENT_CERT | GNUTLS_NO_SIGNAL) < 0 ||
        gnutls_priority_set_direct(session, RD_TLS, NULL) < 0 ||
        gnutls_credentials_set(session, GNUTLS_CRD_CERTIFICATE, credentials) < 0) goto done;
    gnutls_transport_set_int(session, fd);
    gnutls_handshake_set_timeout(session, 6000);
    gnutls_record_set_timeout(session, 15000);
    int status;
    do status = gnutls_handshake(session); while (status == GNUTLS_E_INTERRUPTED);
    if (status < 0) goto done;
    char actual[RD_PIN_LEN + 1];
    if (!rd_peer(session, actual) || strcmp(actual, pin) != 0) {
        result = RD_WRONG_PEER;
        goto done;
    }
    /* Recheck local trust after the handshake and before leaking even a
     * filename. The server checks our certificate independently. */
    result = rd_trusted(engine, pin) ? transfer(session, source, address, port) : RD_UNTRUSTED;
    gnutls_bye(session, GNUTLS_SHUT_WR);
done:
    if (session) gnutls_deinit(session);
    pthread_mutex_lock(&engine->mutex);
    engine->sending = -1;
    pthread_mutex_unlock(&engine->mutex);
    close(fd);
    return result;
}

void rd_prepare_send(rd_engine *engine) {
    pthread_mutex_lock(&engine->mutex);
    engine->cancel = false;
    pthread_mutex_unlock(&engine->mutex);
}

void rd_cancel(rd_engine *engine) {
    pthread_mutex_lock(&engine->mutex);
    engine->cancel = true;
    if (engine->sending >= 0) shutdown(engine->sending, SHUT_RDWR);
    pthread_mutex_unlock(&engine->mutex);
}

/* The caller freezes its queue until the worker completes. */
rd_result rd_send(rd_engine *engine, const rd_network *network, const char *address, uint16_t port,
                  const char *pin, size_t first, size_t *sent) {
    *sent = 0;
    if (!rd_trusted(engine, pin)) return RD_UNTRUSTED;
    if (first >= engine->count) return RD_NO_FILE;
    gnutls_certificate_credentials_t credentials;
    if (gnutls_certificate_allocate_credentials(&credentials) < 0) return RD_FAILED;
    rd_result result = RD_FAILED;
    if (gnutls_certificate_set_x509_key_mem(credentials, &engine->certificate, &engine->key, GNUTLS_X509_FMT_PEM) >= 0) {
        while (first + *sent < engine->count) {
            result = send_one(engine, credentials, network, address, port, pin, &engine->queue[first + *sent]);
            if (result != RD_OK) break;
            ++*sent;
        }
    }
    gnutls_certificate_free_credentials(credentials);
    pthread_mutex_lock(&engine->mutex);
    if (engine->cancel && result != RD_OK) result = RD_CANCELED;
    pthread_mutex_unlock(&engine->mutex);
    return result;
}
