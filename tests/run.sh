#!/usr/bin/env bash
# Runs the action's scripts in action.yml's order, against a local bare repository as origin, with
# curl, keypin and gh stubbed. No network. Usage: tests/run.sh [test name...]
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
BRANCH=keypin/state
ARTIFACT=keypin-state-1-1
failures=0

# Every script action.yml runs, except the install, must run here too.
while read -r script; do
  [ "$script" = scripts/install-keypin.sh ] && continue
  grep -q "${script#scripts/}" "$0" || {
    echo "tests/run.sh doesn't run $script"
    exit 1
  }
done < <(grep -o 'scripts/[a-z-]*\.sh' "$ROOT/action.yml" | sort -u)

# Fresh origin with a default branch, a stub log and a git config of its own.
setup() {
  T=$(mktemp -d)
  export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
  git config --global user.name test
  git config --global user.email test@example.com
  git config --global init.defaultBranch main
  git init --quiet --bare "$T/origin.git"
  git clone --quiet "$T/origin.git" "$T/seed" 2> /dev/null
  echo "# acme/web" > "$T/seed/README.md"
  git -C "$T/seed" add README.md
  git -C "$T/seed" commit --quiet -m "chore: start"
  git -C "$T/seed" push --quiet origin HEAD:refs/heads/main
  export STUB_DIR="$T/stub" STUB_LOG="$T/stub/log"
  mkdir -p "$STUB_DIR"
  unset STUB_ROTATION STUB_STATUS STUB_CLAIM STUB_REPORT STUB_OIDC_FAIL_FROM STUB_ON_ROTATE \
    STUB_ROTATE_EXIT STUB_ROTATE_OUTPUT STUB_REVOKE_EXIT STUB_TOKEN_RESPONSE ON_CHECKOUT \
    STUB_CHECK_EXIT STUB_STATUS_ONLY STUB_CHECK_OUTPUT STUB_SETUP_REPORT OP_TOKEN
}

# Pushes .keypin/ with the given rotation.json to the state branch, as an earlier run would.
seed_state() {
  git -C "$T/seed" switch --quiet --orphan state-seed
  mkdir -p "$T/seed/.keypin"
  cp "$1" "$T/seed/.keypin/rotation.json"
  echo '{"rotated":{}}' > "$T/seed/.keypin/status.json"
  git -C "$T/seed" add .keypin
  git -C "$T/seed" commit --quiet -m "chore: record key rotation"
  git -C "$T/seed" push --quiet origin "HEAD:refs/heads/$BRANCH"
}

# Pushes one more commit to the state branch, as another run would. Creates the branch if needed.
move_state() {
  local other="$T/other-$RANDOM"
  git clone --quiet "$T/origin.git" "$other" 2> /dev/null
  if git -C "$other" fetch --quiet origin "$BRANCH" 2> /dev/null; then
    git -C "$other" switch --quiet --detach FETCH_HEAD
  else
    git -C "$other" switch --quiet --orphan moved
  fi
  mkdir -p "$other/.keypin"
  echo '{"issued":[],"by":"another run"}' > "$other/.keypin/rotation.json"
  echo '{"rotated":{}}' > "$other/.keypin/status.json"
  git -C "$other" add .keypin
  git -C "$other" commit --quiet -m "chore: another run"
  git -C "$other" push --quiet origin "HEAD:refs/heads/$BRANCH"
}

# Makes the keypin stub move the state branch while it rotates.
move_during_rotation() {
  { declare -f move_state; echo "T='$T' BRANCH='$BRANCH' move_state"; } > "$T/move.sh"
  export STUB_ON_ROTATE="$T/move.sh"
}

remote_state() {
  git -C "$T/origin.git" rev-parse --verify --quiet "refs/heads/$BRANCH" || true
}

# Prints a step's output from its GITHUB_OUTPUT file.
output_of() {
  sed -n "s/^$2=//p" "$RUNNER_TEMP/output-$1" 2> /dev/null | tail -n 1
}

# Runs one script in the workspace with the given env, appending what it prints to $T/out.
step() {
  local id=$1 script=$2
  shift 2
  : > "$RUNNER_TEMP/output-$id"
  echo "step $id" >> "$STUB_LOG"
  (cd "$T/workspace" && env GITHUB_OUTPUT="$RUNNER_TEMP/output-$id" "$@" "$ROOT/scripts/$script") >> "$T/out" 2>&1
}

