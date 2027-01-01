## Synthetic fixtures only. Run debug and release:
##   nim c -r tests/test_cache_message.nim
##   nim c -r -d:release tests/test_cache_message.nim
import std/[os, osproc, posix, strutils, times]
import ../cache_message

var passed = 0
proc check(cond: bool, name: string) =
  if not cond: echo "FAIL: ", name; quit(1)
  inc passed; echo "ok ", passed, " - ", name
template expectFail(name: string, body: untyped) =
  var raised = false
  try: body
  except CacheError: raised = true
  check(raised, name)

proc fixture(): Manifest =
  Manifest(scope: "synthetic-scope", repo: "synthetic/repo", tree: "tree1",
    head: "head1", base: "base1", mergeBase: "mb1",
    entries: @[
      TreeEntry(path: "src/a.nim", state: "clean", mode: "100644",
                contentHash: sha256Hex("a")),
      TreeEntry(path: "src/b.nim", state: "unstaged", mode: "100755",
                contentHash: sha256Hex("b")),
      TreeEntry(path: "link", state: "untracked", mode: "120000",
                symlinkTarget: "src/a.nim"),
      TreeEntry(path: "sub", state: "clean", mode: "160000",
                submoduleCommit: "subcommit1"),
      TreeEntry(path: "gone.nim", state: "absent", mode: "absent")],
    dependencies: @["dep-b", "dep-a"], compiler: "nim 2.4.4 synthetic",
    flags: @["-d:release", "--mm:orc"],
    inputs: @[NamedHash(name: "in1", hash: sha256Hex("in1"))],
    oracle: "synthetic-oracle", policy: "synthetic-policy")

# Worker mode for the multi-process concurrency check.
if paramCount() >= 2 and paramStr(1) == "worker-put":
  let m = fixture()
  discard cachePut(paramStr(2), m, m, "synthetic-result", 1000, 3600)
  quit(0)

let root = getTempDir() / ("cm-test-" & $getpid())
removeDir(root); createDir(root)
let cacheDir = root / "cache"
let m = fixture()

