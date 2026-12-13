#!/usr/bin/env bash
# Rebuilds and restarts the preprod workout_backend release.
#
# Automates the manual steps in devops/docs/PREPROD_CONFIGURATION.md
# section 5 ("Release + launchd agents"): source the non-secret config,
# build assets, build the release, then reload the launchd agent so it
# picks up the new release binary.
#
# Secrets (HAP-168, devops/docs/SECRETS.md) are never baked into the
# release: they are read at boot by config/runtime.exs, and the launchd agent
# starts the release through devops/scripts/secrets.sh, which exports them
# from the macOS Keychain. Before building, this script refuses to continue if a
# secret is still in .env.local / .env.preprod or the plist, if those env
# files are readable by other users, or if a required secret is missing
# from the Keychain.
#
# Usage: devops/scripts/deploy_preprod.sh

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SECRETS="$ROOT_DIR/devops/scripts/secrets.sh"
PLIST="$HOME/Library/LaunchAgents/com.hapteo.workoutbackend.preprod.plist"
ENV_FILES=("$ROOT_DIR/.env.local" "$ROOT_DIR/.env.preprod")

for f in "${ENV_FILES[@]}"; do
  if [[ ! -f "$f" ]]; then
    echo "error: $f not found" >&2
    exit 1
  fi
  if [[ "$(stat -f %Lp "$f")" != "600" ]]; then
    echo "error: $f must be readable by you only. Run: chmod 600 \"$f\"" >&2
    exit 1
  fi
done

secret_pattern="^[[:space:]]*(export[[:space:]]+)?($(bash "$SECRETS" names | paste -sd '|' -))="
leaks="$(grep -EHo "$secret_pattern" "${ENV_FILES[@]}" | sed -E 's/=$//; s/(export[[:space:]]+)//' || true)"
if [[ -n "$leaks" ]]; then
  echo "error: secrets must live in the Keychain, not in env files:" >&2
  echo "$leaks" | sed 's/^/  /' >&2
  echo "Move them with: $SECRETS import <file>, then delete those lines." >&2
  exit 1
fi

if ! grep -q "devops/scripts/secrets.sh" "$PLIST"; then
  echo "error: $PLIST does not start the release through secrets.sh." >&2
  echo "See devops/docs/SECRETS.md, \"launchd agent\"." >&2
  exit 1
fi
for name in $(bash "$SECRETS" names); do
  if /usr/libexec/PlistBuddy -c "Print :EnvironmentVariables:$name" "$PLIST" >/dev/null 2>&1; then
    echo "error: $PLIST still holds $name in EnvironmentVariables; remove it (it comes from the Keychain)." >&2
    exit 1
  fi
done

SECRETS_SCOPE=preprod bash "$SECRETS" require SECRET_KEY_BASE MCP_ADMIN_TOKEN

# shellcheck source=/dev/null
source "$ROOT_DIR/.env.local"
# shellcheck source=/dev/null
source "$ROOT_DIR/.env.preprod"

cd "$ROOT_DIR/workout_backend"

# The asset/ecto mix tasks run `app.config`, which evaluates runtime.exs and
# so needs SECRET_KEY_BASE in the environment. The values stay in these
# processes: `mix release` copies runtime.exs, it doesn't evaluate it into
# sys.config.
echo "==> Building preprod assets..."
MIX_ENV=preprod SECRETS_SCOPE=preprod bash "$SECRETS" exec mix assets.deploy

echo "==> Building preprod release..."
MIX_ENV=preprod SECRETS_SCOPE=preprod bash "$SECRETS" exec mix release --overwrite

echo "==> Reloading launchd agent..."
launchctl unload "$PLIST" 2>/dev/null || true
launchctl load "$PLIST"

echo "==> Waiting for boot..."
sleep 3
echo "==> Last 20 log lines:"
tail -n 20 log/preprod.log log/preprod.err.log 2>/dev/null || true

echo "==> Done. Verify with: devops/docs/PREPROD_SMOKE_TESTS.md"
