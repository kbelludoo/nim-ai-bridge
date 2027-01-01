## Exact local det_result cache (FULL_TREE only) and local mini messages.
## No network, no dispatch, no shell. Local trust only: a marked private
## store (0700 dirs, 0600 files, no symlink ancestors) is the boundary;
## a message allowlist is not authenticated identity.
import std/[algorithm, json, os, posix, strutils, tables, unicode]

const
  SchemaVersion* = 2          # cache/store schema
  MessageVersion* = 1
  MaxResultBytes* = 1_048_576
  MaxEntryBytes* = 2_097_152
  MaxManifestBytes* = 1_048_576
  MaxBodyBytes* = 1024
  MaxMessageBytes* = 8192
  MaxPairsPerRound* = 3
  MaxMessagesPerThread* = 6
  MaxFutureSkewSec* = 300
  MaxTimestamp* = 4_102_444_800'i64   # 2100-01-01 UTC
  MaxTtlSec* = 2_592_000'i64          # 30 days
  MaxManifestEntries* = 10_000
  MaxDependencies* = 1_000
  MaxFlags* = 256
  MaxInputs* = 1_000
  MaxFieldBytes* = 512
  MaxPathBytes* = 1024
  MaxRefs* = 16
  MaxAllowlist* = 64
  MaxKnownRefs* = 256
  MaxScopeBytes* = 128
  MaxCacheEntries* = 256
  MaxCacheTotalBytes* = 67_108_864'i64
  MaxJournalEntries* = 256
  MaxJournalTotalBytes* = 4_194_304'i64
  MaxGcRemovePerCall* = 128
  MaxScanEntries* = 4096
  AbsentSentinel* = "ABSENT"

type
  CacheError* = object of CatchableError
  TreeEntry* = object
    path*, state*, mode*, contentHash*, stagedHash*, worktreeHash*: string
    symlinkTarget*, submoduleCommit*: string
  NamedHash* = object
    name*, hash*: string
  Manifest* = object
    scope*, repo*, tree*, head*, base*, mergeBase*, mergeBaseProof*: string
    purpose*, command*, environment*: string
    entries*: seq[TreeEntry]
    dependencies*: seq[string]
    compiler*: string
    flags*: seq[string]
    inputs*: seq[NamedHash]
    oracle*, policy*: string
  CacheHit* = object
    found*: bool
    result*: string
    key*: string
    createdAt*, expiresAt*: int64
    replay*: bool
  RefHash* = object
    hash*, scope*: string
  Message* = object
    version*: int
    id*, thread*, replyTo*, sender*, recipient*: string
    timestamp*, ttl*: int64
    kind*, body*, scope*: string
    refs*: seq[RefHash]

# --- SHA-256 (FIPS 180-4), vendored algorithm, standard vectors in tests ---
const K: array[64, uint32] = [
  0x428a2f98'u32,0x71374491'u32,0xb5c0fbcf'u32,0xe9b5dba5'u32,0x3956c25b'u32,0x59f111f1'u32,0x923f82a4'u32,0xab1c5ed5'u32,
  0xd807aa98'u32,0x12835b01'u32,0x243185be'u32,0x550c7dc3'u32,0x72be5d74'u32,0x80deb1fe'u32,0x9bdc06a7'u32,0xc19bf174'u32,
  0xe49b69c1'u32,0xefbe4786'u32,0x0fc19dc6'u32,0x240ca1cc'u32,0x2de92c6f'u32,0x4a7484aa'u32,0x5cb0a9dc'u32,0x76f988da'u32,
  0x983e5152'u32,0xa831c66d'u32,0xb00327c8'u32,0xbf597fc7'u32,0xc6e00bf3'u32,0xd5a79147'u32,0x06ca6351'u32,0x14292967'u32,
  0x27b70a85'u32,0x2e1b2138'u32,0x4d2c6dfc'u32,0x53380d13'u32,0x650a7354'u32,0x766a0abb'u32,0x81c2c92e'u32,0x92722c85'u32,
  0xa2bfe8a1'u32,0xa81a664b'u32,0xc24b8b70'u32,0xc76c51a3'u32,0xd192e819'u32,0xd6990624'u32,0xf40e3585'u32,0x106aa070'u32,
  0x19a4c116'u32,0x1e376c08'u32,0x2748774c'u32,0x34b0bcb5'u32,0x391c0cb3'u32,0x4ed8aa4a'u32,0x5b9cca4f'u32,0x682e6ff3'u32,
  0x748f82ee'u32,0x78a5636f'u32,0x84c87814'u32,0x8cc70208'u32,0x90befffa'u32,0xa4506ceb'u32,0xbef9a3f7'u32,0xc67178f2'u32]
