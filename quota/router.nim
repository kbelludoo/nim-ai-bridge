## Deterministic quota ledger validator, counter and provider selector.
##
## This module only reads a local ledger and, when explicitly requested,
## applies one local event to a copy of that ledger. It never starts a task,
## authenticates to a service, or calls an external API.
##
## Native units are never compared or converted. A null balance means
## "unknown": it is neither zero nor infinite, so a selected provider with an
## unknown remaining balance always requires coordinator confirmation.

import std/[json, math, options, os, sets, strutils, tables]

type
  LedgerError* = object of CatchableError

  Category* = enum
    catBulk = "bulk"
    catImplement = "implement"
    catResearch = "research"
    catDiagnostic = "diagnostic"
    catComplexReview = "complex_review"
    catIsolatedTests = "isolated_tests"
    catVerification = "verification"

  Metric* = object
    unit*: string
    reportedCapacity*: Option[float]
    limit*: Option[float]
    used*: Option[float]
    remaining*: Option[float]
    period*: Option[string]
    resetsAt*: Option[string]
    source*: string
    observedAt*: Option[string]

  Jobs* = object
    claimed*: int
    done*: int
    blocked*: int
    active*: int
    pending*: int

  Provider* = object
    id*: string
    status*: string
    priority*: string
    metric*: Metric
    jobs*: Jobs
    maxActive*: int

  Ledger* = object
    schemaVersion*: int
    updatedAt*: string
    policy*: Option[string]
    providers*: seq[Provider]
    raw*: JsonNode

const
  KnownStatuses = [
    "ready", "reviewer", "pending_connection", "pending_verification",
    "pending", "blocked", "unavailable", "disabled"
  ]
  EventKinds = ["claimed", "done", "blocked", "balance_observation",
                "provider_status"]

proc fail(message: string) {.noreturn.} =
  raise newException(LedgerError, message)

proc isFiniteNumber(node: JsonNode): bool =
  case node.kind
  of JInt:
    true
  of JFloat:
    node.getFloat.classify notin {fcNan, fcInf, fcNegInf}
  else:
    false

proc asFloat(node: JsonNode): float =
  if node.kind == JInt:
    float(node.getInt)
  else:
    node.getFloat

proc requireObject(node: JsonNode, path: string): JsonNode =
  if node.isNil or node.kind != JObject:
    fail(path & " must be an object")
  node

proc requireField(node: JsonNode, field, path: string): JsonNode =
  if not node.hasKey(field):
    fail(path & "." & field & " is required")
  node[field]

proc requireString(node: JsonNode, path: string,
                   allowEmpty = false): string =
  if node.kind != JString:
    fail(path & " must be a string")
  result = node.getStr
  if not allowEmpty and result.strip.len == 0:
    fail(path & " must not be empty")

proc optionalString(node: JsonNode, path: string): Option[string] =
  if node.kind == JNull:
    none(string)
  else:
    some(requireString(node, path))

proc optionalNonNegativeNumber(node: JsonNode,
                               path: string): Option[float] =
  if node.kind == JNull:
    return none(float)
  if not isFiniteNumber(node):
    fail(path & " must be a finite number or null")
  let value = asFloat(node)
  if value < 0:
    fail(path & " must not be negative")
  some(value)

proc requireNonNegativeInt(node: JsonNode, path: string): int =
  if node.kind != JInt:
    fail(path & " must be an integer")
  let value = node.getInt
  if value < 0 or value > int.high:
    fail(path & " must be a non-negative integer")
  int(value)

