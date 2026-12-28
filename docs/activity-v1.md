# Activity protocol v1

**Status · frozen for the first implementation, 20 December 2026.** This is the interoperability contract for the Mac app, CLI and independently distributed integrations. The name of the product and the implementation language are outside the contract. A producer is a program reporting one or more jobs. The app is the receiver.

## One activity

Each update is a complete snapshot. The example is formatted for reading. On the socket it occupies one line. In this example the download has been running for 40 seconds and the browser estimates another 20 seconds.

```json
{
  "v": 1,
  "type": "activity",
  "source": "chrome.downloads",
  "id": "9d063a05-368d-4159-9b97-22d213d028ad",
  "seq": 5,
  "title": "Download",
  "state": "running",
  "progress": 0.64,
  "eta": "2026-12-20T09:01:00Z",
  "startedAt": "2026-12-20T09:00:00Z",
  "updatedAt": "2026-12-20T09:00:40Z",
  "action": null
}
```

All fields in the example are required, including the nullable fields. Numbers are JSON numbers. Times are UTC RFC 3339 strings with a trailing Z, whole seconds and optionally three fractional digits. Empty strings do not represent unknown values.

| Field | Rule |
| --- | --- |
| `v`, `type` | Integer `1` and string `activity`. |
| `source` | Stable integration name, 1–64 lowercase ASCII letters, digits, dots, underscores or hyphens. Begin with a letter. Must match the connection's paired source. |
| `id` | Lowercase, hyphenated UUID generated for each run. Reuse it for that run across reconnects. Different profiles, shells, retries of completed work and repeat invocations each need fresh IDs. |
| `seq` | Positive integer through 9007199254740991. Start at 1 and increment for every new snapshot, including heartbeats. Retry a transmission with its original number and identical content. |
| `title` | Nonblank single line of at most 128 Unicode scalar values. Use a short safe label such as `make`. Omit arguments, paths, URLs, credentials and output. |
| `state` | Exactly one of `running`, `succeeded`, `failed`, `cancelled`. Only the last three are terminal. |
| `progress` | Fraction from 0 through 1 inclusive, or `null` if unknown. Zero means measured zero. A value of 1 alone never means success. |
| `eta` | Estimated UTC finish instant or `null`. Use only when the producer has a credible estimate. Terminal snapshots must use `null`. Hide expired estimates. |
| `startedAt` | Start of this run, unchanged across updates. |
| `updatedAt` | Time the producer made this snapshot. Receiver arrival time governs freshness. Sequence numbers govern ordering. |
| `action` | `null` or an object containing only a `kind` from the action table below. No user-facing title, arguments, paths, URLs or commands. |

An ordinary successful command may have `null` progress and ETA throughout. A completed browser download may report progress 1 and action `{"kind":"revealInFinder"}`. Do not invent a percentage from elapsed time.

One optional field belongs to the source `github.actions` only: `run`, an object with `repository` (`owner/name`) and `id` (the run's positive number). Arrive builds the page's address on github.com from it, for a click on the row. A `run` it can't read is ignored and the activity still counts.

## Lifecycle and delivery

1. Key records by the pair `(source, id)`. Accept the first valid snapshot even if earlier snapshots were missed. A terminal snapshot received first records an outcome without fabricating a running phase.
2. Apply only higher sequence numbers to a running or lost record. Sequence gaps are valid because updates are full snapshots. Ignore duplicate and older transmissions. They do not refresh the heartbeat or produce additional alerts.
3. While running, the producer sends a fresh snapshot **at least every 10 seconds per job**, even if the underlying command emits nothing. A normal update counts as a heartbeat. The observer must still have evidence that the job is being tracked. A helper that loses its parent must stop reporting.
4. At **30 seconds of awake time** since the last accepted snapshot, mark a running record **Lost**. Measure with the receiver's monotonic clock that pauses during sleep. Lost is a local display state. Stop showing a moving bar or ETA, retain the last known value as stale and keep the item in its group. A socket close alone never implies completion.
5. On wake or reconnect, recheck the real source and publish a newer snapshot with the original ID and start time. Resume a lost record on a valid running snapshot or settle it with an explicit terminal result. A source that cannot reconcile must let the record go lost. Never start a fresh heartbeat from a cached state alone.
6. Terminal results are final. Send immediately and stop heartbeats. Do not reopen a finished job even with a higher sequence. A rerun has a new ID. Keep terminal and dismissed identities for the app session so replay cannot repeat an alert. Acknowledging or dismissing an item never cancels work.

The first receiver keeps state in memory. Quitting loses groups and history. A reconnecting producer can repopulate its own current jobs. The app makes no cross-restart delivery or exactly-once notification guarantee.

## Local transport

Use an AF_UNIX stream socket. No HTTP, TCP listener or remote webhook endpoint. The CLI exposes the current socket path through the planned `socket-path` command so pairing instructions can supply it to any language. Keep the path independent of the protocol version.

- The receiver owns a private directory with mode `0700` and creates the socket with mode `0600`. Reject symlinks, unexpected owners or unsafe parent permissions. Never remove an unrelated file at the endpoint. Both sides verify the peer's effective UID against their own before sending credentials or accepting events. See [Apple's getpeereid documentation](https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man3/getpeereid.3.html).
- Pair each source locally with a distinct revocable token of 32 random bytes encoded as 64 lowercase hexadecimal characters. The bundled CLI and hook may share the CLI source's pairing. Keep tokens in private credential storage and out of process arguments, activity payloads, logs and source control. Revoke by closing that source's sessions and invalidating its token. File permissions distinguish OS users. They cannot fully isolate malicious programs running as the same user.
- Encode one UTF-8 JSON object per LF-terminated line, at most 16,384 bytes before the LF. No embedded physical newlines or duplicate keys. Every frame includes `v` and `type`. Close the connection on invalid framing, authentication or an unsupported major version. Do not change any activity on failure.
- The first frame is `hello` with `source` and `token`. The receiver responds with `ready` and the same source on success. Only then send snapshots. Each connection is bound to one source. Separate processes of that source can report distinct jobs concurrently. One producer owns each run and continues its sequence across connections.
- For each valid activity reply with `ack` containing `id`, the submitted `seq` and `result` equal to `applied` or `ignored`. For a well-framed but invalid activity reply with `error` and `code` equal to `invalid_activity`, without echoing content. A producer can send one snapshot at a time and wait for its acknowledgment. Receipt confirms processing by the hub, not delivery of a notification.
- Transport or app failure must never block a wrapped command. Reporting is best effort with bounded asynchronous retry. Retry the latest unsent snapshot, preserving a terminal result ahead of running updates. If sequence state is lost, reconcile with the source before publishing again.

