# Workflow run fixtures

`queued.json` contains nine fields from the HTTP 200 JSON example in GitHub’s [Get a workflow run](https://docs.github.com/en/rest/actions/workflow-runs#get-a-workflow-run) reference. The recorded values are unchanged. Repository, actor, commit and URL fields are omitted.

The other files are synthetic variations of that run for offline tests. `in_progress.json` advances the update time by ten seconds. The completed cases advance it by thirty seconds. Each uses its filename stem as the conclusion except `completed-empty.json`, which deliberately leaves the conclusion null to test an incomplete result.

No test needs a network connection or a GitHub credential.
