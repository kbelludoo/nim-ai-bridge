import std/[json, options, os, strutils, unittest]
import ../router

proc provider(id, status: string, remaining: JsonNode,
              active = 0, maxActive = 1,
              unit = "credits"): JsonNode =
  %*{
    "id": id,
    "status": status,
    "priority": "bulk",
    "metric": {
      "unit": unit,
      "limit": nil,
      "used": nil,
      "remaining": remaining,
      "period": nil,
      "resets_at": nil,
      "source": "artificial_fixture",
      "observed_at": "2027-01-01T00:00:00Z"
    },
    "jobs": {"done": 0, "active": active, "pending": 0},
    "max_active": maxActive
  }

proc ledgerWith(providers: varargs[JsonNode]): Ledger =
  var arr = newJArray()
  for p in providers:
    arr.add(p)
  parseLedger($(%*{
    "schema_version": 1,
    "updated_at": "2027-01-01T00:00:00Z",
    "policy": "artificial fixture",
    "providers": arr
  }))

proc standardLedger(): Ledger =
  ledgerWith(
    provider("muse", "ready", newJNull(), unit = "tokens"),
    provider("antigravity", "ready", %10, unit = "provider_quota"),
    provider("openhands", "ready", %20, unit = "sandboxes"),
    provider("kiro", "ready", %12.5),
    provider("grok", "pending_connection", newJNull(),
             unit = "provider_usage"),
    provider("mistral", "pending_verification", newJNull(),
             unit = "sessions"),
    provider("dot", "reviewer", newJNull(), unit = "provider_usage")
  )

suite "deterministic selection":
  test "Muse is default for bulk and unknown is not zero or infinite":
    let decision = selectProvider(standardLedger(), catBulk)
    check decision["decision"].getStr == "candidate"
    check decision["candidate"].getStr == "muse"
    check decision["requires_confirmation"].getBool
    check decision["requires_review"].getBool
    check decision["limits"]["remaining"].kind == JNull
    check decision["limits"]["remaining_known"].getBool == false

  test "preferred unavailable falls back deterministically":
    let ledger = ledgerWith(
      provider("muse", "blocked", %100, unit = "tokens"),
      provider("antigravity", "ready", %2, unit = "provider_quota"),
      provider("kiro", "ready", %50)
    )
    let decision = selectProvider(ledger, catBulk)
    check decision["candidate"].getStr == "antigravity"
    check decision["fallback"][0]["id"].getStr == "kiro"
    check decision["rejected"][0]["id"].getStr == "muse"

  test "known zero balance is ineligible":
    let ledger = ledgerWith(
      provider("muse", "ready", %0, unit = "tokens"),
      provider("antigravity", "ready", %1, unit = "provider_quota")
    )
    check selectProvider(ledger, catImplement)["candidate"].getStr ==
      "antigravity"

  test "derived zero from limit minus used is ineligible":
    var muse = provider("muse", "ready", newJNull(), unit = "tokens")
    muse["metric"]["limit"] = %10
    muse["metric"]["used"] = %10
    let ledger = ledgerWith(
      muse,
      provider("antigravity", "ready", %1, unit = "provider_quota"))
    check selectProvider(ledger, catResearch)["candidate"].getStr ==
      "antigravity"

  test "pending and blocked access are prohibited":
    let ledger = ledgerWith(
      provider("antigravity", "pending_connection", %10,
               unit = "provider_quota"),
      provider("grok", "blocked", %10, unit = "provider_usage"),
      provider("muse", "ready", %10, unit = "tokens")
    )
    let decision = selectProvider(ledger, catComplexReview)
    check decision["candidate"].getStr == "muse"
    check ($decision["rejected"]).contains("pending_access")
    check ($decision["rejected"]).contains("blocked")

  test "full active slot is ineligible":
    let ledger = ledgerWith(
      provider("openhands", "ready", %20, active = 1, maxActive = 1,
               unit = "sandboxes"),
      provider("muse", "ready", %10, unit = "tokens")
    )
    check selectProvider(ledger, catIsolatedTests)["candidate"].getStr ==
      "muse"

  test "no eligible provider returns explicit wait":
    let ledger = ledgerWith(
      provider("muse", "ready", %0, unit = "tokens"),
      provider("grok", "pending_connection", newJNull(),
               unit = "provider_usage"),
      provider("dot", "reviewer", newJNull(), unit = "provider_usage")
    )
    let decision = selectProvider(ledger, catBulk)
    check decision["decision"].getStr == "wait"
    check decision["candidate"].kind == JNull
    check decision["requires_review"].getBool
    check decision["fallback"].len == 0

  test "category specialists and Dot reviewer-only rule":
    let ledger = standardLedger()
    check selectProvider(ledger, catDiagnostic)["candidate"].getStr ==
      "kiro"
    check selectProvider(ledger, catComplexReview)["candidate"].getStr ==
      "antigravity"
    check selectProvider(ledger, catIsolatedTests)["candidate"].getStr ==
      "openhands"
    check selectProvider(ledger, catVerification)["candidate"].getStr ==
      "dot"
    check selectProvider(ledger, catBulk)["candidate"].getStr != "dot"

  test "fractional credits remain fractional":
    let decision = selectProvider(standardLedger(), catDiagnostic)
    check decision["limits"]["remaining"].getFloat == 12.5
    check decision["requires_confirmation"].getBool == false