### Example exchange

Each row represents one line on the socket. The credential placeholder below must be replaced with the paired token. The two activity rows refer to the example above.

| Direction | Frame |
| --- | --- |
| Producer to app | `{"v":1,"type":"hello","source":"chrome.downloads","token":"<paired-token>"}` |
| App to producer | `{"v":1,"type":"ready","source":"chrome.downloads"}` |
| Producer to app | The complete activity snapshot at sequence 5. |
| App to producer | `{"v":1,"type":"ack","id":"9d063a05-368d-4159-9b97-22d213d028ad","seq":5,"result":"applied"}` |
| Producer to app | The identical sequence 5 snapshot, retried after an acknowledgment was missed. |
| App to producer | `{"v":1,"type":"ack","id":"9d063a05-368d-4159-9b97-22d213d028ad","seq":5,"result":"ignored"}` |

The next heartbeat is a full sequence 6 snapshot with a fresh `updatedAt`. If progress has not changed, the value remains 0.64. When the job actually succeeds, publish a fresh terminal snapshot immediately, even if ten seconds have not elapsed.

For runtimes without a socket peer credential API, the bundled CLI's planned `publish` mode reads the same activity lines from standard input and handles the private connection, pairing and acknowledgments. A one-way producer still owns heartbeat timing and outcome detection.

## Optional user actions

| Kind | Meaning | Who may handle it |
| --- | --- | --- |
| `focusApp` | Bring the paired source application forward. No exact tab or window guarantee. | The Mac app using a locally configured app identity. |
| `revealInFinder` | Reveal a completed download. | A paired download integration with the original ID mapping and an active channel. |

The user must explicitly invoke an action. Resolve against the selected activity ID, even if the list reorders. Local policy decides which capabilities each source has. Hide unavailable or unknown actions. Never interpret a producer's title or action as executable input.

For a producer-handled action, the receiver sends `v`, `type` equal to `invoke`, `id`, `seq` of the selected snapshot and `kind` on the connection that supplied the latest accepted snapshot. Only invoke an action still advertised and authorized for that record. The producer checks the ID, sequence and kind again, and ignores stale or unrecognized requests. Invocations are best effort, never queued or retried. A one-way client advertises no producer-handled actions.

The Chrome extension uses [Chrome native messaging](https://developer.chrome.com/docs/extensions/develop/concepts/native-messaging) and an exact extension origin allowlist. A separate local host translates Chrome's length-prefixed JSON into socket lines, handles pairing and maps approved actions back to the originating extension. Chrome never receives the socket credential. Keep the host's connection active for any offered Reveal action, otherwise hide it.

## Compatibility

v1 receivers ignore unknown optional activity fields, disable unknown actions and reject unknown states, invalid required fields, changed start times and unpaired sources. New optional data may be added without changing existing semantics. Changing types, required fields, time units, framing, state meanings or heartbeat rules requires a new major version. Integrations remain separate processes and need no Swift dependency.
