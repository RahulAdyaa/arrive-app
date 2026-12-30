// 0.1.1 and 0.1.2 can't be asked to update from outside. Put into an open one,
// this waits for a file and then starts the script inside the app, as a click
// does: from the app itself, with the app's own code for it (spawn in
// App/Updates.swift, which hasn't changed since 0.1.1).
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <mach-o/dyld.h>
#include <string.h>
#include <unistd.h>

void arrive_press(const char *script, const char *log);
static char file[1024], record[1024], script[2048];

static void *press(void *nothing) {
    while (access(file, F_OK)) usleep(100000);
    unlink(file);
    arrive_press(script, record);
    return nothing;
}

__attribute__((constructor)) static void start(void) {
    const char *when = getenv("ARRIVE_TEST_PRESS"), *where = getenv("ARRIVE_TEST_LOG");
    unsetenv("DYLD_INSERT_LIBRARIES");
    char path[1024];
    uint32_t size = sizeof path;
    if (!when || !where || _NSGetExecutablePath(path, &size)) return;
    char *end = strstr(path, "/MacOS/");
    if (!end) return;
    *end = 0;
    strlcpy(file, when, sizeof file);
    strlcpy(record, where, sizeof record);
    snprintf(script, sizeof script, "%s/Resources/get.sh", path);
    pthread_t thread;
    pthread_create(&thread, NULL, press, NULL);
}
