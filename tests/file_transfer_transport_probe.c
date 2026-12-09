/* Test-only native probe for the proposed 64-byte admission transport.
 * The only peers are inherited endpoints of private, unnamed socketpairs.
 * No Files service, compositor, evidence descriptors or filesystem jobs.
 */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif

#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

enum {
    VERSION = 1, FRAME_SIZE = 64, EPOCH_SIZE = 16,
    VERSION_OFFSET = 4, OPCODE_OFFSET = 6, FLAGS_OFFSET = 7,
    EPOCH_OFFSET = 8, CLAIM_OFFSET = 24, GENERATION_OFFSET = 32,
    ARGUMENT_OFFSET = 40, ARGUMENT_SIZE = 8,
    MAX_DISPATCH = 16, PRESSURE_SEND_LIMIT = 512, FIXTURE_SNDBUF = 4096,
    RESERVATION_LIMIT = 1, ORIGIN_LIMIT = 16, WAIT_MS = 500,
};

enum opcode {
    HELLO = 1, HELLO_ACK, PREPARE, READY, REFUSED, COMMIT, ABORT,
    RETIREMENT_REQUESTED, RETIRE_ORIGIN, ORIGIN_RETIRED, QUERY_RECEIPT,
    RELEASE_RECEIPT, RECEIPT, ASSOCIATE_BEGIN, ASSOCIATE_RETURN, ASSOCIATE_ACCEPT,
};

enum direction { FROM_COMPOSITOR, FROM_FILES };
enum sent { ACCEPTED, WOULD_BLOCK, UNCERTAIN };
enum received { PACKET, IDLE, END_OR_EMPTY, INVALID_SIZE, ANCILLARY, IO_ERROR };

static const uint8_t magic[] = { 'R', 'F', 'T', '1' };
static const uint8_t epoch[EPOCH_SIZE] = {
    0x65, 0x23, 0x41, 0xa8, 0x77, 0x16, 0x04, 0x32,
    0x88, 0x29, 0x0e, 0x12, 0x73, 0x99, 0x49, 0xf2,
};

struct record {
    uint8_t opcode;
    uint8_t epoch[EPOCH_SIZE];
    uint64_t claim;
    uint64_t generation;
    uint64_t arguments[3];
};

static void store_u64(uint8_t *out, uint64_t value) {
    for (unsigned i = 0; i < ARGUMENT_SIZE; ++i) {
        out[ARGUMENT_SIZE - 1 - i] = (uint8_t)value;
        value >>= 8;
    }
}

static uint64_t load_u64(const uint8_t *bytes) {
    uint64_t value = 0;
    for (unsigned i = 0; i < ARGUMENT_SIZE; ++i)
        value = (value << 8) | bytes[i];
    return value;
}

static void encode(const struct record *record, uint8_t *bytes) {
    memset(bytes, 0, FRAME_SIZE);
    memcpy(bytes, magic, sizeof magic);
    bytes[VERSION_OFFSET] = VERSION >> 8;
    bytes[VERSION_OFFSET + 1] = VERSION;
    bytes[OPCODE_OFFSET] = record->opcode;
    memcpy(bytes + EPOCH_OFFSET, record->epoch, EPOCH_SIZE);
    store_u64(bytes + CLAIM_OFFSET, record->claim);
    store_u64(bytes + GENERATION_OFFSET, record->generation);
    for (unsigned i = 0; i < 3; ++i)
        store_u64(bytes + ARGUMENT_OFFSET + i * ARGUMENT_SIZE, record->arguments[i]);
}

static bool window_id_valid(uint64_t window_id) {
    return window_id != 0 && window_id <= UINT64_MAX >> 2;
}

