## Synthetic-only tests for the isolated observer design (#13).
## Includes negatives for Dot's PR #3 review (comment 8290061057):
## JSON typing, calendar dates, bounded dedupe RAM, origin separation.
import std/[options, strutils]
import ../observer

var passed = 0
proc check(cond: bool, name: string) =
  if not cond: quit("FAIL " & name, 1)
  inc passed

proc base(id = "0123456789abcdef", seq = 1'i64): Observation =
  Observation(schemaVersion: 1, eventId: id, sequence: seq,
    timestampUtc: "2027-01-01T20:00:00Z", project: "nim-ai-bridge",
    component: "cache", kind: ekGetHit, origin: oSynthetic,
    outcome: ocOk, reasonCode: "exact_match", bytes: some(1404'i64),
    latencyUs: some(120'i64), actionApplied: false, suggestion: sgNone)

proc syntheticObserver(maxBytes: int, maxSeen = DefaultMaxSeen): Observer =
  newObserver(maxBytes, maxSeen = maxSeen, origin = oSynthetic)

# valid round-trip, reward null, no content fields
let o = base()
check(validate(o) == "", "valid")
let line = toJsonLine(o)
check(line.len > 0 and line.len <= MaxSerializedBytes, "line bounded")
check("\"reward\":null" in line, "reward null")
let parsed = parseLine(line)
check(parsed.ok and parsed.obs.eventId == o.eventId, "roundtrip")
check(features(o).isSome and features(o).get.len == 8, "features")

# every event kind validates (design coverage, synthetic only)
for k in EventKind:
  var x = base(); x.kind = k
  check(validate(x) == "", "kind " & $k)

# privacy / negative validation
var x = base(); x.project = "private-name"; check(validate(x) == "project", "project allowlist")
x = base(); x.component = "https://example.invalid"; check(validate(x) == "component", "component allowlist")
x = base(); x.reasonCode = "free text prompt"; check(validate(x) == "reason", "reason allowlist")
x = base(); x.eventId = "not-hex!"; check(validate(x) == "event_id", "id")
x = base(); x.eventId = "0123456789ABCDEF"; check(validate(x) == "event_id", "id uppercase")
x = base(); x.bytes = some(-1'i64); check(validate(x) == "metric", "negative metric")
x = base(); x.reward = some(1.0); check(validate(x) == "reward_unlabelled", "invented reward")
x = base(); x.kind = cast[EventKind](99); check(validate(x) == "enum", "kind out of range")
x = base(); x.origin = cast[Origin](99); check(validate(x) == "enum", "origin out of range")
check(not parseLine(line.replace("\"reward\":null", "\"reward\":1")).ok, "parse reward")
check(not parseLine(line.replace("\"schema\":1", "\"schema\":1,\"prompt\":\"x\"")).ok, "unknown sensitive key")
check(not parseLine("{broken").ok, "broken json")
check(not parseLine(line.replace("ekGetHit", "ekNope")).ok, "unknown kind")

# toJsonLine is fail-closed: invalid/free-text input emits nothing
x = base(); x.project = "secret prompt text"
check(toJsonLine(x) == "", "toJsonLine free text")
x = base(); x.reward = some(1.0)
check(toJsonLine(x) == "", "toJsonLine reward")

# --- Dot defect 1: exact JSON kinds, no get* default fabrication ---
# Each mutation keeps the line otherwise valid; all must be rejected.
let typeMutations = [
  # the two reproduced cases first
  ("\"bytes\":1404", "\"bytes\":\"not-an-integer\""),
  ("\"action_applied\":false", "\"action_applied\":\"not-a-bool\""),
  # schema / seq must be JInt
  ("\"schema\":1", "\"schema\":\"1\""),
  ("\"schema\":1", "\"schema\":1.0"),
  ("\"schema\":1", "\"schema\":true"),
  ("\"schema\":1", "\"schema\":null"),
  ("\"schema\":1", "\"schema\":2"),
  ("\"seq\":1", "\"seq\":\"1\""),
  ("\"seq\":1", "\"seq\":1.0"),
  ("\"seq\":1", "\"seq\":true"),
  ("\"seq\":1", "\"seq\":null"),
  ("\"seq\":1", "\"seq\":-1"),
  ("\"seq\":1", "\"seq\":9223372036854775808"), # beyond int64
  # string fields must be JString
  ("\"event_id\":\"0123456789abcdef\"", "\"event_id\":123"),
  ("\"event_id\":\"0123456789abcdef\"", "\"event_id\":null"),
  ("\"ts_utc\":\"2027-01-01T20:00:00Z\"", "\"ts_utc\":0"),
  ("\"project\":\"nim-ai-bridge\"", "\"project\":null"),
  ("\"component\":\"cache\"", "\"component\":true"),
  ("\"kind\":\"ekGetHit\"", "\"kind\":2"),
  ("\"kind\":\"ekGetHit\"", "\"kind\":\"ekgethit\""), # no case folding
  ("\"kind\":\"ekGetHit\"", "\"kind\":\"2\""),        # no ordinals
  ("\"origin\":\"oSynthetic\"", "\"origin\":null"),
  ("\"origin\":\"oSynthetic\"", "\"origin\":\"oSynthetic \""),
  ("\"outcome\":\"ocOk\"", "\"outcome\":[]"),
  ("\"reason\":\"exact_match\"", "\"reason\":{}"),
  ("\"error\":\"\"", "\"error\":0"),
  ("\"suggestion\":\"sgNone\"", "\"suggestion\":false"),
  # optional metrics: JNull or JInt only
  ("\"bytes\":1404", "\"bytes\":1.5"),
  ("\"bytes\":1404", "\"bytes\":true"),
  ("\"bytes\":1404", "\"bytes\":[]"),
  ("\"bytes\":1404", "\"bytes\":-1"),
  ("\"latency_us\":120", "\"latency_us\":\"120\""),
  ("\"latency_us\":120", "\"latency_us\":false"),
  ("\"rss_bytes\":null", "\"rss_bytes\":\"1024\""),
  ("\"rss_bytes\":null", "\"rss_bytes\":1.0"),
  ("\"rss_bytes\":null", "\"rss_bytes\":{}"),
  # action_applied must be JBool
  ("\"action_applied\":false", "\"action_applied\":0"),
  ("\"action_applied\":false", "\"action_applied\":1"),
  ("\"action_applied\":false", "\"action_applied\":null"),
  # reward must be exactly null
  ("\"reward\":null", "\"reward\":0"),
  ("\"reward\":null", "\"reward\":false"),
  ("\"reward\":null", "\"reward\":\"null\""),
  ("\"reward\":null", "\"reward\":[]"),
]
for (old, new) in typeMutations:
  check(old in line, "mutation anchor " & old)
  check(not parseLine(line.replace(old, new)).ok, "type mutation " & new)

# optional metrics may be null; present rss round-trips
check(parseLine(line.replace("\"bytes\":1404", "\"bytes\":null")).ok,
      "bytes null ok")
check(parseLine(line.replace("\"rss_bytes\":null", "\"rss_bytes\":4096")).ok,
      "rss int ok")

# structural negatives: missing/duplicate/escaped keys, trailing data,
# top-level non-object, control characters, oversized input (bounded
# BEFORE parsing, so even valid JSON padded past the cap is rejected)
check(not parseLine(line.replace("\"seq\":1,", "")).ok, "missing key")
check(not parseLine(line.replace("\"seq\":1", "\"seq\":1,\"seq\":1")).ok,
      "duplicate key")
check(not parseLine(line.replace("\"schema\"", "\"sch\\u0065ma\"")).ok,
      "escaped key")
check(not parseLine(line.replace("nim-ai-bridge", "nim\\u002dai-bridge")).ok,
      "escaped value")
check(not parseLine(line & "x").ok, "trailing garbage")
check(not parseLine("[]").ok, "top-level array")
check(not parseLine("\"x\"").ok, "top-level string")
check(not parseLine("null").ok, "top-level null")
check(not parseLine("").ok, "empty line")
check(not parseLine(line.replace(",", ",\x01")).ok, "control char")
let padded = line & repeat(" ", MaxSerializedBytes)
check(padded.len > MaxSerializedBytes, "padded oversized")
check(parseLine(padded).code == "too_large", "oversized rejected pre-parse")
check(parseLine(repeat("x", MaxSerializedBytes + 1)).code == "too_large",
      "oversized garbage rejected pre-parse")

# --- Dot defect 2: calendar-valid UTC, leap-second policy ---
for badTs in ["2027-02-31T00:00:00Z", # reproduced case
              "2027-02-29T00:00:00Z", # 2027 not a leap year
              "2100-02-29T00:00:00Z", # century, not divisible by 400
              "2027-04-31T00:00:00Z", "2027-06-31T00:00:00Z",
              "2027-01-00T00:00:00Z", "2027-00-01T00:00:00Z",
              "2027-13-01T20:00:00Z", "2027-01-32T00:00:00Z",
              "2027-01-01T24:00:00Z", "2027-01-01T00:60:00Z",
              "2027-01-01T00:00:60Z", # leap second: rejected by policy
              "2027-01-01T00:00:61Z", "0000-01-01T00:00:00Z",
              "2027-1-01T00:00:00Z", "2027-01-01 00:00:00Z",
              "2027-01-01T00:00:00+00:00"]:
  x = base(); x.timestampUtc = badTs
  check(validate(x) == "timestamp", "bad timestamp " & badTs)
  check(not parseLine(line.replace("2027-01-01T20:00:00Z", badTs)).ok,
        "parse bad timestamp " & badTs)
for goodTs in ["2028-02-29T00:00:00Z", # leap year
               "2000-02-29T23:59:59Z", # divisible by 400
               "2027-02-28T00:00:00Z", "2027-12-31T23:59:59Z",
               "0001-01-01T00:00:00Z", "9999-12-31T23:59:59Z"]:
  x = base(); x.timestampUtc = goodTs
  check(validate(x) == "", "good timestamp " & goodTs)

# --- origin separation: observer bound to one origin, dataset too ---
var measured = newObserver(100_000) # default origin: measured
check(not measured.record(base()), "synthetic into measured observer")
check(measured.dropped == 1, "origin mismatch counted")
x = base(); x.origin = oMeasured
check(measured.record(x), "measured into measured observer")
x = base("aaaaaaaaaaaaaaaa", 2); x.origin = oReplay
check(not measured.record(x), "replay into measured observer")
check(datasetFeatures(base(), oSynthetic).isSome, "dataset synthetic match")
check(datasetFeatures(base(), oMeasured).isNone, "dataset synthetic!=measured")
check(datasetFeatures(base(), oReplay).isNone, "dataset synthetic!=replay")
x = base(); x.origin = oMeasured
check(datasetFeatures(x, oMeasured).isSome, "dataset measured match")
check(datasetFeatures(x, oSynthetic).isNone, "dataset measured!=synthetic")

# features validates its input instead of exporting plausible garbage
x = base(); x.reward = some(1.0)
check(features(x).isNone, "features reward")
x = base(); x.bytes = some(-5'i64)
check(features(x).isNone, "features negative metric")
x = base(); x.project = "free text"
check(features(x).isNone, "features free text")
x = base(); x.timestampUtc = "2027-02-31T00:00:00Z"
check(features(x).isNone, "features bad date")
x = base(); x.kind = cast[EventKind](99)
check(features(x).isNone, "features bad enum")

# constructor caps are programming errors, raised at construction
for (mb, ms) in [(0, 10), (-1, 10), (1000, 0), (1000, -3)]:
  var raised = false
  try: discard newObserver(mb, maxSeen = ms)
  except ValueError: raised = true
  check(raised, "constructor caps " & $mb & "/" & $ms)

# observer: dedupe, sequence, sink failure loss counter, never raises
var ob = syntheticObserver(100_000)
check(ob.record(base()), "record")
check(not ob.record(base()), "duplicate id")
check(ob.duplicates == 1, "dup counter")
check(not ob.record(base("aaaaaaaaaaaaaaaa", 1)), "sequence not increasing")
check(not ob.record(base("bbbbbbbbbbbbbbbb", 2), sinkFails = true), "sink failure drops")
check(ob.dropped == 2, "loss counter")
check(ob.record(base("bbbbbbbbbbbbbbbb", 2)), "retry after sink failure")

# bounded rotation: oldest evicted, total never exceeds cap
var small = syntheticObserver(900)
for i in 1..12:
  let id = toHex(i, 16).toLowerAscii
  discard small.record(base(id, int64(i)))
check(small.totalBytes <= 900, "rotation cap")
check(small.rotations > 0, "rotation happened")
check(small.lines.len > 0, "rotation keeps newest")

# oversized single line dropped, observer still usable
var tiny = syntheticObserver(10)
check(not tiny.record(base()), "oversized dropped")
check(tiny.dropped == 1, "oversized counter")

# --- Dot defect 3: dedupe RAM bounded, independent of rotation ---
# Reproduced shape: maxBytes=600, 1,000 distinct records. Lines rotate
# down to ~1, and now the dedupe window is capped too.
var bounded = syntheticObserver(600, maxSeen = 128)
for i in 1..1000:
  let id = toHex(i, 16).toLowerAscii
  check(bounded.record(base(id, int64(i))), "bounded record " & $i)
check(bounded.totalBytes <= 600, "bounded lines cap")
check(bounded.lines.len <= 2, "bounded lines retained")
check(bounded.seen.len == 128, "seen capped at maxSeen")
check(bounded.seenOrder.len == 128, "seenOrder capped at maxSeen")
check(bounded.rotations > 0, "bounded rotation happened")
# newest id still deduped inside the window
check(not bounded.record(base(toHex(1000, 16).toLowerAscii, 1001)),
      "duplicate inside window")
check(bounded.duplicates == 1, "window dup counter")
# evicted id replayed with its OLD sequence: dropped by the sequence
# watermark even though the id left the dedupe window (replay safety)
check(not bounded.record(base(toHex(1, 16).toLowerAscii, 1)),
      "evicted replay blocked by sequence")
# explicit window semantics: evicted id reused with a NEW sequence is
# accepted (producers must still mint a fresh id per operation)
check(bounded.record(base(toHex(1, 16).toLowerAscii, 1002)),
      "evicted id with new sequence accepted")
check(bounded.seen.len == 128, "seen still capped after reuse")

# default window also bounds RAM with no explicit maxSeen
var defaultBounded = syntheticObserver(600)
for i in 1..(DefaultMaxSeen + 1000):
  discard defaultBounded.record(base(toHex(i, 16).toLowerAscii, int64(i)))
check(defaultBounded.seen.len == DefaultMaxSeen, "default seen cap")
check(defaultBounded.seenOrder.len == DefaultMaxSeen, "default order cap")
check(defaultBounded.totalBytes <= 600, "default lines cap")

# maxSeen=1 edge: each new id evicts the previous one
var one = syntheticObserver(100_000, maxSeen = 1)
check(one.record(base("aaaaaaaaaaaaaaaa", 1)), "window1 first")
check(one.record(base("bbbbbbbbbbbbbbbb", 2)), "window1 second")
check(one.seen.len == 1, "window1 cap")
check(not one.record(base("bbbbbbbbbbbbbbbb", 3)), "window1 dup")
check(one.record(base("aaaaaaaaaaaaaaaa", 3)), "window1 evicted reuse")

echo "observer tests OK ", passed