# Mirrors action.yml: a failed step skips the next ones, except those that run always().
# Usage: run_action [check-setup] [event]
run_action() {
  local input=${1:-false} event=${2:-schedule} ok=true restore=skipped staged="" save=skipped
  local rotate=skipped check restored commit
  export RUNNER_TEMP="$T/runner"
  rm -rf "$RUNNER_TEMP" "$T/workspace" "$T/oidc-count" "$STUB_DIR/oidc-count"
  mkdir -p "$RUNNER_TEMP"
  : > "$T/out"
  export PATH="$ROOT/tests/stubs:$PATH" SAVE_RETRY_DELAY=0 GITHUB_REPOSITORY=acme/web
  export ACTIONS_ID_TOKEN_REQUEST_URL="https://oidc.test/token?run=1" ACTIONS_ID_TOKEN_REQUEST_TOKEN=request-token
  local token=${OP_TOKEN-op-stub}
  local op="OP_SERVICE_ACCOUNT_TOKEN=$token" state="STATE_BRANCH=$BRANCH"

  git clone --quiet "$T/origin.git" "$T/workspace" 2> /dev/null # actions/checkout, which runs second
  if [ -n "${ON_CHECKOUT:-}" ]; then (cd "$T/workspace" && bash -c "$ON_CHECKOUT"); fi
  step inputs check-inputs.sh CHECK_SETUP="$input" GITHUB_EVENT_NAME="$event" KEYPIN_VERSION=0.49.0 \
    "$state" "$op" || ok=false
  check=$(output_of inputs check)
  $ok && { step token github-token.sh || ok=false; }
  if $ok; then
    if step restore restore-state.sh "$state" REPORTED="$(output_of token reported)"; then
      restore=success
    else
      ok=false
    fi
  fi
  restored=$(output_of restore commit)
  if $ok && [ "$check" = false ]; then
    step claim claim-revokes.sh "$state" KEYPIN_1PASSWORD=service-account "$op" || ok=false
  fi
  if $ok; then
    if step rotate rotate.sh CHECK_SETUP="$check" KEYPIN_1PASSWORD=service-account "$op"; then
      rotate=success
    else
      rotate=failure ok=false
    fi
  fi
  if [ "$check" = false ] && [ "$restore" = success ]; then
    step stage stage-state.sh RESTORED="$restored" || ok=false
    staged=$(output_of stage staged)
  fi
  if [ "$staged" = true ]; then
    echo "upload-artifact $ARTIFACT" >> "$STUB_LOG"
    if step save save-state.sh "$state" RESTORED="$restored" ARTIFACT="$ARTIFACT"; then
      save=success
    else
      ok=false
    fi
  fi
  commit=$(output_of save commit)
  echo "$commit" > "$T/state-commit"
  if [ "$check" = false ] && [ "$save" = success ]; then
    step report report.sh COMMIT="$commit" || ok=false
  fi
  if [ "$check" = true ]; then
    step setup report-setup.sh CHECK_OUTCOME="$rotate" VAULT=1password \
      VAULT_CREDENTIAL_SET="$([ -n "$token" ] && echo true || echo false)" || ok=false
  fi
  $ok
}

# Records a failed check; the test goes on, so one run shows every failed check.
fail() {
  echo "  FAIL: $*" >> "$T/failed"
}
has() { grep -qF -- "$2" "$1" || fail "expected '$2' in $1"; }
lacks() { ! grep -qF -- "$2" "$1" || fail "didn't expect '$2' in $1"; }
same() { [ "$1" = "$2" ] || fail "expected '$2', got '$1'"; }

# rotation.json with one rotated key whose old key waits for revoke.
waiting_rotation() {
  cat > "$1" << 'EOF'
{"issued":[
  {"key":"OPENAI_API_KEY","environment":"production","issuer":"openai","id":"key-new","at":"2026-11-01T09:17:00Z","old":{"id":"key-old"}},
  {"key":"RESEND_API_KEY","environment":"preview","issuer":"resend","id":"re-new","at":"2026-11-02T09:17:00Z","old":{"id":"re-old"}}
]}
EOF
}

test_first_run_creates_the_state_branch() {
  waiting_rotation "$T/rotation.json"
  export STUB_ROTATION="$T/rotation.json"
  run_action || fail "the run failed"
  local commit
  commit=$(remote_state)
  [ -n "$commit" ] || fail "no $BRANCH on origin"
  same "$(cat "$T/state-commit")" "$commit"
  same "$(git -C "$T/origin.git" show "$commit:.keypin/rotation.json")" "$(cat "$T/rotation.json")"
  same "$(git -C "$T/origin.git" rev-list --count "$commit")" 1
  has "$T/out" "doesn't exist yet"
  lacks "$STUB_LOG" "keypin had state"
  has "$STUB_LOG" "keypin rotate --due --yes 1password=service-account op=op-stub gh=$T/runner/keypin-rotate/gh"
  has "$STUB_LOG" "gh auth login gh=$T/runner/keypin-rotate/gh token=ok"
  has "$STUB_LOG" "curl oidc &audience=https://keypin.dev auth=request-token"
  has "$STUB_LOG" "curl keypin.dev rotation-report auth=oidc-jwt data={\"commit\":\"$commit\"}"
  has "$T/out" "::notice::The old OPENAI_API_KEY (production) still works."
  has "$T/out" "can approve at https://keypin.dev/console/acme/web"
  lacks "$STUB_LOG" "setup-check"
}

test_second_run_restores_and_pushes_nothing() {
  waiting_rotation "$T/rotation.json"
  export STUB_ROTATION="$T/rotation.json"
  run_action || fail "the first run failed"
  local first
  first=$(remote_state)
  : > "$STUB_LOG"
  run_action || fail "the second run failed"
  has "$STUB_LOG" "keypin had state"
  same "$(remote_state)" "$first"
  same "$(cat "$T/state-commit")" "$first"
  has "$T/out" "didn't change"
  has "$STUB_LOG" "curl keypin.dev rotation-report auth=oidc-jwt data={\"commit\":\"$first\"}"
}

