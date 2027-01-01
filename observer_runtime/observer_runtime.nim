## Real lifecycle integration for the mini-IA observer (issue #13).
## Private marked bounded JSONL, internally generated non-content IDs,
## durable sequence, origin partition, append under a bounded-wait OS lock.
## Telemetry is fail-closed (invalid telemetry is dropped, never adopted or
## repaired into the log) while the observed operation is fail-open
## (observer failure never changes cache/journal results or exceptions).
## No arbitrary payloads: only fixed schema-v1 fields are emitted.
## No network, dispatch, training or production hookup.
import std/[monotimes, options, os, posix, strutils, times]
import ../cache_message/cache_message
import ../observer_design/observer
export observer.Origin, cache_message.Manifest, cache_message.TreeEntry,
  cache_message.NamedHash, cache_message.CacheHit, cache_message.Message,
  cache_message.RefHash, cache_message.CacheError

proc cRename(oldPath, newPath: cstring): cint {.importc: "rename",
  header: "<stdio.h>".}
proc cFlock(fd: cint, operation: cint): cint {.importc: "flock",
  header: "<sys/file.h>".}
proc schedYield(): cint {.importc: "sched_yield", header: "<sched.h>".}

const
  LockEx = 2.cint
  LockNb = 4.cint
  LockUn = 8.cint

const
  MinLogBytes* = 1024
  MaxLogBytes* = 16 * 1024 * 1024
  LockWaitMs* = 2
  ONoFollow = 0o400000.cint
  OCloseExec = 0o2000000.cint
  StoreMarker = "observer-store-v1\n"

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
proc markerPath(rt: ObserverRuntime): string = rt.path & ".store"

proc isReg(m: Mode): bool = (int(m) and 0o170000) == 0o100000
proc isDir(m: Mode): bool = (int(m) and 0o170000) == 0o040000
proc isLink(m: Mode): bool = (int(m) and 0o170000) == 0o120000

proc validPrivateStat(s: Stat): bool =
  isReg(s.st_mode) and (int(s.st_mode) and 0o7777) == 0o600 and
    s.st_uid == getuid() and s.st_nlink == 1

proc checkAncestors(path: string): bool =
  ## No symlink ancestor; the immediate parent must be a private 0700
  ## directory owned by this user (the marked store lives inside it).
  let parent = absolutePath(path).parentDir
  var cur = parent
  while true:
    var s: Stat
    if lstat(cur.cstring, s) != 0 or isLink(s.st_mode) or not isDir(s.st_mode):
      return false
    if cur == parent and
       ((int(s.st_mode) and 0o7777) != 0o700 or s.st_uid != getuid()):
      return false
    if cur == "/": return true
    cur = cur.parentDir

proc existsValidPrivate(path: string): tuple[exists, valid: bool] =
  var s: Stat
  if lstat(path.cstring, s) != 0:
    return (false, errno == ENOENT)
  (true, validPrivateStat(s))

proc fsyncParent(path: string): bool =
  let fd = open(absolutePath(path).parentDir.cstring,
                O_RDONLY or ONoFollow or OCloseExec)
  if fd < 0: return false
  var s: Stat
  result = fstat(fd, s) == 0 and isDir(s.st_mode) and fsync(fd) == 0
  discard close(fd)

proc writeAllFd(fd: cint, data: string): bool =
  var off = 0
  while off < data.len:
    let n = write(fd, unsafeAddr data[off], data.len - off)
    if n <= 0: return false
    off += n
  fsync(fd) == 0

proc openPrivate(path: string, flags: cint): cint =
  ## Create 0600 if absent; never adopt symlink/FIFO/non-regular/
  ## wrong-mode/wrong-owner/hard-linked files.
  result = open(path.cstring, flags or O_CREAT or ONoFollow or OCloseExec or
                O_NONBLOCK, 0o600.Mode)
  if result < 0: return -1
  var s: Stat
  if fstat(result, s) != 0 or not validPrivateStat(s):
    discard close(result); return -1
  let fl = fcntl(result, F_GETFL)
  if fl >= 0: discard fcntl(result, F_SETFL, fl and not O_NONBLOCK)

proc readFdBounded(fd: cint, bound: int): string =
  var s: Stat
  if fstat(fd, s) != 0 or not validPrivateStat(s) or s.st_size < 0 or
     s.st_size > bound: return "\x00invalid"
  discard lseek(fd, 0, SEEK_SET)
  result = newString(int(s.st_size))
  var off = 0
  while off < result.len:
    let n = read(fd, addr result[off], result.len - off)
    if n <= 0: return "\x00invalid"
    off += n

proc readPathBounded(path: string, bound: int): string =
  let fd = open(path.cstring, O_RDONLY or ONoFollow or OCloseExec or
                O_NONBLOCK)
  if fd < 0: return "\x00invalid"
  defer: discard close(fd)
  readFdBounded(fd, bound)

