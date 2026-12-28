#pragma once

#include <sys/types.h>

// An unreadable process has no known parent and cannot own sound.
struct OutputProcess {
    pid_t parent = 0;
    bool sameUser = false;
};

enum class OutputAncestor { none, app, arrive };

template<class ReadProcess, class IsVisible>
OutputAncestor findOutputAncestor(pid_t parent, pid_t arrive, ReadProcess read, IsVisible visible) {
    for (unsigned depth = 0; parent > 1 && depth < 32; ++depth) {
        if (parent == arrive) return OutputAncestor::arrive;
        auto process = read(parent);
        // Terminal may start the shell through a root-owned login process.
        // Follow its parent without looking up an app for another user.
        if (process.sameUser && visible(parent)) return OutputAncestor::app;
        parent = process.parent;
    }
    return OutputAncestor::none;
}
