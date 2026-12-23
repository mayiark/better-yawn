/// If this process crashes, sends a line to `file` and then lets the crash go on as usual. Call it on the main thread: only that one gets a
/// second stack, see crash.c.
void say_when_crashing(int file);
/// After this, a crash sends nothing.
void stop_saying(void);