test_a_change_is_pushed_on_top_of_the_restored_commit() {
  echo '{"issued":[]}' > "$T/old.json"
  seed_state "$T/old.json"
  local restored
  restored=$(remote_state)
  waiting_rotation "$T/rotation.json"
  export STUB_ROTATION="$T/rotation.json"
  run_action || fail "the run failed"
  same "$(git -C "$T/origin.git" rev-parse "$(remote_state)^")" "$restored"
  same "$(cat "$T/state-commit")" "$(remote_state)"
}

test_a_moved_state_branch_fails_the_save() {
  echo '{"issued":[]}' > "$T/old.json"
  seed_state "$T/old.json"
  waiting_rotation "$T/rotation.json"
  export STUB_ROTATION="$T/rotation.json"
  move_during_rotation
  if run_action; then fail "the run passed"; fi
  local moved
  moved=$(remote_state)
  same "$(git -C "$T/origin.git" show "$moved:.keypin/rotation.json")" '{"issued":[],"by":"another run"}'
  has "$T/out" "::error::$BRANCH moved after this run restored it"
  has "$T/out" "$ARTIFACT artifact"
  has "$STUB_LOG" "upload-artifact $ARTIFACT"
  same "$(cat "$T/runner/keypin-rotate/state/rotation.json")" "$(cat "$T/rotation.json")"
  lacks "$STUB_LOG" "rotation-report"
}

test_a_branch_created_during_a_first_run_fails_the_save() {
  waiting_rotation "$T/rotation.json"
  export STUB_ROTATION="$T/rotation.json"
  move_during_rotation
  if run_action; then fail "the run passed"; fi
  has "$T/out" "from 'no branch' to"
  lacks "$STUB_LOG" "rotation-report"
}

test_failed_rotation_still_saves_and_reports() {
  waiting_rotation "$T/rotation.json"
  export STUB_ROTATION="$T/rotation.json" STUB_ROTATE_EXIT=1
  if run_action; then fail "the run passed"; fi
  [ -n "$(remote_state)" ] || fail "no $BRANCH on origin"
  has "$STUB_LOG" "rotation-report"
}

# What keypin 0.49.0 prints for a due key whose old key waits.
BLOCKED="FAILED OPENAI_API_KEY (production) was due 2026-12-28, but keypin won't rotate it while its old key waits for approval."
BLOCKED_ERROR="::error::OPENAI_API_KEY (production) is due, but can't rotate until its old key is revoked. If nobody has approved that yet, approve it at https://keypin.dev/console/acme/web"

test_a_due_key_that_waits_fails_with_where_to_approve() {
  waiting_rotation "$T/rotation.json"
  export STUB_ROTATION="$T/rotation.json" STUB_ROTATE_EXIT=3 STUB_ROTATE_OUTPUT=$BLOCKED
  if run_action; then fail "the run passed"; fi
  has "$T/out" "$BLOCKED"
  has "$T/out" "$BLOCKED_ERROR"
  lacks "$T/out" "::notice::The old OPENAI_API_KEY"
  has "$T/out" "::notice::The old RESEND_API_KEY (preview) still works."
  has "$STUB_LOG" "rotation-report"
}

test_rotation_exits_with_keypins_code() {
  local code check expected
  export RUNNER_TEMP="$T/runner" PATH="$ROOT/tests/stubs:$PATH" GITHUB_REPOSITORY=acme/web
  mkdir -p "$RUNNER_TEMP/keypin-rotate"
  for check in true false; do
    for expected in 0 1 3; do
      code=0
      (cd "$T" && CHECK_SETUP=$check STUB_CHECK_EXIT=$expected STUB_ROTATE_EXIT=$expected "$ROOT/scripts/rotate.sh") > "$T/out" 2>&1 || code=$?
      same "$code" "$expected"
      lacks "$T/out" "::error::"
    done
  done
}

test_a_check_of_a_due_key_that_waits_says_where_to_approve() {
  export STUB_CHECK_EXIT=3 STUB_CHECK_OUTPUT=$BLOCKED
  if run_action true; then fail "the check passed"; fi
  has "$T/out" "$BLOCKED_ERROR"
  export STUB_CHECK_OUTPUT=${BLOCKED/was due 2026-12-28/is due today}
  if run_action true; then fail "the check passed"; fi
  has "$T/out" "$BLOCKED_ERROR"
}

test_oidc_failure_in_claim_warns_and_rotation_runs() {
  waiting_rotation "$T/rotation.json"
  seed_state "$T/rotation.json"
  export STUB_ROTATION="$T/rotation.json" STUB_OIDC_FAIL_FROM=2
  run_action || fail "the run failed"
  has "$T/out" "::warning::Couldn't get approved revokes from keypin.dev"
  lacks "$STUB_LOG" "revokes/claim"
  has "$STUB_LOG" "keypin rotate --due --yes"
  has "$T/out" "::warning::keypin.dev didn't record this run's state"
}

