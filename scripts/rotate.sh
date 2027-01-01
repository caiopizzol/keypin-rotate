#!/usr/bin/env bash
# Rotates every due key, or with check-setup, only checks that rotation could run. Exits with
# keypin's code, after saying which keys wait for an approval on keypin.dev.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

PROJECT="$KEYPIN_DEV/console/$GITHUB_REPOSITORY"

# Prints "KEY (environment)" for each due key that keypin's messages in the log $1 say can't rotate
# while its old key waits.
blocked_keys() {
  sed -nE "s/^(.*[^A-Za-z0-9_])?([A-Za-z_][A-Za-z0-9_]*) \(([^)]+)\) (is due today|was due [0-9-]+), but keypin won't rotate it while its old key waits for approval.*/\2 (\3)/p" "$1"
}

say_blocked() {
  local name
  while read -r name; do
    [ -n "$name" ] || continue
    echo "::error::$name is due, but can't rotate until someone approves revoking its old key. Approve it at $PROJECT; the next run then revokes the old key and rotates."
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
waiting=$(jq -r '.issued[] | select(.old.id != null and (.old.revoked | not)) | "\(.key) (\(.environment))"' .keypin/rotation.json 2> /dev/null) ||
  exit "$code"
while read -r name; do
  if [ -z "$name" ] || grep -qxF -- "$name" <<< "$blocked"; then continue; fi
  echo "::notice::The old $name still works. Approvers get an email from keypin.dev, and can approve at $PROJECT; the next run then revokes it."
done <<< "$waiting"
exit "$code"