proc validTimestamp*(value: string): bool =
  ## Accepts RFC3339-like UTC/offset timestamps used by the ledger.
  ## Calendar ranges are checked, including leap years.
  if value.len < 20:
    return false
  if value[4] != '-' or value[7] != '-' or value[10] != 'T' or
      value[13] != ':' or value[16] != ':':
    return false
  for i in [0, 1, 2, 3, 5, 6, 8, 9, 11, 12, 14, 15, 17, 18]:
    if value[i] notin Digits:
      return false

  let year = parseInt(value[0..3])
  let month = parseInt(value[5..6])
  let day = parseInt(value[8..9])
  let hour = parseInt(value[11..12])
  let minute = parseInt(value[14..15])
  let second = parseInt(value[17..18])
  if month < 1 or month > 12 or hour > 23 or minute > 59 or second > 59:
    return false
  let leap = (year mod 4 == 0 and year mod 100 != 0) or year mod 400 == 0
  let daysInMonth = [31, if leap: 29 else: 28, 31, 30, 31, 30,
                     31, 31, 30, 31, 30, 31]
  if day < 1 or day > daysInMonth[month - 1]:
    return false

  var i = 19
  if i < value.len and value[i] == '.':
    inc i
    let start = i
    while i < value.len and value[i] in Digits:
      inc i
    if i == start:
      return false
  if i >= value.len:
    return false
  if value[i] == 'Z':
    return i == value.len - 1
  if value[i] notin {'+', '-'}:
    return false
  # +HH:MM or +HHMM
  let rest = value[i + 1 .. ^1]
  if rest.len == 5 and rest[2] == ':':
    return rest[0] in Digits and rest[1] in Digits and
      rest[3] in Digits and rest[4] in Digits and
      parseInt(rest[0..1]) <= 23 and parseInt(rest[3..4]) <= 59
  if rest.len == 4:
    for c in rest:
      if c notin Digits:
        return false
    return parseInt(rest[0..1]) <= 23 and parseInt(rest[2..3]) <= 59
  false

proc timestampInstant(value: string): tuple[seconds: int64, fraction: string] =
  ## Real instant of a validated RFC3339 timestamp, honouring UTC offsets.
  ## Lexicographic comparison is wrong across offsets, so stale-evidence
  ## checks must compare instants, not strings.
  let year = parseInt(value[0..3])
  let month = parseInt(value[5..6])
  let day = parseInt(value[8..9])
  let hour = parseInt(value[11..12])
  let minute = parseInt(value[14..15])
  let second = parseInt(value[17..18])
  # Days since 1970-01-01 (civil calendar algorithm).
  var y = year
  if month <= 2:
    dec y
  let era = (if y >= 0: y else: y - 399) div 400
  let yoe = y - era * 400
  let mp = (month + 9) mod 12
  let doy = (153 * mp + 2) div 5 + day - 1
  let doe = yoe * 365 + yoe div 4 - yoe div 100 + doy
  let days = era * 146097 + doe - 719468
  var i = 19
  var fraction = ""
  if i < value.len and value[i] == '.':
    inc i
    while i < value.len and value[i] in Digits:
      fraction.add(value[i])
      inc i
  # Canonical decimal fraction: removing trailing zeroes preserves exact
  # numeric ordering under lexicographic comparison, even beyond nine digits.
  while fraction.len > 0 and fraction[^1] == '0':
    fraction.setLen(fraction.len - 1)
  var offsetSeconds = 0
  if i < value.len and value[i] in {'+', '-'}:
    let sign = if value[i] == '-': -1 else: 1
    let rest = value[i + 1 .. ^1]
    let oh = parseInt(rest[0..1])
    let om = if rest.len == 5: parseInt(rest[3..4])
             else: parseInt(rest[2..3])
    offsetSeconds = sign * (oh * 3600 + om * 60)
  (seconds: int64(days) * 86400 + int64(hour * 3600 + minute * 60 + second -
     offsetSeconds), fraction: fraction)

proc timestampBefore(a, b: string): bool =
  let ia = timestampInstant(a)
  let ib = timestampInstant(b)
  ia.seconds < ib.seconds or
    (ia.seconds == ib.seconds and ia.fraction < ib.fraction)

proc requireTimestamp(node: JsonNode, path: string): string =
  result = requireString(node, path)
  if not validTimestamp(result):
    fail(path & " must be an RFC3339 timestamp")

