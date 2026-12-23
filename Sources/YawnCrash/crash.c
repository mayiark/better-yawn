#include "crash.h"
#include <signal.h>
#include <unistd.h>

// In C, because almost nothing is allowed in here: no memory from the system, no locks, no Swift. The three calls
// in `crashed` are on macOS's list of what is (see "man sigaction"), and none of them can wait for anything here.

static volatile sig_atomic_t line = -1;

static void crashed(int crash) {
    // SA_RESETHAND doesn't do this for SIGILL and SIGTRAP. Without it, those would come back here forever.
    signal(crash, SIG_DFL);
    if (line >= 0) write(line, "crashed\n", 8);
    // Ends the process as soon as the handler returns, with macOS's crash report as usual.
    raise(crash);
}

void say_when_crashing(int file) {
    // A stack of its own, because one way to crash is to use up the main thread's. Only the main thread gets one.
    static char room[128 * 1024];
    stack_t stack = {.ss_sp = room, .ss_size = sizeof room};
    sigaltstack(&stack, NULL);
    line = file;
    struct sigaction action = {.sa_handler = crashed, .sa_flags = SA_ONSTACK};
    int signals[] = {SIGILL, SIGTRAP, SIGABRT, SIGFPE, SIGBUS, SIGSEGV, SIGSYS};     // Swift's own errors are the first two
    for (int i = 0; i < sizeof signals / sizeof *signals; i++) sigaction(signals[i], &action, NULL);
}

void stop_saying(void) { line = -1; }
