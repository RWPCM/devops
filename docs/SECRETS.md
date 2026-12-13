# Secrets (HAP-168)

**Rule:** secrets live in the macOS login Keychain. They are never in git, never in
plain-text env files, never in a launchd plist, and never baked into a release.

| Where | Holds |
| --- | --- |
| Keychain, service `com.hapteo.workout` | Every value listed by `devops/scripts/secrets.sh names` |
| `.env.local` / `.env.preprod` (repo root, gitignored, mode `600`) | Non-secret settings only: `PORT`, `PHX_HOST`, `NGROK_URL`, `LLM_PROVIDER`, `STT_PROVIDER`, voice ids, … (see `.env.example`) |
| launchd plist | Non-secret settings only: `PORT`, voice ids, `SECRETS_SCOPE` |
| EAS **preview** environment (sensitive visibility) | `EXPO_PUBLIC_BETA_GATE_KEY` |

## Managed secrets

`SECRET_KEY_BASE`, `OPENAI_API_KEY`, `ANTHROPIC_API_KEY`, `MISTRAL_API_KEY`,
`ASSEMBLYAI_API_KEY_COACH`, `GRADIUM_API_KEY`, `JEV_API_KEY`, `MCP_ADMIN_TOKEN`,
`BETA_GATE_KEY`. To manage a new one, add it to `SECRET_NAMES` in
`devops/scripts/secrets.sh`.

Each is stored once under its own name and shared by dev and preprod. A value that must
differ per environment is stored as `NAME@preprod`, which takes precedence whenever
`SECRETS_SCOPE=preprod` is set. Today only `MCP_ADMIN_TOKEN` differs.

## Commands

```bash
devops/scripts/secrets.sh status                     # what is stored (names only)
devops/scripts/secrets.sh set OPENAI_API_KEY          # add/rotate: prompts, input hidden
SECRETS_SCOPE=preprod devops/scripts/secrets.sh set MCP_ADMIN_TOKEN   # preprod-only value
devops/scripts/secrets.sh import .env.local           # one-off migration from a file
```

To delete an item: `security delete-generic-password -s com.hapteo.workout -a NAME`.
Keychain Access.app also shows the items (search for `com.hapteo.workout`).

## Running things that need secrets

The backend reads secrets from environment variables. `secrets.sh exec` exports them
from the Keychain and then execs the command, so they exist only in that process's
environment:

```bash
cd workout_backend
../devops/scripts/secrets.sh exec iex -S mix phx.server     # dev server
```

Dev config (`config/dev.exs`) reads keys when the server starts, so a rotated key takes
effect on restart. Tests don't need any secret.

### Preprod

- **Build:** `config/preprod.exs` holds no secret. All keys plus `SECRET_KEY_BASE` are
  read at boot in `config/runtime.exs` (the `[:prod, :preprod]` block). Before, they
  were read at `mix release` time and ended up in clear in
  `_build/preprod/rel/workout_backend/releases/*/sys.config`. Mix tasks that load app
  config (`assets.deploy`, `ecto.*`) still evaluate `runtime.exs`, so run them through
  `secrets.sh exec` (as `deploy_preprod.sh` does). The values stay in that process.
- **launchd agent:** starts the release through `secrets.sh` with `SECRETS_SCOPE=preprod`
  (see the next section). Rotating a key = `secrets.sh set NAME` + reloading the agent.
  No rebuild is needed.
- `deploy_preprod.sh` refuses to run if a managed secret is still in `.env.local` /
  `.env.preprod` or in the plist, if those files aren't mode `600`, if the plist doesn't
  go through `secrets.sh`, or if `SECRET_KEY_BASE` / `MCP_ADMIN_TOKEN` is missing.

### launchd agent

`~/Library/LaunchAgents/com.hapteo.workoutbackend.preprod.plist` must contain:

```xml
<key>ProgramArguments</key>
<array>
  <string>/bin/bash</string>
  <string>/Users/regismartin/dev/hyperview/hyperview/devops/scripts/secrets.sh</string>
  <string>exec</string>
  <string>/Users/regismartin/dev/hyperview/hyperview/workout_backend/_build/preprod/rel/workout_backend/bin/workout_backend</string>
  <string>start</string>
</array>
```

Its `EnvironmentVariables` include `SECRETS_SCOPE=preprod` and none of the managed
secrets. The agent runs in your login session, where the login Keychain is unlocked.
If the Keychain is locked, `SECRET_KEY_BASE` is missing and the release refuses to boot
(see `log/preprod.err.log`).

## What is *not* a secret

- **`EXPO_PUBLIC_BETA_GATE_KEY`.** Every `EXPO_PUBLIC_*` value is compiled into the app
  bundle, so anyone holding a beta build can extract it. It's an access gate that keeps
  random traffic off the tunnel, not a credential. Keep it out of git (EAS environment
  with sensitive visibility, or the ignored `workout_frontend/.env.local`), and change it
  if a build leaks. History note: an earlier value was committed in `workout_frontend`
  (`2812b05`, removed in `fc7e220`). That value is burned and must not be reused.
- **The mobile app holds no provider key.** Speech-to-text uses short-lived tokens issued
  by the backend. Keep it that way: never add a provider key under `EXPO_PUBLIC_*`.
- **Dev/test `secret_key_base` and the local `postgres` password** in
  `config/dev.exs` / `config/test.exs`. These are throwaway values for local-only
  databases and sessions.