proc optionalTimestamp(node: JsonNode, path: string): Option[string] =
  if node.kind == JNull:
    none(string)
  else:
    some(requireTimestamp(node, path))

proc validId(value: string): bool =
  if value.len == 0:
    return false
  for c in value:
    if c notin {'a'..'z', '0'..'9', '_', '-'}:
      return false
  true

proc toleranceFor(limit: float): float =
  max(1e-9, abs(limit) * 1e-9)

proc validateMetric(node: JsonNode, path: string): Metric =
  discard requireObject(node, path)
  result.unit = requireString(requireField(node, "unit", path),
                              path & ".unit")
  if not validId(result.unit):
    fail(path & ".unit must use lowercase letters, digits, '_' or '-'")
  if node.hasKey("reported_capacity"):
    result.reportedCapacity = optionalNonNegativeNumber(
      node["reported_capacity"], path & ".reported_capacity")
  result.limit = optionalNonNegativeNumber(
    requireField(node, "limit", path), path & ".limit")
  result.used = optionalNonNegativeNumber(
    requireField(node, "used", path), path & ".used")
  result.remaining = optionalNonNegativeNumber(
    requireField(node, "remaining", path), path & ".remaining")
  result.period = optionalString(requireField(node, "period", path),
                                 path & ".period")
  result.resetsAt = optionalTimestamp(
    requireField(node, "resets_at", path), path & ".resets_at")
  result.source = requireString(requireField(node, "source", path),
                                path & ".source")
  result.observedAt = optionalTimestamp(
    requireField(node, "observed_at", path), path & ".observed_at")

  if result.limit.isSome:
    let limit = result.limit.get
    let tol = toleranceFor(limit)
    if result.used.isSome and result.used.get > limit + tol:
      fail(path & ".used exceeds limit")
    if result.remaining.isSome and result.remaining.get > limit + tol:
      fail(path & ".remaining exceeds limit")
    if result.used.isSome and result.remaining.isSome and
        abs(limit - result.used.get - result.remaining.get) > tol:
      fail(path & " limit, used and remaining are incoherent")

proc validateJobs(node: JsonNode, path: string): Jobs =
  discard requireObject(node, path)
  if node.hasKey("claimed"):
    result.claimed = requireNonNegativeInt(node["claimed"],
                                           path & ".claimed")
  result.done = requireNonNegativeInt(requireField(node, "done", path),
                                      path & ".done")
  if node.hasKey("blocked"):
    result.blocked = requireNonNegativeInt(node["blocked"],
                                           path & ".blocked")
  result.active = requireNonNegativeInt(requireField(node, "active", path),
                                        path & ".active")
  result.pending = requireNonNegativeInt(
    requireField(node, "pending", path), path & ".pending")
  # Extra integer counters (for example verified_smoke_runs) are preserved in
  # raw JSON, but if present they must not be malformed negative counters.
  for key, value in node.fields:
    if key.endsWith("_runs") or key.endsWith("_count"):
      discard requireNonNegativeInt(value, path & "." & key)

proc validateEvents(root: JsonNode, providerIds: HashSet[string]) =
  if not root.hasKey("events"):
    return
  let events = root["events"]
  if events.kind != JArray:
    fail("events must be an array")
  var seen = initHashSet[string]()
  for i, event in events.elems:
    let path = "events[" & $i & "]"
    discard requireObject(event, path)
    let eventId = requireString(requireField(event, "event_id", path),
                                path & ".event_id")
    if eventId in seen:
      fail("duplicate event_id: " & eventId)
    seen.incl(eventId)
    let providerId = requireString(
      requireField(event, "provider_id", path), path & ".provider_id")
    if providerId notin providerIds:
      fail(path & ".provider_id references unknown provider: " & providerId)
    let kind = requireString(requireField(event, "kind", path),
                             path & ".kind")
    if kind notin EventKinds:
      fail(path & ".kind is not supported: " & kind)
    discard requireTimestamp(requireField(event, "occurred_at", path),
                             path & ".occurred_at")
    if event.hasKey("source"):
      discard requireString(event["source"], path & ".source")
    if kind in ["balance_observation", "provider_status"] and
        not event.hasKey("source"):
      fail(path & ".source is required for " & kind)
    if event.hasKey("status"):
      let status = requireString(event["status"], path & ".status")
      if status notin KnownStatuses:
        fail(path & ".status is not supported: " & status)
    if event.hasKey("metric"):
      discard requireObject(event["metric"], path & ".metric")