test_claim_error_warns_and_rotation_runs() {
  waiting_rotation "$T/rotation.json"
  seed_state "$T/rotation.json"
  export STUB_ROTATION="$T/rotation.json" STUB_CLAIM='{"error":"Not claimed: no installation."}'
  run_action || fail "the run failed"
  has "$T/out" "revokes nothing. Not claimed: no installation."
  has "$STUB_LOG" "keypin rotate --due --yes"
}

test_matching_approvals_are_revoked() {
  waiting_rotation "$T/rotation.json"
  seed_state "$T/rotation.json"
  export STUB_ROTATION="$T/rotation.json"
  export STUB_CLAIM='{"revokes":[
    {"key":"OPENAI_API_KEY","environment":"production","newId":"key-new","oldId":"key-old","issuedAt":"2026-11-01T09:17:00Z"},
    {"key":"RESEND_API_KEY","environment":"preview","newId":"re-new","oldId":"re-old","issuedAt":"2026-11-02T09:17:00Z"}]}'
  run_action || fail "the run failed"
  has "$STUB_LOG" "keypin rotate --approve-revoke OPENAI_API_KEY --profile production 1password=service-account op=op-stub"
  has "$STUB_LOG" "keypin rotate --approve-revoke RESEND_API_KEY --profile preview"
  lacks "$T/out" "::warning::"
  # Revokes run before rotation.
  [ "$(grep -n 'approve-revoke RESEND' "$STUB_LOG" | cut -d: -f1)" -lt "$(grep -n 'rotate --due' "$STUB_LOG" | cut -d: -f1)" ] ||
    fail "a revoke ran after rotation"
}

test_mismatched_approvals_are_skipped() {
  waiting_rotation "$T/rotation.json"
  seed_state "$T/rotation.json"
  export STUB_ROTATION="$T/rotation.json"
  export STUB_CLAIM='{"revokes":[
    {"key":"OPENAI_API_KEY","environment":"production","newId":"key-new","oldId":"key-old","issuedAt":"2026-10-01T09:17:00Z"},
    {"key":"RESEND_API_KEY","environment":"production","newId":"re-new","oldId":"re-old","issuedAt":"2026-11-02T09:17:00Z"},
    {"key":"OPENAI_API_KEY; rm -rf /","environment":"production","newId":"key-new","oldId":"key-old","issuedAt":"2026-11-01T09:17:00Z"},
    {"key":"OPENAI_API_KEY","environment":"production"}]}'
  run_action || fail "the run failed"
  lacks "$STUB_LOG" "approve-revoke"
  has "$T/out" "::warning::Skipped OPENAI_API_KEY (production): $BRANCH no longer matches what was approved."
  has "$T/out" "::warning::Skipped RESEND_API_KEY (production)"
  has "$T/out" "::warning::Skipped an approved revoke with an unexpected key or profile name."
  has "$STUB_LOG" "keypin rotate --due --yes"
}

test_a_revoked_old_key_is_skipped() {
  cat > "$T/rotation.json" << 'EOF'
{"issued":[{"key":"OPENAI_API_KEY","environment":"production","id":"key-new","at":"2026-11-01T09:17:00Z","old":{"id":"key-old","revoked":"2026-11-03T09:17:00Z"}}]}
EOF
  seed_state "$T/rotation.json"
  export STUB_CLAIM='{"revokes":[{"key":"OPENAI_API_KEY","environment":"production","newId":"key-new","oldId":"key-old","issuedAt":"2026-11-01T09:17:00Z"}]}'
  run_action || fail "the run failed"
  lacks "$STUB_LOG" "approve-revoke"
}

test_a_failed_revoke_fails_the_run_after_rotation() {
  waiting_rotation "$T/rotation.json"
  seed_state "$T/rotation.json"
  export STUB_ROTATION="$T/rotation.json" STUB_REVOKE_EXIT=1 STUB_STATUS='{"rotated":{"saved":true}}'
  export STUB_CLAIM='{"revokes":[{"key":"OPENAI_API_KEY","environment":"production","newId":"key-new","oldId":"key-old","issuedAt":"2026-11-01T09:17:00Z"}]}'
  if run_action; then fail "the run passed"; fi
  has "$T/out" "::error::Couldn't revoke the old OPENAI_API_KEY (production), which was approved."
  has "$T/out" "A run at least 30 minutes from now tries again"
  has "$T/out" "these approved revokes failed: OPENAI_API_KEY (production)."
  # The others still rotate, and the state is saved and reported.
  has "$STUB_LOG" "keypin rotate --due --yes"
  same "$(git -C "$T/origin.git" show "$(remote_state):.keypin/status.json")" "$STUB_STATUS"
  has "$STUB_LOG" "rotation-report"
  # Only the key nobody approved yet waits for an email.
  lacks "$T/out" "::notice::The old OPENAI_API_KEY"
  has "$T/out" "::notice::The old RESEND_API_KEY (preview) still works."
  # A re-run within 30 minutes isn't told about the approval, so it can't say nobody approved.
  local claim=$STUB_CLAIM
  export STUB_CLAIM='{"revokes":[]}'
  run_action || fail "the re-run failed"
  has "$T/out" "::notice::The old OPENAI_API_KEY (production) still works. If nobody has approved revoking it yet,"
  # A run that gets the revoke again retries it, and passes once the revoke does.
  export STUB_CLAIM=$claim STUB_REVOKE_EXIT=0
  : > "$STUB_LOG"
  run_action || fail "the run failed after the revoke passed"
  has "$STUB_LOG" "approve-revoke OPENAI_API_KEY"
}

