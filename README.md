# keypin-rotate

A GitHub Action that runs [keypin](https://github.com/caiopizzol/keypin) scheduled rotation with
[keypin.dev](https://keypin.dev). Each scheduled run, and each manual run without check setup:

1. Gets a GitHub token from keypin.dev, for keypin to publish keys to GitHub.
2. Restores `.keypin/rotation.json` and `status.json` from the `keypin/state` branch.
3. Revokes the old keys an approver approved on keypin.dev, if `.keypin/rotation.json` still names them. If a revoke
   fails, the run does the steps below and then fails. A run at least 30 minutes later tries again; an earlier one,
   such as a re-run of the failed job, skips that revoke and can pass.
4. Rotates every due key with `keypin rotate --due --yes`.
5. Saves the state to `keypin/state`, and keeps a copy as a 90-day artifact.
6. Tells keypin.dev which old keys wait, so it emails the approvers.

To rotate without keypin.dev, use the workflow in keypin's
[scheduled rotation guide](https://github.com/caiopizzol/keypin/blob/main/docs/guides/scheduled-rotation.md).

## Setup

You need:

- the keypin-app GitHub App installed on the repository, from keypin.dev
- approvers for the repository on keypin.dev
- a 1Password service account for the project's vault, as steps 1 and 3 of the
  [guide](https://github.com/caiopizzol/keypin/blob/main/docs/guides/scheduled-rotation.md#setup) say, with its token
  saved as the secret `OP_SERVICE_ACCOUNT_TOKEN` in an environment named `rotation`, limited to the default branch

Add this workflow as `.github/workflows/rotate-keys.yml` on the default branch. keypin.dev answers only that file,
run from the default branch.

```yaml
name: Rotate keys
on:
  schedule:
    - cron: "17 9 * * *"
  workflow_dispatch:
    inputs:
      check_setup: { description: Only check the setup, type: boolean, default: false }
  push:
    branches: [main] # your default branch
    paths: [.github/workflows/rotate-keys.yml]
jobs:
  rotate:
    runs-on: ubuntu-latest
    environment: rotation
    concurrency:
      group: ${{ (github.event_name == 'push' || inputs.check_setup) && 'rotate-keys-check' || 'rotate-keys' }}
      cancel-in-progress: false
    permissions: { contents: write, id-token: write }
    steps:
      - uses: caiopizzol/keypin-rotate@<full commit SHA> # v1.1.0
        with:
          op-service-account-token: ${{ secrets.OP_SERVICE_ACCOUNT_TOKEN }}
          check-setup: ${{ inputs.check_setup || false }}
```

Pin the action to a full commit SHA, not a tag: the action gets your 1Password token.

Pushing the workflow runs the setup check, `keypin rotate --check`, and keypin.dev shows the result. A push never
rotates and changes nothing. To check again, run the workflow with check setup ticked.

The environment keeps the token from workflows on other branches: it can read and write the vault, including each
issuer's admin key. keypin.dev accepts no other environment. GitHub Free allows environments only on public
repositories; on a private one there, drop the `environment:` line and save the token as a repository secret, which
any workflow on any branch can read.

## Inputs

| Input                      | Default        | Description                                                          |
| -------------------------- | -------------- | -------------------------------------------------------------------- |
| `op-service-account-token` |                | 1Password service account token. Required.                           |
| `check-setup`              | `false`        | `true` runs `keypin rotate --check`, and changes nothing, as a push does. |
| `keypin-version`           | `0.49.0`       | Exact keypin version to install.                                     |
| `state-branch`             | `keypin/state` | Branch that keeps `.keypin/`.                                        |

## Outputs

| Output         | Description                                                                         |
| -------------- | ----------------------------------------------------------------------------------- |
| `state-commit` | Commit on the state branch after the run. Empty on a setup check or with nothing to save. |

## State branch

If the state branch doesn't exist, the first run creates it, from `.keypin/` on the default branch if it's there.
If the repository reported to keypin.dev before, a run without the branch fails before it rotates. Once
the state branch exists, the run ignores `.keypin/` on the default branch. A
runner has no receipts of earlier publishes, so publish the first keys from your laptop, as step 8 of the
[guide](https://github.com/caiopizzol/keypin/blob/main/docs/guides/scheduled-rotation.md#setup) says.

The run pushes only if the state branch is still at the commit it restored. If something else pushed to it in the
meantime, the run fails and leaves the branch as it is. The run's state is then in the `keypin-state-<run id>-<attempt>`
artifact.
