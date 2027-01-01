import std/[options, os, posix, strutils, times, monotimes]
import ../../cache_message/cache_message
import ../../observer_design/observer
import ../observer_runtime

var checks = 0
template ok(c: bool) =
  inc checks
  doAssert c, "check " & $checks & " failed"

proc manifest(): Manifest =
  let h = sha256Hex("synthetic")
  Manifest(scope: "synthetic", repo: "nim-ai-bridge", tree: "tree",
    head: "head", base: "base", mergeBase: "mb",
    mergeBaseProof: "merge-base:mb:base:head", purpose: "test",
    command: "synthetic", environment: "linux", compiler: "nim-2.4.4",
    oracle: "synthetic", policy: "exact",
    entries: @[TreeEntry(path: "a.nim", state: "clean", mode: "100644",
      contentHash: h, stagedHash: h, worktreeHash: h)],
    dependencies: @["stdlib"], flags: @["-d:release"],
    inputs: @[NamedHash(name: "input", hash: h)])

proc lines(path: string): seq[Observation] =
  for line in readFile(path).splitLines():
    if line.len == 0: continue
    let p = parseLine(line); doAssert p.ok, p.code
    result.add(p.obs)

proc countKind(obs: seq[Observation], k: EventKind): int =
  for o in obs: (if o.kind == k: inc result)

let base = getTempDir() / ("observer-runtime-" & $getpid())
removeDir(base); createDir(base); discard chmod(base.cstring, 0o700)
let now = int64(epochTime())
let m = manifest()

# Off vs on: same result/hash, timing measured both ways.
let offStore = base / "off-store"
let t0 = getMonoTime()
let offKey = cachePut(offStore, m, m, "result-16-bytes!", now, 3600)
let offHit = cacheGet(offStore, m, now)
let offUs = (getMonoTime() - t0).inMicroseconds
ok offHit.found and offHit.result == "result-16-bytes!"

let log = base / "obs.jsonl"
var rt = initObserver(log, 8192, oSynthetic, true, now)
ok rt.healthy and rt.written == 1
let onStore = base / "on-store"
let t1 = getMonoTime()
let onKey = rt.observedCachePut(onStore, m, m, "result-16-bytes!", now, 3600)
let onHit = rt.observedCacheGet(onStore, m, now)
let onUs = (getMonoTime() - t1).inMicroseconds
ok onKey == offKey and cacheKey(m) == offKey
ok onHit.found and onHit.result == offHit.result and onHit.replay
echo "timing off_us=", offUs, " on_us=", onUs

# Miss, invalid, GC, journal created/duplicate/refused: real invocations.
var m2 = m; m2.purpose = "other"
ok not rt.observedCacheGet(onStore, m2, now).found
var bad = m; bad.entries = @[]
ok not rt.observedCacheGet(onStore, bad, now).found
ok rt.observedCacheGc(onStore, now) == 0
let msg = Message(version: 1, id: "msg-1", thread: "thread-1",
  sender: "alice", recipient: "bob", timestamp: now, ttl: 3600,
  kind: "question", body: "synthetic", scope: "synthetic")
ok rt.observedAppendMessage(onStore, msg, @["alice", "bob"], @[], now)
ok not rt.observedAppendMessage(onStore, msg, @["alice", "bob"], @[], now)
var refused = msg; refused.id = "msg-2"; refused.sender = "mallory"
var raised = false
try: discard rt.observedAppendMessage(onStore, refused,
                                      @["alice", "bob"], @[], now)
except CacheError: raised = true
ok raised
rt.closeObserver(now)
rt.closeObserver(now) # idempotent, no second close event
var obs = lines(log)
echo "events=", obs.len, " written=", rt.written, " dropped=", rt.dropped,
  " healthy=", rt.healthy
for o in obs: echo o.sequence, " ", o.kind
ok countKind(obs, ekInit) == 1 and countKind(obs, ekClose) == 1
ok countKind(obs, ekPut) == 1 and countKind(obs, ekGetHit) == 1
ok countKind(obs, ekGetMiss) == 1 and countKind(obs, ekInvalid) == 1
ok countKind(obs, ekGc) == 1 and countKind(obs, ekMessageCreated) == 1
ok countKind(obs, ekMessageDuplicate) == 1
ok countKind(obs, ekMessageRefused) == 1
for i, o in obs:
  ok o.sequence == i and o.origin == oSynthetic and o.reward.isNone
  ok o.eventId.len == 32
