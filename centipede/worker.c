#include "centipede_worker.h"
#include "centipede_ipc.h"
#include "multiprocess_coverage.h"

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

static struct ds389_centipede_ipc *ipc;
static pthread_mutex_t bridge_lock = PTHREAD_MUTEX_INITIALIZER;
static uint64_t owner_connection;
static pthread_t owner_thread;
static int tables_exported;

static void attach(void) {
    const char *name = getenv("DS389_CENTIPEDE_SHM");
    int fd;

    if (ipc || !name || name[0] != '/') return;
    fd = shm_open(name, O_RDWR, 0);
    if (fd < 0) return;
    struct stat info;
    if (fstat(fd, &info) != 0 || info.st_size != sizeof(*ipc)) abort();
    ipc = mmap(NULL, sizeof(*ipc), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (ipc == MAP_FAILED || ipc->magic != DS389_CENTIPEDE_MAGIC) abort();
}

void ds389_centipede_before_read(uint64_t connection_id) {
    int requested = 1;

    pthread_mutex_lock(&bridge_lock);
    attach();
    if (!ipc) {
        pthread_mutex_unlock(&bridge_lock);
        return;
    }
    if (atomic_compare_exchange_strong_explicit(&ipc->state, &requested, 2,
                                                memory_order_acq_rel,
                                                memory_order_acquire)) {
        const char *tables = getenv("DS389_CENTIPEDE_TABLES");
        if (tables && !tables_exported) {
            if (!CentipedeDumpCoverageTables(tables)) {
                fprintf(stderr, "389 DS Centipede DSO table export failed\n");
                abort();
            }
            tables_exported = 1;
        }
        owner_connection = connection_id;
        owner_thread = pthread_self();
        CentipedePrepareProcessing();
    } else if (requested == 2 && owner_connection == connection_id &&
               !pthread_equal(owner_thread, pthread_self())) {
        fprintf(stderr, "389 DS Centipede connection changed worker thread\n");
        abort();
    }
    pthread_mutex_unlock(&bridge_lock);
}

void ds389_centipede_after_operation(uint64_t connection_id, int closed) {
    size_t size;

    pthread_mutex_lock(&bridge_lock);
    if (ipc && closed)
        atomic_fetch_add_explicit(&ipc->connections_closed, 1,
                                  memory_order_release);
    if (!ipc || !closed ||
        atomic_load_explicit(&ipc->state, memory_order_acquire) != 2 ||
        owner_connection != connection_id) {
        pthread_mutex_unlock(&bridge_lock);
        return;
    }
    if (!pthread_equal(owner_thread, pthread_self())) abort();
    CentipedeFinalizeProcessing();
    size = CentipedeGetExecutionResult(ipc->result, sizeof(ipc->result));
    if (!size || size > UINT32_MAX) abort();
    atomic_store_explicit(&ipc->result_size, (uint32_t)size, memory_order_release);
    atomic_store_explicit(&ipc->finished_id,
                          atomic_load_explicit(&ipc->input_id, memory_order_acquire),
                          memory_order_release);
    owner_connection = 0;
    atomic_store_explicit(&ipc->state, 3, memory_order_release);
    pthread_mutex_unlock(&bridge_lock);
}
