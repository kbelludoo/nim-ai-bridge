## Exact local det_result cache (FULL_TREE only) and local mini messages.
## No network, no dispatch, no shell. Local trust only: the private
## directory (0700, no symlinks) is the boundary; a message allowlist is
## not authenticated identity.
import std/[algorithm, json, os, posix, strutils, tables, unicode]

const
  SchemaVersion* = 1
  MaxResultBytes* = 1_048_576
  MaxEntryBytes* = 2_097_152
  MaxBodyBytes* = 1024
  MaxPairsPerRound* = 3
  MaxFutureSkewSec* = 300

type
  CacheError* = object of CatchableError
  TreeEntry* = object
    path*, state*, mode*, contentHash*, symlinkTarget*, submoduleCommit*: string
  NamedHash* = object
    name*, hash*: string
  Manifest* = object
    scope*, repo*, tree*, head*, base*, mergeBase*: string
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

proc validateManifest*(m: Manifest) =
  ## Missing required proof => caller must miss / refuse put (fail-closed).
  if m.scope.len == 0 or m.repo.len == 0 or m.tree.len == 0 or m.head.len == 0 or
     m.base.len == 0 or m.compiler.len == 0 or m.oracle.len == 0 or m.policy.len == 0:
    fail("missing required manifest field")
  if m.entries.len == 0: fail("FULL_TREE manifest needs complete entries")
  if m.dependencies.len == 0 or m.flags.len == 0 or m.inputs.len == 0:
    fail("missing dependencies/flags/inputs proof")
  var seen = initTable[string, bool]()
  for e in m.entries:
    if e.path.len == 0 or e.path.startsWith("/") or e.path.contains("..") or
       e.path.contains('\0'): fail("bad path")
    if seen.hasKey(e.path): fail("duplicate path")
    seen[e.path] = true
    if e.state notin ["clean","staged","unstaged","staged_unstaged","untracked","absent"]:
      fail("bad entry state")
    if e.mode notin ["100644","100755","120000","160000","absent"]: fail("bad mode")
    case e.mode
    of "absent":
      if e.state != "absent" or e.contentHash.len != 0: fail("absent entry inconsistent")
    of "120000":
      if e.symlinkTarget.len == 0: fail("symlink without target")
    of "160000":
      if e.submoduleCommit.len == 0: fail("submodule without commit")
    else:
      if not isHex64(e.contentHash): fail("regular file needs sha256 content hash")
  for d in m.dependencies:
    if d.len == 0: fail("empty dependency")
  for i in m.inputs:
    if i.name.len == 0 or not isHex64(i.hash): fail("bad input hash")

proc canonicalManifest*(m: Manifest): string =
  validateManifest(m)
  result = frame("det_result") & frame($SchemaVersion) & frame("FULL_TREE")
  for v in [m.scope, m.repo, m.tree, m.head, m.base, m.mergeBase, m.compiler, m.oracle, m.policy]:
    result.add(frame(v))
  var entries = m.entries
  entries.sort(proc(a, b: TreeEntry): int = cmp(a.path, b.path))
  result.add(frame($entries.len))
  for e in entries:
    for v in [e.path, e.state, e.mode, e.contentHash, e.symlinkTarget, e.submoduleCommit]:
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

proc cacheKey*(m: Manifest): string = sha256Hex(canonicalManifest(m))

# --- private directory, OS lock, atomic immutable publication ---
proc ensurePrivateDir*(dir: string) =
  if dir.len == 0: fail("empty dir")
  if symlinkExists(dir): fail("private dir is a symlink")
  if not dirExists(dir):
    createDir(dir)
  if symlinkExists(dir): fail("private dir is a symlink")
  if chmod(dir.cstring, Mode(0o700)) != 0: fail("chmod 0700 failed")

proc flock(fd: cint, op: cint): cint {.importc, header: "<sys/file.h>".}
const LOCK_EX_C = 2.cint
const LOCK_UN_C = 8.cint
type FileLock = object
  fd: cint
proc acquireLock(dir: string): FileLock =
  let path = dir / ".lock"
  if symlinkExists(path): fail("lock is a symlink")
  let fd = posix.open(path.cstring, O_CREAT or O_RDWR, Mode(0o600))
  if fd < 0: fail("cannot open lock")
  if flock(fd, LOCK_EX_C) != 0:
    discard posix.close(fd); fail("flock failed")
  FileLock(fd: fd)
proc release(l: FileLock) =
  discard flock(l.fd, LOCK_UN_C); discard posix.close(l.fd)
template withLock(dir: string, body: untyped) =
  let lk = acquireLock(dir)
  try: body
  finally: release(lk)

proc fsyncDir(dir: string) =
  let fd = posix.open(dir.cstring, O_RDONLY)
  if fd >= 0:
    discard fsync(fd); discard posix.close(fd)