proc parseLedgerNode*(root: JsonNode): Ledger =
  discard requireObject(root, "ledger")
  let schema = requireField(root, "schema_version", "ledger")
  if schema.kind != JInt or schema.getInt != 1:
    fail("schema_version must be integer 1")
  result.schemaVersion = 1
  result.updatedAt = requireTimestamp(
    requireField(root, "updated_at", "ledger"), "updated_at")
  if root.hasKey("policy"):
    result.policy = optionalString(root["policy"], "policy")
  let providers = requireField(root, "providers", "ledger")
  if providers.kind != JArray:
    fail("providers must be an array")
  if providers.len == 0:
    fail("providers must not be empty")

  var ids = initHashSet[string]()
  for i, node in providers.elems:
    let path = "providers[" & $i & "]"
    discard requireObject(node, path)
    var provider: Provider
    provider.id = requireString(requireField(node, "id", path),
                                path & ".id")
    if not validId(provider.id):
      fail(path & ".id must use lowercase letters, digits, '_' or '-'")
    if provider.id in ids:
      fail("duplicate provider id: " & provider.id)
    ids.incl(provider.id)
    provider.status = requireString(requireField(node, "status", path),
                                    path & ".status")
    if provider.status notin KnownStatuses:
      fail(path & ".status is not supported: " & provider.status)
    provider.priority = requireString(
      requireField(node, "priority", path), path & ".priority")
    provider.metric = validateMetric(requireField(node, "metric", path),
                                     path & ".metric")
    provider.jobs = validateJobs(requireField(node, "jobs", path),
                                 path & ".jobs")
    provider.maxActive = requireNonNegativeInt(
      requireField(node, "max_active", path), path & ".max_active")
    result.providers.add(provider)

  validateEvents(root, ids)
  result.raw = root

proc parseLedger*(text: string): Ledger =
  var root: JsonNode
  try:
    root = parseJson(text)
  except CatchableError as e:
    fail("invalid JSON: " & e.msg)
  parseLedgerNode(root)

proc loadLedger*(path: string): Ledger =
  if not fileExists(path):
    fail("ledger file not found: " & path)
  try:
    parseLedger(readFile(path))
  except IOError as e:
    fail("cannot read ledger: " & e.msg)

proc parseCategory*(value: string): Category =
  case value
  of "bulk": catBulk
  of "implement": catImplement
  of "research": catResearch
  of "diagnostic": catDiagnostic
  of "complex_review": catComplexReview
  of "isolated_tests": catIsolatedTests
  of "verification": catVerification
  else:
    fail("unknown category: " & value)

proc preferenceOrder(category: Category): seq[string] =
  ## Category policy only. Balances in different native units are never
  ## compared to reorder this list.
  case category
  of catBulk, catImplement:
    @["muse", "antigravity", "kiro", "openhands", "grok", "mistral"]
  of catResearch:
    @["muse", "antigravity", "grok", "kiro", "mistral", "openhands"]
  of catDiagnostic:
    @["kiro", "muse", "antigravity", "openhands", "grok", "mistral"]
  of catComplexReview:
    @["antigravity", "grok", "muse", "kiro", "openhands", "mistral"]
  of catIsolatedTests:
    @["openhands", "muse", "kiro", "antigravity", "grok", "mistral"]
  of catVerification:
    @["dot", "antigravity", "grok", "muse", "kiro", "openhands", "mistral"]

proc knownRemaining(provider: Provider): Option[float] =
  if provider.metric.remaining.isSome:
    provider.metric.remaining
  elif provider.metric.limit.isSome and provider.metric.used.isSome:
    some(max(0.0, provider.metric.limit.get - provider.metric.used.get))
  else:
    none(float)