static bool valid_fields(const struct record *record, enum direction direction) {
    const uint64_t arg0 = record->arguments[0];
    const uint64_t arg1 = record->arguments[1];
    const uint64_t arg2 = record->arguments[2];
    const bool control_generation = record->claim == 0 && record->generation != 0;
    const bool origin = control_generation && arg0 != 0 && arg0 <= ORIGIN_LIMIT &&
        window_id_valid(arg1) && arg2 == 0;
    const bool reservation = record->claim != 0 && record->generation != 0 &&
        arg0 < RESERVATION_LIMIT;
    switch (record->opcode) {
    case HELLO:
    case HELLO_ACK:
        return direction == (record->opcode == HELLO ? FROM_COMPOSITOR : FROM_FILES) &&
            record->claim == 0 && record->generation == 0 &&
            arg0 == 0 && arg1 == 0 && arg2 == 0;
    case PREPARE:
        return direction == FROM_COMPOSITOR && record->claim != 0 &&
            record->generation == 0 && arg0 != 0 && arg1 != 0 && arg2 != 0;
    case READY:
        return direction == FROM_FILES && reservation && arg1 == 0 && arg2 == 0;
    case REFUSED:
        return direction == FROM_FILES && record->claim != 0 &&
            record->generation == 0 && arg0 >= 1 && arg0 <= 3 && arg1 == 0 && arg2 == 0;
    case COMMIT:
    case ABORT:
    case QUERY_RECEIPT:
    case RELEASE_RECEIPT:
        return direction == FROM_COMPOSITOR && reservation && arg1 == 0 && arg2 == 0;
    case RETIREMENT_REQUESTED:
    case ORIGIN_RETIRED:
        return direction == FROM_FILES && origin;
    case RETIRE_ORIGIN:
        return direction == FROM_COMPOSITOR && origin;
    case RECEIPT:
        return direction == FROM_FILES && reservation && arg1 >= 1 && arg1 <= 3 &&
            (arg1 == 1 ? arg2 != 0 : arg2 == 0);
    case ASSOCIATE_BEGIN:
        return direction == FROM_FILES && control_generation &&
            window_id_valid(arg0) && arg1 != 0 && arg2 == 0;
    case ASSOCIATE_ACCEPT:
        return direction == FROM_COMPOSITOR &&
            control_generation && window_id_valid(arg0) && arg1 == 0 && arg2 == 0;
    case ASSOCIATE_RETURN:
        return direction == FROM_FILES && control_generation &&
            (arg0 != 0 || arg1 != 0) && window_id_valid(arg2);
    default:
        return false;
    }
}

static bool decode(const uint8_t *bytes, size_t size, enum direction direction,
    const uint8_t *expected_epoch, struct record *record) {
    if (size != FRAME_SIZE || memcmp(bytes, magic, sizeof magic) != 0 ||
        bytes[VERSION_OFFSET] != 0 || bytes[VERSION_OFFSET + 1] != VERSION ||
        bytes[FLAGS_OFFSET] != 0)
        return false;

    const uint8_t zero_epoch[EPOCH_SIZE] = { 0 };
    if (memcmp(bytes + EPOCH_OFFSET, zero_epoch, EPOCH_SIZE) == 0)
        return false;
    if (expected_epoch == NULL) {
        if (bytes[OPCODE_OFFSET] != HELLO)
            return false;
    } else if (memcmp(bytes + EPOCH_OFFSET, expected_epoch, EPOCH_SIZE) != 0) {
        return false;
    }

    struct record candidate = {
        .opcode = bytes[OPCODE_OFFSET],
        .claim = load_u64(bytes + CLAIM_OFFSET),
        .generation = load_u64(bytes + GENERATION_OFFSET),
    };
    memcpy(candidate.epoch, bytes + EPOCH_OFFSET, EPOCH_SIZE);
    for (unsigned i = 0; i < 3; ++i)
        candidate.arguments[i] = load_u64(bytes + ARGUMENT_OFFSET + i * ARGUMENT_SIZE);
    if (!valid_fields(&candidate, direction))
        return false;

    *record = candidate;
    return true;
}

static void open_pair(int *pair) {
    assert(socketpair(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC | SOCK_NONBLOCK,
        0, pair) == 0);
    for (unsigned i = 0; i < 2; ++i) {
        const int status = fcntl(pair[i], F_GETFL);
        const int flags = fcntl(pair[i], F_GETFD);
        assert(status >= 0 && (status & O_NONBLOCK) != 0);
        assert(flags >= 0 && (flags & FD_CLOEXEC) != 0);
    }
}

static int send_flags(void) {
#ifdef __FreeBSD__
    return MSG_DONTWAIT | MSG_NOSIGNAL | MSG_EOR;
#else
    return MSG_DONTWAIT | MSG_NOSIGNAL;
#endif
}

