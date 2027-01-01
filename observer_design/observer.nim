## Isolated design prototype for ai-coordination issue #13.
## No cache integration, no network, no content-bearing fields.
##
## Review fixes (Dot, PR #3 comment 8290061057):
## - parseLine enforces exact JSON kinds (no get* defaults fabricating
##   0/false/"") and a bounded serialized size checked BEFORE parsing.
## - Timestamps are calendar-valid UTC; leap seconds are rejected
##   (schema v1 has no leap flag: producers must normalize/smear).
## - Dedupe memory is bounded by an explicit FIFO window (maxSeen),
##   independent of line rotation; see Observer/record for semantics.
## - features/datasetFeatures validate input and partition by origin.
import std/[deques, json, options, sets, strutils]
export deques, sets # so callers can inspect lines/seen lengths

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
    eventId*: string        ## technical id only: 16..64 lowercase hex.
                            ## Format only: an arbitrary hex string can
                            ## encode data, so real integration MUST
                            ## generate ids internally from randomness/a
                            ## counter, never accept caller-supplied ids
                            ## and never derive them from prompt/message/
                            ## code/URL/credential/secret/content hashes.
    sequence*: int64
    timestampUtc*: string   ## YYYY-MM-DDTHH:MM:SSZ, calendar-valid UTC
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
    maxBytes*: int          ## cap on retained serialized lines (rotation)
    maxSeen*: int           ## cap on dedupe window, independent of rotation
    origin*: Origin         ## only this origin is accepted (no mixing)
    lines*: Deque[string]
    totalBytes*: int
    seen*: HashSet[string]  ## invariant: seen.len <= maxSeen
    seenOrder*: Deque[string] ## FIFO order of `seen`, same length
    lastSequence*: int64    ## watermark of last ACCEPTED sequence
    dropped*: int64
    duplicates*: int64
    rotations*: int64

const
  ## Hard cap on one serialized observation, checked before JSON parsing.
  ## A valid v1 line is ~330 bytes (<= ~460 with 64-hex id and int64
  ## metrics); 1024 leaves headroom without letting input size drive RAM.
  MaxSerializedBytes* = 1024
  ## Default dedupe window: at most this many event ids (<=64 chars each,
  ## held in the set plus the FIFO queue) are ever retained.
  DefaultMaxSeen* = 4096
  Projects = ["nim-ai-bridge"]
  Components = ["cache", "journal", "coordinator", "cli"]
  Reasons = ["none", "exact_match", "absent", "expired", "rollback",
             "invalid_input", "duplicate", "blocked", "refused",
             "storage_error", "limit", "observed"]
  Errors = ["", "io_error", "invalid", "expired", "limit", "corrupt"]

proc isHexId(s: string): bool =
  s.len in 16..64 and s.allCharsInSet({'0'..'9', 'a'..'f'})

proc isLeapYear(y: int): bool =
  (y mod 4 == 0 and y mod 100 != 0) or y mod 400 == 0

proc validTimestamp(s: string): bool =
  ## Calendar-valid proleptic Gregorian UTC, years 0001..9999.
  ## Leap-second policy: second 60 is REJECTED. Schema v1 cannot mark a
  ## leap second, so a producer hitting one must normalize/smear it to
  ## 59 (or the next minute's 00) before emitting; the drop is counted.
  if s.len != 20 or s[4] != '-' or s[7] != '-' or s[10] != 'T' or
     s[13] != ':' or s[16] != ':' or s[19] != 'Z': return false
  for i, c in s:
    if i notin {4, 7, 10, 13, 16, 19} and c notin {'0'..'9'}: return false
  let y = parseInt(s[0..3]); let mo = parseInt(s[5..6])
  let d = parseInt(s[8..9]); let h = parseInt(s[11..12])
  let mi = parseInt(s[14..15]); let sec = parseInt(s[17..18])
  if y < 1 or mo notin 1..12 or h notin 0..23 or mi notin 0..59 or
     sec notin 0..59: return false
  const DaysInMonth = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
  var maxDay = DaysInMonth[mo - 1]
  if mo == 2 and isLeapYear(y): maxDay = 29
  d in 1..maxDay