func rotr(x: uint32, n: int): uint32 = (x shr n) or (x shl (32 - n))
proc sha256Hex*(data: string): string =
  var h: array[8, uint32] = [0x6a09e667'u32,0xbb67ae85'u32,0x3c6ef372'u32,0xa54ff53a'u32,
                             0x510e527f'u32,0x9b05688c'u32,0x1f83d9ab'u32,0x5be0cd19'u32]
  var msg = data
  let bitLen = uint64(data.len) * 8
  msg.add('\x80')
  while (msg.len mod 64) != 56: msg.add('\0')
  for i in countdown(7, 0): msg.add(char((bitLen shr (i * 8)) and 0xff))
  for chunk in countup(0, msg.len - 1, 64):
    var w: array[64, uint32]
    for i in 0 .. 15:
      w[i] = (uint32(ord(msg[chunk + i*4])) shl 24) or (uint32(ord(msg[chunk + i*4+1])) shl 16) or
             (uint32(ord(msg[chunk + i*4+2])) shl 8) or uint32(ord(msg[chunk + i*4+3]))
    for i in 16 .. 63:
      let s0 = rotr(w[i-15],7) xor rotr(w[i-15],18) xor (w[i-15] shr 3)
      let s1 = rotr(w[i-2],17) xor rotr(w[i-2],19) xor (w[i-2] shr 10)
      w[i] = w[i-16] + s0 + w[i-7] + s1
    var (a,b,c,d,e,f,g,hh) = (h[0],h[1],h[2],h[3],h[4],h[5],h[6],h[7])
    for i in 0 .. 63:
      let s1 = rotr(e,6) xor rotr(e,11) xor rotr(e,25)
      let ch = (e and f) xor ((not e) and g)
      let t1 = hh + s1 + ch + K[i] + w[i]
      let s0 = rotr(a,2) xor rotr(a,13) xor rotr(a,22)
      let maj = (a and b) xor (a and c) xor (b and c)
      let t2 = s0 + maj
      hh=g; g=f; f=e; e=d+t1; d=c; c=b; b=a; a=t1+t2
    h[0]+=a; h[1]+=b; h[2]+=c; h[3]+=d; h[4]+=e; h[5]+=f; h[6]+=g; h[7]+=hh
  result = ""
  for x in h: result.add(toHex(int64(x), 8).toLowerAscii())

proc frame(s: string): string = $s.len & ":" & s & "\n"
proc isHex64(s: string): bool =
  s.len == 64 and allCharsInSet(s, {'0'..'9','a'..'f'})
proc fail(msg: string) {.noreturn.} = raise newException(CacheError, msg)

proc checkField(name, v: string, maxLen = MaxFieldBytes) =
  if v.len == 0 or v.len > maxLen: fail("missing or oversized manifest field: " & name)
  for c in v:
    if ord(c) < 0x20 or ord(c) == 0x7f: fail("control character in field: " & name)
  if validateUtf8(v) != -1: fail("field not valid UTF-8: " & name)

proc validateManifest*(m: Manifest) =
  ## Missing required proof => caller must miss / refuse put (fail-closed).
  for (name, v) in [("scope", m.scope), ("repo", m.repo), ("tree", m.tree),
      ("head", m.head), ("base", m.base), ("mergeBase", m.mergeBase),
      ("mergeBaseProof", m.mergeBaseProof), ("purpose", m.purpose),
      ("command", m.command), ("environment", m.environment),
      ("compiler", m.compiler), ("oracle", m.oracle), ("policy", m.policy)]:
    checkField(name, v)
  if m.scope.len > MaxScopeBytes: fail("scope too long")
  # Merge-base proof must explicitly bind merge-base, base and head.
  if m.mergeBaseProof != "merge-base:" & m.mergeBase & ":" & m.base & ":" & m.head:
    fail("merge-base proof does not bind mergeBase/base/head")
  if m.entries.len == 0 or m.entries.len > MaxManifestEntries:
    fail("FULL_TREE entries missing or over bound")
  if m.dependencies.len == 0 or m.dependencies.len > MaxDependencies or
     m.flags.len == 0 or m.flags.len > MaxFlags or
     m.inputs.len == 0 or m.inputs.len > MaxInputs:
    fail("missing or oversized dependencies/flags/inputs proof")
  var seen = initTable[string, bool]()
  for e in m.entries:
    if e.path.len == 0 or e.path.len > MaxPathBytes or e.path.startsWith("/") or
       e.path.contains('\\'): fail("bad path")
    checkField("path", e.path, MaxPathBytes)
    for seg in e.path.split('/'):
      if seg.len == 0 or seg == "." or seg == "..": fail("bad path segment")
    if seen.hasKey(e.path): fail("duplicate path")
    seen[e.path] = true
    if e.state notin ["clean","staged","unstaged","staged_unstaged","untracked","absent"]:
      fail("bad entry state")
    if e.mode notin ["100644","100755","120000","160000","absent"]: fail("bad mode")
    if e.symlinkTarget.len > MaxPathBytes or e.submoduleCommit.len > MaxFieldBytes:
      fail("oversized symlink/submodule field")
    # The value the worktree side must prove, per mode.
    var worktreeValue: string
    case e.mode
    of "absent":
      if e.state != "absent" or e.contentHash != AbsentSentinel or
         e.stagedHash != AbsentSentinel or e.worktreeHash != AbsentSentinel or
         e.symlinkTarget.len != 0 or e.submoduleCommit.len != 0:
        fail("absent entry needs explicit ABSENT sentinels")
      continue
    of "120000":
      if e.symlinkTarget.len == 0 or e.submoduleCommit.len != 0 or
         not isHex64(e.contentHash): fail("symlink proof incomplete")
      checkField("symlinkTarget", e.symlinkTarget, MaxPathBytes)
      worktreeValue = e.contentHash
    of "160000":
      if e.submoduleCommit.len == 0 or e.symlinkTarget.len != 0 or
         not isHex64(e.contentHash): fail("submodule proof incomplete")
      checkField("submoduleCommit", e.submoduleCommit)
      worktreeValue = e.submoduleCommit
    else:
      if e.symlinkTarget.len != 0 or e.submoduleCommit.len != 0 or
         not isHex64(e.contentHash): fail("regular file proof incomplete")
      worktreeValue = e.contentHash
    if e.state == "absent": fail("absent state needs absent mode")
    # Separate staged/worktree proof: staged data can never hide behind
    # an unchanged worktree hash.
    let stagedOk = if e.mode == "160000":
        e.stagedHash == AbsentSentinel or
          (e.stagedHash.len > 0 and e.stagedHash.len <= MaxFieldBytes)
      else: e.stagedHash == AbsentSentinel or isHex64(e.stagedHash)
    let worktreeOk = if e.mode == "160000":
        e.worktreeHash == AbsentSentinel or
          (e.worktreeHash.len > 0 and e.worktreeHash.len <= MaxFieldBytes)
      else: e.worktreeHash == AbsentSentinel or isHex64(e.worktreeHash)
    if not stagedOk or not worktreeOk:
      fail("staged/worktree hash missing or malformed")
    if e.worktreeHash != worktreeValue:
      fail("worktree hash does not prove worktree content")
    case e.state
    of "clean", "staged":
      if e.stagedHash != worktreeValue: fail("clean/staged entry staged hash mismatch")
    of "unstaged", "staged_unstaged":
      if e.stagedHash == AbsentSentinel: fail("dirty entry needs staged proof")
    of "untracked":
      if e.stagedHash != AbsentSentinel: fail("untracked entry staged side must be ABSENT")
    else: discard
  var depSeen = initTable[string, bool]()
  for d in m.dependencies:
    checkField("dependency", d)
    if depSeen.hasKey(d): fail("duplicate dependency")
    depSeen[d] = true
  for f in m.flags: checkField("flag", f)
  var inSeen = initTable[string, bool]()
  for i in m.inputs:
    checkField("input name", i.name)
    if not isHex64(i.hash): fail("bad input hash")
    if inSeen.hasKey(i.name): fail("duplicate input")
    inSeen[i.name] = true

