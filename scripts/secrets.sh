#!/bin/bash
# Secrets live in the macOS login Keychain, never in plain-text files (HAP-168).
#
# One generic-password item per variable: service "$SERVICE", account = the
# variable name. Items are created with an ACL that lets /usr/bin/security read
# them without a prompt, so the launchd agent can start unattended once you are
# logged in (the login Keychain is unlocked).
#
# Usage:
#   secrets.sh set NAME            Prompt for a value (typed, never echoed) and store it
#   secrets.sh import FILE         Copy known secrets out of an env file (the file is
#                                  parsed, never executed); then delete them from it
#   secrets.sh status              Show which secrets are stored (names only)
#   secrets.sh require NAME...     Exit 1 if any NAME is not stored
#   secrets.sh names               Print the managed variable names
#   secrets.sh exec CMD [ARGS...]  Export every stored secret, then exec CMD
#
# SECRETS_SCOPE=preprod makes every command use preprod-specific values
# ("NAME@preprod") when stored, falling back to the shared "NAME".
#
# Examples:
#   ../devops/scripts/secrets.sh exec iex -S mix phx.server     # dev, from workout_backend/
#   SECRETS_SCOPE=preprod devops/scripts/secrets.sh set MCP_ADMIN_TOKEN
#   SECRETS_SCOPE=preprod devops/scripts/secrets.sh exec python3 devops/scripts/render_ngrok_policy.py
#
# Values are read back with `security find-generic-password -w`, which prints
# hex instead of text for values containing non-printable characters: keep
# secrets to printable single-line strings (API keys, tokens, phx.gen.secret).
#
# Written for /bin/bash 3.2 (the one launchd gets), so no bash 4 features.

set -euo pipefail

SERVICE="${HAPTEO_KEYCHAIN_SERVICE:-com.hapteo.workout}"

SECRET_NAMES=(
  SECRET_KEY_BASE
  OPENAI_API_KEY
  ANTHROPIC_API_KEY
  MISTRAL_API_KEY
  ASSEMBLYAI_API_KEY_COACH
  GRADIUM_API_KEY
  JEV_API_KEY
  MCP_ADMIN_TOKEN
  BETA_GATE_KEY
)

die() {
  echo "secrets.sh: $*" >&2
  exit 1
}

is_managed() {
  local name
  for name in "${SECRET_NAMES[@]}"; do
    [[ "$name" == "$1" ]] && return 0
  done
  return 1
}

# With SECRETS_SCOPE set (e.g. preprod), writes go to account "NAME@scope"
# and reads try "NAME@scope" first, then the shared "NAME". This lets one
# environment override a value (e.g. a preprod-only MCP_ADMIN_TOKEN) while
# sharing the rest.
write_account() {
  if [[ -n "${SECRETS_SCOPE:-}" ]]; then echo "$1@$SECRETS_SCOPE"; else echo "$1"; fi
}

# Print the account that holds NAME (scoped first), or fail.
find_account() {
  if [[ -n "${SECRETS_SCOPE:-}" ]] &&
    security find-generic-password -s "$SERVICE" -a "$1@$SECRETS_SCOPE" >/dev/null 2>&1; then
    echo "$1@$SECRETS_SCOPE"
  elif security find-generic-password -s "$SERVICE" -a "$1" >/dev/null 2>&1; then
    echo "$1"
  else
    return 1
  fi
}

has_secret() {
  find_account "$1" >/dev/null
}

read_secret() {
  local account
  account="$(find_account "$1")" || return 1
  security find-generic-password -s "$SERVICE" -a "$account" -w 2>/dev/null
}

# Note: `security` takes the value as an argument, so it is visible in the
# process table for the instant the command runs. `set` avoids that by letting
# `security` prompt on the terminal itself; `import` accepts it (one-off,
# single-user machine).
store_secret() {
  local account
  account="$(write_account "$1")"
  security add-generic-password -U -s "$SERVICE" -a "$account" -l "$SERVICE $account" \
    -T /usr/bin/security -w "$2" >/dev/null
}

cmd_set() {
  [[ $# -eq 1 ]] || die "usage: secrets.sh set NAME"
  is_managed "$1" || die "$1 is not a managed secret (see: secrets.sh names)"
  local account
  account="$(write_account "$1")"
  echo "Enter the value for $account twice (input is hidden)."
  security add-generic-password -U -s "$SERVICE" -a "$account" -l "$SERVICE $account" \
    -T /usr/bin/security -w
  echo "Stored $account."
}

# Return the last `NAME=value` / `export NAME=value` assignment in FILE,
# with one level of surrounding single or double quotes removed. The file is
# read as text, never sourced.
value_in_file() {
  local file="$1" name="$2" line value="" found=1
  local pattern="^[[:space:]]*(export[[:space:]]+)?${name}=(.*)$"
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ $pattern ]]; then
      value="${BASH_REMATCH[2]}"
      found=0
    fi
  done <"$file"
  [[ $found -eq 0 ]] || return 1
  if [[ "$value" =~ ^\"(.*)\"[[:space:]]*$ || "$value" =~ ^\'(.*)\'[[:space:]]*$ ]]; then
    value="${BASH_REMATCH[1]}"
  fi
  printf '%s' "$value"
}

cmd_import() {
  [[ $# -eq 1 ]] || die "usage: secrets.sh import FILE"
  [[ -f "$1" ]] || die "$1: no such file"
  local name value imported=0
  for name in "${SECRET_NAMES[@]}"; do
    value="$(value_in_file "$1" "$name")" || continue
    if [[ -z "$value" ]]; then
      echo "skipped $name (empty)"
      continue
    fi
    store_secret "$name" "$value"
    echo "imported $(write_account "$name")"
    imported=$((imported + 1))
  done
  echo "$imported secret(s) imported from $1. Now delete those lines from it."
}

cmd_status() {
  local name account
  for name in "${SECRET_NAMES[@]}"; do
    if account="$(find_account "$name")"; then
      printf '  stored   %s\n' "$account"
    else
      printf '  missing  %s\n' "$name"
    fi
  done
}

cmd_require() {
  local name missing=()
  for name in "$@"; do
    has_secret "$name" || missing+=("$name")
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    die "missing from Keychain: ${missing[*]} (store with: secrets.sh set NAME)"
  fi
}

cmd_exec() {
  [[ $# -ge 1 ]] || die "usage: secrets.sh exec CMD [ARGS...]"
  local name value missing=()
  for name in "${SECRET_NAMES[@]}"; do
    if value="$(read_secret "$name")"; then
      export "$name=$value"
    else
      missing+=("$name")
    fi
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    echo "secrets.sh: not in Keychain (left unset): ${missing[*]}" >&2
  fi
  exec "$@"
}

command -v security >/dev/null 2>&1 || die "macOS 'security' tool not found"

sub="${1:-}"
[[ $# -gt 0 ]] && shift
case "$sub" in
  set) cmd_set "$@" ;;
  import) cmd_import "$@" ;;
  status) cmd_status ;;
  require) cmd_require "$@" ;;
  names) printf '%s\n' "${SECRET_NAMES[@]}" ;;
  exec) cmd_exec "$@" ;;
  *) sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; [[ -z "$sub" ]] || exit 1 ;;
esac
