#define _GNU_SOURCE
#include "ipc.h"
#include "multiprocess_coverage.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define BIND_FLAG 0x01
#define MULTIPACKET_FLAG 0x02
#define WAIT_FOR_RESPONSE_FLAG 0x04
#define MAX_PACKET_COUNT 64
#define MULTIPACKET_TIMEOUT_MS 5000

static const uint8_t bind_request[] = {
    0x30, 0x2f, 0x02, 0x01, 0x01, 0x60, 0x2a, 0x02, 0x01, 0x03,
    0x04, 0x14, 'c', 'n', '=', 'd', 'i', 'r', 'e', 'c', 't', 'o', 'r',
    'y', ' ', 'm', 'a', 'n', 'a', 'g', 'e', 'r', 0x80, 0x0f, 's', 'e',
    'c', 'R', 'e', 't', '_', 'p', 'a', 's', 's', 'W', 'o', 'r', 'd'};
static const uint8_t bind_response[] = {
    0x30, 0x0c, 0x02, 0x01, 0x01, 0x61, 0x07,
    0x0a, 0x01, 0x00, 0x04, 0x00, 0x04, 0x00};
_Static_assert(sizeof(bind_request) == 49, "LDAP bind fixture changed");
static struct ds389_centipede_ipc *ipc;
static int port;
static unsigned long long case_number;

static void fail(const char *message) {
    fprintf(stderr, "%s\n", message);
    abort();
}