proc canonicalManifest*(m: Manifest): string =
  validateManifest(m)
  result = frame("det_result") & frame($SchemaVersion) & frame("FULL_TREE")
  for v in [m.scope, m.repo, m.tree, m.head, m.base, m.mergeBase,
            m.mergeBaseProof, m.purpose, m.command, m.environment,
            m.compiler, m.oracle, m.policy]:
    result.add(frame(v))
  var entries = m.entries
  entries.sort(proc(a, b: TreeEntry): int = cmp(a.path, b.path))
  result.add(frame($entries.len))
  for e in entries:
    for v in [e.path, e.state, e.mode, e.contentHash, e.stagedHash,
              e.worktreeHash, e.symlinkTarget, e.submoduleCommit]:
      result.add(frame(v))
  var deps = m.dependencies; deps.sort()
  result.add(frame($deps.len))
  for d in deps: result.add(frame(d))
  result.add(frame($m.flags.len))          # flag order is significant
  for f in m.flags: result.add(frame(f))
  var inputs = m.inputs
  inputs.sort(proc(a, b: NamedHash): int = cmp(a.name, b.name))
  result.add(frame($inputs.len))
  for i in inputs: result.add(frame(i.name)); result.add(frame(i.hash))
  if result.len > MaxManifestBytes: fail("canonical manifest over bound")

proc cacheKey*(m: Manifest): string = sha256Hex(canonicalManifest(m))

proc checkTimestamp(name: string, ts: int64) =
  if ts < 0 or ts > MaxTimestamp: fail("invalid " & name & " timestamp")
proc expiryOf(created, ttl: int64): int64 =
  checkTimestamp("created", created)
  if ttl <= 0 or ttl > MaxTtlSec: fail("invalid ttl")
  if created > MaxTimestamp - ttl: fail("expiry overflow")
  created + ttl

# --- marked private store: root + separate cache/ and journal/ dirs ---
# Existing directories are never chmodded and never adopted: a store is
# created by us (0700/0600, marker last) or it is refused.
const
  MarkerName = ".cache-message-store"
  LockName = ".lock"
  ClockName = ".clock-high-water"
  ClockTmpName = ".clock-high-water.tmp"
  ONoFollow = 0o400000.cint   # Linux O_NOFOLLOW

type Store = object
  root, cacheDir, journalDir: string

proc markerContent(kind: string): string =
  "cache_message_store\nschema=" & $SchemaVersion & "\nkind=" & kind & "\n"

proc lstatOrFail(path: string): Stat =
  if lstat(path.cstring, result) != 0: fail("cannot stat: " & path)
proc existsLstat(path: string): bool =
  var s: Stat
  lstat(path.cstring, s) == 0
proc isDirMode(m: Mode): bool = (int(m) and 0o170000) == 0o040000
proc isRegMode(m: Mode): bool = (int(m) and 0o170000) == 0o100000
proc isLinkMode(m: Mode): bool = (int(m) and 0o170000) == 0o120000

proc checkPrivateDir(path: string) =
  let s = lstatOrFail(path)
  if isLinkMode(s.st_mode) or not isDirMode(s.st_mode):
    fail("store path is not a real directory: " & path)
  if (int(s.st_mode) and 0o7777) != 0o700:
    fail("existing store directory is not private 0700 (refusing, no chmod): " & path)
  if s.st_uid != getuid(): fail("store directory owned by another user: " & path)

