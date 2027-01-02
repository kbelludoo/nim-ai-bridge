## Actual Floppy/cache integration with local mini message references; no providers.
import std/[os, osproc, streams, strutils, strtabs, json, tempfiles]
import ../snapshot_evidence
import ../cache_message
var passed=0
proc check(ok:bool,name:string) =
  if not ok:quit("FAIL " & name)
  inc passed
  echo "PASS ", name
if paramCount()!=3:quit("pass audited cache executable, its SHA, audited reader")
let cfg=SnapshotCacheConfig(executable:absolutePath(paramStr(1)),sha256:paramStr(2))
let reader=absolutePath(paramStr(3))
proc direct(raw:string):string =
  let env=newStringTable(modeCaseSensitive)
  env["LANG"]="C"
  let p=startProcess(reader,args=["--read"],env=env,options={poStdErrToStdOut})
  defer:p.close()
  p.inputStream.write(raw);p.inputStream.close()
  result=p.outputStream.readAll()
  if p.waitForExit()!=0:quit("direct reader fixture failed")
proc fixture(url,body,query:string):string =
  $(%*{"url":url,"body":body,"content_type":"text/plain","view":"answer","query":query})
let q="amber fruit evidence"
let syn=fixture("https://public.example/benchmark",repeat("Synthetic public fixture about tables and windows.\n",1600) &
  "Final amber fruit evidence is verified.",q)
let sc=readSnapshotEvidence(cfg,syn,syntheticSnapshot)
let sw=readSnapshotEvidence(cfg,syn,syntheticSnapshot)
check(sc.cacheStatus=="miss" and sc.readerExecutions==1,"synthetic cold actual reader")
check(sw.cacheStatus=="hit" and sw.readerExecutions==0,"synthetic warm skipped reader")
check(sc.rawAnswer==sw.rawAnswer and sc.rawAnswer==direct(syn) and sw.answer["evidence_found"].getBool,
  "synthetic evidence identical to actual direct reader")
let pub=fixture("https://github.com/kbelludoo/FloppyURL-Nim/blob/de33b3631e53f1c804167bbbb97ef41d728311ef/src/sha256.nim",
  "## SHA-256 implementation in pure Nim (RFC 6234)\n## Zero external dependencies.",
  "SHA-256 pure Nim dependencies")
let pc=readSnapshotEvidence(cfg,pub,publicSnapshot)
let pw=readSnapshotEvidence(cfg,pub,publicSnapshot)
check(pc.cacheStatus=="miss" and pc.readerExecutions==1,"public source cold actual reader")
check(pw.cacheStatus=="hit" and pw.readerExecutions==0,"public source warm skipped reader")
check(pc.rawAnswer==pw.rawAnswer and pw.rawAnswer==direct(pub) and pw.answer["evidence_found"].getBool,
  "public exact source excerpt evidence identical")
var refused=false
try:discard readSnapshotEvidence(cfg,pub,syntheticSnapshot)
except SnapshotEvidenceError:refused=true
check(refused,"scope mismatch refused")
refused=false
try:discard readSnapshotEvidence(SnapshotCacheConfig(executable:cfg.executable,sha256:repeat("0",64)),syn,syntheticSnapshot)
except SnapshotEvidenceError:refused=true
check(refused,"wrong executable pin refused")
let invalid=fixture("http://127.0.0.1/","Synthetic private-host negative","evidence")
refused=false
try:discard readSnapshotEvidence(cfg,invalid,syntheticSnapshot)
except SnapshotEvidenceError:refused=true
check(refused,"private host refused")
# An explicit local reference to validated snapshot output, NOT a FULL_TREE cache put.
let root=createTempDir("snapshot-evidence-journal-", "")
let agents = @["fixture-coordinator","fixture-reviewer"]
let refOk=RefHash(hash:sha256Hex(sw.rawAnswer),scope:"synthetic-snapshot-evidence")
let question=Message(version:1,id:"snap-q",thread:"snap-t",sender:agents[0],recipient:agents[1],
  timestamp:1002,ttl:60,kind:"question",body:q,scope:refOk.scope)
let reply=Message(version:1,id:"snap-a",thread:"snap-t",replyTo:"snap-q",sender:agents[1],recipient:agents[0],
  timestamp:1003,ttl:60,kind:"reply",body:"Verified public evidence available",scope:refOk.scope,refs: @[refOk])
let journal=root/"journal-store"
check(appendMessage(journal,question,agents,@[refOk],1002),"local question journaled")
check(appendMessage(journal,reply,agents,@[refOk],1003),"local reply references exact snapshot evidence hash")
check(not appendMessage(journal,reply,agents,@[refOk],1003),"duplicate message idempotent")
echo "SOURCE_BYTES=",parseJson(syn)["body"].getStr.len," EVIDENCE_RESULT_BYTES=",sw.rawAnswer.len
echo "ACTUAL_READER_EXECUTIONS=",sc.readerExecutions+sw.readerExecutions+pc.readerExecutions+pw.readerExecutions,
  " CACHE_HITS=2 (excludes independent direct verification)"
echo "ALL ",passed," CHECKS PASSED"


removeDir(root)
