// Objective-C/C bridge for Charge.swift (API in shim.h): macOS's charge limit through the private PowerUI
// framework, read-only SMC sensor access, and the client side of the root helper's socket.
// Compiled by build.sh with clang -fobjc-arc and linked into the app binary.
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <math.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#include "shim.h"
#include "smc.h"

// Private class in PowerUI.framework that controls macOS's Manual Charge Limit (MCL). There is no public
// header, so only the methods Charge calls are declared here.
@interface PowerUISmartChargeClient : NSObject
- (instancetype)initWithClientName:(NSString *)name;
- (BOOL)isMCLCurrentlyEnabled:(NSError **)error;
- (NSInteger)getMCLLimitWithError:(NSError **)error;  // returns a plain integer, not an object
- (BOOL)setMCLLimit:(NSInteger)limit error:(NSError **)error;
- (BOOL)enableMCL:(NSError **)error;
- (BOOL)disableMCL:(NSError **)error;
@end

// Loads PowerUI at runtime and creates the client once. Stays nil if the framework or the setter is
// missing, so on a macOS without this API the limit calls fail instead of crashing.
static PowerUISmartChargeClient *client(void) {
    static PowerUISmartChargeClient *c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (dlopen("/System/Library/PrivateFrameworks/PowerUI.framework/PowerUI", RTLD_NOW | RTLD_LOCAL)) {
            Class cls = NSClassFromString(@"PowerUISmartChargeClient");
            if ([cls instancesRespondToSelector:@selector(setMCLLimit:error:)]) c = [[cls alloc] initWithClientName:@"charge"];
        }
    });
    return c;
}

// 100 means "no limit": MCL is off, unavailable, or returned an out-of-range value.
int mcl_get(void) {
    if (!client() || ![client() isMCLCurrentlyEnabled:NULL]) return 100;
    NSInteger l = [client() getMCLLimitWithError:NULL];
    return l > 0 && l <= 100 ? (int)l : 100;
}

// Sets the limit and makes sure MCL is enabled; 100 disables it.
int mcl_set(int limit) {
    if (!client()) return 0;
    if (limit >= 100) return [client() disableMCL:NULL];
    return [client() setMCLLimit:limit error:NULL] && ([client() isMCLCurrentlyEnabled:NULL] || [client() enableMCL:NULL]);
}

// Reads a 4-byte "flt " key (TB0T battery temperature, PDTR/PSTR charger and system watts).
double smc_float(const char *key) {
    static io_connect_t c;
    if (!c) c = smc_open();
    UInt8 b[32];
    UInt32 type = 0;
    if (!c || smc_read(c, key, b, &type) != 4 || type != smc_key("flt ")) return NAN;
    float f;
    memcpy(&f, b, 4);
    return f;
}

// Reads a 1-byte key (ACLC, the MagSafe light).
int smc_u8(const char *key, int *value) {
    static io_connect_t c;
    if (!c) c = smc_open();
    UInt8 b[32];
    UInt32 type = 0;
    if (!c || smc_read(c, key, b, &type) != 1) return 0;
    *value = b[0];
    return 1;
}

// Reads a 2-byte signed or unsigned integer key (B0AC battery current in mA, B0AV voltage in mV).
int smc_int(const char *key, int *value) {
    static io_connect_t c;
    if (!c) c = smc_open();
    UInt8 b[32];
    UInt32 type = 0;
    if (!c || smc_read(c, key, b, &type) != 2) return 0;
    if (type == smc_key("si16")) { SInt16 v; memcpy(&v, b, 2); *value = v; return 1; }  // little-endian on Apple Silicon
    if (type == smc_key("ui16")) { UInt16 v; memcpy(&v, b, 2); *value = v; return 1; }
    return 0;
}

// Client side of the helper protocol: connect, send "<cmd>\n", expect "ok". Connecting makes launchd start
// the helper if it isn't running. 3 s timeouts keep the menu from hanging if the helper misbehaves.
int helper_send(const char *cmd) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    struct sockaddr_un addr = {.sun_family = AF_UNIX};
    strlcpy(addr.sun_path, "/var/run/local.charge.helper.sock", sizeof addr.sun_path);
    struct timeval tv = {3, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
    if (connect(fd, (struct sockaddr *)&addr, sizeof addr)) { close(fd); return -1; }
    char line[64], reply[8] = {0};
    int n = snprintf(line, sizeof line, "%s\n", cmd);
    int ok = write(fd, line, n) == n && read(fd, reply, sizeof reply - 1) > 0 && !strncmp(reply, "ok", 2);
    close(fd);
    return ok;
}