proc validate*(o: Observation): string =
  ## Returns "" when valid, else a machine code. Fail-closed allowlists are
  ## the privacy boundary: no field can carry prompt/message/code/URL/secret.
  if o.schemaVersion != 1: return "schema"
  if not isHexId(o.eventId): return "event_id"
  if o.sequence < 0: return "sequence"
  if not validTimestamp(o.timestampUtc): return "timestamp"
  if o.project notin Projects: return "project"
  if o.component notin Components: return "component"
  # Enums can hold out-of-range values via cast/FFI; reject before any
  # `$enum`/ord use downstream.
  if ord(o.kind) notin ord(low(EventKind))..ord(high(EventKind)) or
     ord(o.origin) notin ord(low(Origin))..ord(high(Origin)) or
     ord(o.outcome) notin ord(low(Outcome))..ord(high(Outcome)) or
     ord(o.suggestion) notin ord(low(Suggestion))..ord(high(Suggestion)):
    return "enum"
  if o.reasonCode notin Reasons: return "reason"
  if o.errorCode notin Errors: return "error"
  for m in [o.bytes, o.latencyUs, o.rssBytes]:
    if m.isSome and m.get < 0: return "metric"
  if o.reward.isSome: return "reward_unlabelled"
  ""

proc toJsonLine*(o: Observation): string =
  ## Fail-closed: an invalid observation serializes to "" instead of
  ## emitting whatever free text a caller put in a field.
  if validate(o).len > 0: return ""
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

proc parseExactEnum[T: enum](s: string): Option[T] =
  ## Exact `$value` match only: no case folding, no ordinals, no padding.
  for v in T:
    if $v == s: return some(v)
  none(T)

proc parseLine*(line: string): tuple[ok: bool, obs: Observation, code: string] =
  ## Strict schema-v1 parser. Every field must have its exact JSON kind:
  ## integers are JInt (never string/float/bool), strings are JString,
  ## action_applied is JBool, optional metrics are JNull or JInt, reward
  ## is JNull. Nim's getInt/getBool/getStr defaults are never trusted.
  # Bound input BEFORE parsing so size cannot drive allocations.
  if line.len > MaxSerializedBytes:
    return (false, Observation(), "too_large")
  # Canonical v1 form needs no escapes or control characters (every value
  # is allowlisted ASCII); rejecting them also makes duplicate-key
  # detection below exact (an escaped key cannot alias an allowed key).
  for c in line:
    if c == '\\' or c < ' ':
      return (false, Observation(), "json")
  var n: JsonNode
  try: n = parseJson(line)
  except CatchableError: return (false, Observation(), "json")
  if n.kind != JObject: return (false, Observation(), "json")
  for k in n.keys:
    if k notin AllowedKeys: return (false, Observation(), "unknown_key")
  for k in AllowedKeys:
    if k notin n: return (false, Observation(), "missing_key")
    # Duplicate keys: JsonNode collapses them, so count raw key tokens.
    # With escapes rejected above, `"key"` can only be that key or an
    # (invalid anyway) string value equal to a key name.
    if line.count("\"" & k & "\"") != 1:
      return (false, Observation(), "duplicate_key")
  # Exact kinds, checked before any value is read.
  template need(cond: bool) =
    if not cond: return (false, Observation(), "field_type")
  need n["schema"].kind == JInt
  need n["seq"].kind == JInt
  need n["action_applied"].kind == JBool
  for k in ["event_id", "ts_utc", "project", "component", "kind",
            "origin", "outcome", "reason", "error", "suggestion"]:
    need n[k].kind == JString
  for k in ["bytes", "latency_us", "rss_bytes"]:
    need n[k].kind in {JNull, JInt}
  if n["reward"].kind != JNull:
    return (false, Observation(), "reward_unlabelled")
  let kind = parseExactEnum[EventKind](n["kind"].getStr)
  let origin = parseExactEnum[Origin](n["origin"].getStr)
  let outcome = parseExactEnum[Outcome](n["outcome"].getStr)
  let suggestion = parseExactEnum[Suggestion](n["suggestion"].getStr)
  if kind.isNone or origin.isNone or outcome.isNone or suggestion.isNone:
    return (false, Observation(), "field")
  var o = Observation(
    schemaVersion: int(n["schema"].getBiggestInt),
    eventId: n["event_id"].getStr,
    sequence: n["seq"].getBiggestInt, timestampUtc: n["ts_utc"].getStr,
    project: n["project"].getStr, component: n["component"].getStr,
    kind: kind.get, origin: origin.get, outcome: outcome.get,
    reasonCode: n["reason"].getStr, errorCode: n["error"].getStr,
    actionApplied: n["action_applied"].getBool,
    suggestion: suggestion.get)
  if n["bytes"].kind == JInt: o.bytes = some(n["bytes"].getBiggestInt)
  if n["latency_us"].kind == JInt:
    o.latencyUs = some(n["latency_us"].getBiggestInt)
  if n["rss_bytes"].kind == JInt:
    o.rssBytes = some(n["rss_bytes"].getBiggestInt)
  let c = validate(o)
  if c.len > 0: return (false, Observation(), c)
  (true, o, "")

