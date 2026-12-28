# How Arrive works

[Back to the README](../README.md)

The app receives job updates from small programs called **producers**. Each producer sends a [v1 activity snapshot](activity-v1.md) over a private Unix socket. Arrive validates the updates, tracks groups and decides what to display. Agent hooks use a private socket of their own.

```mermaid
flowchart LR
    subgraph Producers
        CLI["arrivectl run"]
        ZSH["zsh hook"]
        CHR["Chrome native helper"]
        GHA["ArriveActions"]
        EX["Custom scripts"]
    end
    AG["Agent hooks: Claude, Codex and others"]
    BR["macOS download reports"]
    FILES["Files you drag to the notch"]
    SOCK[["Private Unix socket"]]
    ASOCK[["Private agent socket"]]
    subgraph Hub["Arrive.app"]
        CORE["HubCore"]
        GROUP["Wait for all"]
        ETA["Time estimates"]
        MODEL["HubModel"]
    end
    subgraph Views["On your Mac"]
        NOTCH["Notch"]
        MENU["Menu bar"]
        NOTIF["Optional notifications"]
    end
    CLI & ZSH & CHR & GHA & EX --> SOCK
    SOCK -->|JSON lines| CORE
    AG <-->|Events, and answers if switched on| ASOCK
    ASOCK <--> MODEL
    BR & FILES --> MODEL
    CORE --> GROUP --> MODEL
    CORE --> MODEL
    ETA --> MODEL
    MODEL --> NOTCH & MENU & NOTIF
```

## A job's life

While a job runs, its producer sends a snapshot at least every 10 seconds. Each new snapshot has a higher sequence number. After 30 seconds of awake time without an accepted update, Arrive marks the job **Lost**. The producer must check the actual job and send a newer snapshot to recover. A terminal result is final, even if it’s the first snapshot Arrive sees.

```mermaid
stateDiagram-v2
    [*] --> Running
    Running --> Running: Progress or heartbeat
    Running --> Lost: 30 awake seconds
    Lost --> Running: Verified update
    Running --> Succeeded
    Running --> Failed
    Running --> Cancelled
    Lost --> Succeeded
    Lost --> Failed
    Lost --> Cancelled
    Succeeded --> [*]
    Failed --> [*]
    Cancelled --> [*]
```

## Wait for all

```mermaid
sequenceDiagram
    autonumber
    actor You
    participant Notch
    participant Hub as Arrive hub
    participant Build as arrivectl run make
    participant DL as Chrome download

    You->>Build: Start make
    You->>DL: Start download
    Build->>Hub: Running
    DL->>Hub: Running at 10%
    You->>Notch: Click Wait for Both
    Notch->>Hub: Group the two jobs
    DL->>Hub: Succeeded
    Hub->>Notch: 1 of 2 ready
    Build->>Hub: Succeeded
    Hub->>Notch: Both ready
    opt Notifications enabled
        Hub-->>You: One success notification
    end
```

## The notch states

```mermaid
stateDiagram-v2
    [*] --> Rest
    Rest --> Stretch: Activity event
    Stretch --> Rest: After 2 to 4 seconds
    Rest --> Hover: Point at camera for 100 ms
    Stretch --> Hover: Hover off the button for 100 ms
    Hover --> Rest: Pointer leaves for 250 ms
    Hover --> Details: Click a job
    Details --> Rest: Close panel
    Rest --> DropArea: Drag a file near the camera
    DropArea --> Rest: Let go, move away or press Escape
```

## Project layout

```text
App/                    Arrive.app: notch, menu bar, model, presenters (SwiftUI + AppKit)
Packages/HubCore/       Protocol types, validation, store, groups (platform-independent)
Sources/ArriveIPC/      Unix socket server and client, pairing, paths
CLI/                    arrivectl
Integrations/
  zsh/                  Optional shell hook
  chrome/               MV3 extension, native helper, setup.py
  github-actions/       ArriveActions helper
  examples/             Bash, Python, Node producers
Tests/                  App, IPC, CLI, Chrome and Actions tests
docs/                   Guide, protocols, privacy, compatibility
Scripts/                build-app, make-release, swiftpm wrapper
ThirdParty/             Pinned MediaRemoteAdapter source for offline builds
```

## Build and test

The tests use Swift Testing, the built-in macOS Bash, Python 3.9+ and Node.js 18+. The root tests exercise all three example clients.

```sh
./Scripts/build-app release
./Scripts/swiftpm build --product arrivectl
ARRIVE_TEST_DEMO=1 ./Scripts/swiftpm test --no-parallel
./Scripts/swiftpm test --package-path Packages/HubCore
python3 Tests/CLI/test_cli.py dist/arrivectl
node --test Tests/Chrome/*.test.mjs
python3 Tests/Chrome/test_setup.py -v
python3 Tests/install_smoke.py
```

Some display, full-screen, idle and live Chrome checks are opt-in and skipped otherwise. The condition is beside each test. Run the tests with the Mac unlocked and awake, because some of them open windows and measure time. To check the packaged Now Playing helper separately, run `python3 Tests/bundle_smoke.py --now-playing`. This starts a disposable stream, discards its output and checks shutdown after a normal quit, a forced quit and a stopped adapter.
