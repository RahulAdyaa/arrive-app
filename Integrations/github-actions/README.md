# Follow one GitHub Actions run

Build Arrive with `./Scripts/build-app release` and open `dist/Arrive.app`, then pair this source once from the project root. Re-pairing rotates the local credential.

```sh
./dist/arrivectl pair github.actions
```

## Set up read-only access

1. Create a fine-grained GitHub personal access token for the selected repository with **Actions → Read-only**. Leave optional write permissions off. The helper only uses GitHub’s [Get a workflow run](https://docs.github.com/en/rest/actions/workflow-runs#get-a-workflow-run) endpoint.
2. Open **Keychain Access** on your Mac. Select the local **login** keychain and [press Command-N](https://support.apple.com/en-asia/guide/keychain-access/kyca699a9058/mac) for a new password item.
3. Use `local.arrive.github-actions` as the item name. Set the account to your lowercase `owner/repo`, e.g. `octo-org/sample_app`. Enter the token only in the password field. Save it. The helper reads this item when you run it. Keep the token out of shell commands, environment variables, files and logs.

## Start tracking

Use the numeric run ID after `/actions/runs/` in the GitHub page URL. Replace both sample arguments.

```sh
./dist/Arrive.app/Contents/MacOS/ArriveActions octo-org/sample_app 30433642
```

For a public repository, add `--public` before the repository to skip Keychain.

```sh
./dist/Arrive.app/Contents/MacOS/ArriveActions --public octo-org/sample_app 30433642
```

| Mode | Check GitHub | Between checks | Watch limit |
| --- | --- | --- | --- |
| Keychain | Every 5 seconds | Each confirmed running response updates Arrive | No fixed timeout |
| `--public` | Every 75 seconds | Local heartbeat every 10 seconds after a live response | Two hours per invocation |

One public watcher makes at most 48 checks per hour at its normal cadence. Multiple public watchers can share the same [anonymous quota](https://docs.github.com/en/rest/using-the-rest-api/rate-limits-for-the-rest-api). The notch can take about 75 seconds to reflect a public run’s completion. For faster updates or longer watches, use Keychain mode.

- Keep the watcher open. Hover to see a label like **sample_app · Build**. The title uses the repository slug and workflow name, limited to 60 characters and 128 Unicode scalars. Unsafe or missing names fall back to **GitHub Actions**. Arrive omits the owner, run ID, branch, commit, URL and token. macOS notifications always use the generic label.
- Only a successful status check or an unchanged response to a conditional request starts a heartbeat window. A missed heartbeat, sleep or lost connection stops local updates until a fresh GitHub check. [Rate limits](https://docs.github.com/en/rest/using-the-rest-api/best-practices-for-using-the-rest-api#handle-rate-limit-errors-appropriately) and connectivity problems can cause Arrive to show **Lost** after 30 seconds of silence. A fresh response can restore the job. The watcher gives up after five consecutive retries.
- Only an explicit completed success is ready. Failure, timeout, startup failure or action required count as failed. Cancelled, skipped, neutral and stale map to Arrive’s cancelled state. A missing conclusion gets another check. Start a new watcher for a rerun.
- Exit codes are 0 for success, 1 for a failed run, 2 for cancellation or no successful result, 64 for usage and 69 for tracking errors or the two-hour public limit. Ctrl-C stops the local watcher. GitHub continues the run. An unfinished row will go Lost.
- To disconnect, stop the watcher and run `./dist/arrivectl revoke github.actions`. Separately remove the Keychain item and revoke the GitHub token if you no longer need it.

## Offline verification

`./Scripts/swiftpm test --no-parallel --filter 'FollowerTests|WorkflowTitleTests|ActionsGroupTests'` uses [recorded and derived responses](../../Tests/ActionsProducerTests/Fixtures/README.md). The tests use no Keychain entry or GitHub network requests.
