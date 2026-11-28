// local.charge.helper: the only root part of Charge. launchd starts it on demand (socket activation) and it
// exits ~10 s after its last command, so it normally uses no memory at all.
//
// It accepts exactly these commands, only from the installing user:
//   adapter off <seconds>   stop drawing from the charger (battery powers the Mac) for a lease of <= 900 s
//   adapter on              use the charger again
//   led <0|1|3|4>           MagSafe light: 0 system, 1 off, 3 green, 4 orange
//   lowpower <ac> <battery> Low Power Mode on charger / on battery (0 or 1 each), via pmset
//   ping
// The lease is the safety net: if the app dies or the Mac sleeps, the charger comes back by itself.
//
// Protocol: the app connects to /var/run/local.charge.helper.sock (launchd creates it from the plist that
// install-helper.sh writes), sends one line and reads back "ok\n" or "err\n". One command per connection.
// SMC keys written: CHIE (0x08 = stop drawing from the charger, 0x00 = use it again) and ACLC (MagSafe light).
// Built by build.sh (clang, IOKit, ad-hoc signed) and installed to /Library/PrivilegedHelperTools by install-helper.sh.
#include <errno.h>
#include <launch.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include "smc.h"

// State: the SMC connection, whether the charger is currently held off, and when that lease ends.
static io_connect_t smc;
static int adapterOff;
static time_t leaseEnd;
static volatile sig_atomic_t quit;

// SIGTERM/SIGINT (for example launchctl bootout during uninstall or update) end the loop so the charger is restored.
static void onTerm(int sig) { (void)sig; quit = 1; }

// Writes CHIE. This file writes only two SMC keys, CHIE and ACLC, never a key chosen by the client.
static int setAdapter(int off) {
    if (smc_write1(smc, "CHIE", off ? 0x08 : 0x00)) return -1;
    adapterOff = off;
    return 0;
}

extern char **environ;

// Runs /usr/bin/pmset -c|-b lowpowermode 0|1 directly (no shell) and waits for it to succeed.
static int pmset(const char *source, int on) {
    char *argv[] = {"/usr/bin/pmset", (char *)source, "lowpowermode", on ? "1" : "0", NULL};
    pid_t pid;
    int status;
    if (posix_spawn(&pid, argv[0], NULL, NULL, argv, environ)) return -1;
    return waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0 ? 0 : -1;
}

// Parses one command; every argument is range-checked and anything else is answered with "err".
// "adapter off" starts or extends the lease; the main loop turns the charger back on when it expires.
static int handle(const char *cmd) {
    int n, m;
    if (sscanf(cmd, "adapter off %d", &n) == 1 && n > 0 && n <= 900) {
        if (setAdapter(1)) return -1;
        leaseEnd = time(NULL) + n;
        return 0;
    }
    if (!strncmp(cmd, "adapter on", 10)) return setAdapter(0);
    if (sscanf(cmd, "led %d", &n) == 1 && (n == 0 || n == 1 || n == 3 || n == 4)) return smc_write1(smc, "ACLC", (UInt8)n);
    if (sscanf(cmd, "lowpower %d %d", &n, &m) == 2 && (n == 0 || n == 1) && (m == 0 || m == 1))
        return pmset("-c", n) || pmset("-b", m) ? -1 : 0;
    if (!strncmp(cmd, "ping", 4)) return 0;
    return -1;
}

// argv[1] is the uid allowed to send commands (written into the launchd plist at install time).
// launchd owns the listening socket ("Listener" in the plist), so the helper only runs while it is needed.
int main(int argc, char **argv) {
    uid_t owner = argc > 1 ? (uid_t)strtoul(argv[1], NULL, 10) : 0;
    struct sigaction sa = {0};
    sa.sa_handler = onTerm;  // no SA_RESTART: poll() returns EINTR so we can clean up
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);

    if (!(smc = smc_open())) return 1;
    int *fds = NULL;
    size_t count = 0;
    if (launch_activate_socket("Listener", &fds, &count) || count < 1) return 1;
    int listener = fds[0];

    // Wait for a connection, but never past the lease. While the charger is held off the helper stays
    // alive until the lease ends, so it is always there to turn the charger back on.
    while (!quit) {
        int timeout = 10000;  // idle: linger 10 s for follow-up commands, then exit
        if (adapterOff) {
            time_t left = leaseEnd - time(NULL);
            if (left <= 0) { setAdapter(0); continue; }  // lease expired: charger back on
            timeout = (int)left * 1000;
        }
        struct pollfd p = {listener, POLLIN, 0};
        int r = poll(&p, 1, timeout);
        if (r < 0) { if (errno == EINTR) continue; break; }
        if (r == 0) { if (!adapterOff) break; continue; }

        int c = accept(listener, NULL, NULL);
        if (c < 0) continue;
        uid_t uid;
        gid_t gid;
        // Peer credentials come from the kernel: only the owning user or root is obeyed; others get no reply.
        if (getpeereid(c, &uid, &gid) == 0 && (uid == owner || uid == 0)) {
            // 1 s read timeout so a client that never sends can't block the helper.
            struct timeval tv = {1, 0};
            setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
            char buf[64] = {0};
            if (read(c, buf, sizeof buf - 1) > 0) {
                const char *reply = handle(buf) == 0 ? "ok\n" : "err\n";
                write(c, reply, strlen(reply));
            }
        }
        close(c);
    }
    if (adapterOff) setAdapter(0);  // never leave the Mac cut off from its charger
    return 0;
}
