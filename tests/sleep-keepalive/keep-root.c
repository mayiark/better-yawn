// Asks macOS to let the Wi-Fi chip keep ONE connection alive while the Mac sleeps, the same way macOS does for
// Apple's own push connection. Yawn's helper does the same as root. The test starts it twice, to see whether that is needed:
//
//   sudo -k -- keep-root <seconds>        as root, for the "root" connection. Seconds between the chip's checks, 60 to 900
//   keep-user <seconds> socket            the same program as the normal user, for the "user" connection. It gets the
//                                         open connection itself (as file 3) and uses the call in Apple's public
//                                         header. It ends when its input closes.
//
// The rest is about keep-root.
// It reads lines from the test: "<this Mac's address> <port> <server's address> 443". A new line replaces
// the connection before it. Anything else ends the program. It reads no files, writes no files and changes
// no settings. The request lives only as long as this program does, and the program ends when the test
// ends, crashes or is stopped, because its input closes.
//
// It prints "sent" when the request went out. macOS gives no answer when it accepts one, not even to Apple's
// own push service. "answer -65541" while going to sleep means the connection could not be handed over.
#include <arpa/inet.h>
#include <dns_sd.h>
#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define LONGEST (10 * 3600) // it never runs longer than this, whatever happens

#ifdef PRETEND // for the self-tests: no root and no request to macOS
typedef void (*Reply)(DNSServiceRef, DNSServiceErrorType, void *); // never called, just like the real one
static DNSServiceErrorType request(DNSServiceRef *ref, const struct sockaddr *mine, const struct sockaddr *theirs,
                                   unsigned seconds, Reply reply) {
    (void)mine; (void)theirs; (void)seconds; (void)reply;
    *ref = NULL;
    return 0;
}
#else
// In Apple's library and public source, but its header only has the version that takes an open connection.
// That version reads the two addresses from the connection and then sends exactly the same request.
extern DNSServiceErrorType DNSServiceSleepKeepalive_sockaddr(DNSServiceRef *, DNSServiceFlags, const struct sockaddr *,
    const struct sockaddr *, unsigned int, DNSServiceSleepKeepaliveReply, void *);
#define request(ref, mine, theirs, seconds, reply) \
    DNSServiceSleepKeepalive_sockaddr(ref, 0, mine, theirs, seconds, reply, NULL)
#endif

static void on_reply(DNSServiceRef ref, DNSServiceErrorType error, void *context) {
    (void)ref; (void)context;
    printf("answer %d\n", error);
}

static int address(const char *text, unsigned port, struct sockaddr_storage *out) {
    memset(out, 0, sizeof *out);
    struct sockaddr_in *v4 = (struct sockaddr_in *)out;
    struct sockaddr_in6 *v6 = (struct sockaddr_in6 *)out;
    if (port == 0 || port > 65535) return 0;
    if (inet_pton(AF_INET, text, &v4->sin_addr) == 1) {
        v4->sin_family = AF_INET; v4->sin_len = sizeof *v4; v4->sin_port = htons((unsigned short)port);
        return 1;
    }
    if (inet_pton(AF_INET6, text, &v6->sin6_addr) == 1) {
        v6->sin6_family = AF_INET6; v6->sin6_len = sizeof *v6; v6->sin6_port = htons((unsigned short)port);
        return 1;
    }
    return 0;
}

