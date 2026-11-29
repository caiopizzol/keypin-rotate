#!/usr/bin/env bash
# Tells keypin.dev how the setup check went: passed, or failed with one reason and at most a vault
# or issuer name read from keypin's messages. It never sends the messages themselves. A failure
# here is a warning: the job's result is the check's.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

LOG="$WORK/check.log"
# keypin's messages when the 1Password service account token is missing or rejected.
SIGN_IN="sign-in failed: |OP_SERVICE_ACCOUNT_TOKEN isn't a 1Password service account token|OP_SERVICE_ACCOUNT_TOKEN, which is unset or empty"

# Prints the first capture of the first line of the check's messages that matches the ERE $1,
# matched from the start of a word.
first() {
  sed -nE "s|^(.*[^A-Za-z])?$1.*|\\2|p" "$LOG" 2> /dev/null | head -n 1
}

# Sets reason and detail, most basic problem first: a vault that can't sign in fails every read
# after it, and a vault it can't see fails the issuer's admin key too.
classify() {
  local pattern name
  if [ "$VAULT_CREDENTIAL_SET" != true ] || grep -qE "$SIGN_IN" "$LOG" 2> /dev/null; then
    reason=vault-sign-in
    return
  fi
  for pattern in "the vault \"([^\"]*)\" isn't visible to this service account" \
    "can't open the built-in vault \"([^\"]*)\"" "op://([^/]+)/.*: no such item"; do
    name=$(first "$pattern")
    if [ -n "$name" ]; then
      reason=vault-access detail=$name
      return
    fi
  done
  name=$(first "([A-Za-z]+) doesn't accept the admin ")
  if [ -n "$name" ] || grep -qF "couldn't check the issuer's admin key" "$LOG" 2> /dev/null; then
    reason=issuer-access detail=$name
    return
  fi
  reason=other
}

outcome=passed reason="" detail=""
if [ "$CHECK_OUTCOME" != success ]; then
  outcome=failed
  classify
fi
body=$(jq -nc --arg vault "$VAULT" --arg outcome "$outcome" --arg reason "$reason" --arg detail "$detail" \
  '{runner: "github-actions", vault: $vault, outcome: $outcome,
    reason: (($reason | select(. != "")) // null), detail: (($detail[0:100] | select(. != "")) // null)}')
if ! response=$(keypin_dev_post setup-check -H "content-type: application/json" -d "$body") ||
  ! jq -e '.recorded == true' <<< "$response" > /dev/null 2>&1; then
  echo "::warning::keypin.dev didn't record the setup check's result. $(jq -r '.error // empty' <<< "${response:-}" 2> /dev/null)"
  exit 0
fi
echo "Told keypin.dev the setup check $outcome${reason:+: $reason}."
