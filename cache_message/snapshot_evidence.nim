## Local adapter for the optional, pinned Floppy snapshot-answer cache.
## Distinct from FULL_TREE result cache. Never dispatches to an AI provider.
import std/[os, osproc, streams, strutils, strtabs, json, posix]
import cache_message

when not defined(linux):
  {.error: "snapshot evidence adapter requires Linux".}

const
  CacheExecutable {.strdefine.} = ""
  CacheExecutableSha256 {.strdefine.} = ""
  MaxInput = 256 * 1024
  MaxResult = 64 * 1024
  MaxExecutable = 16 * 1024 * 1024

type
  SnapshotScope* = enum syntheticSnapshot, publicSnapshot
  SnapshotCacheConfig* = object
    executable*, sha256*: string # trusted manager config, not request fields
  SnapshotEvidence* = object
    rawAnswer*: string # unchanged floppy.answer.v1 bytes
    answer*: JsonNode
    cacheStatus*: string # hit/miss/bypass
    readerExecutions*: int
  SnapshotEvidenceError* = object of CatchableError

proc refuse() {.noreturn.} =
  raise newException(SnapshotEvidenceError, "snapshot evidence unavailable or rejected")
proc require(ok: bool) =
  if not ok: refuse()
proc verifiedExecutable(config: SnapshotCacheConfig): string =
  result = config.executable
  require(result.isAbsolute and config.sha256.len == 64 and
    config.sha256.allCharsInSet({'0'..'9','a'..'f'}))
  var ancestor = ""
  for part in parentDir(result).split('/'):
    if part.len == 0: continue
    require(part notin [".",".."])
    ancestor &= "/" & part
    var st: Stat
    require(lstat(ancestor.cstring,st)==0 and S_ISDIR(st.st_mode) and
      (st.st_uid==0 or st.st_uid==geteuid()) and
      ((st.st_mode and Mode(0o022))==0 or (st.st_mode and Mode(0o1000))!=0))
  var st: Stat
  require(lstat(result.cstring,st)==0 and S_ISREG(st.st_mode) and st.st_nlink==1 and
    (st.st_uid==0 or st.st_uid==geteuid()) and (st.st_mode and Mode(0o022))==0 and
    st.st_size>0 and st.st_size<=MaxExecutable)
  require(sha256Hex(readFile(result))==config.sha256)
proc bounded(stream: Stream, limit: int): string =
  var buf: array[4096,char]
  while true:
    let n=stream.readData(addr buf[0],buf.len)
    if n<=0: break
    require(result.len+n<=limit)
    let old=result.len
    result.setLen(old+n)
    copyMem(addr result[old],addr buf[0],n)
proc field(node: JsonNode, name: string, kind: JsonNodeKind): JsonNode =
  require(node!=nil and node.kind==JObject and node.hasKey(name) and node[name].kind==kind)
  node[name]
proc verifyAnswer(rawInput, rawOutput: string): JsonNode =
  # The pinned cache has already validated bounded input before executing.
  # Independently verify the reader's provenance before forwarding evidence.
  let input=parseJson(rawInput)
  let body=field(input,"body",JString).getStr
  let digest=sha256Hex(body)
  result=parseJson(rawOutput)
  require(field(result,"schema",JString).getStr=="floppy.answer.v1" and
    field(result,"ok",JBool).getBool and not field(result,"fetch_performed",JBool).getBool and
    not field(result,"answer_generated",JBool).getBool and
    field(result,"view",JString).getStr=="answer" and
    field(result,"content_type",JString).getStr=="text/plain" and
    field(result,"source_url",JString).getStr==field(input,"url",JString).getStr and
    field(result,"source_bytes",JInt).getInt==body.len and
    field(result,"source_sha256",JString).getStr==digest and
    field(result,"extracted_text_sha256",JString).getStr==digest and
    field(result,"offsets",JString).getStr=="extracted text, UTF-8 bytes [start,end)")
  let evidence=field(result,"evidence",JArray)
  require(evidence.len<=4 and field(result,"evidence_found",JBool).getBool==(evidence.len>0))
  for item in evidence:
    let a=field(item,"start_byte",JInt).getInt
    let b=field(item,"end_byte",JInt).getInt
    require(a>=0 and b>a and b<=body.len and field(item,"text",JString).getStr==body[a..<b])
proc readSnapshotEvidence*(config: SnapshotCacheConfig, rawSnapshot: string,
                           scope: SnapshotScope): SnapshotEvidence =
  ## Explicit public/synthetic data only. Inputs are exact bytes, not a
  ## model prompt/response. The executable and SHA must be manager-controlled.
  try:
    require(rawSnapshot.len in 1..MaxInput)
    let exe=verifiedExecutable(config)
    let flag=if scope==publicSnapshot:"--public-snapshot" else:"--synthetic-snapshot"
    let childEnv=newStringTable(modeCaseSensitive)
    childEnv["LANG"]="C"
    let p=startProcess(exe,args=[flag],env=childEnv,options={})
    defer:p.close()
    var status:string
    try:
      p.inputStream.write(rawSnapshot)
      p.inputStream.close()
      result.rawAnswer=bounded(p.outputStream,MaxResult)
      status=bounded(p.errorStream,256)
      require(p.waitForExit()==0)
    except CatchableError:
      if p.running:p.terminate()
      raise
    case status.strip()
    of "cache_status=hit reader_executions=0":
      result.cacheStatus="hit";result.readerExecutions=0
    of "cache_status=miss reader_executions=1":
      result.cacheStatus="miss";result.readerExecutions=1
    of "cache_status=bypass reader_executions=1":
      result.cacheStatus="bypass";result.readerExecutions=1
    else: refuse()
    result.answer=verifyAnswer(rawSnapshot,result.rawAnswer)
  except CatchableError:refuse()

when isMainModule:
  try:
    let args=commandLineParams()
    require(args.len==1 and args[0] in ["--public-snapshot","--synthetic-snapshot"])
    var raw=""
    var buf:array[4096,char]
    while true:
      let n=stdin.readBuffer(addr buf[0],buf.len)
      if n<=0:break
      require(raw.len+n<=MaxInput)
      let old=raw.len
      raw.setLen(old+n)
      copyMem(addr raw[old],addr buf[0],n)
    let scope=if args[0]=="--public-snapshot":publicSnapshot else:syntheticSnapshot
    let answer=readSnapshotEvidence(SnapshotCacheConfig(executable:CacheExecutable,
      sha256:CacheExecutableSha256),raw,scope)
    stdout.write(answer.rawAnswer)
    stderr.writeLine("bridge_cache_status=" & answer.cacheStatus &
      " reader_executions=" & $answer.readerExecutions)
  except CatchableError:
    stderr.writeLine("snapshot evidence unavailable or rejected")
    quit(2)

