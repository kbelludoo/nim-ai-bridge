## Synthetic fixtures only. Run debug and release:
##   nim c -r tests/test_cache_message.nim
##   nim c -r -d:release tests/test_cache_message.nim
import std/[os, osproc, posix, strutils, times, monotimes]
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
    mergeBaseProof: "merge-base:mb1:base1:head1",
    purpose: "synthetic-test", command: "nim c -r synthetic",
    environment: "synthetic-env",
    entries: @[
      TreeEntry(path: "src/a.nim", state: "clean", mode: "100644",
                contentHash: sha256Hex("a"), stagedHash: sha256Hex("a"),
                worktreeHash: sha256Hex("a")),
      TreeEntry(path: "src/b.nim", state: "staged_unstaged", mode: "100755",
                contentHash: sha256Hex("b"), stagedHash: sha256Hex("b-staged"),
                worktreeHash: sha256Hex("b")),
      TreeEntry(path: "link", state: "untracked", mode: "120000",
                contentHash: sha256Hex("src/a.nim"), stagedHash: AbsentSentinel,
                worktreeHash: sha256Hex("src/a.nim"),
                symlinkTarget: "src/a.nim"),
      TreeEntry(path: "sub", state: "clean", mode: "160000",
                contentHash: sha256Hex("subcommit1"),
                stagedHash: "subcommit1", worktreeHash: "subcommit1",
                submoduleCommit: "subcommit1"),
      TreeEntry(path: "gone.nim", state: "absent", mode: "absent",
                contentHash: AbsentSentinel, stagedHash: AbsentSentinel,
                worktreeHash: AbsentSentinel)],
    dependencies: @["dep-b", "dep-a"], compiler: "nim 2.4.4 synthetic",
    flags: @["-d:release", "--mm:orc"],
    inputs: @[NamedHash(name: "in1", hash: sha256Hex("in1"))],
    oracle: "synthetic-oracle", policy: "synthetic-policy")

# Worker mode for the multi-process concurrency check.
if paramCount() >= 2 and paramStr(1) == "worker-put":
  let m = fixture()
  discard cachePut(paramStr(2), m, m, "synthetic-result", 1000, 3600)
  quit(0)

# Run each potentially blocking operation in its own process with a
# deadline enforced by the parent, so the regression cannot hang CI.
if paramCount() >= 2 and paramStr(1) in ["worker-fifo-miss", "worker-fifo-refuse", "worker-fifo-hit"]:
  let m = fixture()
  let operation = paramStr(1)
  try:
    let hit = cacheGet(paramStr(2), m, 1001)
    quit(if operation == "worker-fifo-miss" and not hit.found or
            operation == "worker-fifo-hit" and hit.found: 0 else: 2)
  except CacheError:
    quit(if operation == "worker-fifo-refuse": 0 else: 3)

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
altered("mergeBase", proc(x: var Manifest) =
  x.mergeBase = "mb2"; x.mergeBaseProof = "merge-base:mb2:base1:head1")
altered("purpose", proc(x: var Manifest) = x.purpose = "other")
altered("command", proc(x: var Manifest) = x.command = "nim other")
altered("environment", proc(x: var Manifest) = x.environment = "other-env")
altered("staged hash only", proc(x: var Manifest) =
  x.entries[1].stagedHash = sha256Hex("b-staged-2"))
altered("worktree hash only", proc(x: var Manifest) =
  x.entries[1].contentHash = sha256Hex("b2")
  x.entries[1].worktreeHash = sha256Hex("b2"))
altered("dirty state", proc(x: var Manifest) = x.entries[0].state = "staged")
altered("mode", proc(x: var Manifest) = x.entries[0].mode = "100755")
altered("content", proc(x: var Manifest) = x.entries[0].contentHash = sha256Hex("z"))
altered("symlink target", proc(x: var Manifest) = x.entries[2].symlinkTarget = "src/b.nim")
altered("submodule", proc(x: var Manifest) = x.entries[3].submoduleCommit = "sub2")
altered("absent becomes present", proc(x: var Manifest) =
  x.entries[4] = TreeEntry(path: "gone.nim", state: "untracked", mode: "100644",
                           contentHash: sha256Hex("g"),
                           stagedHash: AbsentSentinel,
                           worktreeHash: sha256Hex("g")))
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

