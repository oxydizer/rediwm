#include "internal.h"
#include <ifaddrs.h>
#include <net/if.h>
#include <qrencode.h>

#define GROUP "239.255.85.32"
#define DISCOVERY_PORT 43671

static bool private_ip(struct in_addr address) {
    uint32_t ip = ntohl(address.s_addr);
    return (ip >> 24) == 10 || (ip >> 20) == 0xac1 || (ip >> 16) == 0xc0a8 ||
           (ip >> 16) == 0xa9fe || (ip >> 24) == 127;
}

bool rd_on_network(const rd_network *network, struct in_addr address) {
    struct in_addr local;
    return inet_pton(AF_INET, network->address, &local) == 1 && network->mask &&
           ((address.s_addr ^ local.s_addr) & network->mask) == 0;
}

/* Bind to one interface, never INADDR_ANY for file transfers. Prefer a LAN
 * to loopback and let a multihomed user select a specific local address. */
bool rd_local(rd_network *network, const char *address) {
    struct ifaddrs *interfaces;
    if (getifaddrs(&interfaces) != 0) return false;
    int best = 0;
    for (struct ifaddrs *item = interfaces; item; item = item->ifa_next) {
        if (!item->ifa_addr || !item->ifa_netmask || !(item->ifa_flags & IFF_UP) ||
            item->ifa_addr->sa_family != AF_INET) continue;
        struct in_addr ip = ((struct sockaddr_in *)item->ifa_addr)->sin_addr;
        uint32_t mask = ((struct sockaddr_in *)item->ifa_netmask)->sin_addr.s_addr;
        char text[INET_ADDRSTRLEN];
        if (!mask || !inet_ntop(AF_INET, &ip, text, sizeof(text))) continue;
        if (address && *address) {
            if (strcmp(address, text) != 0) continue;
        } else if (!private_ip(ip)) continue;
        int score = (item->ifa_flags & IFF_LOOPBACK) ? 1 : 2;
        if (score > 1 && (!strncmp(item->ifa_name, "wl", 2) || !strncmp(item->ifa_name, "en", 2) ||
                          !strncmp(item->ifa_name, "eth", 3))) score++;
        if (score <= best) continue;
        best = score;
        strcpy(network->address, text);
        network->mask = mask;
    }
    freeifaddrs(interfaces);
    return best != 0;
}

int rd_discovery(const rd_network *network) {
    int fd = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
    if (fd < 0) return -1;
    const int one = 1;
    unsigned char ttl = 1;
    const struct sockaddr_in addr = {.sin_family = AF_INET, .sin_port = htons(DISCOVERY_PORT)};
    struct ip_mreq membership = {0};
    if (inet_pton(AF_INET, network->address, &membership.imr_interface) != 1 ||
        inet_pton(AF_INET, GROUP, &membership.imr_multiaddr) != 1 ||
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one)) ||
        bind(fd, (const struct sockaddr *)&addr, sizeof(addr)) ||
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, sizeof(ttl)) ||
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &membership.imr_interface, sizeof(struct in_addr)) ||
        setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &membership, sizeof(membership))) {
        close(fd);
        return -1;
    }
    return fd;
}

bool rd_announce(int fd, const char *message) {
    struct sockaddr_in target = {.sin_family = AF_INET, .sin_port = htons(DISCOVERY_PORT)};
    if (inet_pton(AF_INET, GROUP, &target.sin_addr) != 1) return false;
    const size_t length = strlen(message);
    return sendto(fd, message, length, 0, (struct sockaddr *)&target, sizeof(target)) == (ssize_t)length;
}

int rd_beacon(int fd, const rd_network *network, char *address, char *message, size_t capacity) {
    struct sockaddr_in source = {0};
    socklen_t size = sizeof(source);
    ssize_t got = recvfrom(fd, message, capacity, 0, (struct sockaddr *)&source, &size);
    if (got < 0) return -1;
    if (!got || (size_t)got == capacity || size < sizeof(source) || source.sin_family != AF_INET ||
        !rd_on_network(network, source.sin_addr) ||
        !inet_ntop(AF_INET, &source.sin_addr, address, INET_ADDRSTRLEN)) return 0;
    return (int)got;
}

int rd_qr(const char *url, unsigned char *modules) {
    QRcode *code = QRcode_encodeString8bit(url, 0, QR_ECLEVEL_M);
    if (!code) return 0;
    int width = code->width;
    if (width > 0 && width <= RD_QR_WIDTH) {
        for (int i = 0; i < width * width; ++i) modules[i] = code->data[i] & 1;
    } else width = 0;
    QRcode_free(code);
    return width;
}