static enum sent emit(int fd, const struct record *record) {
    uint8_t bytes[FRAME_SIZE];
    encode(record, bytes);
    const ssize_t size = send(fd, bytes, sizeof bytes, send_flags());
    if (size == FRAME_SIZE)
        return ACCEPTED;
    if (size < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
        return WOULD_BLOCK;
    return UNCERTAIN;
}

static enum received receive_packet(int fd, uint8_t *bytes) {
    struct iovec vector = { .iov_base = bytes, .iov_len = FRAME_SIZE };
    struct msghdr header = { .msg_iov = &vector, .msg_iovlen = 1 };
    /* Deliberately no control buffer. v1 never adopts an attached descriptor. */
    const ssize_t size = recvmsg(fd, &header, MSG_DONTWAIT);
    if (size < 0)
        return errno == EAGAIN || errno == EWOULDBLOCK ? IDLE : IO_ERROR;
    if ((header.msg_flags & MSG_CTRUNC) != 0)
        return ANCILLARY;
    if (size == 0)
        return END_OR_EMPTY;
    if (size != FRAME_SIZE || (header.msg_flags & MSG_TRUNC) != 0)
        return INVALID_SIZE;
#ifdef __FreeBSD__
    if ((header.msg_flags & MSG_EOR) == 0)
        return INVALID_SIZE;
#endif
    return PACKET;
}

static struct record message(uint8_t opcode, uint64_t claim, uint64_t generation) {
    struct record record = { .opcode = opcode, .claim = claim, .generation = generation };
    memcpy(record.epoch, epoch, EPOCH_SIZE);
    return record;
}

static void expect_commit(int fd, uint64_t claim) {
    uint8_t bytes[FRAME_SIZE];
    struct record record;
    assert(receive_packet(fd, bytes) == PACKET);
    assert(decode(bytes, sizeof bytes, FROM_COMPOSITOR, epoch, &record));
    assert(record.opcode == COMMIT && record.claim == claim && record.generation == 1);
}

static void codec_checks(void) {
    const struct record at = message(COMMIT, UINT64_C(0x0102030405060708), 5);
    uint8_t bytes[FRAME_SIZE];
    struct record result;
    encode(&at, bytes);
    assert(bytes[CLAIM_OFFSET] == 1 && bytes[CLAIM_OFFSET + 7] == 8);
    assert(decode(bytes, sizeof bytes, FROM_COMPOSITOR, epoch, &result));
    assert(result.claim == at.claim && result.generation == 5);
    assert(!decode(bytes, sizeof bytes - 1, FROM_COMPOSITOR, epoch, &result));
    assert(!decode(bytes, sizeof bytes, FROM_FILES, epoch, &result));
    assert(!decode(bytes, sizeof bytes, FROM_COMPOSITOR, NULL, &result));

    bytes[FLAGS_OFFSET] = 1;
    assert(!decode(bytes, sizeof bytes, FROM_COMPOSITOR, epoch, &result));
    bytes[FLAGS_OFFSET] = 0;
    bytes[VERSION_OFFSET + 1] = 2;
    assert(!decode(bytes, sizeof bytes, FROM_COMPOSITOR, epoch, &result));
    bytes[VERSION_OFFSET + 1] = VERSION;
    bytes[EPOCH_OFFSET] ^= 1;
    assert(!decode(bytes, sizeof bytes, FROM_COMPOSITOR, epoch, &result));
    bytes[EPOCH_OFFSET] ^= 1;
    bytes[ARGUMENT_OFFSET + 7] = RESERVATION_LIMIT;
    assert(!decode(bytes, sizeof bytes, FROM_COMPOSITOR, epoch, &result));

    struct record receipt = message(RECEIPT, 1, 1);
    receipt.arguments[1] = 1;
    encode(&receipt, bytes);
    assert(!decode(bytes, sizeof bytes, FROM_FILES, epoch, &result));
    receipt.arguments[2] = 42;
    encode(&receipt, bytes);
    assert(decode(bytes, sizeof bytes, FROM_FILES, epoch, &result));
    receipt.arguments[1] = 3;
    encode(&receipt, bytes);
    assert(!decode(bytes, sizeof bytes, FROM_FILES, epoch, &result));
}

static void bootstrap_checks(void) {
    int pair[2];
    open_pair(pair);
    uint8_t bytes[FRAME_SIZE];
    struct record received;

    const struct record hello = message(HELLO, 0, 0);
    assert(emit(pair[0], &hello) == ACCEPTED);
    assert(receive_packet(pair[1], bytes) == PACKET);
    assert(decode(bytes, sizeof bytes, FROM_COMPOSITOR, NULL, &received));
    struct record ack = message(HELLO_ACK, 0, 0);
    memcpy(ack.epoch, received.epoch, EPOCH_SIZE);
    assert(emit(pair[1], &ack) == ACCEPTED);
    assert(receive_packet(pair[0], bytes) == PACKET);
    assert(decode(bytes, sizeof bytes, FROM_FILES, epoch, &received));
    assert(received.opcode == HELLO_ACK);
    assert(close(pair[0]) == 0);
    assert(close(pair[1]) == 0);
}

static void origin_association_checks(void) {
    int pair[2];
    open_pair(pair);
    enum { COMPOSITOR_PEER, FILES_PEER };
    const uint64_t window_id = 61, serial = 14;
    struct record begin = message(ASSOCIATE_BEGIN, 0, serial);
    begin.arguments[0] = window_id;
    begin.arguments[1] = 9;
    struct record proof = message(ASSOCIATE_RETURN, 0, serial);
    proof.arguments[0] = UINT64_C(0x85ac8764d02db8d6);
    proof.arguments[1] = UINT64_C(0xb187171901fdaf80);
    proof.arguments[2] = window_id;
    struct record accept = message(ASSOCIATE_ACCEPT, 0, serial);
    accept.arguments[0] = window_id;
    struct record retired = message(ORIGIN_RETIRED, 0, 4);
    retired.arguments[0] = ORIGIN_LIMIT;
    retired.arguments[1] = window_id;

    const struct record records[] = { begin, proof, accept, retired };
    for (size_t index = 0; index < sizeof records / sizeof *records; ++index) {
        const struct record *outgoing = &records[index];
        const bool from_compositor = outgoing->opcode == ASSOCIATE_ACCEPT;
        const enum direction direction = from_compositor ? FROM_COMPOSITOR : FROM_FILES;
        uint8_t bytes[FRAME_SIZE];
        struct record received;
        assert(emit(pair[from_compositor ? COMPOSITOR_PEER : FILES_PEER], outgoing) == ACCEPTED);
        assert(receive_packet(pair[from_compositor ? FILES_PEER : COMPOSITOR_PEER], bytes) == PACKET);
        assert(decode(bytes, sizeof bytes, direction, epoch, &received));
        assert(received.opcode == outgoing->opcode && received.generation == outgoing->generation);
        assert(memcmp(received.arguments, outgoing->arguments, sizeof received.arguments) == 0);
        assert(!decode(bytes, sizeof bytes, from_compositor ? FROM_FILES : FROM_COMPOSITOR, epoch, &received));
        bytes[EPOCH_OFFSET] ^= 1;
        assert(!decode(bytes, sizeof bytes, direction, epoch, &received));
    }

    uint8_t bytes[FRAME_SIZE];
    struct record received;
    encode(&begin, bytes);
    store_u64(bytes + ARGUMENT_OFFSET + ARGUMENT_SIZE, 0);
    assert(!decode(bytes, sizeof bytes, FROM_FILES, epoch, &received));
    encode(&retired, bytes);
    bytes[ARGUMENT_OFFSET + 7] = ORIGIN_LIMIT + 1;
    assert(!decode(bytes, sizeof bytes, FROM_FILES, epoch, &received));
    encode(&retired, bytes);
    store_u64(bytes + ARGUMENT_OFFSET + ARGUMENT_SIZE, UINT64_MAX);
    assert(!decode(bytes, sizeof bytes, FROM_FILES, epoch, &received));
    encode(&retired, bytes);
    bytes[FRAME_SIZE - 1] = 1;
    assert(!decode(bytes, sizeof bytes, FROM_FILES, epoch, &received));
    encode(&proof, bytes);
    memset(bytes + ARGUMENT_OFFSET, 0, 2 * ARGUMENT_SIZE);
    assert(!decode(bytes, sizeof bytes, FROM_FILES, epoch, &received));
    assert(close(pair[0]) == 0);
    assert(close(pair[1]) == 0);
}

static void pressure_and_close_checks(void) {
    int pair[2];
    open_pair(pair);
    const int buffer = FIXTURE_SNDBUF;
    assert(setsockopt(pair[0], SOL_SOCKET, SO_SNDBUF, &buffer, sizeof buffer) == 0);
    uint64_t accepted = 0;
    for (uint64_t claim = 1; claim <= PRESSURE_SEND_LIMIT; ++claim) {
        const struct record record = message(COMMIT, claim, 1);
        const enum sent result = emit(pair[0], &record);
        if (result == WOULD_BLOCK)
            break;
        assert(result == ACCEPTED);
        ++accepted;
    }
    assert(accepted > 0 && accepted < PRESSURE_SEND_LIMIT);
    assert(close(pair[0]) == 0);
    for (uint64_t first = 1; first <= accepted; first += MAX_DISPATCH) {
        for (uint64_t claim = first; claim <= accepted && claim < first + MAX_DISPATCH; ++claim)
            expect_commit(pair[1], claim);
    }
    uint8_t bytes[FRAME_SIZE];
    assert(receive_packet(pair[1], bytes) == END_OR_EMPTY);
    const struct record after_close = message(COMMIT, accepted + 1, 1);
    assert(emit(pair[1], &after_close) == UNCERTAIN);
    assert(close(pair[1]) == 0);
}

static void malformed_suffix_check(size_t malformed_size, enum received expected) {
    int pair[2];
    open_pair(pair);
    const struct record before = message(COMMIT, 1, 1);
    const struct record after = message(COMMIT, 2, 1);
    uint8_t payload[FRAME_SIZE + 1] = { 0 };

    assert(emit(pair[0], &before) == ACCEPTED);
    assert(send(pair[0], payload, malformed_size, send_flags()) == (ssize_t)malformed_size);
    assert(emit(pair[0], &after) == ACCEPTED);
    assert(close(pair[0]) == 0);
    expect_commit(pair[1], 1);
    assert(receive_packet(pair[1], payload) == expected);
    /* The decoder closes here. It never seeks a valid-looking suffix. */
    assert(close(pair[1]) == 0);
}

static void ancillary_checks(void) {
    int pair[2];
    open_pair(pair);
    int pipe_fds[2];
    assert(pipe(pipe_fds) == 0);
    assert(fcntl(pipe_fds[0], F_SETFL, O_NONBLOCK) == 0);

    uint8_t bytes[FRAME_SIZE];
    const struct record record = message(COMMIT, 1, 1);
    encode(&record, bytes);
    struct iovec vector = { .iov_base = bytes, .iov_len = sizeof bytes };
    union {
        struct cmsghdr aligned;
        uint8_t bytes[CMSG_SPACE(sizeof(int))];
    } ancillary = { 0 };
    struct msghdr header = {
        .msg_iov = &vector, .msg_iovlen = 1,
        .msg_control = ancillary.bytes, .msg_controllen = sizeof ancillary.bytes,
    };
    struct cmsghdr *control = CMSG_FIRSTHDR(&header);
    assert(control != NULL);
    control->cmsg_level = SOL_SOCKET;
    control->cmsg_type = SCM_RIGHTS;
    control->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(control), &pipe_fds[1], sizeof(int));