test_a_failed_revoke_that_blocks_rotation_asks_for_no_approval() {
  waiting_rotation "$T/rotation.json"
  seed_state "$T/rotation.json"
  export STUB_ROTATION="$T/rotation.json" STUB_REVOKE_EXIT=1 STUB_ROTATE_EXIT=3 STUB_ROTATE_OUTPUT=$BLOCKED
  export STUB_CLAIM='{"revokes":[{"key":"OPENAI_API_KEY","environment":"production","newId":"key-new","oldId":"key-old","issuedAt":"2026-11-01T09:17:00Z"}]}'
  if run_action; then fail "the run passed"; fi
  has "$T/out" "::error::OPENAI_API_KEY (production) is due, but can't rotate until its old key, already approved, is revoked."
  lacks "$T/out" "nobody has approved that yet"
  # A re-run within 30 minutes isn't told about the approval, so it can't say nobody approved.
  export STUB_CLAIM='{"revokes":[]}'
  if run_action; then fail "the re-run passed"; fi
  has "$T/out" "$BLOCKED_ERROR"
}

test_check_setup_skips_claim_and_report() {
  waiting_rotation "$T/rotation.json"
  seed_state "$T/rotation.json"
  local before
  before=$(remote_state)
  run_action true workflow_dispatch || fail "the run failed"
  has "$STUB_LOG" "keypin rotate --check"
  lacks "$STUB_LOG" "rotate --due"
  lacks "$STUB_LOG" "revokes/claim"
  lacks "$STUB_LOG" "rotation-report"
  same "$(remote_state)" "$before"
  has "$STUB_LOG" "$(setup_report passed null null)"
}

# The line the curl stub logs for a setup report. $2 and $3 are JSON: null or a quoted string.
setup_report() {
  echo "curl keypin.dev setup-check auth=oidc-jwt data={\"runner\":\"github-actions\",\"vault\":\"1password\",\"outcome\":\"$1\",\"reason\":$2,\"detail\":$3}"
}

test_a_push_only_checks_the_setup() {
  waiting_rotation "$T/rotation.json"
  seed_state "$T/rotation.json"
  local before
  before=$(remote_state)
  export STUB_ROTATION="$T/rotation.json"
  export STUB_CLAIM='{"revokes":[{"key":"OPENAI_API_KEY","environment":"production","newId":"key-new","oldId":"key-old","issuedAt":"2026-11-01T09:17:00Z"}]}'
  run_action false push || fail "the run failed"
  has "$STUB_LOG" "keypin rotate --check"
  lacks "$STUB_LOG" "rotate --due"
  lacks "$STUB_LOG" "approve-revoke"
  lacks "$STUB_LOG" "revokes/claim"
  lacks "$STUB_LOG" "upload-artifact"
  lacks "$STUB_LOG" "rotation-report"
  same "$(remote_state)" "$before"
  same "$(cat "$T/state-commit")" ""
  has "$STUB_LOG" "$(setup_report passed null null)"
  has "$T/out" "Told keypin.dev the setup check passed."
}

# Each line: keypin's exit code, the reason and detail sent, and a line keypin 0.49.0 prints.
test_a_failed_check_reports_its_reason() {
  local code reason detail line
  while IFS='|' read -r code reason detail line; do
    export STUB_CHECK_EXIT=$code STUB_CHECK_OUTPUT=$line
    : > "$STUB_LOG"
    if run_action true; then fail "the check passed with: $line"; fi
    has "$STUB_LOG" "$(setup_report failed "$reason" "$detail")"
    lacks "$STUB_LOG" "$line"
  done << 'CASES'
1|"vault-sign-in"|null|keypin: 1Password account "my.1password.com": sign-in failed: Service Account Deleted The service account in OP_SERVICE_ACCOUNT_TOKEN no longer exists.
1|"vault-sign-in"|null|keypin rotate: OP_SERVICE_ACCOUNT_TOKEN isn't a 1Password service account token (they start with ops_)
1|"vault-access"|"Deploy"|keypin: 1Password account "my.1password.com": the vault "Deploy" isn't visible to this service account (it may not exist, or wasn't granted)
1|"vault-access"|"Private"|keypin: 1Password account "my.1password.com": service accounts can't open the built-in vault "Private"; move the item to a vault you create
1|"vault-access"|"Deploy"|keypin: op://Deploy/mailer resend key/credential (1Password account my.1password.com): no such item
1|"issuer-access"|"Resend"|    Resend doesn't accept the admin key: it was deleted, or the item holds another value
1|"issuer-access"|"Cloudflare"|    Cloudflare doesn't accept the admin token: it was deleted or expired, or the item holds another value
1|"issuer-access"|null|FAILED RESEND_API_KEY (prod): couldn't check the issuer's admin key: the request timed out
3|"other"|null|Approve what waits above, then run the check again. Nothing was created or written.
1|"other"|null|Fix what failed above, then run the check again. Nothing was created or written.
CASES
}