suite "ledger validation":
  test "malformed JSON and trailing garbage fail":
    expect LedgerError:
      discard parseLedger("{")
    expect LedgerError:
      discard parseLedger("{} trailing")

  test "schema, duplicate ids and malformed types fail":
    expect LedgerError:
      discard parseLedger($(%*{
        "schema_version": 2,
        "updated_at": "2027-01-01T00:00:00Z",
        "providers": [provider("muse", "ready", %1)]
      }))
    expect LedgerError:
      discard ledgerWith(provider("muse", "ready", %1),
                         provider("muse", "ready", %2))
    var bad = provider("muse", "ready", %"many")
    expect LedgerError:
      discard ledgerWith(bad)
    bad = provider("muse", "ready", %1)
    bad["jobs"]["active"] = %(-1)
    expect LedgerError:
      discard ledgerWith(bad)
    bad = provider("muse", "ready", %1)
    bad["max_active"] = %1.5
    expect LedgerError:
      discard ledgerWith(bad)

  test "negative and incoherent limits fail":
    expect LedgerError:
      discard ledgerWith(provider("muse", "ready", %(-0.5)))
    var bad = provider("muse", "ready", %4)
    bad["metric"]["limit"] = %10
    bad["metric"]["used"] = %5
    expect LedgerError:
      discard ledgerWith(bad)
    bad["metric"]["remaining"] = %5
    bad["metric"]["used"] = %11
    expect LedgerError:
      discard ledgerWith(bad)

  test "source and timestamps are validated":
    var bad = provider("muse", "ready", %1)
    bad["metric"]["source"] = %""
    expect LedgerError:
      discard ledgerWith(bad)
    bad = provider("muse", "ready", %1)
    bad["metric"]["observed_at"] = %"2027-02-30T00:00:00Z"
    expect LedgerError:
      discard ledgerWith(bad)
    check validTimestamp("2028-02-29T23:59:59.123-03:00")
    check not validTimestamp("2027-02-29T00:00:00Z")

suite "explicit local events":
  test "claimed done blocked counters do not change balance":
    var ledger = standardLedger()
    var outcome = applyEvent(ledger, $(
      %*{"event_id": "evt-1", "provider_id": "muse", "kind": "claimed",
         "occurred_at": "2027-01-01T01:00:00Z"}))
    check outcome.applied
    var updated = parseLedgerNode(outcome.ledger)
    check updated.providers[0].jobs.claimed == 1
    check updated.providers[0].jobs.active == 1
    check updated.providers[0].metric.remaining.isNone

    outcome = applyEvent(updated, $(
      %*{"event_id": "evt-2", "provider_id": "muse", "kind": "done",
         "occurred_at": "2027-01-01T02:00:00Z"}))
    updated = parseLedgerNode(outcome.ledger)
    check updated.providers[0].jobs.done == 1
    check updated.providers[0].jobs.active == 0
    check updated.providers[0].metric.remaining.isNone

    outcome = applyEvent(updated, $(
      %*{"event_id": "evt-3", "provider_id": "muse", "kind": "blocked",
         "occurred_at": "2027-01-01T03:00:00Z"}))
    updated = parseLedgerNode(outcome.ledger)
    check updated.providers[0].jobs.blocked == 1
    check updated.providers[0].metric.remaining.isNone

  test "same event twice is idempotent":
    let ledger = standardLedger()
    let event = $(
      %*{"event_id": "evt-duplicate", "provider_id": "kiro",
         "kind": "claimed", "occurred_at": "2027-01-01T01:00:00Z"})
    let first = applyEvent(ledger, event)
    let second = applyEvent(parseLedgerNode(first.ledger), event)
    check first.applied
    check second.duplicate
    check not second.applied
    check parseLedgerNode(second.ledger).providers[3].jobs.claimed == 1
    check parseLedgerNode(second.ledger).providers[3].jobs.active == 1

  test "balance update requires source and preserves native unit":
    let ledger = standardLedger()
    expect LedgerError:
      discard applyEvent(ledger, $(
        %*{"event_id": "evt-no-source", "provider_id": "kiro",
           "kind": "balance_observation",
           "occurred_at": "2027-01-01T01:00:00Z",
           "metric": {"remaining": 3.25}}))
    expect LedgerError:
      discard applyEvent(ledger, $(
        %*{"event_id": "evt-wrong-unit", "provider_id": "kiro",
           "kind": "balance_observation",
           "occurred_at": "2027-01-01T01:00:00Z",
           "source": "artificial_fixture",
           "metric": {"unit": "tokens", "remaining": 3.25}}))

    let outcome = applyEvent(ledger, $(
      %*{"event_id": "evt-balance", "provider_id": "kiro",
         "kind": "balance_observation",
         "occurred_at": "2027-01-01T01:00:00Z",
         "source": "artificial_fixture",
         "metric": {"limit": 50, "used": 46.75, "remaining": 3.25}}))
    let updated = parseLedgerNode(outcome.ledger)
    check updated.providers[3].metric.remaining.get == 3.25
    check updated.providers[3].metric.source == "artificial_fixture"
    check updated.providers[3].metric.observedAt.get ==
      "2027-01-01T01:00:00Z"

  test "incoherent balance event is rejected without partial result":
    let ledger = standardLedger()
    expect LedgerError:
      discard applyEvent(ledger, $(
        %*{"event_id": "evt-bad-balance", "provider_id": "kiro",
           "kind": "balance_observation",
           "occurred_at": "2027-01-01T01:00:00Z",
           "source": "artificial_fixture",
           "metric": {"limit": 10, "used": 9, "remaining": 9}}))

