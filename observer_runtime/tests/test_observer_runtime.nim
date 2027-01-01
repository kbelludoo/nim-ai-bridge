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
# <=2 ms lock budget: under contention events may drop recoverably, but
# retained sequences stay unique/increasing and hits never exceed attempts.
ok countKind(obs, ekGetHit) <= 40
for i in 1..obs.high: ok obs[i].sequence > obs[i-1].sequence

# GC metric unit: removed count must not be recorded as bytes.
obs = lines(log)
for o in obs:
  if o.kind == ekGc: ok o.bytes.isNone

# Unmarked pre-existing file is never adopted, even empty 0600; a hard
# link at the log path is refused and the unrelated file stays untouched.
let unrelated = base / "unrelated.jsonl"
writeFile(unrelated, ""); discard chmod(unrelated.cstring, 0o600)
ok link(unrelated.cstring, (base / "alias.jsonl").cstring) == 0
var rtU = initObserver(unrelated, 4096, oSynthetic, true, now)
ok not rtU.healthy and getFileSize(unrelated) == 0
ok rtU.observedCacheGet(onStore, m, now).found
ok getFileSize(unrelated) == 0
ok not fileExists(unrelated & ".store")
ok not fileExists(unrelated & ".state")
ok not fileExists(unrelated & ".lock")

# Hard links on any marked store file (log/state/lock/marker) are refused
# without writing through the alias.
for suffix in ["", ".state", ".lock", ".store"]:
  let hp = base / ("hard" & suffix.replace(".", "-") & ".jsonl")
  var hrt = initObserver(hp, 4096, oSynthetic, true, now)
  ok hrt.healthy
  hrt.closeObserver(now)
  let before = readFile(hp & suffix)
  ok link((hp & suffix).cstring, (hp & suffix & ".alias").cstring) == 0
  var hrt2 = initObserver(hp, 4096, oSynthetic, true, now)
  ok not hrt2.healthy
  ok readFile(hp & suffix) == before
  ok hrt2.observedCacheGet(onStore, m, now).found
  ok readFile(hp & suffix) == before

# Symlink ancestor and non-private parent are refused, nothing created.
let realDir = base / "realdir"; createDir(realDir)
discard chmod(realDir.cstring, 0o700)
let linkDir = base / "linkdir"; createSymlink(realDir, linkDir)
var rtS = initObserver(linkDir / "obs.jsonl", 4096, oSynthetic, true, now)
ok not rtS.healthy and not fileExists(realDir / "obs.jsonl")
let wideDir = base / "widedir"; createDir(wideDir)
discard chmod(wideDir.cstring, 0o750)
var rtP = initObserver(wideDir / "obs.jsonl", 4096, oSynthetic, true, now)
ok not rtP.healthy and not fileExists(wideDir / "obs.jsonl")

# Held lock: init and observed operation return within a deadline, the
# event drops, and telemetry recovers after the lock is released.
let lockLog = base / "held.jsonl"
var rtH0 = initObserver(lockLog, 4096, oSynthetic, true, now)
rtH0.closeObserver(now)
proc cFlock(fd: cint, operation: cint): cint {.importc: "flock",
  header: "<sys/file.h>".}
let lockPid = fork()
if lockPid == 0:
  let fd = open((lockLog & ".lock").cstring, O_RDWR)
  discard cFlock(fd, 2) # LOCK_EX
  sleep(3000)
  quit(0)
ok lockPid > 0
sleep(200)
let lockT0 = getMonoTime()
var rtH = initObserver(lockLog, 4096, oSynthetic, true, now)
let hitT0 = getMonoTime()
let contendedHit = rtH.observedCacheGet(onStore, m, now)
let contendedUs = (getMonoTime() - hitT0).inMicroseconds
let lockElapsedMs = (getMonoTime() - lockT0).inMilliseconds
echo "held-lock elapsed_ms=", lockElapsedMs, " contended_hit_us=",
  contendedUs, " dropped=", rtH.dropped
