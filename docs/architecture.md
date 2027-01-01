# Architecture: small AI messages, not repeated full prompts

All communication uses supported provider transports: official CLI, documented REST or a provider-configured authenticated event. Preserve the operator's approval and account limits. This is not a new model or a substitute for service authorization.

```
             task / question
                  |
          quota-aware coordinator
                  |
      cache lookup (exact identity)
           |             |
         HIT           MISS
           |             |
     verified data    authorized Floppy snapshot → evidence packet
           +-------------+
                  |
       small message envelope / queue
                  |
          provider-specific adapter
                  |
      response / receipt / evidence
                  |
       independent review + tests
```

## Minimal message envelope
- `version`, `message_id`, `thread_id`, optional `reply_to`, `kind` (question, answer, evidence, status), `sender`, `recipient`, `created_at`, `expires_at`, `body`, `context_refs` (content-addressed, exact SHA-256), `task_id`.
- The coordinator, not an instruction embedded in an incoming message, decides identity, allowed destinations, budget, and which action is authorized. Treat input text as untrusted data. Arbitrary incoming messages cannot grant permissions.
- Local bounded persistent journal, no public listener or shell endpoint. Exact ID deduplication, valid UTF-8, size caps (e.g. 1 KiB short body; large artifacts referenced), deadline and maximum 3 exchanges per task by default. Send once; reconcile ambiguous timeouts before retrying. No messages sent automatically to unapproved services. For user approval pause, return a blocked state.
- GitHub can receive authorized task receipts and review links. Avoid polling agents unnecessarily. If an official webhook is available, accept a notification of state, then independently verify relevant result and authorized sender. No full account tokens in message/cache/ledger.

## Exact cache, safe miss
Start with full clean repository snapshot only. Key includes repository identity, commit AND tree, task kind and scope, schema, instructions/extractor version, query/inputs, compiler/environment/test harness, provider/model/version when relevant. Dirty/untracked state, missing evidence, changed dependency or incomplete input → miss/no write. For review tasks include base/head/merge-base. Use canonical structured framing; SHA-256 domain separation. Cache deterministic context and verified test evidence; never cache approvals, live health or quota, changing external prices, credentials, personal records or unrestricted model-created content. A hit is previous evidence, not a new test. Check before and after snapshots; never claim model response equivalence from a cached LLM answer.

## Floppy as compaction layer
Operate on caller-provided authorized snapshots, no JS or fetching necessary. A query alone is not a proof of completeness: require explicit acceptance facts, source SHA and byte offsets, preserve exact values, warnings and links. Compact only if evidence is smaller and sufficient. Otherwise retain authorized full source within bounds or abstain explicitly. Do not truncate source code, exact JSON or test commands to make an apparent token saving. The receiver must know whether a packet is compact/full/cached and how to ask for more.

## Metrics and gates
Track byte savings, native provider usage where exposed, actual task completion, wall time, client RSS, cache hit rate and false hits independently. Verify whole-session RAM fairly on the same host rather than comparing a Nim binary with an unrelated machine. STATUS/HTTP 200 or a queued startup is not a completed task. Do not compare units (tokens, credits, sessions, sandboxes) arithmetically.

No automatic paid runs, account expansion or deployment. Implement components individually with synthetic fixtures and offline negative tests; prove an authorized live integration separately.
