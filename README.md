# nim-ai-bridge

A small Nim toolkit for driving AI coding agents through their **official** CLIs and APIs, without running a browser for every request. Goals: keep client overhead low, use structured events, honor account limits, and distinguish a real result from a queued or blocked task.

## Status

| Adapter | Transport | Status |
|---|---|---|
| Kiro | Official Kiro CLI v3, JSONL, local sandbox | Verified: real authenticated run, 8 offline checks |
| Antigravity | Official `agy` CLI | Binary checked; remote sessions support interactive CLI, not print mode according to current docs. Authenticated headless local plan run verified; Nim adapter pending. |
| OpenHands | Documented Cloud REST API V1 | Verified: scoped reader and runner keys, real task start/status, 9 offline checks |
| Kilo Gateway | Official API + OAuth device code | Includes personal-grant scope checks, zero-price catalog guard and explicit refresh/revoke. |
| OpenCode | Official CLI | Installed and version command verified; model execution not yet verified. |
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

Verified 6/6 offline parser tests and a live authorized HTTP response with a real finished conversation using Nim's HTTP client. This is a status lookup, not a new model call or proof of the underlying work's correctness. Agent start requires separately scoped Agent Runner permission, a verified free profile, and an explicit prompt file. No paid model API key used.

### Starting a task after authorizing Agent Runner
```sh
export OH_RUNNER_KEY_FILE=/private/runner.key
export OH_LLM_PROFILE=Default # confirm this is a free profile in your account first
build/openhands-nim start synthetic-prompt.txt
build/openhands-nim start-status <start_task_id>
OH_KEY_FILE=/private/readonly.key build/openhands-nim <conversation_id>
```
A start task is not a finished agent task. The adapter returns IDs and state, never treats READY as a successful outcome. POST requests are not automatically retried; reconcile the existing task ID on ambiguity. A read-only key works for conversation GET; start-task queries require the scoped Runner key on the tested account. The actual result should be verified independently (e.g. a specific test report or result record).

**Live proof:** one synthetic prompt, no repository, free DeepSeek Flash default, API POST WORKING → start-task READY → conversation finished, exact response marker independently confirmed. All 9 parser/validation cases passed. One status lookup measured ~3,816 ms elapsed and 8,192 KiB peak child RSS; no browser RAM comparison was available on the same host. Metrics are for client lookup, not AI inference or provider quota.

## Kilo Gateway

```sh
nim c -d:release -d:ssl -o:build/kilo-nim src/kilo_nim.nim
nim c -r -d:ssl tests/test_kilo.nim
build/kilo-nim preflight
build/kilo-nim public-prompt synthetic.txt
```

Uses the [documented gateway](https://kilo.ai/docs/gateway/authentication) with anonymous or separately authorized personal OAuth access. The explicit model must still be listed free with zero checked prices in the live catalog. No automatic paid fallback, tools, retries or confidential prompts. See [operations guide](docs/operations.md) for private storage, official consent, and explicit refresh/revoke. Account usage and live test receipts belong in a private ledger, never here.

## Quota selector and complete offline test suite

The generic deterministic quota selector is under [quota/](quota/README.md), with synthetic test fixtures only. Keep your real ledger private. It recommends a route; it does not authenticate, reserve slots or start jobs. It rejects exhausted and unavailable providers, stale observations, over-capacity claims, and conflicting IDs. Unknown free quota requires coordinator confirmation. One writer at a time until an interprocess lock is implemented.

Run all five offline suites in both debug and release:

```sh
NIM=nim bash tests/run_all.sh
```

Verified against Nim 2.4.4 on Linux x86_64: router 25, Kiro 8, OpenHands 9, Kilo free model 9, Kilo OAuth 9 cases per configuration = **120 passed**. Separately verified live read-only Kilo catalog, OpenHands finished task lookup, Kiro binary doctor, Antigravity official quota command. The complete Floppy/cache/message pipeline is not implemented yet. No live inference is performed by this runner. Provider quotas and private task contents are never published here.

## Continuity

[Operations and manager handoff](docs/operations.md) contains portable setup, quota and approval rules. Private ledgers, credentials and user data stay outside this public repository.

## Optional Floppy deterministic snapshot evidence

The local Linux adapter can consume explicitly public or synthetic `text/plain` snapshots through a pinned Floppy `--read` cache and return exact `floppy.answer.v1` evidence with fresh/replay execution counts. It is separate from FULL_TREE replay, does not dispatch providers, and does not cache model prompts, model responses, credentials or approvals. See [setup and real-reader offline integration tests](docs/snapshot_evidence.md).
