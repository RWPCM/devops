# Pre-production smoke tests (backend)

Backend-side checks for the MacBook-hosted pre-production environment
(`https://workoutcoach.ngrok.app` → `localhost:4001`). See
`PREPROD_CONFIGURATION.md` for setup details.

These checks cover everything that doesn't require an EAS build on a physical
device. Device-level checks (install, login UI, workout session, audio, voice
commands, OTA update) are tracked separately and must be run manually.

**Beta gate (HAP-170):** every request to `https://workoutcoach.ngrok.app`
(except step 1, which is a raw TLS check) must include the
`X-Beta-Key` header. Without it, the ngrok edge returns `401` before the
request reaches the backend. The key lives in the Keychain
(see `SECRETS.md`):

```bash
BETA_KEY="$(security find-generic-password -s com.hapteo.workout -a BETA_GATE_KEY -w)"
```

Run the commands from the repo root.

---

## 1. TLS certificate validity

Confirms the tunnel presents a publicly-trusted cert (no manual trust step
needed on tester devices).

```bash
echo | openssl s_client -connect workoutcoach.ngrok.app:443 -servername workoutcoach.ngrok.app 2>/dev/null \
  | openssl x509 -noout -subject -issuer -dates
```

Expected: `issuer=... O=Let's Encrypt ...`, `subject=CN=*.ngrok.app`, and
`notAfter` in the future.

---

## 2. PIN login (mobile API)

Uses a seeded `*@beta.test` account (see `priv/repo/seeds/02_users.exs`).

```bash
curl -sS -X POST https://workoutcoach.ngrok.app/api/mobile/auth/login \
  -H "X-Beta-Key: $BETA_KEY" \
  -H "Content-Type: application/json" \
  -d '{"pin":"1111"}'
```

Expected: `{"success":true,"token":"...","entry_url":"/index.xml",...}`.

---

## 3. Authenticated screen fetch

Use the `token` and `entry_url` from step 2.

```bash
TOKEN="<token from step 2>"
curl -sS -o /dev/null -w "GET /index.xml -> %{http_code}\n" \
  https://workoutcoach.ngrok.app/index.xml \
  -H "X-Beta-Key: $BETA_KEY" \
  -H "Authorization: Bearer $TOKEN"
```

Expected: `200`.

---

## 4. launchd crash recovery

Confirms the backend auto-restarts if it crashes during the testing window.

```bash
PID=$(launchctl list | grep com.hapteo.workoutbackend.preprod | awk '{print $1}')
echo "current PID: $PID"
kill -9 "$PID"
sleep 6
launchctl list | grep workoutbackend   # expect a new PID
curl -sS -o /dev/null -w "localhost after restart: %{http_code}\n" http://localhost:4001/
```

Expected: a different PID than before, and `200` from the health check
(localhost bypasses the ngrok gate, so no `X-Beta-Key` needed here).

---

## 5. Tunnel health after restart

```bash
curl -sS -o /dev/null -w "tunnel: %{http_code}\n" \
  -H "X-Beta-Key: $BETA_KEY" \
  https://workoutcoach.ngrok.app/
```

Expected: `200`.

---

## 6. MCP admin auth (HAP-174, HAP-168)

Confirms the running release got `MCP_ADMIN_TOKEN` from the Keychain, and that it's
the preprod value (`MCP_ADMIN_TOKEN@preprod`). Goes to localhost, so no beta key.
The token is passed through `secrets.sh exec` and never printed.

```bash
B='{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}'
curl -s -o /dev/null -w "no token: %{http_code}\n" -X POST \
  -H "Content-Type: application/json" -d "$B" http://localhost:4001/mcp/admin
SECRETS_SCOPE=preprod devops/scripts/secrets.sh exec /bin/bash -c '
  curl -s -o /dev/null -w "preprod token: %{http_code}\n" -X POST \
    -H "Content-Type: application/json" -H "Accept: application/json" \
    -H "Authorization: Bearer $MCP_ADMIN_TOKEN" -d "$0" http://localhost:4001/mcp/admin' "$B"
```

Expected: `no token: 401`, `preprod token: 200`. A `401` with the token means the
release runs with a different (or no) token: check the plist goes through
`secrets.sh` with `SECRETS_SCOPE=preprod`.

---

## 7. Secrets loaded in the running release (HAP-168)

Asks the running release whether each secret is set. It prints booleans only,
never values. All lines should be `true`.

