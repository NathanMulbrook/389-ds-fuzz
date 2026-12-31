#ifndef DS389_CENTIPEDE_WORKER_H
#define DS389_CENTIPEDE_WORKER_H

#include <stdint.h>

void ds389_centipede_before_read(uint64_t connection_id);
void ds389_centipede_after_operation(uint64_t connection_id, int closed);

#endif
