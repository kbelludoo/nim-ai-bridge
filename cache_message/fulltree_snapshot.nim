## Conservative first FULL_TREE collector for an isolated trusted Git checkout.
## Clean regular files only; all unknown/dirty/extra/tree types fail closed.
## No execution of project code, no filters, no shell, no network.
import std/[os, osproc, streams, strutils, strtabs, tables, algorithm, sets, posix]
import cache_message

const
  MaxFileBytes = 1_048_576
  MaxTreeBytes = 16_777_216
  MaxGitOutput = 4_194_304
  NoFollow = 0o400000.cint # Linux
  ModeMask = 0o170000
  RegularMode = 0o100000
  DirectoryMode = 0o040000
  MaxNames = MaxManifestEntries

type SnapshotError* = object of CatchableError
proc refuse(msg:string) {.noreturn.} = raise newException(SnapshotError,msg)

proc rawMode(p:string): int =
  var s: Stat
  if lstat(p.cstring,s)!=0: refuse("cannot stat snapshot path")
  int(s.st_mode)

proc cleanRoot(root:string):string =
  result=absolutePath(root)
  if result.len==0 or result[0]!='/' or result=="/": refuse("invalid root")
  var path=""
  for part in result.split('/'):
    if part.len==0: continue
    if part in [".",".."]: refuse("ambiguous root")
    path &= "/" & part
    if (rawMode(path) and ModeMask) != DirectoryMode: refuse("root ancestor must be real directory")
  if (rawMode(result/".git") and ModeMask) != DirectoryMode: refuse("require isolated normal Git directory")
  # Reject worktree/repository layouts or features not understood here.
  for forbidden in ["commondir", "gitdir", "info/sparse-checkout", "objects/info/alternates", "shallow"]:
    if fileExists(result/".git"/forbidden) or symlinkExists(result/".git"/forbidden):
      refuse("unsupported Git repository layout")

proc gitProcess(root:string,args:seq[string]): Process =
  # Use only installed system tools, not an executable from repository PATH.
  let git=if fileExists("/usr/local/bin/git"): "/usr/local/bin/git" else: "/usr/bin/git"
  let deadline="/usr/bin/timeout"
  if not fileExists(git) or not fileExists(deadline): refuse("Git/timeout unavailable")
  let env=newStringTable(modeCaseSensitive)
  env["PATH"]="/usr/bin:/bin"
  env["LANG"]="C"
  env["GIT_CONFIG_NOSYSTEM"]="1"
  env["GIT_CONFIG_GLOBAL"]="/dev/null"
  env["GIT_OPTIONAL_LOCKS"]="0"
  env["GIT_NO_LAZY_FETCH"]="1"
  env["GIT_NO_REPLACE_OBJECTS"]="1"
  env["GIT_TERMINAL_PROMPT"]="0"
  let fullArgs = @["-k","1s","10s",git,"--git-dir=" & root/".git","--work-tree=" & root,
    "-c","core.fsmonitor=false","-c","core.hooksPath=/dev/null",
    "-c","protocol.allow=never"] & args
  startProcess(deadline,workingDir=root,args=fullArgs,env=env,options={poStdErrToStdOut})

proc runGit(root:string,args:seq[string]): string =
  let p=gitProcess(root,args)
  defer:p.close()
  # Read bounded output. This collector is restricted to isolated local
  # repositories and simple read-only plumbing; no arbitrary user commands.
  var s = p.outputStream
  while not s.atEnd:
    let chunk=s.readStr(4096)
    if result.len+chunk.len>MaxGitOutput:
      p.terminate();discard p.waitForExit();refuse("Git output exceeds bound")
    result.add chunk
  if p.waitForExit()!=0: refuse("Git plumbing failed")

proc checkedOid(s:string):string =
  if s.len notin [40,64] or not allCharsInSet(s,{'0'..'9','a'..'f'}):
    refuse("invalid Git object id")
  s