    assert(sendmsg(pair[0], &header, send_flags()) == FRAME_SIZE);
    assert(close(pipe_fds[1]) == 0);
    assert(receive_packet(pair[1], bytes) == ANCILLARY);
    /* No writer remains if the kernel discarded the unexpected descriptor. */
    char unused;
    assert(read(pipe_fds[0], &unused, 1) == 0);
    assert(close(pipe_fds[0]) == 0);
    assert(close(pair[0]) == 0);
    assert(close(pair[1]) == 0);
}

static void peer_death_check(bool send_first) {
    int pair[2];
    open_pair(pair);
    const pid_t child = fork();
    assert(child >= 0);
    if (child == 0) {
        if (close(pair[1]) != 0)
            _exit(1);
        if (send_first) {
            const struct record record = message(COMMIT, 1, 1);
            if (emit(pair[0], &record) != ACCEPTED)
                _exit(2);
        }
        _exit(0);
    }
    assert(close(pair[0]) == 0);
    struct pollfd pending = { .fd = pair[1], .events = POLLIN | POLLHUP };
    assert(poll(&pending, 1, WAIT_MS) == 1);
    int status;
    assert(waitpid(child, &status, 0) == child);
    assert(WIFEXITED(status) && WEXITSTATUS(status) == 0);
    if (send_first)
        expect_commit(pair[1], 1);
    uint8_t bytes[FRAME_SIZE];
    assert(receive_packet(pair[1], bytes) == END_OR_EMPTY);
    assert(close(pair[1]) == 0);
}