proc checkAncestors(absRoot: string) =
  ## No symlink component anywhere above (or at) the store root.
  var cur = ""
  for part in absRoot.split('/'):
    if part.len == 0: continue
    cur &= "/" & part
    var s: Stat
    if lstat(cur.cstring, s) != 0: continue   # not yet created tail
    if isLinkMode(s.st_mode): fail("symlink ancestor in store path: " & cur)

proc readRegularBounded(path: string, maxBytes: int64,
                        requirePrivate = true): string =
  # Open nonblocking before fstat: opening a FIFO read-only without
  # O_NONBLOCK can wait forever while the store lock is held.
  let fd = posix.open(path.cstring, O_RDONLY or ONoFollow or O_NONBLOCK)
  if fd < 0: fail("cannot open regular file: " & path)
  defer: discard posix.close(fd)
  var s: Stat
  if fstat(fd, s) != 0: fail("cannot fstat: " & path)
  if not isRegMode(s.st_mode): fail("not a regular file: " & path)
  if s.st_uid != getuid(): fail("file owned by another user: " & path)
  if requirePrivate and (int(s.st_mode) and 0o7777) != 0o600:
    fail("store file is not private 0600: " & path)
  if s.st_size < 0 or s.st_size > maxBytes: fail("store file over bound: " & path)
  result = newString(int(s.st_size))
  var off = 0
  while off < result.len:
    let n = posix.read(fd, addr result[off], result.len - off)
    if n <= 0: fail("short read: " & path)
    off += n

proc writeExclusive0600(path, content: string) =
  let fd = posix.open(path.cstring, O_CREAT or O_EXCL or O_WRONLY or ONoFollow,
                      Mode(0o600))
  if fd < 0: fail("cannot create store file: " & path)
  try:
    var off = 0
    while off < content.len:
      let n = posix.write(fd, unsafeAddr content[off], content.len - off)
      if n <= 0: fail("write failed: " & path)
      off += n
    if fsync(fd) != 0: fail("fsync failed: " & path)
  finally:
    discard posix.close(fd)

proc fsyncDir(dir: string) =
  let fd = posix.open(dir.cstring, O_RDONLY or ONoFollow or O_NONBLOCK)
  if fd < 0: fail("cannot open store directory: " & dir)
  defer: discard posix.close(fd)
  var s: Stat
  if fstat(fd, s) != 0 or not isDirMode(s.st_mode):
    fail("not a store directory: " & dir)
  if fsync(fd) != 0: fail("directory fsync failed: " & dir)

proc checkMarker(dir, kind: string) =
  let p = dir / MarkerName
  if readRegularBounded(p, 256) != markerContent(kind):
    fail("store marker mismatch in: " & dir)

proc validateStore(root: string): Store =
  checkAncestors(root)
  checkPrivateDir(root)
  checkMarker(root, "root")
  result = Store(root: root, cacheDir: root / "cache",
                 journalDir: root / "journal")
  checkPrivateDir(result.cacheDir); checkMarker(result.cacheDir, "cache")
  checkPrivateDir(result.journalDir); checkMarker(result.journalDir, "journal")
  discard readRegularBounded(root / ClockName, 64)
  discard readRegularBounded(root / LockName, 0)

proc mkdir0700(path: string): bool =
  ## True if we created it, false if it already existed.
  if posix.mkdir(path.cstring, Mode(0o700)) == 0: return true
  if errno == EEXIST: return false
  fail("cannot create directory: " & path)

proc createStore(root: string): Store =
  let parent = parentDir(root)
  if parent.len == 0 or not dirExists(parent):
    fail("store parent directory must already exist")
  checkAncestors(parent)
  if not mkdir0700(root):
    # Someone else is creating it, or it is an arbitrary existing dir.
    # Wait briefly only for a plausible in-progress creation (empty or
    # only our own partial names); anything else is refused at once.
    for attempt in 1 .. 100:
      if existsLstat(root / MarkerName): return validateStore(root)
      var foreign = false
      var s: Stat
      if lstat(root.cstring, s) == 0:
        if isLinkMode(s.st_mode) or not isDirMode(s.st_mode) or
           (int(s.st_mode) and 0o7777) != 0o700 or s.st_uid != getuid():
          fail("existing directory refused as store (no chmod, no adoption): " & root)
        for kind, p in walkDir(root):
          let n = extractFilename(p)
          if n notin ["cache", "journal", MarkerName, LockName, ClockName,
                      ClockTmpName]:
            foreign = true
      if foreign:
        fail("arbitrary existing directory refused as store: " & root)
      sleep(2)
    fail("store creation did not complete; refusing partial directory: " & root)
  # We created the root: build subdirs/files, root marker last.
  try:
    checkPrivateDir(root)
    for (sub, kind) in [("cache", "cache"), ("journal", "journal")]:
      let d = root / sub
      if not mkdir0700(d): fail("unexpected existing subdir: " & d)
      checkPrivateDir(d)
      writeExclusive0600(d / MarkerName, markerContent(kind))
      fsyncDir(d)
    writeExclusive0600(root / ClockName, "0\n")
    writeExclusive0600(root / LockName, "")
    writeExclusive0600(root / MarkerName, markerContent("root"))
    fsyncDir(root)
  except CatchableError:
    raise   # partial store stays unmarked and will be refused, fail-closed
  validateStore(root)