proc validPath(s:string):bool =
  if s.len==0 or s.len>MaxPathBytes or s[0]=='/' or s.contains('\\'): return false
  for seg in s.split('/'):
    if seg.len==0 or seg in [".","..",".git"]: return false
  for c in s:
    if ord(c)<32 or ord(c)==127: return false
  true

proc sameStat(a,b:Stat):bool =
  a.st_dev==b.st_dev and a.st_ino==b.st_ino and
    a.st_mode==b.st_mode and a.st_size==b.st_size and
    a.st_mtim.tv_sec==b.st_mtim.tv_sec and a.st_mtim.tv_nsec==b.st_mtim.tv_nsec and
    a.st_ctim.tv_sec==b.st_ctim.tv_sec and a.st_ctim.tv_nsec==b.st_ctim.tv_nsec

proc readFileBounded(path:string,mode:string):tuple[content:string,stamp:Stat] =
  let fd=posix.open(path.cstring,O_RDONLY or O_NONBLOCK or NoFollow)
  if fd<0: refuse("cannot open worktree file")
  defer:discard posix.close(fd)
  var st:Stat
  if fstat(fd,st)!=0 or (int(st.st_mode) and ModeMask)!=RegularMode:
    refuse("worktree file not regular")
  let expectedMode = if mode=="100755": 0o755 else: 0o644
  if (int(st.st_mode) and 0o7777) != expectedMode:
    refuse("index/worktree mode or permission mismatch")
  if st.st_size<0 or st.st_size>MaxFileBytes:refuse("worktree file exceeds bound")
  result.content=newString(int(st.st_size))
  var off=0
  while off<result.content.len:
    let n=posix.read(fd,addr result.content[off],result.content.len-off)
    if n<=0:refuse("worktree read changed")
    off+=n
  # A file that grew during the read is not a stable snapshot.
  var extra:char
  if posix.read(fd,addr extra,1)!=0:refuse("worktree read changed")
  var after:Stat
  if fstat(fd,after)!=0 or not sameStat(st,after):
    refuse("file changed during read")
  result.stamp=after

# One Git process for all blobs. Send one known OID at a time and
# consume its exact declared binary length before sending another.
# This avoids pipe fill deadlocks and per-file process startup.
proc readBlob(p:Process,oid:string):string =
  p.inputStream.writeLine(oid)
  p.inputStream.flush()
  var header:string
  for i in 0..127:
    if p.outputStream.atEnd:refuse("missing blob header")
    let c=p.outputStream.readChar()
    if c=='\n':break
    header.add c
    if i==127:refuse("blob header exceeds bound")
  let fields=header.splitWhitespace()
  if fields.len!=3 or fields[0]!=oid or fields[1]!="blob":
    refuse("unexpected blob header")
  var size:int
  try:size=parseInt(fields[2])
  except ValueError:refuse("invalid blob size")
  if size<0 or size>MaxFileBytes:refuse("blob exceeds bound")
  result=p.outputStream.readStr(size)
  if result.len!=size or p.outputStream.readChar()!='\n':
    refuse("truncated Git blob")

type Node = tuple[mode,oid:string]
proc parseTree(s:string, index:bool):Table[string,Node] =
  result=initTable[string,Node]()
  for rec in s.split('\0'):
    if rec.len==0:continue
    let tab=rec.find('\t')
    if tab<0:refuse("invalid Git path record")
    let fields=rec[0..<tab].splitWhitespace()
    let name=rec[tab+1..^1]
    if fields.len!=3 or not validPath(name) or fields[0] notin ["100644","100755"]:
      refuse("unsupported tree/index path or mode")
    if (index and fields[2]!="0") or (not index and fields[1]!="blob"):
      refuse("unmerged index or non-blob")
    let oid=checkedOid(if index:fields[1] else:fields[2])
    if result.hasKey(name):refuse("duplicate path")
    result[name]=(fields[0],oid)
    if result.len>MaxNames:refuse("too many paths")
  if result.len==0:refuse("empty tree")

