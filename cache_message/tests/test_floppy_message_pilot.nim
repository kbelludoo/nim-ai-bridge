## Synthetic-only offline integration. No calls to an AI provider or network.
import std/[os,osproc,streams,json,strutils,tempfiles,times]
import ../cache_message
import ../fulltree_snapshot
var passed=0
proc check(b:bool,n:string)=
  if not b:echo "FAIL ",n;quit(1)
  inc passed;echo "ok ",passed," ",n
if paramCount()!=1:quit("pass absolute path to audited Floppy build")
let floppy=absolutePath(paramStr(1))
if not fileExists(floppy):quit("missing Floppy executable")
let root=createTempDir("floppy-pilot-", "")
let work=root/"repo";createDir(work)
proc git(args:seq[string]):string=
  let p=startProcess("git",workingDir=work,args=args,options={poUsePath,poStdErrToStdOut})
  defer:p.close()
  result=p.outputStream.readAll()
  if p.waitForExit()!=0:quit("git fixture failed")
discard git(@["init","-q"])
discard git(@["config","user.name","Fixture"])
discard git(@["config","user.email","fixture@example.invalid"])
let body=repeat("Synthetic unrelated paragraph about trees and flowers.\n",450) &
  "Benchmark oraculo: teste passou 123 checks; latencia 42 ms.\n" &
  repeat("Synthetic filler about tables and windows.\n",100)
let q="Benchmark oraculo 123 checks 42 ms"
let request= $(%*{"url":"https://example.com/report.txt","http_status":newJNull(),
   "content_type":"text/plain; charset=utf-8","body":body,"view":"answer","query":q})
writeFile(work/"report.txt",body)
writeFile(work/"query.json",request)
discard git(@["add","."]);discard git(@["commit","-qm","synthetic Floppy fixture"])
let base=git(@["rev-parse","HEAD"]).strip
let compilerHash=sha256Hex(readFile(floppy))
let provenance=Manifest(scope:"synthetic-floppy",repo:"synthetic/fixture",base:base,
  purpose:"offline Floppy evidence only",command:"floppy --read",
  environment:"local isolated fixture, no network",compiler:compilerHash,
  oracle:"exact bytes/hash/offset and required terms",policy:"clean-only-v1",
  dependencies: @["audited-floppy-build:" & compilerHash],
  flags: @["--read"],inputs: @[NamedHash(name:"query.json",hash:sha256Hex(request))])
let cacheDir=root/"store"
proc runReader():string =
  let p=startProcess(floppy,workingDir=work,args= @["--read"],options={poStdErrToStdOut})
  defer:p.close()
  p.inputStream.write(request);p.inputStream.close()
  result=p.outputStream.readAll()
  if p.waitForExit()!=0:quit("Floppy reader failed")
proc evidencePacket(raw:string):string =
  let x=parseJson(raw)
  if not x["ok"].getBool or not x["evidence_found"].getBool or
    x["source_sha256"].getStr!=sha256Hex(body):quit("invalid reader evidence")
  var joined=""
  var e=newJArray()
  for item in x["evidence"]:
    let a=item["start_byte"].getInt
    let b=item["end_byte"].getInt
    let s=item["text"].getStr
    if a<0 or b<a or b>body.len or body[a..<b]!=s:quit("wrong byte offsets")
    joined.add s
    e.add(%*{"start_byte":a,"end_byte":b,"text":s})
  for term in ["123 checks","42 ms"]:
    if term notin joined:quit("evidence missing required term")
  result = $(%*{"source":"https://example.com/report.txt","source_sha256":sha256Hex(body),
     "query":q,"evidence":e,"answer_generated":false})
let start=epochTime()
var fresh=""
var baselineRuns=0
for i in 1..10:
  let got=runReader()
  if i==1:fresh=got
  elif got!=fresh:quit("Floppy nondeterministic result")
  inc baselineRuns
let coldMs=(epochTime()-start)*1000
let snapshot=collectCleanFullTree(work,provenance)
let actual=runReader()
check(actual==fresh,"11 real Floppy executions exactly equal")
let packet=evidencePacket(actual)
check(packet.len<body.len,"exact evidence packet smaller than full source")
let key=cachePut(cacheDir,snapshot,collectCleanFullTree(work,provenance),actual,1000,60)
check(key==cacheKey(snapshot),"cache manifest matches clean tracked input")
let startWarm=epochTime()
for i in 1..10:
  let m=collectCleanFullTree(work,provenance)
  let h=cacheGet(cacheDir,m,1001)
  check(h.found and h.replay and h.result==fresh and evidencePacket(h.result)==packet,
        "actual Floppy replay " & $i)
let warmMs=(epochTime()-startWarm)*1000
let evidenceHash=sha256Hex(packet)
let refOk=RefHash(hash:evidenceHash,scope:"synthetic-floppy")
let allowed= @["fixture-coordinator","fixture-reviewer"]
let question=Message(version:1,id:"q1",thread:"t1",sender:allowed[0],recipient:allowed[1],
  timestamp:1002,ttl:60,kind:"question",body:q,scope:"synthetic-floppy")
let answer=Message(version:1,id:"a1",thread:"t1",replyTo:"q1",sender:allowed[1],recipient:allowed[0],
  timestamp:1003,ttl:60,kind:"reply",body:"Exact evidence available",scope:"synthetic-floppy",refs: @[refOk])
check(appendMessage(cacheDir,question,allowed,@[refOk],1002),"local question journaled")
check(appendMessage(cacheDir,answer,allowed,@[refOk],1003),"local reply references evidence hash")
check(not appendMessage(cacheDir,answer,allowed,@[refOk],1003),"duplicate message idempotent")
check(not cacheGet(cacheDir,collectCleanFullTree(work,provenance),1061).found,"expiry refuses replay")
echo "SOURCE_BYTES=",body.len," PACKET_BYTES=",packet.len," reduction_pct=",100.0*(1-packet.len.float/body.len.float)
echo "FRESH_TARGET_RUNS=",baselineRuns," verified_warm_target_runs=0 cold_ms=",coldMs," warm_ms=",warmMs
echo "ALL ",passed," CHECKS PASSED"
removeDir(root)