proc rejectionReasons(provider: Provider, category: Category): seq[string] =
  if provider.id == "dot" and category != catVerification:
    result.add("dot_is_reviewer_not_routine_worker")
  if provider.status.startsWith("pending"):
    result.add("pending_access")
  elif provider.status == "blocked":
    result.add("blocked")
  elif provider.status == "reviewer":
    if category != catVerification:
      result.add("reviewer_only")
  elif provider.status != "ready":
    result.add("status_" & provider.status)

  let remaining = knownRemaining(provider)
  if remaining.isSome and remaining.get <= 0:
    result.add("quota_exhausted")
  if provider.jobs.active >= provider.maxActive:
    result.add("active_slot_full")

proc optionNumberJson(value: Option[float]): JsonNode =
  if value.isSome:
    let number = value.get
    if number == trunc(number) and abs(number) <= 9.0e15:
      %int64(number)
    else:
      %number
  else:
    newJNull()

proc optionStringJson(value: Option[string]): JsonNode =
  if value.isSome: %value.get else: newJNull()

proc limitsJson(provider: Provider): JsonNode =
  let remaining = knownRemaining(provider)
  %*{
    "unit": provider.metric.unit,
    "reported_capacity": optionNumberJson(provider.metric.reportedCapacity),
    "limit": optionNumberJson(provider.metric.limit),
    "used": optionNumberJson(provider.metric.used),
    "remaining": optionNumberJson(remaining),
    "remaining_known": remaining.isSome,
    "period": optionStringJson(provider.metric.period),
    "resets_at": optionStringJson(provider.metric.resetsAt),
    "source": provider.metric.source,
    "observed_at": optionStringJson(provider.metric.observedAt),
    "active": provider.jobs.active,
    "max_active": provider.maxActive,
    "jobs": {
      "claimed": provider.jobs.claimed,
      "done": provider.jobs.done,
      "blocked": provider.jobs.blocked,
      "active": provider.jobs.active,
      "pending": provider.jobs.pending
    }
  }

proc selectProvider*(ledger: Ledger, category: Category): JsonNode =
  var byId = initTable[string, Provider]()
  for provider in ledger.providers:
    byId[provider.id] = provider

  var orderedIds: seq[string]
  var seen = initHashSet[string]()
  for id in preferenceOrder(category):
    if id in byId and id notin seen:
      orderedIds.add(id)
      seen.incl(id)
  # Future providers are deterministic fallbacks in ledger order. They do not
  # jump ahead of the category policy merely because of a larger balance in
  # some unrelated unit.
  for provider in ledger.providers:
    if provider.id notin seen:
      orderedIds.add(provider.id)
      seen.incl(provider.id)

  var eligible: seq[Provider]
  var rejected = newJArray()
  for id in orderedIds:
    let provider = byId[id]
    let reasons = rejectionReasons(provider, category)
    if reasons.len == 0:
      eligible.add(provider)
    else:
      var reasonJson = newJArray()
      for reason in reasons:
        reasonJson.add(%reason)
      rejected.add(%*{"id": provider.id, "reasons": reasonJson})

  if eligible.len == 0:
    return %*{
      "decision": "wait",
      "category": $category,
      "candidate": nil,
      "requires_review": true,
      "requires_confirmation": true,
      "justification": "No eligible provider; wait for access, a free active slot, or a verified balance update.",
      "limits": nil,
      "fallback": [],
      "rejected": rejected,
      "ledger_updated_at": ledger.updatedAt,
      "warnings": ["no_eligible_provider"]
    }

  let candidate = eligible[0]
  let remaining = knownRemaining(candidate)
  let unknownBalance = remaining.isNone
  var fallback = newJArray()
  for provider in eligible[1..^1]:
    fallback.add(%*{
      "id": provider.id,
      "requires_confirmation": knownRemaining(provider).isNone,
      "limits": limitsJson(provider)
    })

  var warnings = newJArray()
  if unknownBalance:
    warnings.add(%"remaining_balance_unknown_confirm_before_dispatch")
  if candidate.metric.reportedCapacity.isSome and
      candidate.metric.limit.isNone:
    warnings.add(%"reported_capacity_is_not_verified_remaining_balance")

  let justification =
    if unknownBalance:
      "First eligible provider in the deterministic category order; remaining balance is unknown, so coordinator/human confirmation is required before dispatch."
    else:
      "First eligible provider in the deterministic category order with a known positive remaining balance and a free active slot."

  %*{
    "decision": "candidate",
    "category": $category,
    "candidate": candidate.id,
    "requires_review": unknownBalance or category == catVerification,
    "requires_confirmation": unknownBalance,
    "justification": justification,
    "limits": limitsJson(candidate),
    "fallback": fallback,
    "rejected": rejected,
    "ledger_updated_at": ledger.updatedAt,
    "warnings": warnings
  }