static void run_native_checks(void) {
    alarm(5);
    codec_checks();
    bootstrap_checks();
    origin_association_checks();
    pressure_and_close_checks();
    malformed_suffix_check(FRAME_SIZE - 1, INVALID_SIZE);
    malformed_suffix_check(FRAME_SIZE + 1, INVALID_SIZE);
    malformed_suffix_check(0, END_OR_EMPTY);
    ancillary_checks();
    peer_death_check(false);
    peer_death_check(true);
    alarm(0);
}

#ifdef REDIWM_TRANSPORT_COMPOSED_TEST
void rediwm_transport_probe_native_checks(void) {
    run_native_checks();
}

void rediwm_transport_probe_open(int *pair) {
    open_pair(pair);
    const int buffer = FIXTURE_SNDBUF;
    assert(setsockopt(pair[0], SOL_SOCKET, SO_SNDBUF, &buffer, sizeof buffer) == 0);
}

int rediwm_transport_probe_send(int fd, int opcode, uint64_t claim) {
    assert(opcode == COMMIT || opcode == ABORT);
    const struct record record = message((uint8_t)opcode, claim, 1);
    return emit(fd, &record);
}

int rediwm_transport_probe_receive(int fd, uint8_t *opcode, uint64_t *claim) {
    uint8_t bytes[FRAME_SIZE];
    const enum received result = receive_packet(fd, bytes);
    if (result != PACKET)
        return result;
    struct record record;
    if (!decode(bytes, sizeof bytes, FROM_COMPOSITOR, epoch, &record) ||
        (record.opcode != COMMIT && record.opcode != ABORT) || record.generation != 1)
        return INVALID_SIZE;
    *opcode = record.opcode;
    *claim = record.claim;
    return PACKET;
}

