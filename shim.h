// C interface the Swift app uses for the private PowerUI API, SMC sensor reads and the root helper.
// Implemented in shim.m; build.sh hands this header to swiftc with -import-objc-header.
#pragma once

/// macOS's own charge limit (System Settings > Battery > Charge Limit). Allowed values: 80, 85, 90, 95, 100.
int mcl_get(void);          // active limit, or 100 when off
int mcl_set(int limit);     // 100 turns it off; returns 1 on success

/// SMC sensor reads (no root needed). Each function keeps its own SMC connection open for reuse.
double smc_float(const char *key);  // flt sensor value, or NaN
int smc_int(const char *key, int *value);  // si16/ui16 sensor; returns 1 on success
int smc_u8(const char *key, int *value);   // ui8 key (e.g. ACLC MagSafe light); returns 1 on success

/// Sends one command to the root helper. 1 = done, 0 = refused, -1 = helper not installed/reachable.
int helper_send(const char *cmd);
