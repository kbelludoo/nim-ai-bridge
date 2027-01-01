## Isolated design prototype for ai-coordination issue #13.
## No cache integration, no network, no content-bearing fields.
import std/[json, options, sets, strutils]

type
  EventKind* = enum
    ekInit, ekClose, ekPut, ekGetHit, ekGetMiss, ekInvalid,
    ekTtlExpired, ekRollback, ekGc, ekMessageCreated,
    ekMessageDuplicate, ekMessageBlocked, ekMessageRefused,
    ekDispatch, ekReview
  Origin* = enum oMeasured, oReplay, oSynthetic
  Outcome* = enum ocOk, ocMiss, ocRejected, ocError, ocSkipped
  Suggestion* = enum sgNone, sgObserve, sgReviewLater
  Observation* = object
    schemaVersion*: int
    eventId*: string        ## technical id only: 16..64 lowercase hex
    sequence*: int64
    timestampUtc*: string   ## YYYY-MM-DDTHH:MM:SSZ
    project*: string        ## fixed allowlisted slug, never free text
    component*: string      ## fixed allowlisted slug
    kind*: EventKind
    origin*: Origin
    outcome*: Outcome
    reasonCode*: string     ## allowlisted machine code, never prose
    errorCode*: string      ## "" or allowlisted machine code
    bytes*: Option[int64]
    latencyUs*: Option[int64]
    rssBytes*: Option[int64]
    actionApplied*: bool
    suggestion*: Suggestion
    reward*: Option[float]  ## must stay none until audited labels exist
  Observer* = object
    maxBytes*: int
    lines*: seq[string]
    totalBytes*: int
    seen*: HashSet[string]
    lastSequence*: int64
    dropped*: int64
    duplicates*: int64
    rotations*: int64

const
  Projects = ["nim-ai-bridge"]
  Components = ["cache", "journal", "coordinator", "cli"]
  Reasons = ["none", "exact_match", "absent", "expired", "rollback",
             "invalid_input", "duplicate", "blocked", "refused",
             "storage_error", "limit", "observed"]
  Errors = ["", "io_error", "invalid", "expired", "limit", "corrupt"]

proc isHexId(s: string): bool =
  s.len in 16..64 and s.allCharsInSet({'0'..'9', 'a'..'f'})

proc validTimestamp(s: string): bool =
  if s.len != 20 or s[4] != '-' or s[7] != '-' or s[10] != 'T' or
     s[13] != ':' or s[16] != ':' or s[19] != 'Z': return false
  for i, c in s:
    if i notin {4, 7, 10, 13, 16, 19} and c notin {'0'..'9'}: return false
  let mo = parseInt(s[5..6]); let d = parseInt(s[8..9])
  let h = parseInt(s[11..12]); let mi = parseInt(s[14..15]); let sec = parseInt(s[17..18])
  mo in 1..12 and d in 1..31 and h in 0..23 and mi in 0..59 and sec in 0..60

proc validate*(o: Observation): string =
  ## Returns "" when valid, else a machine code. Fail-closed allowlists are
  ## the privacy boundary: no field can carry prompt/message/code/URL/secret.
  if o.schemaVersion != 1: return "schema"
  if not isHexId(o.eventId): return "event_id"
  if o.sequence < 0: return "sequence"
  if not validTimestamp(o.timestampUtc): return "timestamp"
  if o.project notin Projects: return "project"
  if o.component notin Components: return "component"
  if o.reasonCode notin Reasons: return "reason"
  if o.errorCode notin Errors: return "error"
  for m in [o.bytes, o.latencyUs, o.rssBytes]:
    if m.isSome and m.get < 0: return "metric"
  if o.reward.isSome: return "reward_unlabelled"
  ""

