// Minimal AppleSMC interface shared by the app (reads) and the root helper (writes).
// Talks to the AppleSMC driver through IOConnectCallStructMethod (selector 2). The app only reads sensor
// keys; writes happen only in the root helper.
#include <IOKit/IOKitLib.h>

// These structs mirror the driver's input/output buffer, so their fields, order and sizes must not change.
typedef struct { char major, minor, build, reserved; UInt16 release; } SMCVersion;
typedef struct { UInt16 version, length; UInt32 cpuPLimit, gpuPLimit, memPLimit; } SMCPLimit;
typedef struct { UInt32 dataSize, dataType; UInt8 dataAttributes; } SMCKeyInfo;
typedef struct {
    UInt32 key;
    SMCVersion vers;
    SMCPLimit pLimit;
    SMCKeyInfo keyInfo;
    UInt8 result, status, command;
    UInt32 data32;
    UInt8 bytes[32];
} SMCParam;

// Commands for the struct call: read a key's bytes, write them, or look up its size and type.
enum { SMC_READ = 5, SMC_WRITE = 6, SMC_KEY_INFO = 9 };

// Packs a four-character key name such as "CHIE" into a big-endian UInt32.
static inline UInt32 smc_key(const char *s) { return (UInt32)s[0] << 24 | (UInt32)s[1] << 16 | (UInt32)s[2] << 8 | (UInt32)s[3]; }

// One round trip to the driver; succeeds only if both IOKit and the SMC report success.
static inline int smc_call(io_connect_t c, SMCParam *in, SMCParam *out) {
    size_t size = sizeof(SMCParam);
    return IOConnectCallStructMethod(c, 2, in, sizeof(SMCParam), out, &size) == kIOReturnSuccess && out->result == 0 ? 0 : -1;
}

// Opens a connection to the AppleSMC service; returns 0 if it isn't available.
static inline io_connect_t smc_open(void) {
    io_connect_t c = 0;
    io_service_t s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (s) { IOServiceOpen(s, mach_task_self(), 0, &c); IOObjectRelease(s); }
    return c;
}

/// Reads a key; returns its size (0 on failure) and fills bytes/type.
static inline UInt32 smc_read(io_connect_t c, const char *key, UInt8 bytes[32], UInt32 *type) {
    SMCParam in = {0}, out = {0};
    in.key = smc_key(key);
    in.command = SMC_KEY_INFO;
    if (smc_call(c, &in, &out)) return 0;
    SMCKeyInfo info = out.keyInfo;
    in.keyInfo.dataSize = info.dataSize;
    in.command = SMC_READ;
    memset(&out, 0, sizeof out);
    if (smc_call(c, &in, &out)) return 0;
    memcpy(bytes, out.bytes, 32);
    if (type) *type = info.dataType;
    return info.dataSize;
}

// Writes one byte. Refuses keys that don't exist or aren't 1 byte, so a typo can't create or clobber a wider key.
static inline int smc_write1(io_connect_t c, const char *key, UInt8 value) {
    UInt8 bytes[32];
    if (smc_read(c, key, bytes, NULL) != 1) return -1;  // only ever touch existing 1-byte keys
    SMCParam in = {0}, out = {0};
    in.key = smc_key(key);
    in.keyInfo.dataSize = 1;
    in.command = SMC_WRITE;
    in.bytes[0] = value;
    return smc_call(c, &in, &out);
}
