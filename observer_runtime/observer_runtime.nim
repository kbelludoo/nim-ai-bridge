## Real lifecycle integration for the mini-IA observer (issue #13).
## Private bounded JSONL, internally generated non-content IDs, durable
## sequence, origin partition, append under an OS lock. Telemetry is
## fail-closed (invalid telemetry is dropped, never repaired into the log)
## while the observed operation is fail-open (observer failure never
## changes cache/journal results or exceptions). No arbitrary payloads:
## only the fixed schema-v1 fields from observer_design are emitted.
## No network, dispatch, training or production hookup.
import std/[monotimes, options, os, posix, strutils, times]
import ../cache_message/cache_message
import ../observer_design/observer
export observer.Origin, cache_message.Manifest, cache_message.TreeEntry,
  cache_message.NamedHash, cache_message.CacheHit, cache_message.Message,
  cache_message.RefHash, cache_message.CacheError

const
  MinLogBytes* = 1024
  MaxLogBytes* = 16 * 1024 * 1024
  ONoFollow = 0o400000.cint
  OCloseExec = 0o2000000.cint

type
  ObserverRuntime* = object
    path*: string
    maxBytes*: int
    origin*: Origin
    enabled*: bool
    healthy*: bool
    closed*: bool
    written*: int64
    dropped*: int64
    rotations*: int64
    lastSequence*: int64

proc statePath(rt: ObserverRuntime): string = rt.path & ".state"
proc lockPath(rt: ObserverRuntime): string = rt.path & ".lock"

proc isReg(m: Mode): bool = (int(m) and 0o170000) == 0o100000
proc isDir(m: Mode): bool = (int(m) and 0o170000) == 0o040000
proc isLink(m: Mode): bool = (int(m) and 0o170000) == 0o120000

proc checkAncestors(path: string): bool =
  var cur = absolutePath(path).parentDir
  while true:
    var s: Stat
    if lstat(cur.cstring, s) != 0 or isLink(s.st_mode) or not isDir(s.st_mode):
      return false
    if cur == "/" : return true
    cur = cur.parentDir

proc openPrivate(path: string, flags: cint): cint =
  ## Create 0600 if absent; never adopt symlink/FIFO/non-regular/wrong-mode.
  result = open(path.cstring, flags or O_CREAT or ONoFollow or OCloseExec or
                O_NONBLOCK, 0o600.Mode)
  if result < 0: return -1
  var s: Stat
  if fstat(result, s) != 0 or not isReg(s.st_mode) or
     (int(s.st_mode) and 0o7777) != 0o600 or s.st_uid != getuid():
    discard close(result); return -1
  # Clear O_NONBLOCK for regular-file writes.
  let fl = fcntl(result, F_GETFL)
  if fl >= 0: discard fcntl(result, F_SETFL, fl and not O_NONBLOCK)

proc readFdBounded(fd: cint, bound: int): string =
  var s: Stat
  if fstat(fd, s) != 0 or s.st_size < 0 or s.st_size > bound: return "\x00invalid"
  discard lseek(fd, 0, SEEK_SET)
  result = newString(int(s.st_size))
  var off = 0
  while off < result.len:
    let n = read(fd, addr result[off], result.len - off)
    if n <= 0: return "\x00invalid"
    off += n

proc writeAll(fd: cint, data: string): bool =
  var off = 0
  while off < data.len:
    let n = write(fd, unsafeAddr data[off], data.len - off)
    if n <= 0: return false
    off += n
  fsync(fd) == 0

proc fsyncParent(path: string): bool =
  let fd = open(absolutePath(path).parentDir.cstring,
                O_RDONLY or ONoFollow or OCloseExec)
  if fd < 0: return false
  result = fsync(fd) == 0
  discard close(fd)

proc parseState(data: string, origin: Origin): int64 =
  ## "observer-state-v1\norigin=oSynthetic\nseq=123\n"; -2 invalid, else seq.
  let lines = data.splitLines()
  if lines.len != 4 or lines[3].len != 0 or
     lines[0] != "observer-state-v1" or
     lines[1] != "origin=" & $origin or not lines[2].startsWith("seq="):
    return -2
  try:
    result = parseBiggestInt(lines[2][4..^1])
    if result < -1: return -2
  except CatchableError: return -2