proc openStore(dir: string, create: bool): Store =
  if dir.len == 0: fail("empty store dir")
  let root = absolutePath(dir)
  checkAncestors(root)
  if existsLstat(root):
    # A marked store, or refuse. Never adopt/chmod an existing directory.
    var s: Stat
    discard lstat(root.cstring, s)
    if isLinkMode(s.st_mode) or not isDirMode(s.st_mode):
      fail("store path is not a real directory: " & root)
    if (int(s.st_mode) and 0o7777) != 0o700 or s.st_uid != getuid():
      fail("existing directory refused as store (no chmod, no adoption): " & root)
    if existsLstat(root / MarkerName):
      return validateStore(root)
    if not create:
      fail("unmarked existing directory refused as store: " & root)
    return createStore(root)   # waits for a concurrent creator, else refuses
  if not create: fail("store does not exist")
  createStore(root)

proc ensurePrivateDir*(dir: string) =
  ## Creates a marked private store, or validates an existing marked one.
  ## Arbitrary existing directories are refused, never chmodded/adopted.
  discard openStore(dir, create = true)

proc flock(fd: cint, op: cint): cint {.importc, header: "<sys/file.h>".}
proc renameC(oldPath, newPath: cstring): cint {.importc: "rename", header: "<stdio.h>".}
const LOCK_EX_C = 2.cint
const LOCK_UN_C = 8.cint
type FileLock = object
  fd: cint
proc acquireLock(store: Store): FileLock =
  let path = store.root / LockName
  discard readRegularBounded(path, 0)
  let fd = posix.open(path.cstring, O_RDWR or ONoFollow or O_NONBLOCK)
  if fd < 0: fail("cannot open lock")
  var s: Stat
  if fstat(fd, s) != 0 or not isRegMode(s.st_mode) or
     (int(s.st_mode) and 0o7777) != 0o600 or s.st_uid != getuid():
    discard posix.close(fd); fail("lock file invariant violated")
  if flock(fd, LOCK_EX_C) != 0:
    discard posix.close(fd); fail("flock failed")
  FileLock(fd: fd)
proc release(l: FileLock) =
  discard flock(l.fd, LOCK_UN_C); discard posix.close(l.fd)
template withStoreLock(store: Store, body: untyped) =
  let lk = acquireLock(store)
  try: body
  finally: release(lk)

# Durable monotonic wall-clock high-water mark, updated only under lock.
proc readHighWater(store: Store): int64 =
  let raw = readRegularBounded(store.root / ClockName, 64)
  if raw.len < 2 or raw[^1] != '\n': fail("corrupt clock high-water mark")
  let digits = raw[0 ..< raw.len - 1]
  if digits.len == 0 or not allCharsInSet(digits, {'0'..'9'}):
    fail("corrupt clock high-water mark")
  try: result = parseBiggestInt(digits)
  except CatchableError: fail("corrupt clock high-water mark")
  checkTimestamp("high-water", result)
  if $result & "\n" != raw: fail("non-canonical clock high-water mark")

proc writeHighWater(store: Store, value: int64) =
  let tmp = store.root / ClockTmpName
  if existsLstat(tmp):
    let s = lstatOrFail(tmp)
    if not isRegMode(s.st_mode): fail("clock temp is not a regular file")
    removeFile(tmp)
  writeExclusive0600(tmp, $value & "\n")
  if renameC(tmp.cstring, (store.root / ClockName).cstring) != 0:
    fail("cannot publish clock high-water mark")
  fsyncDir(store.root)

proc effectiveNow(store: Store, now: int64): int64 =
  ## Caller must hold the lock. Rollback never resurrects anything: the
  ## effective clock is max(now, durable high-water mark).
  checkTimestamp("now", now)
  let hw = readHighWater(store)
  if now > hw:
    writeHighWater(store, now)
    return now
  hw

var tmpCounter {.global.}: int
proc publishImmutable(dir, finalName, tmpPrefix, content: string): bool =
  ## True if published, false if identical file already exists.
  ## Conflicting existing content raises; never overwrites.
  let finalPath = dir / finalName
  if existsLstat(finalPath):
    if readRegularBounded(finalPath, MaxEntryBytes) == content: return false
    fail("immutable entry conflict")
  inc tmpCounter
  let tmp = dir / (tmpPrefix & $getpid() & "-" & $tmpCounter)
  writeExclusive0600(tmp, content)
  if link(tmp.cstring, finalPath.cstring) != 0:
    discard unlink(tmp.cstring)
    if existsLstat(finalPath) and
       readRegularBounded(finalPath, MaxEntryBytes) == content: return false
    fail("publish conflict")
  discard unlink(tmp.cstring)
  fsyncDir(dir)
  true

proc scanDir(dir: string): seq[tuple[name, path: string, size: int64, regular: bool]] =
  var names: seq[string]
  for kind, p in walkDir(dir):
    names.add(extractFilename(p))
    if names.len > MaxScanEntries: fail("store directory over scan bound")
  names.sort()
  for n in names:
    let p = dir / n
    let s = lstatOrFail(p)
    result.add((n, p, int64(s.st_size), isRegMode(s.st_mode)))

proc isCacheEntryName(n: string): bool =
  n.len == 4 + 64 + 5 and n.startsWith("det-") and n.endsWith(".json") and
    isHex64(n[4 ..< 68])
proc isCacheTempName(n: string): bool =
  n.startsWith(".det-tmp-") and n.len <= 64 and
    allCharsInSet(n, {'a'..'z','0'..'9','-','.'})
proc isJournalEntryName(n: string): bool =
  n.len == 4 + 64 + 5 and n.startsWith("msg-") and n.endsWith(".json") and
    isHex64(n[4 ..< 68])