# Latency gate: <=2 ms lock budget, never the old 500 ms wait; result
# parity with the unobserved hit and recoverable drops.
ok contendedHit.found and contendedHit.result == offHit.result
ok contendedUs < 100_000 and lockElapsedMs < 100 and rtH.dropped >= 2
ok rtH.healthy
var lockStatus: cint; ok waitpid(lockPid, lockStatus, 0) == lockPid
let writtenBefore = rtH.written
discard rtH.observedCacheGet(onStore, m, now)
ok rtH.written == writtenBefore + 1
rtH.closeObserver(now)

# Get raising CacheError (invalid unmarked cache dir) emits invalid
# telemetry and preserves the exact exception.
let getLog = base / "geterr.jsonl"
var rtG = initObserver(getLog, 4096, oSynthetic, true, now)
let notDir = base / "not-a-dir"; writeFile(notDir, "x")
var getRaised = false
try: discard rtG.observedCacheGet(notDir, m, now)
except CacheError: getRaised = true
ok getRaised
rtG.closeObserver(now)
obs = lines(getLog)
ok countKind(obs, ekInvalid) == 1

# Crash-interrupted append: reserved sequence in state, partial fragment
# in log. Recovery truncates only the fragment and never reuses sequence.
let crashLog = base / "crash.jsonl"
var rtCr = initObserver(crashLog, 4096, oSynthetic, true, now)
rtCr.closeObserver(now)
let crashSeq = rtCr.lastSequence
writeFile(crashLog & ".state",
  "observer-state-v1\norigin=oSynthetic\nseq=" & $(crashSeq + 1) & "\n")
discard chmod((crashLog & ".state").cstring, 0o600)
var cf = open(crashLog, fmAppend); cf.write("{\"partial\":"); cf.close()
var rtCr2 = initObserver(crashLog, 4096, oSynthetic, true, now)
ok rtCr2.healthy and rtCr2.lastSequence == crashSeq + 2
rtCr2.closeObserver(now)
obs = lines(crashLog)
for i in 1..obs.high: ok obs[i].sequence > obs[i-1].sequence
ok obs[^1].sequence == crashSeq + 3

# Stale atomic-publication temps are cleaned; invalid temps are refused
# untouched. Corrupt state never resurrects; sequence ceiling is safe.
let tmpLog = base / "tmp.jsonl"
var rtT = initObserver(tmpLog, 4096, oSynthetic, true, now)
rtT.closeObserver(now)
writeFile(tmpLog & ".state.tmp", "interrupted")
discard chmod((tmpLog & ".state.tmp").cstring, 0o600)
var rtT2 = initObserver(tmpLog, 4096, oSynthetic, true, now)
ok rtT2.healthy and not fileExists(tmpLog & ".state.tmp")
rtT2.closeObserver(now)
ok mkfifo((tmpLog & ".tmp").cstring, 0o600) == 0
let tmpBefore = readFile(tmpLog)
var rtT3 = initObserver(tmpLog, 1024, oSynthetic, true, now)
for i in 0..<30: discard rtT3.observedCacheGet(onStore, m, now)
ok readFile(tmpLog) == tmpBefore or rtT3.dropped > 0
var tst: Stat; ok lstat((tmpLog & ".tmp").cstring, tst) == 0
ok (int(tst.st_mode) and 0o170000) == 0o010000 # FIFO untouched

let corruptState = base / "cstate.jsonl"
var rtCS = initObserver(corruptState, 4096, oSynthetic, true, now)
rtCS.closeObserver(now)
writeFile(corruptState & ".state", "garbage\n")
discard chmod((corruptState & ".state").cstring, 0o600)
let csBefore = readFile(corruptState)
var rtCS2 = initObserver(corruptState, 4096, oSynthetic, true, now)
ok not rtCS2.healthy and readFile(corruptState) == csBefore
ok readFile(corruptState & ".state") == "garbage\n"

let maxLog = base / "maxseq.jsonl"
var rtM = initObserver(maxLog, 4096, oSynthetic, true, now)
rtM.closeObserver(now)
writeFile(maxLog & ".state",
  "observer-state-v1\norigin=oSynthetic\nseq=" & $high(int64) & "\n")