proc inventory(root:string, tracked:Table[string,Node]):seq[string] =
  var dirs = @[root]
  var names:seq[string]
  var visited=0
  var expectedDirs=initHashSet[string]()
  for key in tracked.keys:
    var p=parentDir(key)
    while p.len>0 and p!=".":
      expectedDirs.incl p
      p=parentDir(p)
  while dirs.len>0:
    let dir=dirs.pop()
    for kind,path in walkDir(dir,relative=false):
      if dir==root and extractFilename(path)==".git":continue
      inc visited
      if visited>MaxNames*2:refuse("too many filesystem paths")
      case kind
      of pcDir:
        if relativePath(path,root) notin expectedDirs:
          refuse("extra directory in worktree")
        dirs.add path
      of pcFile:
        let name=relativePath(path,root)
        if not validPath(name) or (rawMode(path) and ModeMask)!=RegularMode:
          refuse("non-regular worktree path")
        names.add name
        if names.len>MaxNames:refuse("too many worktree paths")
      else:refuse("symlink or unsupported path in worktree")
  names.sort()
  names

proc collectCleanFullTree*(root:string,provenance:Manifest):Manifest =
  ## Only caller-owned, isolated trusted repositories. Build inputs outside the
  ## tree (compiler, environment, dependencies, oracle) are explicit caller
  ## proofs. Refuses all dirty or extra paths, including ignored files.
  if provenance.entries.len!=0:refuse("collector owns manifest entries")
  let r=cleanRoot(root)
  let ids=runGit(r,@["rev-parse","HEAD","HEAD^{tree}"]).splitWhitespace()
  if ids.len!=2:refuse("invalid HEAD/tree evidence")
  let head=checkedOid(ids[0])
  let tree=checkedOid(ids[1])
  let base=checkedOid(provenance.base)
  let mergeBase=checkedOid(runGit(r,@["merge-base",base,head]).strip)
  var tracked=parseTree(runGit(r,@["ls-tree","-rz",head]),false)
  let index=parseTree(runGit(r,@["ls-files","--stage","-z"]),true)
  if tracked!=index:refuse("index differs from HEAD")
  let paths=inventory(r,tracked)
  if paths.len!=tracked.len:refuse("worktree path set differs from index")
  result=provenance
  result.head=head
  result.tree=tree
  result.mergeBase=mergeBase
  result.mergeBaseProof="merge-base:" & mergeBase & ":" & base & ":" & head
  var total=0
  var stamps=initTable[string,Stat]()
  let blobs=gitProcess(r,@["cat-file","--batch"])
  defer:
    if blobs.running:
      blobs.terminate()
      discard blobs.waitForExit()
    blobs.close()
  for path in paths:
    if not tracked.hasKey(path):refuse("untracked or ignored file")
    let node=tracked[path]
    let (content,stamp)=readFileBounded(r/path,node.mode)
    stamps[path]=stamp
    total+=content.len
    if total>MaxTreeBytes:refuse("tree bytes exceed bound")
    let blob=readBlob(blobs,node.oid)
    if blob!=content:refuse("worktree content differs from index")
    let h=sha256Hex(content)
    result.entries.add TreeEntry(path:path,state:"clean",mode:node.mode,
      contentHash:h,stagedHash:h,worktreeHash:h)
  blobs.inputStream.close()
  if blobs.waitForExit()!=0:refuse("Git blob reader failed")
  # Recheck index/tree/paths and per-file metadata, including inode and
  # nanosecond stamps. This detects ordinary mutations during collection,
  # not a lock or protection against a hostile concurrent writer.
  # Caller must run a second full snapshot after the deterministic operation.
  if head!=runGit(r,@["rev-parse","--verify","HEAD"]).strip or
    index!=parseTree(runGit(r,@["ls-files","--stage","-z"]),true) or paths!=inventory(r,tracked):
    refuse("snapshot changed during collection")
  for path in paths:
    var current:Stat
    if lstat((r/path).cstring,current)!=0 or not sameStat(stamps[path],current):
      refuse("worktree changed during collection")
  validateManifest(result)
