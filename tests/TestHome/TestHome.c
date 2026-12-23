#include <errno.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

// Every test program has this in it. It runs before the first test, and gives all of them another home folder. So a test that
// takes the usual folders by mistake can't get to the real ~/.claude, ~/.codex or Yawn's files of whoever runs it. Programs
// that a test starts get the same home folder. It stays, because macOS keeps a few things in there for the next run.

__attribute__((constructor)) static void useAnotherHome(void) {
    char home[PATH_MAX];
    if (!confstr(_CS_DARWIN_USER_TEMP_DIR, home, sizeof home)) abort();
    strlcat(home, "yawn-tests-home", sizeof home);
    if ((mkdir(home, 0700) && errno != EEXIST) || setenv("HOME", home, 1) || setenv("CFFIXED_USER_HOME", home, 1)) abort();
    unsetenv("CLAUDE_CONFIG_DIR");
    unsetenv("CODEX_HOME");
}