proc findProviderNode(root: JsonNode, providerId: string): JsonNode =
  for provider in root["providers"].elems:
    if provider["id"].getStr == providerId:
      return provider
  fail("unknown provider_id: " & providerId)

proc ensureCounter(jobs: JsonNode, field: string): int =
  if jobs.hasKey(field):
    jobs[field].getInt
  else:
    jobs[field] = %0
    0

proc jsonContentEqual(a, b: JsonNode): bool =
  ## Structural equality for duplicate detection: object key order does not
  ## matter and 100 equals 100.0, but any value difference is a conflict.
  if a.isNil or b.isNil:
    return a.isNil and b.isNil
  if isFiniteNumber(a) and isFiniteNumber(b):
    return asFloat(a) == asFloat(b)
  if a.kind != b.kind:
    return false
  case a.kind
  of JObject:
    if a.len != b.len:
      return false
    for key, value in a.fields:
      if not b.hasKey(key) or not jsonContentEqual(value, b[key]):
        return false
    true
  of JArray:
    if a.len != b.len:
      return false
    for i in 0 ..< a.len:
      if not jsonContentEqual(a[i], b[i]):
        return false
    true
  of JString:
    a.getStr == b.getStr
  of JBool:
    a.getBool == b.getBool
  of JNull:
    true
  else:
    false

proc eventRecord(event: JsonNode, eventId, providerId, kind,
                 occurredAt, source: string): JsonNode =
  ## The stored record keeps the full semantic content (status / metric
  ## observation) so a repeated event_id can be checked for conflicts,
  ## including a different observed balance value.
  result = %*{
    "event_id": eventId,
    "provider_id": providerId,
    "kind": kind,
    "occurred_at": occurredAt
  }
  if source.len > 0:
    result["source"] = %source
  if event.hasKey("status"):
    result["status"] = parseJson($event["status"])
  if event.hasKey("metric"):
    result["metric"] = parseJson($event["metric"])

proc lastEvidenceAt(updated: JsonNode, provider: JsonNode,
                    providerId: string): string =
  ## Latest balance/status evidence instant known for this provider:
  ## the metric observation plus any recorded evidence events.
  result = ""
  let observed = provider["metric"]["observed_at"]
  if observed.kind == JString:
    result = observed.getStr
  if updated.hasKey("events"):
    for existing in updated["events"].elems:
      if existing["provider_id"].getStr == providerId and
          existing["kind"].getStr in ["balance_observation",
                                      "provider_status"]:
        let at = existing["occurred_at"].getStr
        if result.len == 0 or timestampBefore(result, at):
          result = at

