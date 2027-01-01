#!/usr/bin/env bash
# Installs the keypin version action.yml defaults to, and runs rotate.sh with it on a project that
# uses the newest issuer, destination and rotation.json version the action supports. The 1Password
# token is malformed, so a keypin that reads all three stops at the sign-in, with no network call.
# Needs npm; the keypin it installs replaces any global one.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SIGN_IN="OP_SERVICE_ACCOUNT_TOKEN isn't a 1Password service account token"

KEYPIN_VERSION=$(sed -nE '/^  keypin-version:/,/default:/s/.*default: "(.*)"/\1/p' "$ROOT/action.yml")
grep -qE "^\| \`keypin-version\` +\| \`$KEYPIN_VERSION\` " "$ROOT/README.md" || {
  echo "README.md doesn't give $KEYPIN_VERSION as keypin-version's default"
  exit 1
}
export KEYPIN_VERSION
"$ROOT/scripts/install-keypin.sh"

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export HOME="$T/home" RUNNER_TEMP="$T/runner" GITHUB_REPOSITORY=acme/web KEYPIN_1PASSWORD=service-account OP_SERVICE_ACCOUNT_TOKEN=malformed
mkdir -p "$HOME" "$RUNNER_TEMP/keypin-rotate" "$T/project/.keypin"
cd "$T/project"
cat > secretspec.toml << 'EOF_TOML'
[project]
name = "web"
revision = "1.0"

[providers]
acme = "onepassword://Acme"

[defaults]
providers = ["acme"]

[profiles.production]
R2_SECRET_ACCESS_KEY = { description = "R2 secret access key" }
R2_ACCESS_KEY_ID = { description = "R2 access key ID" }
STRIPE_KEY = { description = "Stripe" }

[tool.keypin.production.R2_SECRET_ACCESS_KEY]
rotate_every = "90d"
publish = [{ to = "github-actions", repo = "acme/web" }]
issuer = { kind = "cloudflare-r2", account_id = "0123456789abcdef0123456789abcdef", admin = "op://Acme/cloudflare/credential", key_id = "R2_ACCESS_KEY_ID" }

[tool.keypin.production.R2_ACCESS_KEY_ID]
publish = [{ to = "github-actions", repo = "acme/web" }]

[tool.keypin.production.STRIPE_KEY]
publish = [{ to = "google-secret-manager", project = "acme-prod", secret = "stripe-key" }]
EOF_TOML

# rotation.json as keypin rotate writes it, or with version 2, as keypin verify does.
rotation() {
  jq -n --argjson version "$1" '("0" * 64) as $hash | {version: $version, published: [], issued: [
    {key: "R2_SECRET_ACCESS_KEY", environment: "production", issuer: "cloudflare-r2", id: "new", generation: $hash,
      at: "2026-11-01T09:17:00.000Z", old: {id: "old", generation: $hash, revoked: false}, proof: {new: $hash, old: $hash}}
    + if $version == 2 then {adopted: {check: "web", at: "2026-11-02T09:17:00.000Z", proof: $hash}} else {} end]}'
}

failures=0
for version in 1 2; do
  rotation "$version" > .keypin/rotation.json
  for check in true false; do
    name="rotation.json version $version, check-setup $check"
    if CHECK_SETUP=$check "$ROOT/scripts/rotate.sh" > "$T/out" 2>&1 < /dev/null ||
      ! grep -qF "$SIGN_IN" "$T/out"; then
      echo "FAIL $name: keypin $KEYPIN_VERSION didn't get as far as the 1Password sign-in"
      sed 's/^/  | /' "$T/out"
      failures=$((failures + 1))
    else
      echo "ok   $name"
    fi
  done
done
[ "$failures" = 0 ]