proc newObserver*(maxBytes: int, maxSeen = DefaultMaxSeen,
                  origin = oMeasured): Observer =
  ## `origin` binds the observer to one origin (default measured, so
  ## synthetic/replay records can never pollute a production log; tests
  ## and replay use their own observer/file). Invalid caps are a
  ## programming error and raise here, at construction, never in record.
  if maxBytes <= 0 or maxSeen <= 0:
    raise newException(ValueError, "observer caps must be positive")
  Observer(maxBytes: maxBytes, maxSeen: maxSeen, origin: origin,
           lastSequence: -1)

proc record*(ob: var Observer, o: Observation, sinkFails = false): bool =
  ## Never raises into the observed operation. Returns false on drop/dup.
  ## Rotation here models the bounded-file policy for isolated tests; the
  ## real integration must append under lock to a 0600 private file.
  ##
  ## Retention semantics (explicit):
  ## - Retained lines: totalBytes <= maxBytes; oldest evicted first.
  ## - Dedupe: only the last `maxSeen` ACCEPTED event ids are remembered
  ##   (FIFO), independent of line rotation, so RAM stays bounded by
  ##   maxBytes + O(maxSeen) ids no matter how many records flow through.
  ## - Replay safety does not depend on the window: a replayed record
  ##   carries sequence <= lastSequence (the accepted watermark) and is
  ##   dropped even after its id leaves the dedupe window.
  ## - The window only catches id reuse with a NEW sequence; an id reused
  ##   with a new sequence after eviction from the window is accepted.
  ##   Producers must still generate a fresh id per operation.
  ## - Drops/duplicates/sink failures never advance the watermark and
  ##   never enter the dedupe window, so a retry can still be accepted.
  if validate(o).len > 0 or o.origin != ob.origin or sinkFails:
    inc ob.dropped; return false
  if o.eventId in ob.seen:
    inc ob.duplicates; return false
  if o.sequence <= ob.lastSequence:
    inc ob.dropped; return false
  let line = toJsonLine(o)
  if line.len == 0 or line.len + 1 > ob.maxBytes:
    inc ob.dropped; return false
  while ob.totalBytes + line.len + 1 > ob.maxBytes and ob.lines.len > 0:
    ob.totalBytes -= ob.lines.popFirst().len + 1
    inc ob.rotations
  ob.lines.addLast line
  ob.totalBytes += line.len + 1
  ob.seen.incl o.eventId
  ob.seenOrder.addLast o.eventId
  while ob.seen.len > ob.maxSeen:
    ob.seen.excl ob.seenOrder.popFirst()
  ob.lastSequence = o.sequence
  true

proc features*(o: Observation): Option[seq[float]] =
  ## Numeric export only, and only for a valid observation: invalid input
  ## (free-text fields, negative metrics, invented reward, bad enum/date)
  ## yields none instead of a plausible-looking vector. No label is
  ## invented: reward stays absent and a future dataset needs audited
  ## labels + chronological split + baseline. Metric values are float64,
  ## exact for integers up to 2^53.
  if validate(o).len > 0: return none(seq[float])
  some(@[float(ord(o.kind)), float(ord(o.origin)), float(ord(o.outcome)),
    float(o.bytes.get(-1)), float(o.latencyUs.get(-1)),
    float(o.rssBytes.get(-1)), (if o.actionApplied: 1.0 else: 0.0),
    float(ord(o.suggestion))])

proc datasetFeatures*(o: Observation, origin: Origin): Option[seq[float]] =
  ## Dataset export partitioned by origin: synthetic or replay rows can
  ## never silently enter a measured dataset (and vice versa).
  if o.origin != origin: return none(seq[float])
  features(o)