proc manifestToJson(m: Manifest): JsonNode =
  result = %*{"scope": m.scope, "repo": m.repo, "tree": m.tree, "head": m.head,
    "base": m.base, "merge_base": m.mergeBase,
    "merge_base_proof": m.mergeBaseProof, "purpose": m.purpose,
    "command": m.command, "environment": m.environment,
    "compiler": m.compiler, "oracle": m.oracle, "policy": m.policy,
    "dependencies": m.dependencies, "flags": m.flags,
    "entries": [], "inputs": []}
  for e in m.entries:
    result["entries"].add(%*{"path": e.path, "state": e.state, "mode": e.mode,
      "content_hash": e.contentHash, "staged_hash": e.stagedHash,
      "worktree_hash": e.worktreeHash, "symlink_target": e.symlinkTarget,
      "submodule_commit": e.submoduleCommit})
  for i in m.inputs: result["inputs"].add(%*{"name": i.name, "hash": i.hash})

proc jStr(n: JsonNode, key: string): string =
  if n.kind != JObject or not n.hasKey(key) or n[key].kind != JString:
    fail("stored JSON field missing/not string: " & key)
  n[key].getStr()
proc jInt(n: JsonNode, key: string): int64 =
  if n.kind != JObject or not n.hasKey(key) or n[key].kind != JInt:
    fail("stored JSON field missing/not int: " & key)
  n[key].getBiggestInt()
proc jArr(n: JsonNode, key: string, maxLen: int): JsonNode =
  if n.kind != JObject or not n.hasKey(key) or n[key].kind != JArray or
     n[key].len > maxLen:
    fail("stored JSON field missing/not bounded array: " & key)
  n[key]

proc manifestFromJson(sm: JsonNode): Manifest =
  result = Manifest(scope: jStr(sm, "scope"), repo: jStr(sm, "repo"),
    tree: jStr(sm, "tree"), head: jStr(sm, "head"), base: jStr(sm, "base"),
    mergeBase: jStr(sm, "merge_base"),
    mergeBaseProof: jStr(sm, "merge_base_proof"),
    purpose: jStr(sm, "purpose"), command: jStr(sm, "command"),
    environment: jStr(sm, "environment"), compiler: jStr(sm, "compiler"),
    oracle: jStr(sm, "oracle"), policy: jStr(sm, "policy"))
  for d in jArr(sm, "dependencies", MaxDependencies):
    if d.kind != JString: fail("stored dependency not string")
    result.dependencies.add(d.getStr())
  for f in jArr(sm, "flags", MaxFlags):
    if f.kind != JString: fail("stored flag not string")
    result.flags.add(f.getStr())
  for e in jArr(sm, "entries", MaxManifestEntries):
    result.entries.add(TreeEntry(path: jStr(e, "path"), state: jStr(e, "state"),
      mode: jStr(e, "mode"), contentHash: jStr(e, "content_hash"),
      stagedHash: jStr(e, "staged_hash"), worktreeHash: jStr(e, "worktree_hash"),
      symlinkTarget: jStr(e, "symlink_target"),
      submoduleCommit: jStr(e, "submodule_commit")))
  for i in jArr(sm, "inputs", MaxInputs):
    result.inputs.add(NamedHash(name: jStr(i, "name"), hash: jStr(i, "hash")))

proc cachePut*(dir: string, before, after: Manifest, res: string,
               now, ttl: int64): string =
  ## before/after snapshots must be identical: a tree that changed during
  ## execution is never cached. Returns the key.
  checkTimestamp("now", now)
  let expires = expiryOf(now, ttl)
  if res.len > MaxResultBytes: fail("result too large")
  let canonBefore = canonicalManifest(before)
  if canonBefore != canonicalManifest(after):
    fail("tree changed during execution; not caching")
  let key = sha256Hex(canonBefore)
  let store = openStore(dir, create = true)
  let entry = %*{"schema": SchemaVersion, "kind": "det_result",
    "scope_kind": "FULL_TREE", "key": key, "manifest": manifestToJson(before),
    "result": res, "result_sha256": sha256Hex(res), "created_at": now,
    "expires_at": expires, "provenance": "executed"}
  let content = $entry
  if content.len > MaxEntryBytes: fail("entry too large")
  withStoreLock(store):
    let eff = effectiveNow(store, now)
    let finalName = "det-" & key & ".json"
    if eff != now:
      # Only a byte-identical idempotent re-put may proceed under rollback;
      # creating/backdating anything new is refused.
      let p = store.cacheDir / finalName
      if existsLstat(p) and readRegularBounded(p, MaxEntryBytes) == content and
         eff < expires:
        return key
      fail("clock rollback: refusing to backdate cache entry")
    var count = 0
    var total: int64 = 0
    var already = false
    for item in scanDir(store.cacheDir):
      if item.name == MarkerName: continue
      if not item.regular: fail("unexpected non-regular artifact in cache dir")
      total += item.size
      if isCacheEntryName(item.name):
        inc count
        if item.name == finalName: already = true
    if not already:
      if count >= MaxCacheEntries: fail("cache entry count bound reached")
      if total + content.len > MaxCacheTotalBytes:
        fail("cache total storage bound reached")
    discard publishImmutable(store.cacheDir, finalName, ".det-tmp-", content)
  key

