#!/usr/bin/env bash
# Rotates every due key, or with check-setup, only checks that rotation could run. Exits with
# keypin's code, after saying which keys wait for an approval on keypin.dev. When keypin passes but
# an approved revoke failed in claim-revokes.sh, exits 1.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

PROJECT="$KEYPIN_DEV/console/$GITHUB_REPOSITORY"

# Prints "KEY (environment)" for each due key that keypin's messages in the log $1 say can't rotate
# while its old key waits.
blocked_keys() {
  sed -nE "s/^(.*[^A-Za-z0-9_])?([A-Za-z_][A-Za-z0-9_]*) \(([^)]+)\) (is due today|was due [0-9-]+), but keypin won't rotate it while its old key waits for approval.*/\2 (\3)/p" "$1"
}

# Succeeds if revoking the old key of $1 was approved, but failed earlier in this run.
revoke_failed() {
  grep -qxF -- "$1" "$FAILED_REVOKES" 2> /dev/null
}

# An approved revoke that another run attempt holds isn't in the claim, so an approval may already
# exist for a key this run knows nothing about.
say_blocked() {
  local name
  while read -r name; do
    [ -n "$name" ] || continue
    if revoke_failed "$name"; then
      echo "::error::$name is due, but can't rotate until its old key, already approved, is revoked."
      continue
    fi
    echo "::error::$name is due, but can't rotate until its old key is revoked. If nobody has approved that yet, approve it at $PROJECT; a later run then revokes the old key and rotates."
  done <<< "$1"
}

code=0
# Anything but false only checks, so a missing value never rotates. report-setup.sh reads the
# check's messages for what failed.
if [ "$CHECK_SETUP" != false ]; then
  keypin rotate --check 2>&1 | tee "$WORK/check.log" || code=$?
  say_blocked "$(blocked_keys "$WORK/check.log")"
  exit "$code"
fi

keypin rotate --due --yes 2>&1 | tee "$WORK/rotate.log" || code=$?
blocked=$(blocked_keys "$WORK/rotate.log")
say_blocked "$blocked"
if [ "$code" = 0 ] && [ -s "$FAILED_REVOKES" ]; then
  echo "Rotation passed, but this run fails because these approved revokes failed: $(paste -sd , "$FAILED_REVOKES")."
  code=1
fi
waiting=$(jq -r '.issued[] | select(.old.id != null and (.old.revoked | not)) | "\(.key) (\(.environment))"' .keypin/rotation.json 2> /dev/null) ||
  exit "$code"
while read -r name; do
  if [ -z "$name" ] || revoke_failed "$name" || grep -qxF -- "$name" <<< "$blocked"; then continue; fi
  echo "::notice::The old $name still works. If nobody has approved revoking it yet, approvers get an email from keypin.dev, and can approve at $PROJECT; a later run then revokes it."
done <<< "$waiting"
exit "$code"