proc validateLog(data: string, origin: Origin, stateSeq: int64): bool =
  if data.len == 0: return true
  if not data.endsWith("\n"): return false
  var last = -1'i64
  for line in data[0..^2].splitLines():
    let p = parseLine(line)
    if not p.ok or p.obs.origin != origin or p.obs.sequence <= last or
       p.obs.sequence > stateSeq: return false
    last = p.obs.sequence
  true

proc randomId(): string =
  let fd = open("/dev/urandom".cstring, O_RDONLY or OCloseExec)
  if fd < 0: return ""
  var buf: array[16, byte]
  var off = 0
  while off < 16:
    let n = read(fd, addr buf[off], 16 - off)
    if n <= 0: discard close(fd); return ""
    off += n
  discard close(fd)
  result = ""
  for b in buf: result.add(toHex(int(b), 2).toLowerAscii())

proc tsUtc(epoch: int64): string =
  fromUnix(epoch).utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")

proc emit(rt: var ObserverRuntime, kind: EventKind, component: string,
          outcome: Outcome, reason, error: string, epoch: int64,
          bytes = none(int64), latencyUs = none(int64),
          actionApplied = true) =
  if not rt.enabled or rt.closed and kind != ekClose: return
  if not rt.healthy: inc rt.dropped; return
  try:
    if not checkAncestors(rt.path): inc rt.dropped; rt.healthy = false; return
    let lockFd = openPrivate(rt.lockPath, O_RDWR)
    if lockFd < 0: inc rt.dropped; rt.healthy = false; return
    defer: discard close(lockFd)
    if lockf(lockFd, F_LOCK, 0) != 0:
      inc rt.dropped; return
    defer: discard lockf(lockFd, F_ULOCK, 0)
    let stateFd = openPrivate(rt.statePath, O_RDWR)
    if stateFd < 0: inc rt.dropped; rt.healthy = false; return
    defer: discard close(stateFd)
    var stateData = readFdBounded(stateFd, 256)
    var stateSeq: int64
    if stateData.len == 0:
      stateSeq = -1
      if not writeAll(stateFd, "observer-state-v1\norigin=" & $rt.origin &
                      "\nseq=-1\n") or not fsyncParent(rt.statePath):
        inc rt.dropped; return
    else:
      stateSeq = parseState(stateData, rt.origin)
      if stateSeq == -2: inc rt.dropped; rt.healthy = false; return
    let logFd = openPrivate(rt.path, O_RDWR)
    if logFd < 0: inc rt.dropped; rt.healthy = false; return
    defer: discard close(logFd)
    var data = readFdBounded(logFd, rt.maxBytes)
    if data == "\x00invalid" or not validateLog(data, rt.origin, stateSeq):
      inc rt.dropped; rt.healthy = false; return
    let seq = stateSeq + 1
    let id = randomId()
    if id.len != 32: inc rt.dropped; return
    let obs = Observation(schemaVersion: 1, eventId: id, sequence: seq,
      timestampUtc: tsUtc(epoch), project: "nim-ai-bridge",
      component: component, kind: kind, origin: rt.origin, outcome: outcome,
      reasonCode: reason, errorCode: error, bytes: bytes,
      latencyUs: latencyUs, rssBytes: none(int64),
      actionApplied: actionApplied, suggestion: sgNone,
      reward: none(float))
    let line = toJsonLine(obs)
    if line.len == 0 or line.len + 1 > rt.maxBytes:
      inc rt.dropped; return
    # Reserve the sequence durably before appending: a crash leaves a gap,
    # never a reused sequence.
    let newState = "observer-state-v1\norigin=" & $rt.origin &
                   "\nseq=" & $seq & "\n"
    discard lseek(stateFd, 0, SEEK_SET)
    if ftruncate(stateFd, 0) != 0 or not writeAll(stateFd, newState):
      inc rt.dropped; return
    var rotated = false
    if data.len + line.len + 1 > rt.maxBytes:
      # Keep newest complete lines that fit with the new line.
      var kept: seq[string]
      var total = line.len + 1
      if data.len > 0:
        let old = data[0..^2].splitLines()
        for i in countdown(old.len - 1, 0):
          if total + old[i].len + 1 > rt.maxBytes: break
          kept.insert(old[i], 0); total += old[i].len + 1
      data = if kept.len > 0: kept.join("\n") & "\n" else: ""
      rotated = true
    let outData = data & line & "\n"
    discard lseek(logFd, 0, SEEK_SET)
    if ftruncate(logFd, 0) != 0 or not writeAll(logFd, outData) or
       not fsyncParent(rt.path):
      inc rt.dropped; rt.healthy = false; return
    rt.lastSequence = seq
    inc rt.written
    if rotated: inc rt.rotations
  except CatchableError:
    inc rt.dropped