var noPurpose = fixture(); noPurpose.purpose = ""
expectFail("missing purpose refuses put"):
  discard cachePut(cacheDir, noPurpose, noPurpose, "r", 1000, 60)
var noMbProof = fixture(); noMbProof.mergeBaseProof = ""
expectFail("missing merge-base proof refuses put"):
  discard cachePut(cacheDir, noMbProof, noMbProof, "r", 1000, 60)
var badMbProof = fixture(); badMbProof.mergeBaseProof = "merge-base:mbX:base1:head1"
expectFail("unbound merge-base proof refuses put"):
  discard cachePut(cacheDir, badMbProof, badMbProof, "r", 1000, 60)
var noStaged = fixture(); noStaged.entries[1].stagedHash = ""
expectFail("missing staged hash refuses put"):
  discard cachePut(cacheDir, noStaged, noStaged, "r", 1000, 60)

# Tree changed during execution: not cached.
var changed = fixture(); changed.head = "head2"
changed.mergeBaseProof = "merge-base:mb1:base1:head2"
expectFail("before/after mismatch refuses put"):
  discard cachePut(cacheDir, m, changed, "r", 1000, 60)

# Corruption/symlink miss; GC removes only own namespace artifacts and
# preserves unrelated files in root, cache dir and journal dir.
let entryPath = cacheDir / "cache" / ("det-" & key & ".json")
let saved = readFile(entryPath)
writeFile(entryPath, "{corrupt")
check(not cacheGet(cacheDir, m, 1001).found, "corrupt entry misses")
writeFile(cacheDir / "cache" / ".det-tmp-999-1", "partial")
writeFile(cacheDir / "unrelated.json", "{ \"not_a_cache_entry\": true }")
writeFile(cacheDir / "cache" / "unrelated.json", "{ \"not_a_cache_entry\": true }")
writeFile(cacheDir / "journal" / "unrelated.json", "{ \"not_a_cache_entry\": true }")
check(cacheGc(cacheDir, 1001) == 2, "gc removes only corrupt own entry and temp")
check(fileExists(cacheDir / "unrelated.json") and
      fileExists(cacheDir / "cache" / "unrelated.json") and
      fileExists(cacheDir / "journal" / "unrelated.json"),
      "gc preserves unrelated and journal files")
writeFile(entryPath, saved)
discard chmod(entryPath.cstring, Mode(0o600))
check(cacheGet(cacheDir, m, 1001).found, "restored entry hits again")
removeFile(entryPath)
createSymlink(root / "elsewhere", entryPath)
check(not cacheGet(cacheDir, m, 1001).found, "symlink entry misses")
check(cacheGc(cacheDir, 1001) == 0 and symlinkExists(entryPath),
      "gc never deletes symlink entry")
removeFile(entryPath); writeFile(entryPath, saved)
discard chmod(entryPath.cstring, Mode(0o600))

# FIFO poison: create only synthetic private stores; the worker must
# return before the deadline. A subsequent process must acquire the lock.
proc fifoWorker(op, dir: string): bool =
  let child = startProcess(getAppFilename(), args = @[op, dir],
                          options = {poParentStreams})
  defer: child.close()
  let deadline = getMonoTime() + initDuration(seconds = 3)
  var code = child.peekExitCode()
  while code == -1 and getMonoTime() < deadline:
    sleep(10)
    code = child.peekExitCode()
  if code == -1:
    child.kill()
    discard child.waitForExit()
    return false
  code == 0

let fifoDir = root / "fifo-store"
let fifoKey = cachePut(fifoDir, m, m, "safe payload", 1000, 300)
let fifoEntry = fifoDir / "cache" / ("det-" & fifoKey & ".json")
let fifoSaved = readFile(fifoEntry)
removeFile(fifoEntry)
check(mkfifo(fifoEntry.cstring, Mode(0o600)) == 0, "synthetic cache FIFO created")
check(fifoWorker("worker-fifo-miss", fifoDir), "FIFO entry misses before deadline")
var fifoStat: Stat
check(lstat(fifoEntry.cstring, fifoStat) == 0 and
      (int(fifoStat.st_mode) and 0o170000) == 0o010000 and
      cacheGc(fifoDir, 1001) == 0, "GC preserves FIFO, lock released")
