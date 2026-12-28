// Offline. From the repository root:
// xcrun clang++ -std=c++17 -O2 -I Sources/ArriveAudio Tests/Audio/OutputAncestryTests.cpp -o /tmp/arrive-ancestry-tests
// /tmp/arrive-ancestry-tests
#include "OutputAncestry.hpp"
#include <cassert>

int main() {
    constexpr pid_t shell = 40, login = 30, terminal = 20, arrive = 10;
    auto read = [](pid_t pid) -> OutputProcess {
        switch (pid) {
            case shell: return {login, true};
            case login: return {terminal, false}; // root
            case terminal: return {1, true};
            default: return {}; // unreadable
        }
    };

    // afplay's parent is a non-GUI shell. Even a visible foreign process
    // must never be considered as an app.
    pid_t owner = 0;
    auto visible = [&](pid_t pid) {
        assert(pid == shell || pid == terminal);
        if (pid == shell) return false;
        owner = pid;
        return true;
    };
    assert(findOutputAncestor(shell, arrive, read, visible) == OutputAncestor::app);
    assert(owner == terminal);

    // No visible host, a broken chain or a foreign app alone all use the fallback.
    auto hidden = [](pid_t) { return false; };
    assert(findOutputAncestor(shell, arrive, read, hidden) == OutputAncestor::none);
    assert(findOutputAncestor(99, arrive, read, visible) == OutputAncestor::none);
    auto foreign = [](pid_t) { return OutputProcess{1, false}; };
    assert(findOutputAncestor(50, arrive, foreign, visible) == OutputAncestor::none);

    // Arrive in the chain suppresses the client entirely, even if hidden.
    auto ownChild = [](pid_t) { return OutputProcess{arrive, true}; };
    assert(findOutputAncestor(shell, arrive, ownChild, hidden) == OutputAncestor::arrive);

    // A stale or cyclic chain must stop after 32 ancestors.
    unsigned reads = 0;
    auto cycle = [&](pid_t pid) {
        ++reads;
        assert(reads <= 32);
        return OutputProcess{pid, false};
    };
    assert(findOutputAncestor(login, arrive, cycle, visible) == OutputAncestor::none);
    assert(reads == 32);
}
