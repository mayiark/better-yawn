// The root part of the backup test. Asks macOS to wake the Mac at a few set times, and cancels every one
// that is left when the test ends, crashes or is stopped.
//
//   sudo -k -- clock-root <seconds between wakes, 60 to 600> <how many, 1 to 30>
//
// It only ever cancels wakes it made itself, found by their exact time and the name below.
// It reads no files and takes no other input. If this program itself is killed by force, its last wakes stay
// planned until their time has passed. The test checks for that and shows how to cancel them.
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

#define NAME CFSTR("sh.starlit.yawn.test")
#define MOST 30

static volatile sig_atomic_t stopped = 0;
static void stop(int signal) { (void)signal; stopped = 1; }

#ifdef PRETEND // for the self-tests: only says what it would do
static IOReturn schedule(CFDateRef date) { printf("wake %.0f\n", CFDateGetAbsoluteTime(date) + kCFAbsoluteTimeIntervalSince1970); return 0; }
static IOReturn cancel(CFDateRef date) { printf("cancel %.0f\n", CFDateGetAbsoluteTime(date) + kCFAbsoluteTimeIntervalSince1970); return 0; }
#else
static IOReturn schedule(CFDateRef date) {
    IOReturn error = IOPMSchedulePowerEvent(date, NAME, CFSTR(kIOPMAutoWake));
    if (!error) printf("wake %.0f\n", CFDateGetAbsoluteTime(date) + kCFAbsoluteTimeIntervalSince1970);
    return error;
}
static IOReturn cancel(CFDateRef date) { return IOPMCancelScheduledPowerEvent(date, NAME, CFSTR(kIOPMAutoWake)); }
#endif

static long number(const char *text, long low, long high) {
    char *rest;
    long n = strtol(text, &rest, 10);
    return *text && !*rest && n >= low && n <= high ? n : 0;
}

int main(int argc, char **argv) {
    long every = argc == 3 ? number(argv[1], 60, 600) : 0;
    long count = argc == 3 ? number(argv[2], 1, MOST) : 0;
    setvbuf(stdout, NULL, _IOLBF, 0);
    if (!every || !count) { puts("refused: give the seconds, 60 to 600, and how many, 1 to 30"); return 2; }
#ifndef PRETEND
    if (geteuid() != 0) { puts("refused: needs sudo"); return 2; }
#endif
    signal(SIGINT, stop); signal(SIGTERM, stop); signal(SIGHUP, stop); signal(SIGPIPE, SIG_IGN);

    CFDateRef dates[MOST];
    CFAbsoluteTime start = (CFAbsoluteTime)(long)CFAbsoluteTimeGetCurrent();
    long made = 0;
    int result = 0;
    for (; made < count && !stopped; made++) {
        dates[made] = CFDateCreate(NULL, start + (double)(every * (made + 1)));
        IOReturn error = dates[made] ? schedule(dates[made]) : kIOReturnNoMemory;
        if (error) { printf("failed %x\n", error); result = 1; break; }
    }
    if (!result) puts("ready");

    double last = made ? CFDateGetAbsoluteTime(dates[made - 1]) : 0;
    while (!result && !stopped && CFAbsoluteTimeGetCurrent() < last) {
        struct pollfd wait = { STDIN_FILENO, POLLIN, 0 };
        if (poll(&wait, 1, 1000) > 0) { // any input, or its end, means stop
            break;
        }
    }

    long left = 0;
    for (long i = 0; i < made; i++) {
        if (CFDateGetAbsoluteTime(dates[i]) <= CFAbsoluteTimeGetCurrent()) continue; // already happened
        if (cancel(dates[i])) { usleep(200000); if (cancel(dates[i])) left++; }
    }
    if (left) { printf("left %ld\n", left); return 1; }
    puts("ended");
    return result;
}