removeFile(fifoEntry); writeFile(fifoEntry, fifoSaved)
discard chmod(fifoEntry.cstring, Mode(0o600))
check(fifoWorker("worker-fifo-hit", fifoDir), "restored entry hits without held lock")

for control in [".clock-high-water", ".lock", ".cache-message-store"]:
  let path = fifoDir / control
  let content = readFile(path)
  removeFile(path)
  check(mkfifo(path.cstring, Mode(0o600)) == 0, "synthetic control FIFO " & control)
  check(fifoWorker("worker-fifo-refuse", fifoDir), "FIFO control refused before deadline: " & control)
  check(lstat(path.cstring, fifoStat) == 0 and
        (int(fifoStat.st_mode) and 0o170000) == 0o010000, "FIFO control unchanged: " & control)
  removeFile(path); writeFile(path, content)
  discard chmod(path.cstring, Mode(0o600))
  check(fifoWorker("worker-fifo-hit", fifoDir), "restored control lets hit: " & control)

# TTL expiry + durable high-water: no resurrection after expiry/rewind.
let ttlDir = root / "ttl"
discard cachePut(ttlDir, m, m, "ttl-result", 1000, 10)
check(cacheGet(ttlDir, m, 1005).found, "entry hits inside TTL")
check(not cacheGet(ttlDir, m, 1011).found, "expired entry misses")
check(not cacheGet(ttlDir, m, 1005).found,
      "rewound clock does not resurrect expired entry")
expectFail("backdated put after high-water refused"):
  discard cachePut(ttlDir, m, m, "ttl-result", 1005, 10)
expectFail("zero ttl refused"):
  discard cachePut(ttlDir, m, m, "r", 2000, 0)
expectFail("oversized ttl refused"):
  discard cachePut(ttlDir, m, m, "r", 2000, MaxTtlSec + 1)
expectFail("negative timestamp refused"):
  discard cachePut(ttlDir, m, m, "r", -1, 10)
expectFail("expiry overflow refused"):
  discard cachePut(ttlDir, m, m, "r", MaxTimestamp, 10)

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
for kind, path in walkDir(concDir / "cache"):
  if kind == pcFile and extractFilename(path).startsWith("det-"): inc entries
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

# --- review negatives: dirs, GC bounds, storage bounds, reply expiry ---
let arbDir = root / "arbitrary"
createDir(arbDir)
writeFile(arbDir / "unrelated.json", "{ \"not_a_cache_entry\": true }")
discard chmod(arbDir.cstring, Mode(0o750))
expectFail("preexisting 0750 dir refused on put"):
  discard cachePut(arbDir, m, m, "r", 1000, 60)
expectFail("preexisting 0750 dir refused on get"):
  discard cacheGet(arbDir, m, 1000)
expectFail("preexisting 0750 dir refused on gc"):
  discard cacheGc(arbDir, 1000)
expectFail("preexisting 0750 dir refused on message"):
  discard appendMessage(arbDir, msg("qArb", "question", "agent-a", "agent-b",
    "x", 1000), allow, @[], 1000)
check((getFileInfo(arbDir).permissions * {fpGroupRead, fpGroupExec}).card == 2 and
      fileExists(arbDir / "unrelated.json"),
      "refused dir permissions and files untouched (no chmod)")
let arb700 = root / "arbitrary700"
createDir(arb700); discard chmod(arb700.cstring, Mode(0o700))
writeFile(arb700 / "foreign.txt", "x")
expectFail("unmarked existing 0700 dir refused"):
  discard cachePut(arb700, m, m, "r", 1000, 60)
let realParent = root / "real-parent"
createDir(realParent)
createSymlink(realParent, root / "link-parent")
expectFail("symlink ancestor refused"):
  discard cachePut(root / "link-parent" / "store", m, m, "r", 1000, 60)