test_a_failed_check_reports_the_most_basic_problem() {
  export STUB_CHECK_EXIT=1 STUB_CHECK_OUTPUT="    Resend doesn't accept the admin key: it was deleted, or the item holds another value
keypin: 1Password account \"my.1password.com\": the vault \"Deploy\" isn't visible to this service account
keypin: 1Password account \"my.1password.com\": sign-in failed: \"Unauthorized\""
  if run_action true; then fail "the failed check passed"; fi
  has "$STUB_LOG" "$(setup_report failed '"vault-sign-in"' null)"
  export STUB_CHECK_OUTPUT="    Resend doesn't accept the admin key: it was deleted, or the item holds another value
keypin: 1Password account \"my.1password.com\": the vault \"Deploy\" isn't visible to this service account"
  if run_action true; then fail "the failed check passed"; fi
  has "$STUB_LOG" "$(setup_report failed '"vault-access"' '"Deploy"')"
}

test_a_long_vault_name_is_cut_to_100_characters() {
  local name
  name=$(printf 'v%.0s' {1..120})
  export STUB_CHECK_EXIT=1 STUB_CHECK_OUTPUT="keypin: 1Password account \"my.1password.com\": the vault \"$name\" isn't visible to this service account"
  if run_action true; then fail "the failed check passed"; fi
  has "$STUB_LOG" "$(setup_report failed '"vault-access"' "\"${name:0:100}\"")"
}

test_a_check_that_never_ran_is_reported_as_failed() {
  export STUB_TOKEN_RESPONSE='{"error":"No token: keypin-app isn'"'"'t installed on acme/web."}'
  if run_action false push; then fail "the run passed"; fi
  lacks "$STUB_LOG" "keypin rotate"
  has "$STUB_LOG" "$(setup_report failed '"other"' null)"
}

test_an_empty_token_is_reported_as_vault_sign_in() {
  export OP_TOKEN=""
  if run_action false push; then fail "the run passed"; fi
  has "$T/out" "::error::op-service-account-token is empty."
  lacks "$STUB_LOG" "keypin rotate"
  has "$STUB_LOG" "$(setup_report failed '"vault-sign-in"' null)"
}

test_a_failed_setup_report_warns_and_the_job_follows_the_check() {
  export STUB_SETUP_REPORT='{"error":"Not recorded: the workflow isn'"'"'t rotate-keys.yml."}'
  run_action false push || fail "the run failed"
  has "$T/out" "::warning::keypin.dev didn't record the setup check's result. Not recorded: the workflow isn't rotate-keys.yml."
  export STUB_CHECK_EXIT=1
  if run_action false push; then fail "the failed check passed"; fi
  has "$T/out" "::warning::keypin.dev didn't record the setup check's result."
  unset STUB_CHECK_EXIT STUB_SETUP_REPORT
  export STUB_OIDC_FAIL_FROM=2
  : > "$STUB_LOG"
  run_action false push || fail "the run failed without an OIDC token for the report"
  has "$T/out" "::warning::keypin.dev didn't record the setup check's result."
  lacks "$STUB_LOG" "setup-check"
}

test_check_setup_on_a_first_run_saves_nothing() {
  run_action true || fail "the run failed"
  same "$(remote_state)" ""
  lacks "$STUB_LOG" "upload-artifact"
}

test_check_setup_saves_nothing_seeded_from_the_default_branch() {
  commit_keypin_on_main '{"issued":[],"from":"main"}'
  run_action true || fail "the run failed"
  export STUB_CHECK_EXIT=1
  if run_action true; then fail "the failed check passed"; fi
  same "$(remote_state)" ""
  lacks "$STUB_LOG" "upload-artifact"
}

test_a_first_run_saves_status_alone() {
  export STUB_STATUS_ONLY=1
  run_action || fail "the run failed"
  local commit
  commit=$(remote_state)
  [ -n "$commit" ] || fail "no $BRANCH on origin"
  same "$(git -C "$T/origin.git" ls-tree --name-only -r "$commit")" ".keypin/status.json"
  has "$STUB_LOG" "rotation-report"
}

test_a_status_only_seed_is_restored() {
  mkdir -p "$T/seed/.keypin"
  echo '{"rotated":{"seed":true}}' > "$T/seed/.keypin/status.json"
  git -C "$T/seed" add .keypin
  git -C "$T/seed" commit --quiet -m "chore: status only"
  git -C "$T/seed" push --quiet origin HEAD:refs/heads/main
  run_action || fail "the run failed"
  same "$(cat "$T/workspace/.keypin/status.json")" '{"rotated":{"seed":true}}'
  [ ! -e "$T/workspace/.keypin/rotation.json" ] || fail "restore made a rotation.json"
  same "$(git -C "$T/origin.git" show "$(remote_state):.keypin/status.json")" '{"rotated":{"seed":true}}'
}