proc applyEvent*(ledger: Ledger, eventText: string):
    tuple[applied: bool, duplicate: bool, ledger: JsonNode] =
  ## Apply one explicit local event to a deep copy. Job counters and balance
  ## observations are separate: claimed/done/blocked never invent quota use.
  var event: JsonNode
  try:
    event = parseJson(eventText)
  except CatchableError as e:
    fail("invalid event JSON: " & e.msg)
  discard requireObject(event, "event")
  let eventId = requireString(requireField(event, "event_id", "event"),
                              "event.event_id")
  let providerId = requireString(
    requireField(event, "provider_id", "event"), "event.provider_id")
  let kind = requireString(requireField(event, "kind", "event"),
                           "event.kind")
  if kind notin EventKinds:
    fail("event.kind is not supported: " & kind)
  let occurredAt = requireTimestamp(
    requireField(event, "occurred_at", "event"), "event.occurred_at")
  var source = ""
  if event.hasKey("source"):
    source = requireString(event["source"], "event.source")
  if kind in ["balance_observation", "provider_status"] and source.len == 0:
    fail("event.source is required for " & kind)

  let updated = parseJson($ledger.raw)
  if not updated.hasKey("events"):
    updated["events"] = newJArray()
  let record = eventRecord(event, eventId, providerId, kind, occurredAt,
                           source)
  for existing in updated["events"].elems:
    if existing["event_id"].getStr == eventId:
      if jsonContentEqual(existing, record):
        return (applied: false, duplicate: true, ledger: updated)
      fail("event_id already recorded with different content: " & eventId)

  let provider = findProviderNode(updated, providerId)
  if kind in ["balance_observation", "provider_status"]:
    let lastEvidence = lastEvidenceAt(updated, provider, providerId)
    if lastEvidence.len > 0 and timestampBefore(occurredAt, lastEvidence):
      fail(kind & " at " & occurredAt &
        " is older than the latest evidence for " & providerId &
        " at " & lastEvidence & "; stale evidence rejected")
  case kind
  of "claimed":
    # A claim is a dispatch: refuse it for a provider selection would
    # reject (pending/blocked/unavailable access, proven zero balance or
    # a full active slot) instead of pushing active past max_active.
    # Nothing is mutated before this check, so a refused claim changes
    # neither counters nor balance.
    var providerObj: Provider
    var found = false
    for candidate in ledger.providers:
      if candidate.id == providerId:
        providerObj = candidate
        found = true
    if not found:
      fail("unknown provider_id: " & providerId)
    if providerObj.status.startsWith("pending"):
      fail("claimed rejected: " & providerId & " access is pending")
    if providerObj.status in ["blocked", "unavailable", "disabled"]:
      fail("claimed rejected: " & providerId & " status is " &
        providerObj.status)
    let remaining = knownRemaining(providerObj)
    if remaining.isSome and remaining.get <= 0:
      fail("claimed rejected: " & providerId & " quota is exhausted")
    if providerObj.jobs.active >= providerObj.maxActive:
      fail("claimed rejected: " & providerId & " active slot is full (" &
        $providerObj.jobs.active & "/" & $providerObj.maxActive & ")")
    let jobs = provider["jobs"]
    jobs["claimed"] = %(ensureCounter(jobs, "claimed") + 1)
    jobs["active"] = %(jobs["active"].getInt + 1)
    if jobs["pending"].getInt > 0:
      jobs["pending"] = %(jobs["pending"].getInt - 1)
  of "done":
    let jobs = provider["jobs"]
    discard ensureCounter(jobs, "claimed")
    discard ensureCounter(jobs, "blocked")
    jobs["done"] = %(jobs["done"].getInt + 1)
    if jobs["active"].getInt > 0:
      jobs["active"] = %(jobs["active"].getInt - 1)
  of "blocked":
    let jobs = provider["jobs"]
    discard ensureCounter(jobs, "claimed")
    jobs["blocked"] = %(ensureCounter(jobs, "blocked") + 1)
    if jobs["active"].getInt > 0:
      jobs["active"] = %(jobs["active"].getInt - 1)
  of "provider_status":
    let status = requireString(requireField(event, "status", "event"),
                               "event.status")
    if status notin KnownStatuses:
      fail("event.status is not supported: " & status)
    provider["status"] = %status
  of "balance_observation":
    let metricEvent = requireObject(
      requireField(event, "metric", "event"), "event.metric")
    var touchedBalance = false
    for field in ["limit", "used", "remaining"]:
      if metricEvent.hasKey(field):
        touchedBalance = true
        discard optionalNonNegativeNumber(metricEvent[field],
                                          "event.metric." & field)
        provider["metric"][field] = parseJson($metricEvent[field])
    if not touchedBalance:
      fail("balance_observation must include limit, used, or remaining")
    if metricEvent.hasKey("unit"):
      let unit = requireString(metricEvent["unit"], "event.metric.unit")
      if unit != provider["metric"]["unit"].getStr:
        fail("event.metric.unit must match the provider native unit")
    for field in ["reported_capacity"]:
      if metricEvent.hasKey(field):
        discard optionalNonNegativeNumber(metricEvent[field],
                                          "event.metric." & field)
        provider["metric"][field] = parseJson($metricEvent[field])
    for field in ["period"]:
      if metricEvent.hasKey(field):
        discard optionalString(metricEvent[field],
                               "event.metric." & field)
        provider["metric"][field] = parseJson($metricEvent[field])
    if metricEvent.hasKey("resets_at"):
      discard optionalTimestamp(metricEvent["resets_at"],
                                "event.metric.resets_at")
      provider["metric"]["resets_at"] =
        parseJson($metricEvent["resets_at"])
    provider["metric"]["source"] = %source
    provider["metric"]["observed_at"] = %occurredAt
  else:
    fail("unsupported event kind")

  updated["events"].add(record)
  if timestampBefore(updated["updated_at"].getStr, occurredAt):
    updated["updated_at"] = %occurredAt

  # Revalidate the complete result before returning or writing anything.
  discard parseLedgerNode(updated)
  (applied: true, duplicate: false, ledger: updated)