type StoreCheck = enum scOk, scInvalid, scTemporary

proc ensureStore(rt: ObserverRuntime): StoreCheck =
  ## A store is adopted only with its marker. If the marker is absent and
  ## any store file already exists, that file is unrelated: refuse without
  ## creating or writing anything. A brand-new store gets its marker first.
  ## A marker whose content is not written yet is temporary: the event
  ## drops recoverably within the same <=2 ms budget, never poisoning
  ## health, and a later event adopts the completed marker.
  if not checkAncestors(rt.path): return scInvalid
  let marker = existsValidPrivate(rt.markerPath)
  if marker.exists:
    if not marker.valid: return scInvalid
    let deadline = getMonoTime() + initDuration(milliseconds = LockWaitMs)
    while readPathBounded(rt.markerPath, 256) != StoreMarker:
      if getMonoTime() >= deadline: return scTemporary
      discard schedYield()
  else:
    if not marker.valid: return scInvalid
    for p in [rt.path, rt.statePath, rt.lockPath]:
      if existsValidPrivate(p).exists: return scInvalid
    let fd = open(rt.markerPath.cstring,
                  O_WRONLY or O_CREAT or O_EXCL or ONoFollow or OCloseExec,
                  0o600.Mode)
    if fd < 0:
      # Lost a creation race: adopt only a valid completed marker; an
      # in-progress marker is a recoverable temporary drop.
      let again = existsValidPrivate(rt.markerPath)
      if again.exists and again.valid:
        return if readPathBounded(rt.markerPath, 256) == StoreMarker: scOk
               else: scTemporary
      return scInvalid
    var s: Stat
    let ok = fstat(fd, s) == 0 and validPrivateStat(s) and
             writeAllFd(fd, StoreMarker)
    discard close(fd)
    if not ok or not fsyncParent(rt.markerPath): return scInvalid
  # Validate every existing store file before opening/creating any of them.
  for p in [rt.path, rt.statePath, rt.lockPath]:
    let e = existsValidPrivate(p)
    if e.exists and not e.valid: return scInvalid
    if not e.exists and not e.valid: return scInvalid
  scOk

proc acquireLock(fd: cint): bool =
  ## Bounded nonblocking wait on a Linux flock: locks are associated with
  ## the open file description, so separate opens exclude each other
  ## across both processes and threads of one process (unlike POSIX
  ## lockf record locks, which are per-process). Telemetry drops instead
  ## of ever blocking the observed operation indefinitely.
  let deadline = getMonoTime() + initDuration(milliseconds = LockWaitMs)
  while true:
    if cFlock(fd, LockEx or LockNb) == 0: return true
    if getMonoTime() >= deadline: return false
    discard schedYield()

proc publishAtomic(path, data: string): bool =
  ## Crash-atomic publication: private temp file, fsync, rename over the
  ## validated destination, fsync parent. A stale temp from an interrupted
  ## write is removed only if it is a valid private regular file; an
  ## invalid temp (symlink/FIFO/hard link/wrong mode) is never touched.
  let tmp = path & ".tmp"
  let e = existsValidPrivate(tmp)
  if e.exists:
    if not e.valid: return false
    if unlink(tmp.cstring) != 0: return false
  elif not e.valid:
    return false
  let fd = open(tmp.cstring, O_WRONLY or O_CREAT or O_EXCL or ONoFollow or
                OCloseExec or O_NONBLOCK, 0o600.Mode)
  if fd < 0: return false
  var s: Stat
  var ok = fstat(fd, s) == 0 and validPrivateStat(s) and writeAllFd(fd, data)
  discard close(fd)
  if not ok:
    discard unlink(tmp.cstring); return false
  if cRename(tmp.cstring, path.cstring) != 0:
    discard unlink(tmp.cstring); return false
  fsyncParent(path)

proc parseState(data: string, origin: Origin): int64 =
  ## "observer-state-v1\norigin=oSynthetic\nseq=123\n"; -2 invalid, else seq.
  let lines = data.splitLines()
  if lines.len != 4 or lines[3].len != 0 or
     lines[0] != "observer-state-v1" or
     lines[1] != "origin=" & $origin or not lines[2].startsWith("seq="):
    return -2
  let raw = lines[2][4..^1]
  if raw.len == 0 or (raw.len > 1 and raw[0] == '0') or
     (raw.len > 2 and raw[0] == '-' and raw[1] == '0'):
    return -2
  try:
    result = parseBiggestInt(raw)
    if result < -1: return -2
  except CatchableError: return -2

