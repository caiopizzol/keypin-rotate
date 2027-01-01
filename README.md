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

### Record the first publishes

A scheduled run writes a key only to destinations you published it to before, and it knows only the publishes that
`.keypin/rotation.json` records. Record them before you add the workflow, on your laptop, from the folder that holds
`secretspec.toml`:

1. Publish each key the action will rotate: `keypin publish <VARIABLE>`.
2. Run `keypin rotate --due`, which writes the publishes to `.keypin/`. It also rotates any key already due, and asks
   before each one.
3. Commit `.keypin/` and push it to the default branch. The first run that rotates, scheduled or started by hand with
   check setup unticked, copies it to the state branch.

If the state branch already exists, [add them there](#add-a-publish-to-the-state-branch) instead.

### Add the workflow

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
the state branch exists, the run ignores `.keypin/` on the default branch.

The run pushes only if the state branch is still at the commit it restored. If something else pushed to it in the
meantime, the run fails and leaves the branch as it is. The run's state is then in the `keypin-state-<run id>-<attempt>`
artifact.

### Add a publish to the state branch

When you add a key or a destination after the state branch exists, or a run says to publish a key from your laptop and
commit `.keypin/`, add the publish to the state branch. If that branch doesn't exist yet,
[record the first publishes](#record-the-first-publishes) instead.

Push the `secretspec.toml` change to the default branch first, and work from an up-to-date checkout of it: keypin drops
what the state records about any key that `secretspec.toml` doesn't list, including an old key waiting for revoke.

While no run is in progress, start from the branch's latest state, so the entries it has are kept. From the folder that
holds `secretspec.toml`, at the repository's root:

```sh
git fetch origin keypin/state &&
  git worktree add --detach ../keypin-state FETCH_HEAD &&
  mkdir -p .keypin && rm -f .keypin/rotation.json .keypin/status.json &&
  cp ../keypin-state/.keypin/*.json .keypin/
```

Publish the key, then record it. `keypin rotate --due` also rotates any key already due, and asks before each one:

```sh
keypin publish <VARIABLE>
keypin rotate --due
```

When it has written `.keypin/rotation.json`, save the state:

```sh
cp .keypin/rotation.json .keypin/status.json ../keypin-state/.keypin/
git -C ../keypin-state add .keypin
git -C ../keypin-state commit -m "chore: record key rotation"
git -C ../keypin-state push origin HEAD:refs/heads/keypin/state &&
  git worktree remove ../keypin-state
```

If the push is rejected, a run saved newer state in the meantime: remove the worktree with `--force` and start again.
keypin also keeps what it published and rotated on your laptop, and `keypin rotate --due` records it again, unless the
run rotated the same key later. Don't force the push. When the push succeeds, run the workflow with check setup ticked.
