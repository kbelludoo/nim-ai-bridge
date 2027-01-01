# nim-ai-bridge

A small Nim toolkit for driving AI coding agents through their **official** CLIs and APIs, without running a browser for every request. Goals: keep client overhead low, use structured events, honor account limits, and distinguish a real result from a queued or blocked task.

## Status

| Adapter | Transport | Status |
|---|---|---|
| Kiro | Official Kiro CLI v3, JSONL, local sandbox | Verified: real authenticated run, 8 offline checks |
| Antigravity | Official `agy` CLI | Binary checked; remote sessions support interactive CLI, not print mode according to current docs. Authentication/adapter testing remains. |
| OpenHands | Documented Cloud REST API V1 | Verified: scoped read-only account key, real status GET, 6 offline checks |
| Grok Bot | Documented authenticated routine webhook | Planned; requires connected Bot and an explicit routine |
| Muse | Approved browser / GitHub task queue | No equivalent official direct consumer endpoint verified. |
| Mistral Vibe | Official CLI and documented output modes | Planned; verify authentication and plan bounds. |

This library does not reverse-engineer private web endpoints, copy browser session cookies, bypass service quotas or approvals, or provide a paid-plan feature for free.

## Kiro adapter

Use Nim 2.4.4 and install the official [Kiro CLI](https://kiro.dev/docs/cli/). Authenticate via the provider's official login flow in a private account directory. Do not commit the account directory, token or logs.

```sh
mkdir -p build
nim c -d:release -o:build/kiro-nim src/kiro_nim.nim
export KIRO_NIM_CLI=/path/to/official/kiro-cli
export KIRO_NIM_HOME=/private/isolated/kiro-account
build/kiro-nim doctor
build/kiro-nim run --workspace:/isolated/checkout --prompt-file:task.txt --timeout:120
python3 tests/test_cli.py
```

The adapter invokes an argument vector without shell evaluation, strips unnecessary environment variables and API keys, requires Kiro's local command sandbox, uses untrusted workspace mode and no automatic tool approvals, and preserves native JSON Lines on stdout. No automatic retries. Timeouts exit 124; subprocess exit status is otherwise preserved. Keep a separate private home and checkout without secrets.

### Verification (Linux x86-64)
- Nim 2.4.4: build passed.
- Offline mock: 8/8 checks for arguments, input length/emptiness, no API-key propagation, exit status, timeout, workspace and rejection of extra trust flags.
- Official Kiro 3.14.0 authenticated through its own device login, verified package digest against the official manifest, sandbox state active (bubblewrap), and successful JSONL `runFinished` with exact response. A separate real architecture question returned a bounded answer. No paid API key.
- Actual remaining model credits and memory/latency improvement are not yet benchmarked.

## Next
Add narrow adapters using documented surfaces and exact cache keys, with separate measurements of RAM, latency, task completion and provider-native usage. **No automatic completion from HTTP 200/exit 0**; require task-specific evidence and terminal status. Keep quota units separate and secrets external. Use only services and repositories you are authorized to access.

MIT license.

## OpenHands read-only adapter

Compile with Nim 2.4.4 and SSL enabled. Use a dedicated account-scoped read-only API key from the [official OpenHands settings](https://docs.openhands.dev/openhands/usage/cloud/cloud-api); store it as a private regular file (0600), never commit it. The client uses only the documented V1 conversation status/search GET, respects the configured HTTPS proxy, validates TLS, prohibits redirects, caps response size and emits only IDs/status fields, not titles, source code or conversation contents.

```sh
nim c -d:release -d:ssl -o:build/openhands-nim src/openhands_nim.nim
nim c -r -d:release -d:ssl tests/test_readonly.nim
OH_KEY_FILE=/private/readonly.key build/openhands-nim
```

Verified 6/6 offline parser tests and a live authorized HTTP response with a real finished conversation using Nim's HTTP client. This is a status lookup, not a new model call or proof of the underlying work's correctness. Agent start requires separately scoped permission and is not implemented in this version. No paid model API key used.