# SHA-256 standard vectors (FIPS 180-4 examples).
check(sha256Hex("") == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", "sha256 empty vector")
check(sha256Hex("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "sha256 abc vector")
check(sha256Hex("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq") ==
  "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1", "sha256 long vector")

# Framing: field-boundary shifts must change the key.
var f1 = fixture(); f1.scope = "ab"; f1.repo = "c"
var f2 = fixture(); f2.scope = "a"; f2.repo = "bc"
check(cacheKey(f1) != cacheKey(f2), "length framing separates field boundaries")

# Cold miss, put, warm hit marked as replay.
check(not cacheGet(cacheDir, m, 1000).found, "cold cache misses")
let key = cachePut(cacheDir, m, m, "synthetic-result", 1000, 3600)
let hit = cacheGet(cacheDir, m, 1001)
check(hit.found and hit.result == "synthetic-result" and hit.replay, "warm hit is replay")
check(hit.key == key, "hit key matches put key")
let info = getFileInfo(cacheDir)
check((info.permissions * {fpUserRead, fpUserWrite, fpUserExec}).card == 3 and
      (info.permissions * {fpGroupRead, fpOthersRead}).card == 0, "cache dir is 0700")

# Idempotent identical put; conflicting result for same key rejected.
discard cachePut(cacheDir, m, m, "synthetic-result", 1000, 3600)
check(true, "identical put idempotent")
expectFail("conflicting immutable entry rejected"):
  discard cachePut(cacheDir, m, m, "other-result", 1000, 3600)

# Every component alteration misses.
proc altered(name: string, mutate: proc(x: var Manifest)) =
  var x = fixture(); mutate(x)
  check(not cacheGet(cacheDir, x, 1001).found, "altered " & name & " misses")
altered("scope", proc(x: var Manifest) = x.scope = "other")
altered("tree", proc(x: var Manifest) = x.tree = "tree2")
altered("head", proc(x: var Manifest) = x.head = "head2")
altered("base", proc(x: var Manifest) = x.base = "base2")
altered("mergeBase", proc(x: var Manifest) = x.mergeBase = "mb2")
altered("dirty state", proc(x: var Manifest) = x.entries[0].state = "staged")
altered("mode", proc(x: var Manifest) = x.entries[0].mode = "100755")
altered("content", proc(x: var Manifest) = x.entries[0].contentHash = sha256Hex("z"))
altered("symlink target", proc(x: var Manifest) = x.entries[2].symlinkTarget = "src/b.nim")
altered("submodule", proc(x: var Manifest) = x.entries[3].submoduleCommit = "sub2")
altered("absent becomes present", proc(x: var Manifest) =
  x.entries[4] = TreeEntry(path: "gone.nim", state: "untracked", mode: "100644",
                           contentHash: sha256Hex("g")))
altered("dependency", proc(x: var Manifest) = x.dependencies = @["dep-a", "dep-c"])
altered("compiler", proc(x: var Manifest) = x.compiler = "nim other")
altered("flag order", proc(x: var Manifest) = x.flags = @["--mm:orc", "-d:release"])
altered("input", proc(x: var Manifest) = x.inputs[0].hash = sha256Hex("in2"))
altered("oracle", proc(x: var Manifest) = x.oracle = "other")
altered("policy", proc(x: var Manifest) = x.policy = "other")

# Missing proof: miss on get, refuse on put.
var noProof = fixture(); noProof.dependencies = @[]
check(not cacheGet(cacheDir, noProof, 1001).found, "missing proof misses")
expectFail("missing proof refuses put"):
  discard cachePut(cacheDir, noProof, noProof, "r", 1000, 60)
var emptyTree = fixture(); emptyTree.entries = @[]
expectFail("empty FULL_TREE refuses put"):
  discard cachePut(cacheDir, emptyTree, emptyTree, "r", 1000, 60)

# Tree changed during execution: not cached.
var changed = fixture(); changed.head = "head2"
expectFail("before/after mismatch refuses put"):
  discard cachePut(cacheDir, m, changed, "r", 1000, 60)

# TTL expiry and backwards clock fail closed.
check(not cacheGet(cacheDir, m, 1000 + 3600).found, "expired entry misses")
check(not cacheGet(cacheDir, m, 999).found, "backwards clock misses")

# Corruption and symlink entries miss; interrupted temp is ignored and GC'd.
let entryPath = cacheDir / (key & ".json")
let saved = readFile(entryPath)
writeFile(entryPath, "{corrupt")
check(not cacheGet(cacheDir, m, 1001).found, "corrupt entry misses")
writeFile(cacheDir / ".tmp-999-1", "partial")
check(cacheGc(cacheDir, 1001) >= 2, "gc removes corrupt entry and temp")
writeFile(entryPath, saved)
check(cacheGet(cacheDir, m, 1001).found, "restored entry hits again")
removeFile(entryPath)
createSymlink(root / "elsewhere", entryPath)
check(not cacheGet(cacheDir, m, 1001).found, "symlink entry misses")
removeFile(entryPath); writeFile(entryPath, saved)

# Oversized result refused.
expectFail("oversized result refused"):
  discard cachePut(cacheDir, m, m, repeat("x", MaxResultBytes + 1), 1000, 60)

# Multi-process concurrency: 8 identical puts, one entry, all succeed.
let concDir = root / "conc"
var procs: seq[Process]
for i in 1 .. 8:
  procs.add(startProcess(getAppFilename(), args = @["worker-put", concDir],
                         options = {poStdErrToStdOut}))
var allOk = true
for p in procs:
  if p.waitForExit() != 0: allOk = false
  p.close()
check(allOk, "8 concurrent identical puts succeed")
var entries = 0
for kind, path in walkDir(concDir):
  if kind == pcFile and path.endsWith(".json"): inc entries
check(entries == 1, "concurrency leaves exactly one entry")

# Benchmark: bytes and time only, no invented tokens.
let t0 = epochTime()
for i in 1 .. 200: discard cacheGet(cacheDir, m, 1001)
let hitMs = (epochTime() - t0) * 1000
echo "bench: 200 warm gets in ", hitMs.formatFloat(ffDecimal, 2),
     " ms; entry bytes=", getFileSize(entryPath), " result bytes=", "synthetic-result".len
check(hitMs < 5000, "warm get benchmark sane")

# --- mini messages ---
let msgDir = root / "msgs"
let allow = @["agent-a", "agent-b"]
let refOk = RefHash(hash: sha256Hex("evidence"), scope: "synthetic-scope")
proc msg(id, kind, sender, recipient, body: string, ts: int64,
         replyTo = "", refs: seq[RefHash] = @[]): Message =
  Message(version: 1, id: id, thread: "thread-1", replyTo: replyTo,
          sender: sender, recipient: recipient, timestamp: ts, ttl: 3600,
          kind: kind, body: body, scope: "synthetic-scope", refs: refs)

check(appendMessage(msgDir, msg("q1", "question", "agent-a", "agent-b",
      "synthetic question?", 1000, refs = @[refOk]), allow, @[refOk], 1000),
      "question journaled")
check(not appendMessage(msgDir, msg("q1", "question", "agent-a", "agent-b",
      "synthetic question?", 1000, refs = @[refOk]), allow, @[refOk], 1000),
      "identical duplicate idempotent")
expectFail("conflicting duplicate id rejected"):
  discard appendMessage(msgDir, msg("q1", "question", "agent-a", "agent-b",
    "different", 1000), allow, @[], 1000)
check(appendMessage(msgDir, msg("r1", "reply", "agent-b", "agent-a",
      "synthetic answer", 1001, replyTo = "q1"), allow, @[], 1001), "reply journaled")
expectFail("second reply to same question rejected"):
  discard appendMessage(msgDir, msg("r1b", "reply", "agent-b", "agent-a",
    "again", 1002, replyTo = "q1"), allow, @[], 1002)
expectFail("reply to missing target rejected"):
  discard appendMessage(msgDir, msg("rX", "reply", "agent-b", "agent-a",
    "x", 1002, replyTo = "nope"), allow, @[], 1002)
expectFail("sender outside allowlist rejected"):
  discard appendMessage(msgDir, msg("qX", "question", "mallory", "agent-b",
    "x", 1002), allow, @[], 1002)
expectFail("body over 1024 bytes rejected"):
  discard appendMessage(msgDir, msg("qBig", "question", "agent-a", "agent-b",
    repeat("x", 1025), 1002), allow, @[], 1002)
check(appendMessage(msgDir, msg("q2", "question", "agent-a", "agent-b",
      repeat("é", 512), 1003), allow, @[], 1003), "1024-byte UTF-8 body accepted")
expectFail("invalid UTF-8 rejected"):
  discard appendMessage(msgDir, msg("qBad", "question", "agent-a", "agent-b",
    "\xff\xfe", 1004), allow, @[], 1004)
expectFail("unknown ref rejected"):
  discard appendMessage(msgDir, msg("qRef", "question", "agent-a", "agent-b",
    "x", 1004, refs = @[RefHash(hash: sha256Hex("unknown"), scope: "synthetic-scope")]),
    allow, @[refOk], 1004)
expectFail("out-of-scope ref rejected"):
  discard appendMessage(msgDir, msg("qRef2", "question", "agent-a", "agent-b",
    "x", 1004, refs = @[RefHash(hash: refOk.hash, scope: "other-scope")]),
    allow, @[refOk], 1004)
expectFail("expired replay rejected"):
  discard appendMessage(msgDir, msg("qOld", "question", "agent-a", "agent-b",
    "x", 1000), allow, @[], 1000 + 3600)
expectFail("far-future timestamp rejected"):
  discard appendMessage(msgDir, msg("qFut", "question", "agent-a", "agent-b",
    "x", 100000), allow, @[], 1004)
# Fill the round: q3 is the third question, q4 exceeds 3 pairs.
check(appendMessage(msgDir, msg("q3", "question", "agent-a", "agent-b",
      "third?", 1005), allow, @[], 1005), "third question accepted")
expectFail("fourth question exceeds round limit"):
  discard appendMessage(msgDir, msg("q4", "question", "agent-a", "agent-b",
    "fourth?", 1006), allow, @[], 1006)

echo "ALL ", passed, " CHECKS PASSED"
