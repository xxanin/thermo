#include "smc.h"
#include <IOKit/IOKitLib.h>
#include <string.h>

typedef struct { uint8_t major, minor, build, reserved; uint16_t release; } Vers;
typedef struct { uint16_t version, length; uint32_t cpu, gpu, mem; } PLimit;
typedef struct { uint32_t size, type; uint8_t attributes; } KeyInfo;
typedef struct {
    uint32_t key;
    Vers vers;
    PLimit plimit;
    KeyInfo info;
    uint8_t result, status, cmd;
    uint32_t data32;
    uint8_t bytes[32];
} Param;
_Static_assert(sizeof(Param) == 80, "AppleSMC expects 80 bytes");

enum { CMD_READ = 5, CMD_WRITE = 6, CMD_INDEX = 8, CMD_INFO = 9, SELECTOR = 2 };

static io_connect_t conn;

int smc_open(void) {
    if (conn) return 0;
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (!svc) return -1;
    kern_return_t kr = IOServiceOpen(svc, mach_task_self(), 0, &conn);
    IOObjectRelease(svc);
    return kr == KERN_SUCCESS ? 0 : -1;
}

void smc_close(void) {
    if (conn) IOServiceClose(conn);
    conn = 0;
}

static int call(Param *in, Param *out) {
    size_t n = sizeof(Param);
    memset(out, 0, n);
    if (smc_open()) return -1;
    if (IOConnectCallStructMethod(conn, SELECTOR, in, n, out, &n) != KERN_SUCCESS) { smc_close(); return -1; }
    return out->result;
}

static int info(uint32_t key, KeyInfo *ki) {
    Param in = {.key = key, .cmd = CMD_INFO}, out;
    int r = call(&in, &out);
    if (r == 0) *ki = out.info;
    return r;
}

int smc_read(uint32_t key, SMCValue *v) {
    KeyInfo ki;
    int r = info(key, &ki);
    if (r) return r;
    Param in = {.key = key, .cmd = CMD_READ, .info = {.size = ki.size}}, out;
    if ((r = call(&in, &out))) return r;
    v->key = key;
    v->type = ki.type;
    v->size = ki.size > 32 ? 32 : ki.size;
    memcpy(v->bytes, out.bytes, v->size);
    return 0;
}

int smc_write(const SMCValue *v) {
    Param in = {.key = v->key, .cmd = CMD_WRITE, .info = {.size = v->size}}, out;
    memcpy(in.bytes, v->bytes, v->size > 32 ? 32 : v->size);
    return call(&in, &out);
}

uint32_t smc_key_count(void) {
    SMCValue v;
    if (smc_read('#KEY', &v) || v.size < 4) return 0;
    return (uint32_t)v.bytes[0] << 24 | v.bytes[1] << 16 | v.bytes[2] << 8 | v.bytes[3];
}

uint32_t smc_key_at(uint32_t index) {
    Param in = {.cmd = CMD_INDEX, .data32 = index}, out;
    return call(&in, &out) == 0 ? out.key : 0;
}
