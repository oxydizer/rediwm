/* RediDrop's private transport interface. Only the app links TLS and HTTP. */
#ifndef REDIDROP_H
#define REDIDROP_H
#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

#define RD_MAX_ITEMS 64
#define RD_PIN_LEN 64
#define RD_NAME_LEN 255
#define RD_QR_WIDTH 177
#define RD_PHONE_SECONDS 600

typedef struct rd_engine rd_engine;
typedef struct {
    char address[16];
    uint32_t mask;
} rd_network;
typedef struct {
    char name[RD_NAME_LEN + 1];
    uint64_t size;
    char link[RD_NAME_LEN + 1]; /* Local display only, never a transfer name. */
} rd_item;
typedef enum {
    RD_OK, RD_BAD_NAME, RD_NO_FILE, RD_TOO_LARGE, RD_FULL, RD_IO, RD_OFFLINE,
    RD_UNTRUSTED, RD_WRONG_PEER, RD_REFUSED, RD_CHANGED, RD_FAILED, RD_CANCELED
} rd_result;

rd_engine *rd_open(const char *state, const char *inbox, int wake);
void rd_close(rd_engine *engine);
const char *rd_fingerprint(rd_engine *engine);
bool rd_trusted(rd_engine *engine, const char *pin);
bool rd_trust(rd_engine *engine, const char *pin, bool allow);
rd_result rd_add_file(rd_engine *engine, const char *path);
rd_result rd_add_bytes(rd_engine *engine, const char *name, const void *bytes, size_t length);
void rd_truncate(rd_engine *engine, size_t count);
void rd_remove(rd_engine *engine, size_t index);
size_t rd_items(rd_engine *engine, rd_item *items);
bool rd_received(rd_engine *engine, rd_item *item);

bool rd_local(rd_network *network, const char *address);
int rd_discovery(const rd_network *network);
bool rd_announce(int fd, const char *message);
int rd_beacon(int fd, const rd_network *network, char *address, char *message, size_t capacity);
uint16_t rd_listen(rd_engine *engine, const rd_network *network, uint16_t port, const char *page);
rd_result rd_send(rd_engine *engine, const rd_network *network, const char *address, uint16_t port, const char *pin, size_t first, size_t *sent);
void rd_prepare_send(rd_engine *engine);
void rd_cancel(rd_engine *engine);
bool rd_share(rd_engine *engine, char *token);
void rd_stop_share(rd_engine *engine);
int rd_qr(const char *url, unsigned char *modules);
#endif