# Bounded GC: at most MaxGcRemovePerCall own artifacts per call.
let gcDir = root / "gc"
discard cachePut(gcDir, m, m, "gc-result", 1000, 3600)
for i in 1 .. MaxGcRemovePerCall + 2:
  let p = gcDir / "cache" / ("det-" & sha256Hex("corrupt-" & $i) & ".json")
  writeFile(p, "{corrupt"); discard chmod(p.cstring, Mode(0o600))
writeFile(gcDir / "cache" / "unrelated.json", "{}")
check(cacheGc(gcDir, 1001) == MaxGcRemovePerCall, "gc removal is bounded")
check(cacheGc(gcDir, 1001) == 2, "gc second call removes remainder")
check(fileExists(gcDir / "cache" / "unrelated.json") and
      cacheGet(gcDir, m, 1001).found, "bounded gc preserves unrelated and valid")

# Cache count bound.
let fullDir = root / "full"
discard cachePut(fullDir, m, m, "full-result", 1000, 3600)
for i in 1 .. MaxCacheEntries - 1:
  let p = fullDir / "cache" / ("det-" & sha256Hex("filler-" & $i) & ".json")
  writeFile(p, "{}"); discard chmod(p.cstring, Mode(0o600))
var otherManifest = fixture(); otherManifest.scope = "other-scope"
expectFail("cache entry count bound refused"):
  discard cachePut(fullDir, otherManifest, otherManifest, "r", 1000, 60)

# Reply to expired target, and rollback after observing expiry.
let expDir = root / "reply-expiry"
var shortQ = msg("qShort", "question", "agent-a", "agent-b", "short?", 1000)
shortQ.ttl = 10
check(appendMessage(expDir, shortQ, allow, @[], 1000), "short question journaled")
expectFail("reply after target expiry rejected"):
  discard appendMessage(expDir, msg("rLate", "reply", "agent-b", "agent-a",
    "late", 1011, replyTo = "qShort"), allow, @[], 1011)
expectFail("reply with rewound clock rejected"):
  discard appendMessage(expDir, msg("rRewind", "reply", "agent-b", "agent-a",
    "rewind", 1005, replyTo = "qShort"), allow, @[], 1005)
var badTtlMsg = msg("qTtl", "question", "agent-a", "agent-b", "x", 2000)
badTtlMsg.ttl = MaxTtlSec + 1
expectFail("message oversized ttl rejected"):
  discard appendMessage(expDir, badTtlMsg, allow, @[], 2000)
var manyRefs: seq[RefHash]
for i in 1 .. MaxRefs + 1: manyRefs.add(refOk)
expectFail("too many refs rejected"):
  discard appendMessage(expDir, msg("qRefs", "question", "agent-a", "agent-b",
    "x", 2000, refs = manyRefs), allow, @[refOk], 2000)
var longScope = msg("qScope", "question", "agent-a", "agent-b", "x", 2000)
longScope.scope = repeat("s", MaxScopeBytes + 1)
expectFail("oversized scope rejected"):
  discard appendMessage(expDir, longScope, allow, @[], 2000)
expectFail("oversized sender rejected"):
  discard appendMessage(expDir, msg("qSender", "question",
    repeat("a", 65), "agent-b", "x", 2000), allow, @[], 2000)

# Journal count bound with valid synthetic messages.
let journalDir = root / "journal-full"
for i in 1 .. MaxJournalEntries:
  var q = msg("jq" & $i, "question", "agent-a", "agent-b", "x", 1000 + i)
  q.thread = "thread-" & $i
  discard appendMessage(journalDir, q, allow, @[], 1000 + i)
var overflowQ = msg("jq-overflow", "question", "agent-a", "agent-b", "x",
                    1000 + MaxJournalEntries + 1)
overflowQ.thread = "thread-overflow"
expectFail("journal entry count bound refused"):
  discard appendMessage(journalDir, overflowQ, allow, @[],
                        1000 + MaxJournalEntries + 1)

echo "ALL ", passed, " CHECKS PASSED"