test_a_state_branch_with_no_state_is_refused() {
  git -C "$T/seed" switch --quiet --orphan state-seed
  echo "# not state" > "$T/seed/NOTES.md"
  git -C "$T/seed" add NOTES.md
  git -C "$T/seed" commit --quiet -m "chore: not state"
  git -C "$T/seed" push --quiet origin "HEAD:refs/heads/$BRANCH"
  local before
  before=$(remote_state)
  if run_action; then fail "the run passed"; fi
  has "$T/out" "::error::$BRANCH has neither .keypin/rotation.json nor .keypin/status.json."
  lacks "$STUB_LOG" "revokes/claim"
  lacks "$STUB_LOG" "keypin rotate"
  same "$(remote_state)" "$before"
}

test_a_deleted_branch_is_told_from_a_ref_ending_like_it() {
  echo '{"issued":[]}' > "$T/old.json"
  seed_state "$T/old.json"
  local git="git -C $T/origin.git"
  echo "$git update-ref refs/backup/refs/heads/$BRANCH refs/heads/$BRANCH && $git update-ref -d refs/heads/$BRANCH" > "$T/delete.sh"
  export STUB_ON_ROTATE="$T/delete.sh"
  if run_action; then fail "the run passed"; fi
  has "$T/out" "to 'no branch'), so keypin didn't overwrite it"
  lacks "$STUB_LOG" "rotation-report"
}

test_a_keypin_symlink_on_the_default_branch_is_refused() {
  ln -s docs "$T/seed/.keypin"
  git -C "$T/seed" add .keypin
  git -C "$T/seed" commit --quiet -m "chore: link"
  git -C "$T/seed" push --quiet origin HEAD:refs/heads/main
  if run_action; then fail "the run passed"; fi
  has "$T/out" "::error::.keypin on the default branch isn't a folder (mode '120000')"
  lacks "$STUB_LOG" "keypin rotate"
  same "$(remote_state)" ""
}

test_unchanged_state_on_a_moved_branch_fails_the_save() {
  echo '{"issued":[]}' > "$T/old.json"
  seed_state "$T/old.json"
  move_during_rotation
  if run_action; then fail "the run passed"; fi
  has "$T/out" "::error::$BRANCH moved after this run restored it"
  same "$(cat "$T/state-commit")" ""
  lacks "$STUB_LOG" "rotation-report"
}

test_no_github_token_stops_rotation_and_keeps_state() {
  waiting_rotation "$T/rotation.json"
  seed_state "$T/rotation.json"
  local before
  before=$(remote_state)
  export STUB_TOKEN_RESPONSE='{"error":"No token: keypin-app isn'"'"'t installed on acme/web."}'
  if run_action; then fail "the run passed"; fi
  has "$T/out" "::error::keypin.dev gave no GitHub token. No token: keypin-app isn't installed on acme/web."
  lacks "$STUB_LOG" "keypin rotate"
  same "$(remote_state)" "$before"
}

test_a_lost_state_branch_is_refused_when_keypin_dev_has_reports() {
  export STUB_TOKEN_RESPONSE='{"token":"ghs_stub","reported":true}'
  if run_action; then fail "the run passed"; fi
  has "$T/out" "::error::$BRANCH is gone, though this repository reported to keypin.dev before."
  has "$T/out" "Restore $BRANCH from the latest keypin-state-<run id>-<attempt> artifact, or ask keypin.dev to reset this repository to start over."
  lacks "$STUB_LOG" "keypin rotate"
  lacks "$STUB_LOG" "revokes/claim"
  lacks "$STUB_LOG" "upload-artifact"
  same "$(remote_state)" ""
}

test_a_first_run_starts_with_no_state_when_keypin_dev_has_no_reports_or_doesnt_say() {
  local response
  waiting_rotation "$T/rotation.json"
  export STUB_ROTATION="$T/rotation.json"
  for response in '{"token":"ghs_stub","reported":false}' '{"token":"ghs_stub","reported":null}'; do
    export STUB_TOKEN_RESPONSE=$response
    git -C "$T/origin.git" update-ref -d "refs/heads/$BRANCH" 2> /dev/null || true
    run_action || fail "the run failed with $response"
    has "$T/out" "doesn't exist yet, so keypin starts with no state"
    [ -n "$(remote_state)" ] || fail "no $BRANCH on origin with $response"
  done
}

test_a_lost_state_branch_isnt_seeded_again_from_the_default_branch() {
  commit_keypin_on_main '{"issued":[],"from":"main"}'
  waiting_rotation "$T/rotation.json"
  export STUB_ROTATION="$T/rotation.json"
  run_action || fail "the first run failed"
  [ -n "$(remote_state)" ] || fail "the first run saved no $BRANCH"
  git -C "$T/origin.git" update-ref -d "refs/heads/$BRANCH"
  : > "$STUB_LOG"
  export STUB_TOKEN_RESPONSE='{"token":"ghs_stub","reported":true}'
  if run_action; then fail "the run passed"; fi
  has "$T/out" "::error::$BRANCH is gone, though this repository reported to keypin.dev before."
  lacks "$STUB_LOG" "revokes/claim"
  lacks "$STUB_LOG" "keypin rotate"
  same "$(remote_state)" ""
}