proc scanLog(data: string, origin: Origin,
             stateSeq: int64): tuple[ok: bool, lastSeq: int64,
                                      validLen: int, partial: bool] =
  ## Validate complete lines. A trailing partial fragment is reported
  ## separately so crash recovery can distinguish it from corruption.
  result = (true, -1'i64, data.len, false)
  if data.len == 0: return
  var body = data
  if not data.endsWith("\n"):
    let cut = data.rfind('\n')
    body = if cut >= 0: data[0..cut] else: ""
    result.validLen = body.len
    result.partial = true
  if body.len == 0: return
  for line in body[0..^2].splitLines():
    let p = parseLine(line)
    if not p.ok or p.obs.origin != origin or
       p.obs.sequence <= result.lastSeq or p.obs.sequence > stateSeq:
      return (false, result.lastSeq, result.validLen, result.partial)
    result.lastSeq = p.obs.sequence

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
    case ensureStore(rt)
    of scTemporary: inc rt.dropped; return
    of scInvalid: inc rt.dropped; rt.healthy = false; return
    of scOk: discard
    let lockFd = openPrivate(rt.lockPath, O_RDWR)
    if lockFd < 0: inc rt.dropped; rt.healthy = false; return
    defer: discard close(lockFd)
    if not acquireLock(lockFd):
      inc rt.dropped; return
    defer: discard cFlock(lockFd, LockUn)
    # Re-validate under the lock: files may have been swapped while waiting.
    case ensureStore(rt)
    of scTemporary: inc rt.dropped; return
    of scInvalid: inc rt.dropped; rt.healthy = false; return
    of scOk: discard
    let stateExists = existsValidPrivate(rt.statePath).exists
    var stateSeq: int64
    if not stateExists:
      stateSeq = -1
    else:
      let stateData = readPathBounded(rt.statePath, 256)
      if stateData == "\x00invalid":
        inc rt.dropped; rt.healthy = false; return
      stateSeq = parseState(stateData, rt.origin)
      if stateSeq == -2:
        # Corrupt state is never reset: sequence must not resurrect.
        inc rt.dropped; rt.healthy = false; return
    if stateSeq == high(int64):
      inc rt.dropped; rt.healthy = false; return
    let logFd = openPrivate(rt.path, O_RDWR or O_APPEND)
    if logFd < 0: inc rt.dropped; rt.healthy = false; return
    defer: discard close(logFd)
    var data = readFdBounded(logFd, rt.maxBytes)
    if data == "\x00invalid":
      inc rt.dropped; rt.healthy = false; return
    let scan = scanLog(data, rt.origin, stateSeq)
    if not scan.ok:
      inc rt.dropped; rt.healthy = false; return
    if scan.partial:
      # Crash-interrupted append: the sequence was reserved in state
      # (stateSeq is ahead of the last complete line) but the line never
      # landed whole. Truncate only that fragment; anything else is
      # corruption and stays untouched.
      if stateSeq <= scan.lastSeq:
        inc rt.dropped; rt.healthy = false; return
      if ftruncate(logFd, Off(scan.validLen)) != 0 or fsync(logFd) != 0:
        inc rt.dropped; rt.healthy = false; return
      data = data[0..<scan.validLen]
    if not stateExists and data.len > 0:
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
    # Reserve the sequence crash-atomically before appending: a crash
    # leaves a gap, never a reused sequence.
    let newState = "observer-state-v1\norigin=" & $rt.origin &
                   "\nseq=" & $seq & "\n"
    if not publishAtomic(rt.statePath, newState):
      inc rt.dropped; return
    var rotated = false
    if data.len + line.len + 1 > rt.maxBytes:
      # Rotation publishes the whole bounded log atomically.
      var kept: seq[string]
      var total = line.len + 1
      if data.len > 0:
        let old = data[0..^2].splitLines()
        for i in countdown(old.len - 1, 0):
          if total + old[i].len + 1 > rt.maxBytes: break
          kept.insert(old[i], 0); total += old[i].len + 1
      let outData = (if kept.len > 0: kept.join("\n") & "\n" else: "") &
                    line & "\n"
      if not publishAtomic(rt.path, outData):
        inc rt.dropped; rt.healthy = false; return
      rotated = true
    else:
      # Normal path is a plain append, no whole-log rewrite.
      if not writeAllFd(logFd, line & "\n") or not fsyncParent(rt.path):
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
  if maxBytes < MinLogBytes or maxBytes > MaxLogBytes:
    result.healthy = false; inc result.dropped; return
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
  try:
    result = cacheGet(dir, m, now)
  except CacheError:
    rt.emit(ekInvalid, "cache", ocRejected, "invalid_input", "invalid", now,
            none(int64), some(elapsedUs(t0)), false)
    raise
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
    # The removed-entry count is not bytes; schema v1 has no count metric,
    # so bytes stays absent until an explicitly versioned count exists.
    rt.emit(ekGc, "cache", ocOk, "observed", "", now,
            none(int64), some(elapsedUs(t0)), result > 0)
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