suite "review regressions: stale evidence, full slot, conflicting id":
  test "stale balance observation cannot resurrect a zero balance":
    var muse = provider("muse", "ready", %0, unit = "tokens")
    muse["metric"]["observed_at"] = %"2027-01-01T12:00:00Z"
    let ledger = ledgerWith(
      muse,
      provider("antigravity", "ready", %1, unit = "provider_quota"))
    # 08:00-03:00 is 11:00Z, one hour before the zero observation.
    expect LedgerError:
      discard applyEvent(ledger, $(
        %*{"event_id": "evt-stale-balance", "provider_id": "muse",
           "kind": "balance_observation",
           "occurred_at": "2027-01-01T08:00:00-03:00",
           "source": "artificial_fixture",
           "metric": {"remaining": 100}}))
    check ledger.providers[0].metric.remaining.get == 0
    check selectProvider(ledger, catBulk)["candidate"].getStr ==
      "antigravity"
    # A genuinely newer observation, also expressed with an offset, applies.
    let outcome = applyEvent(ledger, $(
      %*{"event_id": "evt-fresh-balance", "provider_id": "muse",
         "kind": "balance_observation",
         "occurred_at": "2027-01-01T09:00:01-03:00",
         "source": "artificial_fixture",
         "metric": {"remaining": 100}}))
    check outcome.applied
    check parseLedgerNode(outcome.ledger).providers[0]
      .metric.remaining.get == 100

  test "stale provider status transition is rejected":
    var muse = provider("muse", "blocked", %10, unit = "tokens")
    muse["metric"]["observed_at"] = %"2027-01-01T12:00:00Z"
    let ledger = ledgerWith(muse)
    expect LedgerError:
      discard applyEvent(ledger, $(
        %*{"event_id": "evt-stale-status", "provider_id": "muse",
           "kind": "provider_status",
           "occurred_at": "2027-01-01T11:00:00Z",
           "source": "artificial_fixture", "status": "ready"}))
    check ledger.providers[0].status == "blocked"
    # Newer status applies, then an in-between one is stale against it.
    let outcome = applyEvent(ledger, $(
      %*{"event_id": "evt-status-ready", "provider_id": "muse",
         "kind": "provider_status",
         "occurred_at": "2027-01-01T13:00:00Z",
         "source": "artificial_fixture", "status": "ready"}))
    let updated = parseLedgerNode(outcome.ledger)
    check updated.providers[0].status == "ready"
    expect LedgerError:
      discard applyEvent(updated, $(
        %*{"event_id": "evt-status-between", "provider_id": "muse",
           "kind": "provider_status",
           "occurred_at": "2027-01-01T12:30:00Z",
           "source": "artificial_fixture", "status": "blocked"}))
    check updated.providers[0].status == "ready"

  test "claimed on a full slot is rejected without touching counters":
    let ledger = ledgerWith(
      provider("muse", "ready", %10, active = 1, maxActive = 1,
               unit = "tokens"))
    expect LedgerError:
      discard applyEvent(ledger, $(
        %*{"event_id": "evt-claim-full", "provider_id": "muse",
           "kind": "claimed", "occurred_at": "2027-01-01T01:00:00Z"}))
    check ledger.providers[0].jobs.active == 1
    check ledger.providers[0].jobs.claimed == 0
    check ledger.providers[0].metric.remaining.get == 10
    check not ledger.raw.hasKey("events")

  test "claimed for ineligible providers is rejected":
    for status in ["pending_connection", "blocked", "unavailable"]:
      let ledger = ledgerWith(provider("muse", status, %10,
                                       unit = "tokens"))
      expect LedgerError:
        discard applyEvent(ledger, $(
          %*{"event_id": "evt-claim-" & status, "provider_id": "muse",
             "kind": "claimed", "occurred_at": "2027-01-01T01:00:00Z"}))
      check ledger.providers[0].jobs.active == 0
    let zero = ledgerWith(provider("muse", "ready", %0, unit = "tokens"))
    expect LedgerError:
      discard applyEvent(zero, $(
        %*{"event_id": "evt-claim-zero", "provider_id": "muse",
           "kind": "claimed", "occurred_at": "2027-01-01T01:00:00Z"}))
    check zero.providers[0].jobs.active == 0

  test "identical duplicate is idempotent, conflicting id is rejected":
    let ledger = standardLedger()
    let event = $(
      %*{"event_id": "evt-observed", "provider_id": "kiro",
         "kind": "balance_observation",
         "occurred_at": "2027-01-01T01:00:00Z",
         "source": "artificial_fixture",
         "metric": {"remaining": 3.25}})
    let first = applyEvent(ledger, event)
    let updated = parseLedgerNode(first.ledger)
    let again = applyEvent(updated, event)
    check again.duplicate
    check not again.applied
    # Same id, different observed value: explicit conflict, balance kept.
    expect LedgerError:
      discard applyEvent(updated, $(
        %*{"event_id": "evt-observed", "provider_id": "kiro",
           "kind": "balance_observation",
           "occurred_at": "2027-01-01T01:00:00Z",
           "source": "artificial_fixture",
           "metric": {"remaining": 99}}))
    check updated.providers[3].metric.remaining.get == 3.25
    # Same id, different kind/provider/instant also conflict.
    expect LedgerError:
      discard applyEvent(updated, $(
        %*{"event_id": "evt-observed", "provider_id": "kiro",
           "kind": "claimed", "occurred_at": "2027-01-01T01:00:00Z"}))
    expect LedgerError:
      discard applyEvent(updated, $(
        %*{"event_id": "evt-observed", "provider_id": "muse",
           "kind": "balance_observation",
           "occurred_at": "2027-01-01T01:00:00Z",
           "source": "artificial_fixture",
           "metric": {"remaining": 3.25}}))
    expect LedgerError:
      discard applyEvent(updated, $(
        %*{"event_id": "evt-observed", "provider_id": "kiro",
           "kind": "balance_observation",
           "occurred_at": "2027-01-01T02:00:00Z",
           "source": "artificial_fixture",
           "metric": {"remaining": 3.25}}))

