#ifndef DS389_CENTIPEDE_IPC_H
#define DS389_CENTIPEDE_IPC_H

#include <stdatomic.h>
#include <stdint.h>

#define DS389_CENTIPEDE_MAGIC UINT64_C(0x445333383943454e)
#define DS389_CENTIPEDE_RESULT_CAPACITY (8u * 1024u * 1024u)

struct ds389_centipede_ipc {
    uint64_t magic;
    _Atomic int state; /* 0: idle, 1: requested, 2: running, 3: complete */
    _Atomic uint64_t input_id;
    _Atomic uint64_t finished_id;
    _Atomic uint64_t connections_closed;
    _Atomic uint32_t result_size;
    uint8_t result[DS389_CENTIPEDE_RESULT_CAPACITY];
};

#endif