test_a_symlinked_state_file_is_refused() {
  git -C "$T/seed" switch --quiet --orphan state-seed
  mkdir -p "$T/seed/.keypin"
  ln -s /etc/hosts "$T/seed/.keypin/rotation.json"
  echo '{}' > "$T/seed/.keypin/status.json"
  git -C "$T/seed" add .keypin
  git -C "$T/seed" commit --quiet -m "chore: bad state"
  git -C "$T/seed" push --quiet origin "HEAD:refs/heads/$BRANCH"
  local before
  before=$(remote_state)
  if run_action; then fail "the run passed"; fi
  has "$T/out" "isn't a regular file (mode '120000')"
  lacks "$STUB_LOG" "keypin rotate"
  same "$(remote_state)" "$before"
}

# Commits .keypin/ to the default branch, as keypin's free workflow keeps it. $1 is rotation.json's
# content; with $2 = link, rotation.json is a symlink instead.
commit_keypin_on_main() {
  mkdir -p "$T/seed/.keypin"
  if [ "${2:-}" = link ]; then
    ln -s /etc/hosts "$T/seed/.keypin/rotation.json"
  else
    echo "$1" > "$T/seed/.keypin/rotation.json"
  fi
  echo '{"rotated":{}}' > "$T/seed/.keypin/status.json"
  git -C "$T/seed" add .keypin
  git -C "$T/seed" commit --quiet -m "chore: record key rotation"
  git -C "$T/seed" push --quiet origin HEAD:refs/heads/main
}

test_a_first_run_seeds_state_from_the_default_branch() {
  commit_keypin_on_main '{"issued":[],"from":"main"}'
  # Restore reads the commit, not the working tree.
  export ON_CHECKOUT='echo "{\"issued\":[],\"from\":\"working tree\"}" > .keypin/rotation.json'
  run_action || fail "the run failed"
  local commit
  commit=$(remote_state)
  [ -n "$commit" ] || fail "no $BRANCH on origin"
  same "$(git -C "$T/origin.git" show "$commit:.keypin/rotation.json")" '{"issued":[],"from":"main"}'
  same "$(git -C "$T/origin.git" rev-list --count "$commit")" 1
  has "$STUB_LOG" "keypin had state"
  has "$T/out" "keypin starts from .keypin/ on the default branch"
  has "$STUB_LOG" "curl keypin.dev rotation-report auth=oidc-jwt data={\"commit\":\"$commit\"}"
}

test_the_state_branch_wins_over_the_default_branch() {
  commit_keypin_on_main '{"issued":[],"from":"main"}'
  echo '{"issued":[],"from":"state"}' > "$T/state.json"
  seed_state "$T/state.json"
  local before
  before=$(remote_state)
  run_action || fail "the run failed"
  same "$(cat "$T/workspace/.keypin/rotation.json")" '{"issued":[],"from":"state"}'
  has "$T/out" "keypin uses $BRANCH and ignores the default branch's copy"
  same "$(remote_state)" "$before"
}

test_a_symlink_in_the_default_branch_keypin_is_refused() {
  commit_keypin_on_main "" link
  if run_action; then fail "the run passed"; fi
  has "$T/out" ".keypin/rotation.json on the default branch isn't a regular file (mode '120000')"
  lacks "$STUB_LOG" "keypin rotate"
  same "$(remote_state)" ""
}

test_inputs_are_checked() {
  export RUNNER_TEMP="$T/runner" GITHUB_OUTPUT=/dev/null
  mkdir -p "$RUNNER_TEMP"
  if CHECK_SETUP=yes GITHUB_EVENT_NAME=schedule KEYPIN_VERSION=latest STATE_BRANCH="bad..branch" \
    OP_SERVICE_ACCOUNT_TOKEN="" "$ROOT/scripts/check-inputs.sh" > "$T/out" 2>&1; then
    fail "bad inputs passed"
  fi
  has "$T/out" "check-setup must be true or false"
  has "$T/out" "keypin-version must be an exact version"
  has "$T/out" "state-branch must be a branch name"
  has "$T/out" "op-service-account-token is empty"
}

tests=("$@")
if [ ${#tests[@]} = 0 ]; then
  while read -r name; do tests+=("${name#test_}"); done < <(declare -F | awk '{print $3}' | grep '^test_')
fi
for name in "${tests[@]}"; do
  setup
  ("test_$name") > "$T/test-out" 2>&1 || echo "  FAIL: the test stopped early" >> "$T/failed"
  if [ -e "$T/failed" ]; then
    echo "FAIL $name"
    cat "$T/failed" "$T/test-out"
    echo "  --- output"
    sed 's/^/  | /' "$T/out" 2> /dev/null || true
    echo "  --- stub log"
    sed 's/^/  | /' "$STUB_LOG" 2> /dev/null || true
    failures=$((failures + 1))
  else
    echo "ok   $name"
  fi
  rm -rf "$T"
done
echo "${#tests[@]} tests, $failures failed"
[ "$failures" = 0 ]