var tmpCounter {.global.}: int
proc publishImmutable(dir, finalName, content: string): bool =
  ## Returns true if published, false if an identical file already exists.
  ## Conflicting existing content raises; never overwrites.
  let finalPath = dir / finalName
  if symlinkExists(finalPath): fail("entry is a symlink")
  if fileExists(finalPath):
    if getFileSize(finalPath) > MaxEntryBytes: fail("existing entry too large")
    if readFile(finalPath) == content: return false
    fail("immutable entry conflict")
  inc tmpCounter
  let tmp = dir / (".tmp-" & $getpid() & "-" & $tmpCounter)
  let fd = posix.open(tmp.cstring, O_CREAT or O_EXCL or O_WRONLY, Mode(0o600))
  if fd < 0: fail("cannot create temp")
  try:
    var off = 0
    while off < content.len:
      let n = posix.write(fd, unsafeAddr content[off], content.len - off)
      if n <= 0: fail("write failed")
      off += n
    if fsync(fd) != 0: fail("fsync failed")
  finally:
    discard posix.close(fd)
  if link(tmp.cstring, finalPath.cstring) != 0:
    discard unlink(tmp.cstring)
    if fileExists(finalPath) and not symlinkExists(finalPath) and
       readFile(finalPath) == content: return false
    fail("publish conflict")
  discard unlink(tmp.cstring)
  fsyncDir(dir)
  true

proc manifestToJson(m: Manifest): JsonNode =
  result = %*{"scope": m.scope, "repo": m.repo, "tree": m.tree, "head": m.head,
    "base": m.base, "merge_base": m.mergeBase, "compiler": m.compiler,
    "oracle": m.oracle, "policy": m.policy, "dependencies": m.dependencies,
    "flags": m.flags, "entries": [], "inputs": []}
  for e in m.entries:
    result["entries"].add(%*{"path": e.path, "state": e.state, "mode": e.mode,
      "content_hash": e.contentHash, "symlink_target": e.symlinkTarget,
      "submodule_commit": e.submoduleCommit})
  for i in m.inputs: result["inputs"].add(%*{"name": i.name, "hash": i.hash})

proc cachePut*(dir: string, before, after: Manifest, res: string,
               now, ttl: int64): string =
  ## before/after snapshots must be identical: a tree that changed during
  ## execution is never cached. Returns the key.
  if ttl <= 0: fail("ttl must be positive")
  if res.len > MaxResultBytes: fail("result too large")
  let canonBefore = canonicalManifest(before)
  if canonBefore != canonicalManifest(after):
    fail("tree changed during execution; not caching")
  let key = sha256Hex(canonBefore)
  ensurePrivateDir(dir)
  let entry = %*{"schema": SchemaVersion, "kind": "det_result", "scope_kind": "FULL_TREE",
    "key": key, "manifest": manifestToJson(before), "result": res,
    "result_sha256": sha256Hex(res), "created_at": now, "expires_at": now + ttl,
    "provenance": "executed"}
  let content = $entry
  if content.len > MaxEntryBytes: fail("entry too large")
  withLock(dir):
    discard publishImmutable(dir, key & ".json", content)
  key

proc cacheGet*(dir: string, m: Manifest, now: int64): CacheHit =
  ## Any doubt (missing proof, corruption, symlink, expiry, backwards
  ## clock) is a miss. A hit is explicitly a replay, not a fresh execution.
  result = CacheHit(found: false, replay: true)
  var key: string
  try: key = cacheKey(m)
  except CacheError: return
  result.key = key
  if symlinkExists(dir) or not dirExists(dir): return
  let path = dir / (key & ".json")
  withLock(dir):
    if symlinkExists(path) or not fileExists(path): return
    if getFileSize(path) > MaxEntryBytes: return
    var node: JsonNode
    try: node = parseJson(readFile(path))
    except CatchableError: return
    try:
      if node["schema"].getInt() != SchemaVersion or node["kind"].getStr() != "det_result" or
         node["scope_kind"].getStr() != "FULL_TREE" or node["key"].getStr() != key: return
      let created = node["created_at"].getBiggestInt()
      let expires = node["expires_at"].getBiggestInt()
      if now < created or now >= expires: return   # backwards clock / TTL: fail-closed
      let res = node["result"].getStr()
      if res.len > MaxResultBytes or sha256Hex(res) != node["result_sha256"].getStr(): return
      # Stored manifest must hash back to the same key.
      let sm = node["manifest"]
      var stored = Manifest(scope: sm["scope"].getStr(), repo: sm["repo"].getStr(),
        tree: sm["tree"].getStr(), head: sm["head"].getStr(), base: sm["base"].getStr(),
        mergeBase: sm["merge_base"].getStr(), compiler: sm["compiler"].getStr(),
        oracle: sm["oracle"].getStr(), policy: sm["policy"].getStr())
      for d in sm["dependencies"]: stored.dependencies.add(d.getStr())
      for f in sm["flags"]: stored.flags.add(f.getStr())
      for e in sm["entries"]:
        stored.entries.add(TreeEntry(path: e["path"].getStr(), state: e["state"].getStr(),
          mode: e["mode"].getStr(), contentHash: e["content_hash"].getStr(),
          symlinkTarget: e["symlink_target"].getStr(),
          submoduleCommit: e["submodule_commit"].getStr()))
      for i in sm["inputs"]:
        stored.inputs.add(NamedHash(name: i["name"].getStr(), hash: i["hash"].getStr()))
      if cacheKey(stored) != key: return
      result.found = true; result.result = res
      result.createdAt = created; result.expiresAt = expires
    except CatchableError:
      result.found = false