void rediwm_transport_probe_send_short(int fd) {
    const uint8_t payload[FRAME_SIZE - 1] = { 0 };
    assert(send(fd, payload, sizeof payload, send_flags()) == (ssize_t)sizeof payload);
}

static int send_origin_record(int fd, uint8_t opcode, uint64_t slot, uint64_t generation, uint64_t window_id) {
    struct record ack = message(opcode, 0, generation);
    ack.arguments[0] = slot;
    ack.arguments[1] = window_id;
    return emit(fd, &ack);
}

static int receive_origin_record(int fd, uint8_t opcode, enum direction direction, uint64_t *fields) {
    uint8_t bytes[FRAME_SIZE];
    const enum received result = receive_packet(fd, bytes);
    if (result != PACKET)
        return result;
    struct record record;
    if (!decode(bytes, sizeof bytes, direction, epoch, &record) || record.opcode != opcode)
        return INVALID_SIZE;
    fields[0] = record.arguments[0];
    fields[1] = record.generation;
    fields[2] = record.arguments[1];
    return PACKET;
}

int rediwm_transport_probe_send_origin_ack(int fd, uint64_t slot, uint64_t generation, uint64_t window_id) {
    return send_origin_record(fd, ORIGIN_RETIRED, slot, generation, window_id);
}

int rediwm_transport_probe_receive_origin_ack(int fd, uint64_t *fields) {
    return receive_origin_record(fd, ORIGIN_RETIRED, FROM_FILES, fields);
}

int rediwm_transport_probe_send_retire_origin(int fd, uint64_t slot, uint64_t generation, uint64_t window_id) {
    return send_origin_record(fd, RETIRE_ORIGIN, slot, generation, window_id);
}

int rediwm_transport_probe_receive_retire_origin(int fd, uint64_t *fields) {
    return receive_origin_record(fd, RETIRE_ORIGIN, FROM_COMPOSITOR, fields);
}

int rediwm_transport_probe_send_association(int fd, int opcode, uint64_t serial, const uint64_t *arguments) {
    assert(opcode >= ASSOCIATE_BEGIN && opcode <= ASSOCIATE_ACCEPT);
    struct record record = message((uint8_t)opcode, 0, serial);
    memcpy(record.arguments, arguments, sizeof record.arguments);
    return emit(fd, &record);
}

int rediwm_transport_probe_receive_association(int fd, int from_files, int opcode, uint64_t *fields) {
    uint8_t bytes[FRAME_SIZE];
    const enum received result = receive_packet(fd, bytes);
    if (result != PACKET)
        return result;
    assert(opcode >= ASSOCIATE_BEGIN && opcode <= ASSOCIATE_ACCEPT);
    struct record record;
    if (!decode(bytes, sizeof bytes, from_files ? FROM_FILES : FROM_COMPOSITOR, epoch, &record) ||
        record.opcode != opcode)
        return INVALID_SIZE;
    fields[0] = record.generation;
    memcpy(fields + 1, record.arguments, sizeof record.arguments);
    return PACKET;
}
#else
int main(void) {
    run_native_checks();
    puts("PASS native protected control-channel probe");
    return 0;
}
#endif