proc toJsonLine*(o: Observation): string =
  let n = %*{
    "schema": o.schemaVersion, "event_id": o.eventId, "seq": o.sequence,
    "ts_utc": o.timestampUtc, "project": o.project,
    "component": o.component, "kind": $o.kind, "origin": $o.origin,
    "outcome": $o.outcome, "reason": o.reasonCode, "error": o.errorCode,
    "bytes": (if o.bytes.isSome: %o.bytes.get else: newJNull()),
    "latency_us": (if o.latencyUs.isSome: %o.latencyUs.get else: newJNull()),
    "rss_bytes": (if o.rssBytes.isSome: %o.rssBytes.get else: newJNull()),
    "action_applied": o.actionApplied, "suggestion": $o.suggestion,
    "reward": newJNull()}
  $n

const AllowedKeys = ["schema", "event_id", "seq", "ts_utc", "project",
  "component", "kind", "origin", "outcome", "reason", "error", "bytes",
  "latency_us", "rss_bytes", "action_applied", "suggestion", "reward"]

proc parseLine*(line: string): tuple[ok: bool, obs: Observation, code: string] =
  var n: JsonNode
  try: n = parseJson(line)
  except CatchableError: return (false, Observation(), "json")
  if n.kind != JObject: return (false, Observation(), "json")
  for k in n.keys:
    if k notin AllowedKeys: return (false, Observation(), "unknown_key")
  for k in AllowedKeys:
    if k notin n: return (false, Observation(), "missing_key")
  if n["reward"].kind != JNull: return (false, Observation(), "reward_unlabelled")
  try:
    var o = Observation(
      schemaVersion: n["schema"].getInt, eventId: n["event_id"].getStr,
      sequence: n["seq"].getBiggestInt, timestampUtc: n["ts_utc"].getStr,
      project: n["project"].getStr, component: n["component"].getStr,
      kind: parseEnum[EventKind](n["kind"].getStr),
      origin: parseEnum[Origin](n["origin"].getStr),
      outcome: parseEnum[Outcome](n["outcome"].getStr),
      reasonCode: n["reason"].getStr, errorCode: n["error"].getStr,
      actionApplied: n["action_applied"].getBool,
      suggestion: parseEnum[Suggestion](n["suggestion"].getStr))
    if n["bytes"].kind != JNull: o.bytes = some(n["bytes"].getBiggestInt)
    if n["latency_us"].kind != JNull: o.latencyUs = some(n["latency_us"].getBiggestInt)
    if n["rss_bytes"].kind != JNull: o.rssBytes = some(n["rss_bytes"].getBiggestInt)
    let c = validate(o)
    if c.len > 0: return (false, Observation(), c)
    (true, o, "")
  except CatchableError:
    (false, Observation(), "field")

proc newObserver*(maxBytes: int): Observer =
  Observer(maxBytes: maxBytes, lastSequence: -1)

proc record*(ob: var Observer, o: Observation, sinkFails = false): bool =
  ## Never raises into the observed operation. Returns false on drop/dup.
  ## Rotation here models the bounded-file policy for isolated tests; the
  ## real integration must append under lock to a 0600 private file.
  if validate(o).len > 0 or sinkFails:
    inc ob.dropped; return false
  if o.eventId in ob.seen:
    inc ob.duplicates; return false
  if o.sequence <= ob.lastSequence:
    inc ob.dropped; return false
  let line = toJsonLine(o)
  if line.len + 1 > ob.maxBytes:
    inc ob.dropped; return false
  while ob.totalBytes + line.len + 1 > ob.maxBytes and ob.lines.len > 0:
    ob.totalBytes -= ob.lines[0].len + 1
    ob.lines.delete(0)
    inc ob.rotations
  ob.lines.add line
  ob.totalBytes += line.len + 1
  ob.seen.incl o.eventId
  ob.lastSequence = o.sequence
  true

proc features*(o: Observation): seq[float] =
  ## Numeric export only. No label is invented: reward stays absent and a
  ## future dataset needs audited labels + chronological split + baseline.
  @[float(ord(o.kind)), float(ord(o.origin)), float(ord(o.outcome)),
    float(o.bytes.get(-1)), float(o.latencyUs.get(-1)),
    float(o.rssBytes.get(-1)), (if o.actionApplied: 1.0 else: 0.0),
    float(ord(o.suggestion))]