suite "CLI-shaped ledger file":
  test "artificial ledger can be loaded from a temporary file":
    let path = getTempDir() / "quota-router-artificial-ledger.json"
    writeFile(path, $standardLedger().raw)
    defer: removeFile(path)
    let loaded = loadLedger(path)
    check selectProvider(loaded, catBulk)["candidate"].getStr == "muse"


suite "Dot independent timestamp edge cases":
  test "reject out-of-order subnanosecond observation without truncation":
    var muse = provider("muse", "ready", %0, unit = "tokens")
    muse["metric"]["observed_at"] = %"2027-01-01T12:00:00.0000000002Z"
    let ledger = ledgerWith(muse)
    expect LedgerError:
      discard applyEvent(ledger, $(%*{
        "event_id":"fraction-regression", "provider_id":"muse",
        "kind":"balance_observation", "source":"fixture",
        "occurred_at":"2027-01-01T12:00:00.0000000001Z",
        "metric":{"remaining":100}}))
    check selectProvider(ledger, catBulk)["decision"].getStr == "wait"

  test "reject unsupported leap seconds instead of misordering an instant":
    check not validTimestamp("2027-01-01T12:00:60Z")
    check validTimestamp("2027-01-01T12:00:59Z")
    var muse = provider("muse", "ready", %0, unit = "tokens")
    muse["metric"]["observed_at"] = %"2027-01-01T12:01:00Z"
    expect LedgerError:
      discard applyEvent(ledgerWith(muse), $(%*{
        "event_id":"leap-regression", "provider_id":"muse",
        "kind":"balance_observation", "source":"fixture",
        "occurred_at":"2027-01-01T12:00:60Z",
        "metric":{"remaining":100}}))
