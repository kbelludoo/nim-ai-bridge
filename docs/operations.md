# Operations and manager handoff

This repository is a provider-neutral engineering toolkit, not a user's account, credential store, or autonomous dispatcher. A new manager can use the same documented workflows after the owner grants fresh authorization. No credentials, personal messages, usage ledger, repository snapshots, private model output, or approval cards should be committed.

## Get started

1. Install Nim 2.4.4 and the relevant official CLI; run `NIM=nim bash tests/run_all.sh` from this repository. The tests use synthetic fixtures and do not start model calls.
2. Configure the tools in a private account-specific environment. Provider login and user consent must be completed by the owner through official authentication. A new manager must not copy a browser session or another manager's tokens.
3. Keep a private task queue and private ledger. Validate it with `router validate <ledger.json>` and ask `router select <ledger.json> <category>`. Unknown balances require confirmation; preserve units, timestamps and sources. Selection is a recommendation, never a dispatch.
4. Keep only one coordinator editing the ledger until interprocess coordination is implemented. Every task identifies provider, repository, base SHA, isolated branch, permitted files, acceptance tests and prohibitions. Claim exactly one assigned task. Report DONE with commit, test results and limitations. A manager independently reproduces findings and merges only authorized, scoped, tested changes.
5. Verify task-specific evidence. HTTP success, sandbox READY, CLI exit code zero, or an assistant claiming success do not establish correctness. Compare expected marker/test outputs, code hashes and terminal status. Do not retry an uncertain POST or a spent authorization code.

## Official connections

- Kilo: [device code instructions](https://kilo.ai/docs/gateway/oauth#device-code-flow-for-clis-and-headless-apps), [public app metadata](oauth/client.json). Personal inference only, with explicit zero-price model verified from the catalog; any missing price, unknown route or nonzero price blocks use. Free models may retain/train on prompts; send only public/synthetic content. Rate-limit errors stop, no paid fallback.
- OpenHands Cloud: separate read-only and Agent Runner scopes using the [official REST API](https://docs.openhands.dev/openhands/usage/cloud/cloud-api); a verified free LLM profile for a task you explicitly authorize.
- Kiro: [official CLI](https://kiro.dev/docs/cli/) with isolated private home, sandbox and untrusted workspace. Verify native quota and permissions; no automated tools granted.
- Antigravity: [official CLI headless mode](https://antigravity.google/docs/cli/headless/). Local plan mode and remote interactive agent are separate; do not assume remote headless is supported.
- Muse and Grok Bot: only supported account/browser/official webhook flows, task queue and visible approvals. No private endpoints or cookie reuse.
- OpenCode: optional [official CLI](https://opencode.ai/docs/cli/). Verify a permitted free model separately; a working CLI does not identify its inference allowance.

## Kilo OAuth device lifecycle
```sh
mkdir -p build
nim c -d:release -d:ssl -o:build/kilo-device src/kilo_device.nim
nim c -d:release -d:ssl -o:build/kilo-nim src/kilo_nim.nim
umask 077
# Choose a fresh private directory OUTSIDE the repository:
mkdir -m 700 /path/to/private-grant
build/kilo-device authorize /path/to/private-grant
# Owner types the displayed user code at the official verification page,
# selects a PERSONAL account and grants inference. Do not share device or refresh tokens.
export KILO_GRANT_FILE=/path/to/private-grant/grant.json
build/kilo-nim preflight
build/kilo-nim public-prompt synthetic.txt
# Explicit refresh uses a lock and an in-flight marker. Never automatically
# retry an ambiguous result or manually restore an old refresh token.
build/kilo-device refresh /path/to/private-grant
# Disconnect only on owner request:
build/kilo-device revoke /path/to/private-grant
```
The CLI uses an exclusive file creation and private permissions, rotates before reusing an access token, and retires the old grant before requesting a refresh. If an operation fails or leaves a marker, stop and reauthorize with the owner; never replay the retired refresh. The access token is short-lived; the provider limits the refresh family's lifetime. The owner can withdraw the app grant at [Kilo consent management](https://uts.kiloapps.io/signin/apps). The generic static OAuth metadata does not confer access.

## Estimate cost and quota separately

Maintain a native per-provider ledger. Measure prompt/completion tokens when the provider returns them, credits, sandboxes, and timing separately. Bytes avoided or cache hits are not proof of billed token saving. Never use anonymous/free modes to work around a signed-in account limit, open additional accounts to amplify the quota, or send private data to free endpoints that may train on it. Stop when a rate limit is exhausted. No automatic paid fallback or purchases.

## Evidence and continuity

Record source hashes, commit SHAs, artifact hashes, acceptance tests, version, date, exact scope, and known limitations in the queue. On manager change, stop duplicate schedules, arrange fresh account connections and permissions, revoke old access through official controls as appropriate, and revalidate the current ledger. Do not transfer secret files or browser state. Keep live usage data and private task outputs out of the public repository.