```bash
workout_backend/_build/preprod/rel/workout_backend/bin/workout_backend rpc '
  for k <- [:openai, :anthropic, :mistral, :assembly_ai, :gradium_stt, :gradium_tts] do
    v = Application.get_env(:workout_backend, k, [])[:api_key]
    IO.puts("#{k}: #{is_binary(v) and v != ""}")
  end
  skb = Application.get_env(:workout_backend, WorkoutBackendWeb.Endpoint)[:secret_key_base]
  IO.puts("secret_key_base: #{is_binary(skb)}")
  IO.puts("MCP_ADMIN_TOKEN: #{System.get_env("MCP_ADMIN_TOKEN", "") != ""}")'
```

A `false` means that secret is missing from the Keychain (check with
`SECRETS_SCOPE=preprod devops/scripts/secrets.sh status`). This checks that the
keys are present, not that they work: proving a key works takes a real, billed
provider call. Note that with `LLM_PROVIDER=ollama`, coach requests use none of
these keys.

---

## All-in-one

```bash
#!/usr/bin/env bash
set -euo pipefail

# Run from the repo root.
DOMAIN="workoutcoach.ngrok.app"
BETA_KEY="$(security find-generic-password -s com.hapteo.workout -a BETA_GATE_KEY -w)"

echo "--- 1. TLS certificate ---"
echo | openssl s_client -connect "$DOMAIN:443" -servername "$DOMAIN" 2>/dev/null \
  | openssl x509 -noout -subject -issuer -dates

echo "--- 2. PIN login ---"
LOGIN_RESPONSE=$(curl -sS -X POST "https://$DOMAIN/api/mobile/auth/login" \
  -H "X-Beta-Key: $BETA_KEY" \
  -H "Content-Type: application/json" \
  -d '{"pin":"1111"}')
echo "$LOGIN_RESPONSE"
TOKEN=$(echo "$LOGIN_RESPONSE" | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')

echo "--- 3. Authenticated screen fetch ---"
curl -sS -o /dev/null -w "GET /index.xml -> %{http_code}\n" \
  "https://$DOMAIN/index.xml" \
  -H "X-Beta-Key: $BETA_KEY" \
  -H "Authorization: Bearer $TOKEN"

echo "--- 4. launchd crash recovery ---"
PID=$(launchctl list | grep com.hapteo.workoutbackend.preprod | awk '{print $1}')
echo "current PID: $PID"
kill -9 "$PID"
sleep 6
launchctl list | grep workoutbackend
curl -sS -o /dev/null -w "localhost after restart: %{http_code}\n" http://localhost:4001/

echo "--- 5. Tunnel health ---"
curl -sS -o /dev/null -w "tunnel: %{http_code}\n" -H "X-Beta-Key: $BETA_KEY" "https://$DOMAIN/"

echo "--- 6. MCP admin auth ---"
B='{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}'
curl -s -o /dev/null -w "no token: %{http_code}\n" -X POST \
  -H "Content-Type: application/json" -d "$B" http://localhost:4001/mcp/admin
SECRETS_SCOPE=preprod devops/scripts/secrets.sh exec /bin/bash -c '
  curl -s -o /dev/null -w "preprod token: %{http_code}\n" -X POST \
    -H "Content-Type: application/json" -H "Accept: application/json" \
    -H "Authorization: Bearer $MCP_ADMIN_TOKEN" -d "$0" http://localhost:4001/mcp/admin' "$B"

echo "--- 7. Secrets loaded in the release ---"
workout_backend/_build/preprod/rel/workout_backend/bin/workout_backend rpc '
  for k <- [:openai, :anthropic, :mistral, :assembly_ai, :gradium_stt, :gradium_tts] do
    v = Application.get_env(:workout_backend, k, [])[:api_key]
    IO.puts("#{k}: #{is_binary(v) and v != ""}")
  end
  skb = Application.get_env(:workout_backend, WorkoutBackendWeb.Endpoint)[:secret_key_base]
  IO.puts("secret_key_base: #{is_binary(skb)}")
  IO.puts("MCP_ADMIN_TOKEN: #{System.get_env("MCP_ADMIN_TOKEN", "") != ""}")'
```

---

## Pending (device-level, manual)

- EAS internal-distribution build install (Android + iOS)
- Login + full workout session via the app UI
- Audio cues / voice commands
- OTA update via `eas update --channel beta` (no reinstall required)

These are tracked in HAP-167 (left open until run manually).