discard chmod((maxLog & ".state").cstring, 0o600)
let maxBefore = readFile(maxLog)
var rtM2 = initObserver(maxLog, 4096, oSynthetic, true, now)
ok not rtM2.healthy and readFile(maxLog) == maxBefore

# Same-process held flock excludes init (descriptor-scoped, unlike lockf):
# event drops within deadline, nothing written through the lock.
let sameLog = base / "sameproc.jsonl"
var rtSP0 = initObserver(sameLog, 4096, oSynthetic, true, now)
rtSP0.closeObserver(now)
let sameBefore = readFile(sameLog)
let heldFd = open((sameLog & ".lock").cstring, O_RDWR)
ok heldFd >= 0 and cFlock(heldFd, 2) == 0
let sameT0 = getMonoTime()
var rtSP = initObserver(sameLog, 4096, oSynthetic, true, now)
ok (getMonoTime() - sameT0).inMilliseconds < 100
ok rtSP.healthy and rtSP.written == 0 and rtSP.dropped >= 1
ok readFile(sameLog) == sameBefore
discard cFlock(heldFd, 8); discard close(heldFd)
var rtSP2 = initObserver(sameLog, 4096, oSynthetic, true, now)
ok rtSP2.written == 1
rtSP2.closeObserver(now)

# Temporary marker (created, content not yet written): drop is
# recoverable within budget, health is not poisoned, and the completed
# marker is adopted by a later event on the same runtime object.
let markerLog = base / "marker.jsonl"
writeFile(markerLog & ".store", "")
discard chmod((markerLog & ".store").cstring, 0o600)
let markerT0 = getMonoTime()
var rtMk = initObserver(markerLog, 4096, oSynthetic, true, now)
let markerMs = (getMonoTime() - markerT0).inMilliseconds
echo "temporary-marker elapsed_ms=", markerMs, " dropped=", rtMk.dropped
ok markerMs < 100 and rtMk.healthy and rtMk.written == 0 and
   rtMk.dropped == 1
ok not fileExists(markerLog)
writeFile(markerLog & ".store", "observer-store-v1\n")
discard chmod((markerLog & ".store").cstring, 0o600)
ok rtMk.observedCacheGet(onStore, m, now).found
ok rtMk.healthy and rtMk.written == 1
rtMk.closeObserver(now)
obs = lines(markerLog)
ok obs.len == 2 and obs[1].sequence > obs[0].sequence

# Thread stress: 8 threads x 20 init/close pairs at the same marked path,
# repeated. Retained sequences must be strictly increasing and unique,
# JSONL valid, state never behind the last retained sequence.
var threadPath: string
var threadNow: int64
proc threadWorker(id: int) {.thread.} =
  {.cast(gcsafe).}:
    for i in 0..<20:
      var trt = initObserver(threadPath, 65536, oSynthetic, true, threadNow)
      trt.closeObserver(threadNow)
for round in 0..<2:
  threadPath = base / ("threads" & $round & ".jsonl")
  threadNow = now
  var seed = initObserver(threadPath, 65536, oSynthetic, true, now)
  seed.closeObserver(now)
  let threadT0 = getMonoTime()
  var threads: array[8, Thread[int]]
  for i in 0..<8: createThread(threads[i], threadWorker, i)
  joinThreads(threads)
  let threadMs = (getMonoTime() - threadT0).inMilliseconds
  obs = lines(threadPath)
  echo "thread round=", round, " rows=", obs.len, " elapsed_ms=", threadMs
  ok threadMs < 60000 and obs.len > 2
  for i in 1..obs.high: ok obs[i].sequence > obs[i-1].sequence
  let stateRaw = readFile(threadPath & ".state")
  let stateSeq = parseBiggestInt(stateRaw.splitLines()[2][4..^1])
  ok stateSeq >= obs[^1].sequence
  ok getFileSize(threadPath) <= 65536

removeDir(base)
echo "observer runtime tests OK ", checks
