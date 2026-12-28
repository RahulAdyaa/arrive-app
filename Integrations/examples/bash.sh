#!/bin/bash
# Four simulated export batches. Compatible with macOS Bash 3.2.
set -uo pipefail
cli=${ARRIVE_CLI:-"$(cd "$(dirname "$0")/../.." && pwd)/dist/arrivectl"}
if [[ "$cli" != /* || ! -x "$cli" ]]; then
    echo 'Build Arrive or set ARRIVE_CLI to the absolute path of arrivectl.' >&2
    exit 69
fi

delay=2
fail=0
for arg in "$@"; do
    case "$arg" in
        --fast) delay=0.25 ;;
        --fail) fail=1 ;;
        *) echo 'Usage: bash.sh [--fail] [--fast]' >&2; exit 64 ;;
    esac
done

utc() { /bin/date -u '+%Y-%m-%dT%H:%M:%SZ'; }
id=$(/usr/bin/uuidgen | /usr/bin/tr A-Z a-z) || exit 1
started=$(utc)
seq=0
progress=0
timer=''

publish() {
    local state=$1 frame
    seq=$((seq + 1))
    # Only fixed labels, generated identifiers, timestamps and numbers go here.
    # Use a JSON encoder if you adapt this to accept user-supplied strings.
    frame='{"v":1,"type":"activity","source":"example.bash","title":"Bash export",'
    frame+="\"id\":\"$id\",\"seq\":$seq,\"state\":\"$state\",\"progress\":$progress,"
    frame+="\"startedAt\":\"$started\",\"updatedAt\":\"$(utc)\","
    frame+='"eta":null,"action":null}'
    # arrivectl verifies the acknowledgment. Retry the identical snapshot once.
    printf '%s\n' "$frame" | "$cli" publish example.bash >/dev/null 2>/dev/null ||
        printf '%s\n' "$frame" | "$cli" publish example.bash >/dev/null
}

cancel() {
    trap '' INT TERM
    if [[ -n "$timer" ]]; then
        kill "$timer" 2>/dev/null
        wait "$timer" 2>/dev/null
    fi
    publish cancelled
    exit "$1"
}
trap 'cancel 130' INT
trap 'cancel 143' TERM

# The second zero is a heartbeat after preparation, before batch one.
for progress in 0 0 0.25 0.5 0.75; do
    publish running || exit 69
    /bin/sleep "$delay" &
    timer=$!
    wait "$timer"
    timer=''
done

trap '' INT TERM
if (( fail )); then
    publish failed || exit 69
    exit 1
fi
progress=1
publish succeeded || exit 69
