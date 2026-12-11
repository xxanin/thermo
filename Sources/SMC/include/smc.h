#pragma once
#include <stdint.h>

typedef struct {
    uint32_t key;
    uint32_t type;
    uint32_t size;
    uint8_t bytes[32];
} SMCValue;

int smc_open(void);
void smc_close(void);
uint32_t smc_key_count(void);
uint32_t smc_key_at(uint32_t index);
// Returns 0 on success, SMC result code (e.g. 132 = no such key) or -1 on IOKit failure.
int smc_read(uint32_t key, SMCValue *out);
int smc_write(const SMCValue *val);
