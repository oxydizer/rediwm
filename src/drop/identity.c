#include "internal.h"

/* Persist one key and leaf certificate together. Both halves of a native
 * connection compare the handshake certificate with a locally approved pin. */
static void hex(const unsigned char *bytes, size_t count, char *output) {
    static const char digits[] = "0123456789abcdef";
    for (size_t i = 0; i < count; ++i) {
        output[i * 2] = digits[bytes[i] >> 4];
        output[i * 2 + 1] = digits[bytes[i] & 15];
    }
    output[2 * count] = 0;
}

bool rd_random(char token[RD_PIN_LEN + 1]) {
    unsigned char bytes[32];
    if (gnutls_rnd(GNUTLS_RND_RANDOM, bytes, sizeof(bytes)) < 0) return false;
    hex(bytes, sizeof(bytes), token);
    gnutls_memset(bytes, 0, sizeof(bytes));
    return true;
}

static bool fingerprint(const gnutls_datum_t *der, char pin[RD_PIN_LEN + 1]) {
    unsigned char hash[32];
    size_t size = sizeof(hash);
    if (gnutls_fingerprint(GNUTLS_DIG_SHA256, der, hash, &size) < 0 || size != sizeof(hash)) return false;
    hex(hash, size, pin);
    return true;
}

bool rd_peer(gnutls_session_t session, char pin[RD_PIN_LEN + 1]) {
    unsigned count = 0;
    const gnutls_datum_t *certs = gnutls_certificate_get_peers(session, &count);
    return certs && count > 0 && fingerprint(&certs[0], pin);
}

static bool create_identity(int dir) {
    gnutls_x509_privkey_t key = NULL;
    gnutls_x509_crt_t cert = NULL;
    gnutls_datum_t private = {0}, public = {0};
    unsigned char serial[16];
    time_t now = time(NULL);
    bool ok = false;
    if (gnutls_x509_privkey_init(&key) < 0 || gnutls_x509_crt_init(&cert) < 0 ||
        gnutls_rnd(GNUTLS_RND_NONCE, serial, sizeof(serial)) < 0) goto done;
    serial[0] = (serial[0] & 0x7f) | 1;
    if (gnutls_x509_privkey_generate(key, GNUTLS_PK_ECDSA, GNUTLS_CURVE_TO_BITS(GNUTLS_ECC_CURVE_SECP256R1), 0) < 0 ||
        gnutls_x509_crt_set_version(cert, 3) < 0 ||
        gnutls_x509_crt_set_serial(cert, serial, sizeof(serial)) < 0 ||
        gnutls_x509_crt_set_key(cert, key) < 0 ||
        gnutls_x509_crt_set_activation_time(cert, now - 3600) < 0 ||
        gnutls_x509_crt_set_expiration_time(cert, now + 10LL * 365 * 86400) < 0 ||
        gnutls_x509_crt_set_dn_by_oid(cert, GNUTLS_OID_X520_COMMON_NAME, 0, "RediDrop", 8) < 0 ||
        gnutls_x509_crt_set_basic_constraints(cert, 0, -1) < 0 ||
        gnutls_x509_crt_set_key_usage(cert, GNUTLS_KEY_DIGITAL_SIGNATURE) < 0 ||
        gnutls_x509_crt_sign2(cert, cert, key, GNUTLS_DIG_SHA256, 0) < 0 ||
        gnutls_x509_privkey_export2(key, GNUTLS_X509_FMT_PEM, &private) < 0 ||
        gnutls_x509_crt_export2(cert, GNUTLS_X509_FMT_PEM, &public) < 0) goto done;
    char temp[RD_PIN_LEN + 1];
    if (!rd_random(temp)) goto done;
    int fd = openat(dir, temp, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600);
    if (fd < 0) goto done;
    if (rd_write(fd, private.data, private.size) && rd_write(fd, public.data, public.size) && fsync(fd) == 0) {
        ok = linkat(dir, temp, dir, "identity.pem", 0) == 0 || errno == EEXIST;
    }
    close(fd);
    unlinkat(dir, temp, 0);
done:
    if (private.data) gnutls_memset(private.data, 0, private.size);
    gnutls_free(private.data);
    gnutls_free(public.data);
    if (cert) gnutls_x509_crt_deinit(cert);
    if (key) gnutls_x509_privkey_deinit(key);
    return ok;
}