proc cacheGc*(dir: string, now: int64): int =
  ## Removes expired/corrupt entries under the same lock. No stale-lock
  ## takeover: flock is released by the OS when a holder dies.
  if symlinkExists(dir) or not dirExists(dir): return 0
  withLock(dir):
    for kind, path in walkDir(dir):
      if kind != pcFile: continue
      let name = extractFilename(path)
      if name.startsWith(".tmp-"):
        removeFile(path); inc result; continue
      if not name.endsWith(".json"): continue
      var drop = false
      try:
        if getFileSize(path) > MaxEntryBytes: drop = true
        else:
          let node = parseJson(readFile(path))
          if now >= node["expires_at"].getBiggestInt() or
             now < node["created_at"].getBiggestInt(): drop = true
      except CatchableError: drop = true
      if drop: removeFile(path); inc result
    fsyncDir(dir)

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
  result = Message(version: n["version"].getInt(), id: n["id"].getStr(),
    thread: n["thread"].getStr(), replyTo: n["reply_to"].getStr(),
    sender: n["sender"].getStr(), recipient: n["recipient"].getStr(),
    timestamp: n["timestamp"].getBiggestInt(), ttl: n["ttl"].getBiggestInt(),
    kind: n["kind"].getStr(), body: n["body"].getStr(), scope: n["scope"].getStr())
  for r in n["refs"]:
    result.refs.add(RefHash(hash: r["hash"].getStr(), scope: r["scope"].getStr()))

proc appendMessage*(dir: string, m: Message, allowlist: seq[string],
                    knownRefs: seq[RefHash], now: int64): bool =
  ## Returns true if journaled, false if an identical duplicate already
  ## exists. Conflicting duplicate, bad reply, expired replay, unknown or
  ## out-of-scope ref, and exceeding 3 question/reply pairs all raise.
  ## Allowlist is local-trust bookkeeping, not authenticated identity.
  if m.version != SchemaVersion: fail("bad version")
  if not validId(m.id) or not validId(m.thread): fail("bad id/thread")
  if m.sender notin allowlist or m.recipient notin allowlist: fail("outside allowlist")
  if m.sender == m.recipient: fail("sender == recipient")
  if m.scope.len == 0: fail("missing scope")
  if m.kind notin ["question", "reply"]: fail("bad kind")
  if m.body.len > MaxBodyBytes: fail("body over 1024 bytes")
  if validateUtf8(m.body) != -1: fail("body not valid UTF-8")
  if m.ttl <= 0: fail("ttl must be positive")
  if m.timestamp > now + MaxFutureSkewSec: fail("timestamp too far in future")
  if now >= m.timestamp + m.ttl: fail("expired (replay after TTL rejected)")
  for r in m.refs:
    if not isHex64(r.hash): fail("ref is not a sha256 hash")
    if r.scope != m.scope: fail("ref scope mismatch")
    if r notin knownRefs: fail("ref unknown or out of scope")
  ensurePrivateDir(dir)
  let content = $messageToJson(m)
  withLock(dir):
    let path = dir / (sha256Hex(m.id) & ".json")
    if symlinkExists(path): fail("journal entry is a symlink")
    if fileExists(path):
      if readFile(path) == content: return false
      fail("conflicting duplicate id")
    # Scan journal for thread state.
    var questions, replies = 0
    var lastTs = int64.low
    var repliedTo: seq[string]
    var target: Message
    var targetFound = false
    for kind, p in walkDir(dir):
      if kind != pcFile or not p.endsWith(".json"): continue
      var old: Message
      try: old = messageFromJson(parseJson(readFile(p)))
      except CatchableError: fail("corrupt journal entry")
      if old.thread != m.thread: continue
      if old.scope != m.scope: fail("thread scope mismatch")
      lastTs = max(lastTs, old.timestamp)
      if old.kind == "question": inc questions
      else: inc replies; repliedTo.add(old.replyTo)
      if m.replyTo.len > 0 and old.id == m.replyTo:
        target = old; targetFound = true
    if m.timestamp < lastTs: fail("non-monotonic timestamp in thread")
    if m.kind == "question":
      if m.replyTo.len != 0: fail("question must not reply")
      if questions >= MaxPairsPerRound: fail("round limit: max 3 question/reply pairs")
    else:
      if not targetFound: fail("reply target not found")
      if target.kind != "question": fail("reply target is not a question")
      if target.sender != m.recipient or target.recipient != m.sender:
        fail("reply sender/recipient not swapped")
      if m.replyTo in repliedTo: fail("question already answered")
      if replies >= MaxPairsPerRound: fail("round limit: max 3 question/reply pairs")
    discard publishImmutable(dir, sha256Hex(m.id) & ".json", content)
  true
