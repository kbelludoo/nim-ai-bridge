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

# valid round-trip, reward null, no content fields
let o = base()
check(validate(o) == "", "valid")
let line = toJsonLine(o)
check("\"reward\":null" in line, "reward null")
let parsed = parseLine(line)
check(parsed.ok and parsed.obs.eventId == o.eventId, "roundtrip")
check(features(o).len == 8, "features")

# every event kind validates (design coverage, synthetic only)
for k in EventKind:
  var x = base(); x.kind = k
  check(validate(x) == "", "kind " & $k)

# privacy / negative validation
var x = base(); x.project = "private-name"; check(validate(x) == "project", "project allowlist")
x = base(); x.component = "https://example.invalid"; check(validate(x) == "component", "component allowlist")
x = base(); x.reasonCode = "free text prompt"; check(validate(x) == "reason", "reason allowlist")
x = base(); x.eventId = "not-hex!"; check(validate(x) == "event_id", "id")
x = base(); x.timestampUtc = "2027-13-01T20:00:00Z"; check(validate(x) == "timestamp", "timestamp")
x = base(); x.bytes = some(-1'i64); check(validate(x) == "metric", "negative metric")
x = base(); x.reward = some(1.0); check(validate(x) == "reward_unlabelled", "invented reward")
check(not parseLine(line.replace("\"reward\":null", "\"reward\":1")).ok, "parse reward")
check(not parseLine(line.replace("\"schema\":1", "\"schema\":1,\"prompt\":\"x\"")).ok, "unknown sensitive key")
check(not parseLine("{broken").ok, "broken json")
check(not parseLine(line.replace("ekGetHit", "ekNope")).ok, "unknown kind")

# observer: dedupe, sequence, sink failure loss counter, never raises
var ob = newObserver(100_000)
check(ob.record(base()), "record")
check(not ob.record(base()), "duplicate id")
check(ob.duplicates == 1, "dup counter")
check(not ob.record(base("aaaaaaaaaaaaaaaa", 1)), "sequence not increasing")
check(not ob.record(base("bbbbbbbbbbbbbbbb", 2), sinkFails = true), "sink failure drops")
check(ob.dropped == 2, "loss counter")
check(ob.record(base("bbbbbbbbbbbbbbbb", 2)), "retry after sink failure")

# bounded rotation: oldest evicted, total never exceeds cap
var small = newObserver(900)
for i in 1..12:
  let id = toHex(i, 16).toLowerAscii
  discard small.record(base(id, int64(i)))
check(small.totalBytes <= 900, "rotation cap")
check(small.rotations > 0, "rotation happened")
check(small.lines.len > 0, "rotation keeps newest")

# oversized single line dropped, observer still usable
var tiny = newObserver(10)
check(not tiny.record(base()), "oversized dropped")
check(tiny.dropped == 1, "oversized counter")

echo "observer tests OK ", passed