var st: Stat; ok stat(log.cstring, st) == 0
ok (int(st.st_mode) and 0o7777) == 0o600
ok getFileSize(log) <= 8192
ok not readFile(log).contains("result-16")
ok not readFile(log).contains("msg-1")

# Restart: sequence persists and continues, origin partition enforced.
let lastSeq = obs[^1].sequence
var rt2 = initObserver(log, 8192, oSynthetic, true, now)
ok rt2.lastSequence == lastSeq + 1
discard rt2.observedCacheGet(onStore, m, now)
rt2.closeObserver(now)
obs = lines(log)
for i in 1..obs.high: ok obs[i].sequence > obs[i-1].sequence
let beforeWrongOrigin = readFile(log)
var rtWrong = initObserver(log, 8192, oMeasured, true, now)
ok not rtWrong.healthy
ok readFile(log) == beforeWrongOrigin # fail-closed telemetry
# Observed operation still works with unhealthy observer (fail-open).
ok rtWrong.observedCacheGet(onStore, m, now).found
ok readFile(log) == beforeWrongOrigin

# Corrupt log: no append/repair, operation unaffected.
let corrupt = base / "corrupt.jsonl"
writeFile(corrupt, "{\"not\":\"telemetry\"}\n")
discard chmod(corrupt.cstring, 0o600)
var rtC = initObserver(corrupt, 4096, oSynthetic, true, now)
ok not rtC.healthy
ok rtC.observedCacheGet(onStore, m, now).found
ok readFile(corrupt) == "{\"not\":\"telemetry\"}\n"

# Wrong mode and FIFO/symlink paths are refused without blocking.
let wide = base / "wide.jsonl"; writeFile(wide, "")
discard chmod(wide.cstring, 0o644)
var rtW = initObserver(wide, 4096, oSynthetic, true, now)
ok not rtW.healthy and getFileSize(wide) == 0
let fifo = base / "fifo.jsonl"; ok mkfifo(fifo.cstring, 0o600) == 0
var rtF = initObserver(fifo, 4096, oSynthetic, true, now)
ok not rtF.healthy
ok rtF.observedCacheGet(onStore, m, now).found
let link = base / "link.jsonl"; createSymlink(log, link)
var rtL = initObserver(link, 4096, oSynthetic, true, now)
ok not rtL.healthy

# Rotation bound + sequence survives rotation and restart.
let rot = base / "rot.jsonl"
var rtR = initObserver(rot, 1024, oSynthetic, true, now)
for i in 0..<30:
  discard rtR.observedCacheGet(onStore, m, now)
ok getFileSize(rot) <= 1024 and rtR.rotations > 0
let rotSeq = rtR.lastSequence
rtR.closeObserver(now)
var rtR2 = initObserver(rot, 1024, oSynthetic, true, now)
ok rtR2.lastSequence > rotSeq
rtR2.closeObserver(now)
obs = lines(rot)
for i in 1..obs.high: ok obs[i].sequence > obs[i-1].sequence
ok getFileSize(rot) <= 1024

# Disabled observer writes nothing; invalid bounds unhealthy.
let dis = base / "disabled.jsonl"
var rtD = initObserver(dis, 4096, oSynthetic, false, now)
ok rtD.observedCacheGet(onStore, m, now).found
ok not fileExists(dis)
var rtBad = initObserver(base / "bad.jsonl", 10, oSynthetic, true, now)
ok not rtBad.healthy

# Concurrent processes: unique increasing sequences under lock.
let conc = base / "conc.jsonl"
var rt0 = initObserver(conc, 65536, oSynthetic, true, now)
rt0.closeObserver(now)
for child in 0..<4:
  let pid = fork()
  if pid == 0:
    var crt = initObserver(conc, 65536, oSynthetic, true, now)
    for i in 0..<10:
      discard crt.observedCacheGet(onStore, m, now)
    crt.closeObserver(now)
    quit(0)
  ok pid > 0
for child in 0..<4:
  var status: cint; ok waitpid(-1, status, 0) > 0
obs = lines(conc)
var seenSeq: seq[int64]
for o in obs:
  ok o.sequence notin seenSeq; seenSeq.add(o.sequence)
ok countKind(obs, ekGetHit) == 40

removeDir(base)
echo "observer runtime tests OK ", checks