proc writeLedgerAtomic(path: string, ledger: JsonNode) =
  let tempPath = path & ".tmp"
  writeFile(tempPath, pretty(ledger, 2) & "\n")
  moveFile(tempPath, path)

proc usage(): string =
  """
Usage:
  router select <ledger.json> <category>
  router <ledger.json> <category>
  router validate <ledger.json>
  router apply-event <ledger.json> <event.json> [--write]

Categories:
  bulk, implement, research, diagnostic, complex_review,
  isolated_tests, verification

Selection never starts a task or calls an API. apply-event prints the updated
ledger unless --write is explicitly supplied.
""".strip

when isMainModule:
  let args = commandLineParams()
  try:
    if args.len == 1 and args[0] in ["-h", "--help", "help"]:
      echo usage()
      quit(0)
    if args.len == 2 and args[0] == "validate":
      let ledger = loadLedger(args[1])
      echo $(%*{
        "valid": true,
        "schema_version": ledger.schemaVersion,
        "providers": ledger.providers.len,
        "updated_at": ledger.updatedAt
      })
    elif args.len == 3 and args[0] == "select":
      let ledger = loadLedger(args[1])
      echo pretty(selectProvider(ledger, parseCategory(args[2])), 2)
    elif args.len == 2:
      let ledger = loadLedger(args[0])
      echo pretty(selectProvider(ledger, parseCategory(args[1])), 2)
    elif args.len in [3, 4] and args[0] == "apply-event":
      if args.len == 4 and args[3] != "--write":
        fail("unknown apply-event option: " & args[3])
      let ledger = loadLedger(args[1])
      if not fileExists(args[2]):
        fail("event file not found: " & args[2])
      let outcome = applyEvent(ledger, readFile(args[2]))
      if args.len == 4 and outcome.applied:
        writeLedgerAtomic(args[1], outcome.ledger)
      echo pretty(%*{
        "applied": outcome.applied,
        "duplicate": outcome.duplicate,
        "written": args.len == 4 and outcome.applied,
        "ledger": outcome.ledger
      }, 2)
    else:
      stderr.writeLine(usage())
      quit(2)
  except LedgerError as e:
    stderr.writeLine($(%*{"error": e.msg}))
    quit(1)