// Replaces the connection being kept alive. Returns 0 if the line isn't exactly what is expected.
static int keep(const char *line, unsigned seconds, DNSServiceRef *ref) {
    char mine[46], theirs[46];
    unsigned my_port, their_port;
    int used = 0;
    struct sockaddr_storage a, b;
    if (sscanf(line, "%45[0-9a-fA-F:.] %5u %45[0-9a-fA-F:.] %5u%n", mine, &my_port, theirs, &their_port, &used) != 4
        || line[used] != 0 || !address(mine, my_port, &a) || !address(theirs, their_port, &b) || a.ss_family != b.ss_family) return 0;
#ifndef PRETEND
    if (their_port != 443) return 0;
#endif
    if (*ref) DNSServiceRefDeallocate(*ref);
    *ref = NULL;
    DNSServiceErrorType error = request(ref, (struct sockaddr *)&a, (struct sockaddr *)&b, seconds, on_reply);
    if (error) {
        if (*ref) DNSServiceRefDeallocate(*ref); // Apple's code leaves it behind when macOS refuses
        *ref = NULL;
        printf("not sent %d\n", error);
    } else puts("sent");
    return 1;
}

// The user's way: one open connection, until the input closes.
static int keep_socket(unsigned seconds) {
    DNSServiceRef ref = NULL;
#ifdef PRETEND
    (void)seconds;
    DNSServiceErrorType error = 0;
#else
    if (geteuid() == 0) { puts("refused: this part must not be root"); return 2; }
    struct sockaddr_in there = { 0 };
    socklen_t size = sizeof there;
    if (getpeername(3, (struct sockaddr *)&there, &size) || there.sin_family != AF_INET || ntohs(there.sin_port) != 443) {
        puts("refused: not a connection"); return 2;
    }
    DNSServiceErrorType error = DNSServiceSleepKeepalive(&ref, 0, 3, seconds, on_reply, NULL);
#endif
    close(3); // the test's own copy stays open, and only that one counts
    puts("ready");
    if (error) printf("not sent %d\n", error); else puts("sent");
    while (!error) {
        struct pollfd wait[2] = { { STDIN_FILENO, POLLIN, 0 }, { ref ? DNSServiceRefSockFD(ref) : -1, POLLIN, 0 } };
        if (poll(wait, 2, -1) < 0 && errno != EINTR) break;
        if (wait[1].revents && DNSServiceProcessResult(ref)) { puts("service gone"); break; }
        if (wait[0].revents) break;
    }
    if (ref) DNSServiceRefDeallocate(ref);
    puts("ended");
    return error ? 1 : 0;
}

int main(int argc, char **argv) {
    char *rest = "";
    int by_socket = argc == 3 && !strcmp(argv[2], "socket");
    long seconds = argc == 2 || by_socket ? strtol(argv[1], &rest, 10) : 0;
    setvbuf(stdout, NULL, _IOLBF, 0);
    if (seconds < 60 || seconds > 900 || *rest) { puts("refused: give the seconds, 60 to 900"); return 2; }
    if (by_socket) return keep_socket((unsigned)seconds);
#ifndef PRETEND
    if (geteuid() != 0) { puts("refused: needs sudo"); return 2; }
#endif
    puts("ready");
    time_t end = time(NULL) + LONGEST;
    DNSServiceRef ref = NULL;
    char line[128];
    size_t length = 0;
    int result = 0;
    while (time(NULL) < end) {
        struct pollfd wait[2] = { { STDIN_FILENO, POLLIN, 0 }, { ref ? DNSServiceRefSockFD(ref) : -1, POLLIN, 0 } };
        if (poll(wait, 2, 60000) < 0 && errno != EINTR) break;
        if (wait[1].revents && DNSServiceProcessResult(ref)) { // macOS's Bonjour service went away
            puts("service gone"); // the test then sends the connection again
            DNSServiceRefDeallocate(ref);
            ref = NULL;
        }
        if (!wait[0].revents) continue;
        char c;
        if (read(STDIN_FILENO, &c, 1) != 1) break; // the test has ended
        if (c != '\n' && length < sizeof line - 1) { line[length++] = c; continue; }
        line[length] = 0;
        length = 0;
        if (c != '\n' || !keep(line, (unsigned)seconds, &ref)) { puts("refused: not a connection"); result = 2; break; }
    }
    if (ref) DNSServiceRefDeallocate(ref); // macOS forgets the request here, or when this program is killed
    puts("ended");
    return result;
}
