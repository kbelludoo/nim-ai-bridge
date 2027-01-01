import std/[os,osproc,strutils,tempfiles,posix,times,streams]
import ../cache_message
import ../fulltree_snapshot
var passed=0
proc check(ok:bool,name:string)=
  if not ok:echo "FAIL ",name;quit(1)
  inc passed;echo "ok ",passed," ",name
template refuses(name:string, body:untyped)=
  var did=false
  try:body
  except SnapshotError:did=true
  check(did,name)
let root=createTempDir("collector-clean-", "")
let work=root/"repo"
createDir(work)
proc git(args:seq[string]):string=
  let p=startProcess("git",workingDir=work,args=args,options={poUsePath,poStdErrToStdOut})
  defer:p.close()
  if p.waitForExit()!=0:quit("git test failed")
  p.outputStream.readAll()
discard git(@["init","-q"])
discard git(@["config","user.name","Fixture"])
discard git(@["config","user.email","fixture@example.invalid"])
writeFile(work/"data.txt","needle\nexample\n")
writeFile(work/".gitignore","ignored.tmp\n")
createDir(work/"nested")
writeFile(work/"nested"/"program.txt","fixture\n")
discard git(@["add","."])
discard git(@["commit","-qm","initial fixture"])
let base=git(@["rev-parse","HEAD"]).strip()
let p=Manifest(scope:"synthetic-local",repo:"synthetic/repo",base:base,
  purpose:"cache deterministic fixture",command:"git show HEAD:data.txt",
  environment:"fixture-only",compiler:"git local and nim 2.4.4",oracle:"exact byte equality",
  policy:"clean-only-v1",dependencies: @["git fixture"],flags: @["explicit"],
  inputs: @[NamedHash(name:"fixture",hash:sha256Hex("fixture"))])
let m=collectCleanFullTree(work,p)
check(m.entries.len==3,"clean tracked paths collected")
check(m.head==base and m.mergeBase==base,"actual HEAD and merge-base")
check(cacheKey(m)==cacheKey(collectCleanFullTree(work,p)),"snapshot repeat exact")
let c=root/"private-cache"
let fresh=git(@["show","HEAD:data.txt"])
discard cachePut(c,m,collectCleanFullTree(work,p),fresh,1000,60)
let hit=cacheGet(c,collectCleanFullTree(work,p),1001)
check(hit.found and hit.result==fresh and hit.replay,"real deterministic result replayed exactly")
writeFile(work/"data.txt","dirty")
refuses("unstaged content refused"): discard collectCleanFullTree(work,p)
discard git(@["checkout","--","data.txt"])
writeFile(work/"data.txt","staged")
discard git(@["add","data.txt"])
refuses("staged content refused"): discard collectCleanFullTree(work,p)
discard git(@["reset","-q","HEAD","data.txt"])
discard git(@["checkout","--","data.txt"])
setFilePermissions(work/"data.txt",{fpUserRead,fpUserWrite,fpUserExec,fpGroupRead,fpOthersRead})
refuses("unstaged mode refused"): discard collectCleanFullTree(work,p)
setFilePermissions(work/"data.txt",{fpUserRead,fpUserWrite,fpGroupRead,fpOthersRead})
discard git(@["update-index","--chmod=+x","data.txt"])
refuses("staged mode refused"): discard collectCleanFullTree(work,p)
discard git(@["reset","-q","HEAD","data.txt"])
writeFile(work/"untracked.txt","extra")
refuses("untracked file refused"): discard collectCleanFullTree(work,p)
removeFile(work/"untracked.txt")
writeFile(work/"ignored.tmp","extra")
refuses("ignored file refused"): discard collectCleanFullTree(work,p)
removeFile(work/"ignored.tmp")
createDir(work/"empty")
refuses("extra empty directory refused"): discard collectCleanFullTree(work,p)
removeDir(work/"empty")
createSymlink(work/"data.txt",work/"link")
refuses("symlink refused"): discard collectCleanFullTree(work,p)
removeFile(work/"link")
doAssert mkfifo((work/"fifo").cstring,Mode(0o600))==0
refuses("FIFO refused without blocking"): discard collectCleanFullTree(work,p)
removeFile(work/"fifo")
removeFile(work/"nested"/"program.txt")
refuses("missing tracked path refused"): discard collectCleanFullTree(work,p)
discard git(@["checkout","--","nested/program.txt"])
check(cacheKey(collectCleanFullTree(work,p))==cacheKey(m),"restored tree exact")
# Benchmark separately: the collector itself can cost more than short commands.
let start=epochTime()
var baseline=0
for i in 1..10:discard git(@["show","HEAD:data.txt"]);inc baseline
let baselineMs=(epochTime()-start)*1000
let warmStart=epochTime()
var hits=0
for i in 1..10:
  let h=cacheGet(c,collectCleanFullTree(work,p),1001)
  if h.found and h.result==fresh:inc hits
let warmMs=(epochTime()-warmStart)*1000
check(hits==10,"10 exact replays avoided target process")
echo "baseline process runs=",baseline," warm target runs=0; baseline ms=",baselineMs," verified warm ms=",warmMs
removeDir(root)
echo "ALL ",passed," CHECKS PASSED"