proc cacheGet*(dir: string, m: Manifest, now: int64): CacheHit =
  ## Any doubt (missing proof, corruption, symlink, expiry, rollback) is a
  ## miss. An existing unmarked/non-private directory is refused outright.
  ## A hit is explicitly a replay, not a fresh execution.
  result = CacheHit(found: false, replay: true)
  checkTimestamp("now", now)
  var key: string
  try: key = cacheKey(m)
  except CacheError: return
  result.key = key
  let root = absolutePath(dir)
  if not existsLstat(root): return
  let store = openStore(dir, create = false)   # raises on arbitrary dirs
  let path = store.cacheDir / ("det-" & key & ".json")
  withStoreLock(store):
    let eff = effectiveNow(store, now)   # durable high-water; no resurrection
    if not existsLstat(path): return
    var raw: string
    try: raw = readRegularBounded(path, MaxEntryBytes)
    except CacheError: return
    var node: JsonNode
    try: node = parseJson(raw)
    except CatchableError: return
    try:
      if jInt(node, "schema") != SchemaVersion or
         jStr(node, "kind") != "det_result" or
         jStr(node, "scope_kind") != "FULL_TREE" or
         jStr(node, "key") != key or
         jStr(node, "provenance") != "executed": return
      let created = jInt(node, "created_at")
      let expires = jInt(node, "expires_at")
      checkTimestamp("created", created)
      checkTimestamp("expires", expires)
      if expires <= created or expires - created > MaxTtlSec: return
      if created > eff + MaxFutureSkewSec: return
      if eff < created or eff >= expires: return
      let res = jStr(node, "result")
      if res.len > MaxResultBytes or sha256Hex(res) != jStr(node, "result_sha256"):
        return
      if cacheKey(manifestFromJson(node["manifest"])) != key: return
      result.found = true; result.result = res
      result.createdAt = created; result.expiresAt = expires
    except CatchableError:
      result.found = false

proc cacheGc*(dir: string, now: int64): int =
  ## Removes at most MaxGcRemovePerCall expired/corrupt OWN cache artifacts
  ## (det-<sha256>.json entries and .det-tmp-* temps in the marked cache
  ## dir) under the store lock. Unrelated files and journal entries are
  ## never touched. Nonexistent store: 0. Unmarked existing dir: refused.
  checkTimestamp("now", now)
  let root = absolutePath(dir)
  if not existsLstat(root): return 0
  let store = openStore(dir, create = false)
  withStoreLock(store):
    let eff = effectiveNow(store, now)
    for item in scanDir(store.cacheDir):
      if result >= MaxGcRemovePerCall: break
      if not item.regular: continue          # symlinks/dirs: never delete
      var drop = false
      if isCacheTempName(item.name):
        drop = true                            # lock held: no live publisher
      elif isCacheEntryName(item.name):
        try:
          let node = parseJson(readRegularBounded(item.path, MaxEntryBytes,
                                                  requirePrivate = false))
          let created = jInt(node, "created_at")
          let expires = jInt(node, "expires_at")
          checkTimestamp("created", created)
          checkTimestamp("expires", expires)
          if jInt(node, "schema") != SchemaVersion or
             jStr(node, "kind") != "det_result" or
             jStr(node, "scope_kind") != "FULL_TREE" or
             item.name != "det-" & jStr(node, "key") & ".json" or
             expires <= created or expires - created > MaxTtlSec or
             created > eff + MaxFutureSkewSec or eff >= expires:
            drop = true
        except CatchableError:
          drop = true   # corrupt own-namespace entry remains removable
      else:
        continue        # unrelated file: preserved, always
      if drop:
        removeFile(item.path); inc result
    if result > 0: fsyncDir(store.cacheDir)

# --- mini messages: local journal only, never dispatched ---
proc validId(s: string): bool =
  s.len >= 1 and s.len <= 64 and
    allCharsInSet(s, {'a'..'z','A'..'Z','0'..'9','-','_','.'})
proc messageToJson(m: Message): JsonNode =
  result = %*{"version": m.version, "id": m.id, "thread": m.thread,
    "reply_to": m.replyTo, "sender": m.sender, "recipient": m.recipient,
    "timestamp": m.timestamp, "ttl": m.ttl, "kind": m.kind, "body": m.body,
    "scope": m.scope, "refs": []}
  for r in m.refs: result["refs"].add(%*{"hash": r.hash, "scope": r.scope})
proc messageFromJson(n: JsonNode): Message =
  result = Message(version: int(jInt(n, "version")), id: jStr(n, "id"),
    thread: jStr(n, "thread"), replyTo: jStr(n, "reply_to"),
    sender: jStr(n, "sender"), recipient: jStr(n, "recipient"),
    timestamp: jInt(n, "timestamp"), ttl: jInt(n, "ttl"),
    kind: jStr(n, "kind"), body: jStr(n, "body"), scope: jStr(n, "scope"))
  for r in jArr(n, "refs", MaxRefs):
    result.refs.add(RefHash(hash: jStr(r, "hash"), scope: jStr(r, "scope")))

