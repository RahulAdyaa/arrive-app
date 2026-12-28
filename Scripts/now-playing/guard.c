// Observe the process that owns the adapter, even if it is killed while
// playback is idle. Only the adapter writes to the parent's pipe.
#define _DARWIN_C_SOURCE
#include <errno.h>
#include <signal.h>
#include <string.h>
#ifdef ARRIVE_BUNDLED
#include <limits.h>
#include <mach-o/dyld.h>
#include <stdlib.h>
#endif
#include <sys/event.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static const int stops[] = {SIGTERM, SIGINT, SIGHUP, SIGQUIT};

static int watch(int queue, uintptr_t id, int16_t filter, uint32_t flags) {
    struct kevent change;
    EV_SET(&change, id, filter, EV_ADD | EV_ONESHOT, flags, 0, NULL);
    return kevent(queue, &change, 1, NULL, 0, NULL);
}

static int reap(pid_t pid, int *status, int flags) {
    int result;
    do {
        result = waitpid(pid, status, flags);
    } while (result < 0 && errno == EINTR);
    return result;
}

static void stop(pid_t pid, int sig) {
    int status;
    kill(pid, sig);
    // Give the adapter's run loop a bounded chance to shut down cleanly.
    for (int i = 0; i < 50; ++i) {
        if (reap(pid, &status, WNOHANG) != 0) return;
        nanosleep(&(struct timespec){.tv_nsec = 10000000}, NULL);
    }
    kill(pid, SIGKILL);
    reap(pid, &status, 0);
}

#ifdef ARRIVE_BUNDLED
// Limit the app helper to its own bundle, even if invoked by another process.
static int bundled(const char *script, const char *framework) {
    char raw[PATH_MAX], path[PATH_MAX], resolved[PATH_MAX];
    uint32_t len = sizeof(raw);
    if (_NSGetExecutablePath(raw, &len) != 0 || !realpath(raw, path)) return 0;
    const char suffix[] = "/MacOS/ArriveNowPlaying";
    size_t end = strlen(path);
    if (end < sizeof(suffix)) return 0;
    end -= sizeof(suffix) - 1;
    if (strcmp(path + end, suffix)) return 0;
    const char *names[] = {"/Resources/mediaremote-adapter.pl", "/Frameworks/MediaRemoteAdapter.framework"};
    const char *paths[] = {script, framework};
    for (int i = 0; i < 2; ++i) {
        if (end + strlen(names[i]) >= sizeof(path)) return 0;
        strcpy(path + end, names[i]);
        if (!realpath(paths[i], resolved) || strcmp(path, resolved)) return 0;
    }
    return 1;
}
#endif

// One app by its bundle ID: letters, digits, "-" and ".", at least two parts.
// Nothing else may reach the adapter, least of all another option.
static int bundle_id(const char *id) {
    const size_t len = strlen(id);
    if (len < 3 || len > 155 || id[0] == '-' || id[0] == '.' || id[len - 1] == '.') return 0;
    int parts = 1;
    for (size_t i = 0; i < len; ++i) {
        const char c = id[i];
        if (c == '.') {
            if (id[i + 1] == '.') return 0;
            ++parts;
        } else if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-')) return 0;
    }
    return parts > 1;
}

int main(int argc, char **argv) {
    if (argc < 3 || argv[1][0] != '/' || argv[2][0] != '/') return 64;
#ifdef ARRIVE_BUNDLED
    if (argc < 4 || !bundled(argv[1], argv[2])) return 64;
#endif
    // The standalone probe defaults to stream. App callers are explicit.
    const int stream = argc == 3 || (argc == 4 && !strcmp(argv[3], "stream"));
    // Reading can be limited to one app, picked by macOS or not.
    const char *app = argc == 5 && bundle_id(argv[4]) ? argv[4] : NULL;
    const int read = argc == 4 || app;
    const int get = read && !strcmp(argv[3], "get");
    // The same read with the picture. It can take megabytes and longer.
    const int cover = read && !strcmp(argv[3], "cover");
    // Play, pause, forward and back. Nothing else, and no seeking.
    const int send = argc == 5 && !strcmp(argv[3], "send") &&
                     (!strcmp(argv[4], "0") || !strcmp(argv[4], "1") ||
                      !strcmp(argv[4], "4") || !strcmp(argv[4], "5"));
    if (!stream && !get && !cover && !send) return 64;
    const pid_t owner = getppid();
    if (owner <= 1) return 1;
    int queue = kqueue();
    if (queue < 0 || watch(queue, owner, EVFILT_PROC, NOTE_EXIT) < 0) return 1;

    // kqueue observes ignored signals. Do not let a normal stop kill the
    // supervisor before it has reaped its child.
    for (size_t i = 0; i < sizeof(stops) / sizeof(*stops); ++i) {
        if (watch(queue, stops[i], EVFILT_SIGNAL, 0) < 0 ||
            signal(stops[i], SIG_IGN) == SIG_ERR) return 1;
    }
    sigset_t empty;
    sigemptyset(&empty);
    if (signal(SIGCHLD, SIG_DFL) == SIG_ERR ||
        sigprocmask(SIG_SETMASK, &empty, NULL) < 0 || getppid() != owner) return 1;

    // Do not let a stalled command validation eventually target a new player.
    if (!stream) {
        struct kevent timer;
        EV_SET(&timer, 1, EVFILT_TIMER, EV_ADD | EV_ONESHOT, 0, cover ? 1350 : 650, NULL);
        if (kevent(queue, &timer, 1, NULL, 0, NULL) < 0) return 1;
    }

    pid_t child = fork();
    if (child < 0) return 1;
    if (child == 0) {
        close(queue);
        for (size_t i = 0; i < sizeof(stops) / sizeof(*stops); ++i)
            signal(stops[i], SIG_DFL);
        char only[200] = "--bundle-id=";
        char *args[9] = {"/usr/bin/perl", argv[1], argv[2],
                         stream ? "stream" : send ? "send" : "get",
                         send ? argv[4] : "--allow-missing-title"};
        int count = 5;
        if (stream || get) {
            args[count++] = "--no-artwork";
            args[count++] = "--micros";
        }
        if (app && !send) args[count++] = strcat(only, app);
        char *env[] = {"PATH=/usr/bin:/bin", "LC_ALL=C", NULL};
        execve(args[0], args, env);
        _exit(127);
    }
    close(STDOUT_FILENO);

    struct kevent event;
    int count = -1;
    if (watch(queue, child, EVFILT_PROC, NOTE_EXIT) == 0) {
        do {
            count = kevent(queue, NULL, 0, &event, 1, NULL);
        } while (count < 0 && errno == EINTR);
    }
    // The child could have exited before registration. Never signal a
    // reaped PID or restart a failed stream.
    int status;
    int exited = count == 1 && event.filter == EVFILT_PROC &&
                 event.ident == (uintptr_t)child && !(event.flags & EV_ERROR);
    int result = reap(child, &status, exited ? 0 : WNOHANG);
    if (result == child) return WIFEXITED(status) ? WEXITSTATUS(status) : 1;
    if (result < 0) return 1;
    if (!stream) {
        kill(child, SIGKILL);
        reap(child, &status, 0);
        return count == 1 && event.filter == EVFILT_TIMER ? 124 : 1;
    }
    if (count != 1 || (event.flags & EV_ERROR)) {
        stop(child, SIGTERM);
        return 1;
    }
    stop(child, event.filter == EVFILT_SIGNAL ? (int)event.ident : SIGTERM);
    return 0;
}
