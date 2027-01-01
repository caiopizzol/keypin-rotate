#!/usr/bin/env bash
# Revokes the old keys approvers approved on keypin.dev, when .keypin/rotation.json still names
# the same keys. This step never fails, so rotation still runs; rotate.sh fails the run after it
# when an approved revoke failed here. keypin.dev gives an approved revoke to one run attempt for 30
# minutes, so re-running the job sooner doesn't get it again.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

claimed=""
if ! claimed=$(keypin_dev_post revokes/claim) ||
  ! jq -e '.revokes | type == "array"' <<< "$claimed" > /dev/null 2>&1; then
  echo "::warning::Couldn't get approved revokes from keypin.dev, so this run revokes nothing. $(jq -r '.error // empty' <<< "$claimed" 2> /dev/null)"
  exit 0
fi

jq -c '.revokes[]' <<< "$claimed" | while read -r revoke; do
  key=$(jq -r '.key | strings' <<< "$revoke")
  profile=$(jq -r '.environment | strings' <<< "$revoke")
  if ! [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ && "$profile" =~ ^[a-z0-9-]+$ ]]; then
    echo "::warning::Skipped an approved revoke with an unexpected key or profile name."
    continue
  fi
  if ! jq -e --argjson r "$revoke" '$r.newId != null and $r.oldId != null and $r.issuedAt != null and any(.issued[]; .key == $r.key and .environment == $r.environment and .id == $r.newId and .old.id == $r.oldId and .at == $r.issuedAt and (.old.revoked | not))' .keypin/rotation.json > /dev/null 2>&1; then
    echo "::warning::Skipped $key ($profile): $STATE_BRANCH no longer matches what was approved."
    continue
  fi
  keypin rotate --approve-revoke "$key" --profile "$profile" < /dev/null && continue
  echo "::error::Couldn't revoke the old $key ($profile), which was approved. It may still work. keypin's reason is in this step's log. A run at least 30 minutes from now tries again; an earlier one skips it."
  echo "$key ($profile)" >> "$FAILED_REVOKES"
done
exit 0