bool rd_identity(rd_engine *engine) {
    int flags = O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW;
    int fd = openat(engine->state, "identity.pem", flags);
    if (fd < 0 && errno == ENOENT && create_identity(engine->state))
        fd = openat(engine->state, "identity.pem", flags);
    if (fd < 0) return false;
    unsigned char data[16384];
    struct stat info;
    bool ok = false;
    gnutls_x509_crt_t cert = NULL;
    gnutls_x509_privkey_t key = NULL;
    gnutls_datum_t der = {0};
    if (fstat(fd, &info) || !S_ISREG(info.st_mode) || info.st_uid != getuid() ||
        (info.st_mode & 0077) || info.st_size < 1 || info.st_size >= (off_t)sizeof(data)) goto done;
    size_t used = 0;
    while (used < (size_t)info.st_size) {
        ssize_t got = read(fd, data + used, (size_t)info.st_size - used);
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0) goto done;
        used += got;
    }
    const gnutls_datum_t pem = {.data = data, .size = (unsigned)used};
    if (gnutls_x509_crt_init(&cert) < 0 || gnutls_x509_privkey_init(&key) < 0 ||
        gnutls_x509_crt_import(cert, &pem, GNUTLS_X509_FMT_PEM) < 0 ||
        gnutls_x509_privkey_import(key, &pem, GNUTLS_X509_FMT_PEM) < 0 ||
        gnutls_x509_crt_export2(cert, GNUTLS_X509_FMT_DER, &der) < 0 ||
        !fingerprint(&der, engine->fingerprint) ||
        gnutls_x509_crt_export2(cert, GNUTLS_X509_FMT_PEM, &engine->certificate) < 0 ||
        gnutls_x509_privkey_export2(key, GNUTLS_X509_FMT_PEM, &engine->key) < 0) goto done;
    ok = true;
done:
    close(fd);
    gnutls_memset(data, 0, sizeof(data));
    gnutls_free(der.data);
    if (cert) gnutls_x509_crt_deinit(cert);
    if (key) gnutls_x509_privkey_deinit(key);
    return ok;
}

const char *rd_fingerprint(rd_engine *engine) {
    return engine->fingerprint;
}

static bool marker(rd_engine *engine, const char *pin, char *path) {
    if (!pin || strlen(pin) != RD_PIN_LEN || strspn(pin, "0123456789abcdef") != RD_PIN_LEN ||
        strcmp(pin, engine->fingerprint) == 0) return false;
    snprintf(path, RD_PIN_LEN + 7, "trust-%s", pin);
    return true;
}

bool rd_trusted(rd_engine *engine, const char *pin) {
    char path[RD_PIN_LEN + 7];
    struct stat stat;
    return marker(engine, pin, path) &&
           !fstatat(engine->state, path, &stat, AT_SYMLINK_NOFOLLOW) &&
           S_ISREG(stat.st_mode) && stat.st_uid == getuid() && !(stat.st_mode & 0077);
}

bool rd_trust(rd_engine *engine, const char *pin, bool allow) {
    char path[RD_PIN_LEN + 7];
    if (!marker(engine, pin, path)) return false;
    if (!allow) {
        pthread_mutex_lock(&engine->mutex);
        bool removed = unlinkat(engine->state, path, 0) == 0 || errno == ENOENT;
        pthread_mutex_unlock(&engine->mutex);
        return removed;
    }
    int fd = openat(engine->state, path, O_CREAT | O_EXCL | O_CLOEXEC | O_WRONLY, 0600);
    if (fd < 0) return errno == EEXIST && rd_trusted(engine, pin);
    close(fd);
    return true;
}