proc validateMessageFields(m: Message) =
  if m.version != MessageVersion: fail("bad version")
  if not validId(m.id) or not validId(m.thread): fail("bad id/thread")
  if m.replyTo.len > 0 and not validId(m.replyTo): fail("bad reply_to")
  if not validId(m.sender) or not validId(m.recipient):
    fail("sender/recipient over field bound or malformed")
  if m.sender == m.recipient: fail("sender == recipient")
  checkField("scope", m.scope, MaxScopeBytes)
  if m.kind notin ["question", "reply"]: fail("bad kind")
  if m.body.len > MaxBodyBytes: fail("body over 1024 bytes")
  if validateUtf8(m.body) != -1: fail("body not valid UTF-8")
  discard expiryOf(m.timestamp, m.ttl)
  if m.refs.len > MaxRefs: fail("too many refs")
  var refSeen = initTable[string, bool]()
  for r in m.refs:
    if not isHex64(r.hash): fail("ref is not a sha256 hash")
    checkField("ref scope", r.scope, MaxScopeBytes)
    if r.scope != m.scope: fail("ref scope mismatch")
    if refSeen.hasKey(r.hash): fail("duplicate ref")
    refSeen[r.hash] = true

proc appendMessage*(dir: string, m: Message, allowlist: seq[string],
                    knownRefs: seq[RefHash], now: int64): bool =
  ## True if journaled, false if an identical duplicate already exists.
  ## Conflicting duplicate, bad/expired reply target, expired replay,
  ## clock rollback, unknown/out-of-scope ref, field/thread/total bounds
  ## and exceeding 3 question/reply pairs all raise. Allowlist is
  ## local-trust bookkeeping, not authenticated identity.
  checkTimestamp("now", now)
  validateMessageFields(m)
  if allowlist.len == 0 or allowlist.len > MaxAllowlist:
    fail("allowlist missing or over bound")
  var allowSeen = initTable[string, bool]()
  for a in allowlist:
    if not validId(a): fail("allowlist entry malformed")
    if allowSeen.hasKey(a): fail("duplicate allowlist entry")
    allowSeen[a] = true
  if m.sender notin allowlist or m.recipient notin allowlist:
    fail("outside allowlist")
  if knownRefs.len > MaxKnownRefs: fail("knownRefs over bound")
  var knownSeen = initTable[string, bool]()
  for r in knownRefs:
    if not isHex64(r.hash): fail("known ref is not a sha256 hash")
    checkField("known ref scope", r.scope, MaxScopeBytes)
    let k = r.hash & "\0" & r.scope
    if knownSeen.hasKey(k): fail("duplicate known ref")
    knownSeen[k] = true
  for r in m.refs:
    if r notin knownRefs: fail("ref unknown or out of scope")
  if m.timestamp > now + MaxFutureSkewSec: fail("timestamp too far in future")
  if now >= expiryOf(m.timestamp, m.ttl):
    fail("expired (replay after TTL rejected)")
  let content = $messageToJson(m)
  if content.len > MaxMessageBytes: fail("message entry over bound")
  let store = openStore(dir, create = true)
  withStoreLock(store):
    let eff = effectiveNow(store, now)
    if eff >= expiryOf(m.timestamp, m.ttl):
      fail("expired (replay after TTL)")
    let finalName = "msg-" & sha256Hex(m.id) & ".json"
    let path = store.journalDir / finalName
    if existsLstat(path):
      if readRegularBounded(path, MaxMessageBytes) == content: return false
      fail("conflicting duplicate id")
    if eff != now: fail("clock rollback: refusing message append")
    var questions, replies, threadCount, journalCount = 0
    var journalTotal: int64 = 0
    var lastTs = int64.low
    var repliedTo: seq[string]
    var target: Message
    var targetFound = false
    for item in scanDir(store.journalDir):
      if item.name == MarkerName: continue
      if not item.regular: fail("unexpected non-regular artifact in journal dir")
      journalTotal += item.size
      if not isJournalEntryName(item.name): continue  # unrelated: preserved
      inc journalCount
      var old: Message
      try:
        old = messageFromJson(parseJson(
          readRegularBounded(item.path, MaxMessageBytes)))
        validateMessageFields(old)
      except CatchableError:
        fail("corrupt journal entry")
      if item.name != "msg-" & sha256Hex(old.id) & ".json":
        fail("journal entry name/id mismatch")
      if old.thread != m.thread: continue
      if old.scope != m.scope: fail("thread scope mismatch")
      inc threadCount
      lastTs = max(lastTs, old.timestamp)
      if old.kind == "question": inc questions
      else: inc replies; repliedTo.add(old.replyTo)
      if m.replyTo.len > 0 and old.id == m.replyTo:
        target = old; targetFound = true
    if journalCount >= MaxJournalEntries: fail("journal entry count bound")
    if journalTotal + content.len > MaxJournalTotalBytes:
      fail("journal total storage bound")
    if threadCount >= MaxMessagesPerThread: fail("thread message bound")
    if m.timestamp < lastTs: fail("non-monotonic timestamp in thread")
    if m.kind == "question":
      if m.replyTo.len != 0: fail("question must not reply")
      if questions >= MaxPairsPerRound:
        fail("round limit: max 3 question/reply pairs")
    else:
      if not targetFound: fail("reply target not found")
      if target.kind != "question": fail("reply target is not a question")
      if target.sender != m.recipient or target.recipient != m.sender:
        fail("reply sender/recipient not swapped")
      if m.replyTo in repliedTo: fail("question already answered")
      # Expired target can never be answered, at reply timestamp or now,
      # and rollback is already refused above via the high-water mark.
      if m.timestamp >= expiryOf(target.timestamp, target.ttl) or
         now >= expiryOf(target.timestamp, target.ttl):
        fail("reply target expired")
      if replies >= MaxPairsPerRound:
        fail("round limit: max 3 question/reply pairs")
    discard publishImmutable(store.journalDir, finalName, ".msg-tmp-", content)
  true

