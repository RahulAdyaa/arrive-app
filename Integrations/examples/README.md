# Publish your first Arrive activity

Each example simulates a four-batch export in about ten seconds. The scripts need only the bundled `arrivectl` and the chosen runtime. The Bash example uses macOS’s built-in Bash 3.2, Python uses 3.9 or newer, and the Node example targets Node.js 18 or newer.

From the project root, build Arrive with `./Scripts/build-app release` and open `dist/Arrive.app`. Pick a row and pair its source once. Pairing again rotates the local credential.

| Runtime | Pair once | Run |
| --- | --- | --- |
| Bash | `./dist/arrivectl pair example.bash` | `/bin/bash Integrations/examples/bash.sh` |
| Python | `./dist/arrivectl pair example.python` | `python3 Integrations/examples/python.py` |
| Node.js | `./dist/arrivectl pair example.node` | `node Integrations/examples/node.mjs` |

Hover over the notch. The export starts at zero and sends a heartbeat while preparing. Then it reports one, two and three completed batches before a successful finish. Try `--fail` to fail the last batch, Ctrl-C to cancel, or `--fast` to shorten the pauses to 250 ms.

Each script sends one [v1 snapshot](../../docs/activity-v1.md) at a time to `arrivectl publish` over standard input. The CLI handles credentials, peer checks and acknowledgments. A failed send retries once with the same snapshot. The script exits with 0 on success, 1 for the simulated failure, 130 on Ctrl-C, or 69 when the publisher is unavailable.

## Adapt an example

- Give your integration its own paired source and a safe, short title. Keep paths, URLs and private data out of titles.
- Generate one UUID and start time per job. Advance the sequence on each update, including heartbeats. Report measured progress or `null` if the total is unknown.
- During real work send updates at least every ten seconds while the task is alive. Replace the simulated delays with work callbacks. Use the actual outcome for the terminal state.
- These short demos wait for each acknowledgment. For a wrapper around an independent command, keep reporting off its critical path and preserve its exit status.
- If you move a script, set `ARRIVE_CLI` to the absolute path of your trusted `arrivectl`. To remove pairing, use `./dist/arrivectl revoke example.bash` with the relevant source.

Run `./Scripts/swiftpm test --no-parallel --filter ExampleProducerTests` to exercise all three clients against isolated test hubs.