proc initObserver*(path: string, maxBytes: int, origin = oMeasured,
                   enabled = true, epoch: int64): ObserverRuntime =
  result = ObserverRuntime(path: absolutePath(path), maxBytes: maxBytes,
    origin: origin, enabled: enabled, healthy: true, lastSequence: -1)
  if not enabled: return
  if maxBytes < MinLogBytes or maxBytes > MaxLogBytes or
     not checkAncestors(result.path):
    result.healthy = false; inc result.dropped; return
  # Probe/create private files and validate existing telemetry fail-closed.
  let lockFd = openPrivate(result.lockPath, O_RDWR)
  if lockFd < 0: result.healthy = false; inc result.dropped; return
  discard close(lockFd)
  result.emit(ekInit, "coordinator", ocOk, "observed", "", epoch)

proc closeObserver*(rt: var ObserverRuntime, epoch: int64) =
  if rt.closed: return
  rt.emit(ekClose, "coordinator", ocOk, "observed", "", epoch)
  rt.closed = true

proc elapsedUs(t0: MonoTime): int64 =
  max(0'i64, (getMonoTime() - t0).inMicroseconds)

proc observedCachePut*(rt: var ObserverRuntime, dir: string,
                       before, after: Manifest, res: string,
                       now, ttl: int64): string =
  let t0 = getMonoTime()
  try:
    result = cachePut(dir, before, after, res, now, ttl)
    rt.emit(ekPut, "cache", ocOk, "observed", "", now,
            some(int64(res.len)), some(elapsedUs(t0)))
  except CacheError:
    rt.emit(ekInvalid, "cache", ocRejected, "invalid_input", "invalid", now,
            some(int64(res.len)), some(elapsedUs(t0)), false)
    raise

proc observedCacheGet*(rt: var ObserverRuntime, dir: string, m: Manifest,
                       now: int64): CacheHit =
  let t0 = getMonoTime()
  var invalid = false
  try: validateManifest(m)
  except CacheError: invalid = true
  result = cacheGet(dir, m, now)
  if invalid:
    rt.emit(ekInvalid, "cache", ocRejected, "invalid_input", "invalid", now,
            none(int64), some(elapsedUs(t0)), false)
  elif result.found:
    rt.emit(ekGetHit, "cache", ocOk, "exact_match", "", now,
            some(int64(result.result.len)), some(elapsedUs(t0)))
  else:
    rt.emit(ekGetMiss, "cache", ocMiss, "absent", "", now,
            none(int64), some(elapsedUs(t0)), false)

proc observedCacheGc*(rt: var ObserverRuntime, dir: string,
                      now: int64): int =
  let t0 = getMonoTime()
  try:
    result = cacheGc(dir, now)
    rt.emit(ekGc, "cache", ocOk, "observed", "", now,
            some(int64(result)), some(elapsedUs(t0)), result > 0)
  except CacheError:
    rt.emit(ekInvalid, "cache", ocRejected, "invalid_input", "invalid", now,
            none(int64), some(elapsedUs(t0)), false)
    raise

proc observedAppendMessage*(rt: var ObserverRuntime, dir: string, m: Message,
                            allowlist: seq[string], knownRefs: seq[RefHash],
                            now: int64): bool =
  let t0 = getMonoTime()
  try:
    result = appendMessage(dir, m, allowlist, knownRefs, now)
    if result:
      rt.emit(ekMessageCreated, "journal", ocOk, "observed", "", now,
              some(int64(m.body.len)), some(elapsedUs(t0)))
    else:
      rt.emit(ekMessageDuplicate, "journal", ocSkipped, "duplicate", "", now,
              some(int64(m.body.len)), some(elapsedUs(t0)), false)
  except CacheError:
    rt.emit(ekMessageRefused, "journal", ocRejected, "refused", "invalid",
            now, some(int64(m.body.len)), some(elapsedUs(t0)), false)
    raise