static int connect_target(void) {
    struct sockaddr_in6 address = {.sin6_family = AF_INET6};
    struct timeval timeout = {.tv_sec = 1};
    int one = 1;
    int fd = socket(AF_INET6, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    address.sin6_port = htons((uint16_t)port);
    inet_pton(AF_INET6, "::1", &address.sin6_addr);
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
    if (connect(fd, (struct sockaddr *)&address, sizeof(address)) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static int send_all(int fd, const uint8_t *data, size_t size) {
    while (size) {
        ssize_t sent = send(fd, data, size, MSG_NOSIGNAL);
        if (sent > 0) {
            data += sent;
            size -= (size_t)sent;
        } else if (sent != -1 || errno != EINTR) {
            return -1;
        }
    }
    return 0;
}

static int bind_and_check(int fd) {
    uint8_t response[sizeof(bind_response)];
    size_t offset = 0;
    if (send_all(fd, bind_request, sizeof(bind_request)) != 0) return -1;
    while (offset < sizeof(response)) {
        ssize_t n = recv(fd, response + offset, sizeof(response) - offset, 0);
        if (n > 0) offset += (size_t)n;
        else if (n != -1 || errno != EINTR) return -1;
    }
    return memcmp(response, bind_response, sizeof(response)) == 0 ? 0 : -1;
}

static int wait_response(int fd) {
    struct pollfd event = {.fd = fd, .events = POLLIN};
    uint8_t data[4096];
    int result;
    do { result = poll(&event, 1, 500); } while (result == -1 && errno == EINTR);
    return result > 0 && recv(fd, data, sizeof(data), 0) > 0 ? 0 : -1;
}

static void attach(void) {
    const char *name = getenv("DS389_CENTIPEDE_SHM");
    int fd, created = 0;
    struct stat info;
    if (!name || name[0] != '/' || !name[1]) fail("DS389_CENTIPEDE_SHM");
    fd = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
    if (fd >= 0) {
        created = 1;
        if (ftruncate(fd, sizeof(*ipc)) != 0) fail("389 DS IPC resize");
    } else if (errno == EEXIST) {
        fd = shm_open(name, O_RDWR, 0);
    }
    if (fd < 0 || fstat(fd, &info) != 0 || info.st_size != sizeof(*ipc))
        fail("389 DS IPC attach");
    ipc = mmap(NULL, sizeof(*ipc), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (ipc == MAP_FAILED) fail("389 DS IPC map");
    if (created) {
        memset(ipc, 0, sizeof(*ipc));
        ipc->magic = DS389_CENTIPEDE_MAGIC;
    }
    if (ipc->magic != DS389_CENTIPEDE_MAGIC) fail("389 DS IPC layout");
    if (atomic_load_explicit(&ipc->state, memory_order_acquire) != 0)
        fail("389 DS IPC has unfinished input from a prior driver");
}

int LLVMFuzzerInitialize(int *argc, char ***argv) {
    const char *port_text = getenv("DS389_CENTIPEDE_PORT");
    char *end;
    int fd = -1;
    (void)argc;
    (void)argv;
    port = port_text ? (int)strtol(port_text, &end, 10) : 5601;
    if (port < 1 || port > 65535 ||
        (port_text && (end == port_text || *end)))
        fail("389 DS port");
    attach();
    for (int i = 0; i < 300; ++i) {
        uint64_t closed_before = atomic_load_explicit(&ipc->connections_closed,
                                                       memory_order_acquire);
        fd = connect_target();
        if (fd >= 0 && bind_and_check(fd) == 0) {
            close(fd);
            for (int wait = 0; wait < 5000; ++wait) {
                if (atomic_load_explicit(&ipc->connections_closed,
                                         memory_order_acquire) > closed_before)
                    return 0;
                struct timespec short_pause = {0, 1000000L};
                nanosleep(&short_pause, NULL);
            }
            fail("389 DS readiness connection did not complete");
        }
        if (fd >= 0) close(fd);
        struct timespec pause = {0, 100000000L};
        nanosleep(&pause, NULL);
    }
    fail("389 DS bind readiness check");
    return 1;
}

static int valid_frames(const uint8_t *data, size_t size) {
    size_t offset = 0, count = 0;
    while (offset < size && count < MAX_PACKET_COUNT) {
        size_t length;
        if (size - offset < 2) return 0;
        length = ((size_t)data[offset] << 8) | data[offset + 1];
        offset += 2;
        if (!length || length > size - offset) return 0;
        offset += length;
        count++;
    }
    return count > 0 && offset == size;
}

static void log_case(const uint8_t *data, size_t size) {
    const char *path = getenv("DS389_TEST_CASE_LOG");
    FILE *file;
    if (!path || !*path) return;
    file = fopen(path, "a");
    if (!file) fail("389 DS testcase log");
    fprintf(file, "seq=%llu size=%zu hex=", ++case_number, size);
    for (size_t i = 0; i < size; ++i) fprintf(file, "%02x", data[i]);
    fputc('\n', file);
    if (fclose(file) != 0) fail("389 DS testcase log flush");
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    uint64_t id = CentipedeCoverageInputId();
    CentipedeWorkerCoverage worker;
    const uint8_t *payload = size ? data + 1 : data;
    size_t payload_size = size ? size - 1 : 0;
    uint8_t flags = size ? data[0] : 0;
    int fd;

    if (!id || atomic_load_explicit(&ipc->state, memory_order_acquire) != 0)
        fail("389 DS worker is not idle");
    log_case(data, size);
    atomic_store_explicit(&ipc->result_size, 0, memory_order_release);
    atomic_store_explicit(&ipc->input_id, id, memory_order_release);
    atomic_store_explicit(&ipc->state, 1, memory_order_release);
    fd = connect_target();
    if (fd < 0) fail("389 DS testcase connection");
    if ((flags & BIND_FLAG) && bind_and_check(fd) != 0)
        fail("389 DS testcase bind");
    if (flags & MULTIPACKET_FLAG) {
        if (valid_frames(payload, payload_size)) {
            size_t offset = 0;
            struct timespec started;
            clock_gettime(CLOCK_MONOTONIC, &started);
            while (offset < payload_size) {
                struct timespec now;
                clock_gettime(CLOCK_MONOTONIC, &now);
                if ((now.tv_sec - started.tv_sec) * 1000 +
                    (now.tv_nsec - started.tv_nsec) / 1000000 >=
                    MULTIPACKET_TIMEOUT_MS) break;
                size_t length = ((size_t)payload[offset] << 8) | payload[offset + 1];
                offset += 2;
                if (send_all(fd, payload + offset, length) != 0) break;
                offset += length;
                if (offset < payload_size) {
                    if (flags & WAIT_FOR_RESPONSE_FLAG) wait_response(fd);
                    else usleep(20000);
                }
            }
        }
    } else if (payload_size) {
        send_all(fd, payload, payload_size);
    }
    shutdown(fd, SHUT_WR);
    wait_response(fd);
    close(fd);

    for (int i = 0; i < 5000; ++i) {
        if (atomic_load_explicit(&ipc->state, memory_order_acquire) == 3) break;
        struct timespec pause = {0, 1000000L};
        nanosleep(&pause, NULL);
    }
    if (atomic_load_explicit(&ipc->state, memory_order_acquire) != 3 ||
        atomic_load_explicit(&ipc->finished_id, memory_order_acquire) != id)
        fail("389 DS worker result timeout");
    worker.input_id = id;
    worker.data = ipc->result;
    worker.size = atomic_load_explicit(&ipc->result_size, memory_order_acquire);
    if (!worker.size || worker.size > sizeof(ipc->result) ||
        !CentipedeSubmitWorkerCoverage(&worker, 1))
        fail("389 DS worker coverage submission");
    atomic_store_explicit(&ipc->state, 0, memory_order_release);
    return 0;
}
