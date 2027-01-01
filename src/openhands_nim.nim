## OpenHands Cloud V1 client with separate read-only and runner credentials, official REST API. No browser cookie use.
import std/[os, httpclient, json, strutils, uri]

const Origin* = "https://app.all-hands.dev"
const MaxBody = 1024 * 1024

proc validId*(id: string): bool =
  id.len in 1..128 and id.allCharsInSet({'a'..'z','A'..'Z','0'..'9','-'})

proc summarize*(body: string): JsonNode =
  if body.len > MaxBody: raise newException(ValueError, "oversized response")
  let doc = parseJson(body)
  let items = if doc.kind == JObject: doc.getOrDefault("items") else: doc
  if items.isNil or items.kind != JArray:
    raise newException(ValueError, "invalid conversation response schema")
  result = %*{"count": items.len, "items": newJArray()}
  for item in items:
    if item.kind != JObject: raise newException(ValueError, "invalid item")
    let idNode = item.getOrDefault("id")
    if idNode.isNil or idNode.kind != JString or not validId(idNode.getStr):
      raise newException(ValueError, "invalid conversation id")
    var row = %*{"id":idNode.getStr, "sandbox_status":"unknown", "execution_status":"unknown"}
    # Avoid returning private conversation titles, repositories or content.
    for k in ["sandbox_status", "execution_status"]:
      let x = item.getOrDefault(k)
      if not x.isNil and x.kind == JString and x.getStr.len <= 64: row[k] = x
    result["items"].add(row)

proc loadKey(path: string): string =
  if path.len == 0 or not fileExists(path) or symlinkExists(path):
    raise newException(ValueError, "key file must exist and not be a symlink")
  when defined(posix):
    if getFilePermissions(path) * {fpGroupRead,fpGroupWrite,fpGroupExec,fpOthersRead,fpOthersWrite,fpOthersExec} != {}:
      raise newException(ValueError, "key file permissions must be private (0600)")
  if getFileSize(path) > 4096: raise newException(ValueError, "invalid key file size")
  result = readFile(path).strip
  if not result.startsWith("sk-oh-") or result.len > 512 or
      not result.allCharsInSet({'a'..'z','A'..'Z','0'..'9','-','_'}):
    raise newException(ValueError, "invalid OpenHands API key format")

proc makeClient(keyFile: string): HttpClient =
  let key = loadKey(keyFile)
  # Honor the execution environment's normal HTTPS proxy if configured.
  let proxyUrl = getEnv("https_proxy", getEnv("HTTPS_PROXY"))
  let exclusion = getEnv("no_proxy", getEnv("NO_PROXY")).toLowerAscii
  var useProxy = proxyUrl.len > 0
  for raw in exclusion.split(','):
    let host = raw.strip.strip(chars={'.'})
    if host in ["*", "app.all-hands.dev", "all-hands.dev"]: useProxy = false
  let proxy = if useProxy: newProxy(proxyUrl) else: nil
  result = newHttpClient(timeout=10000,maxRedirects=0,maxBodySize=MaxBody,proxy=proxy)
  result.headers = newHttpHeaders({"Authorization":"Bearer " & key,"Accept":"application/json","Content-Type":"application/json"})

proc requestStatus*(keyFile: string,id = ""): JsonNode =
  if id.len > 0 and not validId(id): raise newException(ValueError,"invalid ID")
  let client = makeClient(keyFile)
  defer: client.close()
  let path = if id.len == 0: "/api/v1/app-conversations/search?limit=1"
             else: "/api/v1/app-conversations?ids=" & encodeUrl(id)
  let resp = client.get(Origin & path)
  if resp.code != Http200: raise newException(IOError, "OpenHands HTTP " & $resp.code)
  result = summarize(resp.body)

proc summarizeStart*(body: string): JsonNode =
  if body.len > MaxBody: raise newException(ValueError,"oversized response")
  var doc=parseJson(body)
  if doc.kind == JArray:
    if doc.len != 1: raise newException(ValueError,"expected one start task")
    doc=doc[0]
  if doc.kind != JObject: raise newException(ValueError,"invalid start task")
  let id=doc.getOrDefault("id")
  let state=doc.getOrDefault("status")
  if id.isNil or id.kind != JString or not validId(id.getStr):
    raise newException(ValueError,"invalid start task id")
  if state.isNil or state.kind != JString or state.getStr.len>64:
    raise newException(ValueError,"invalid start state")
  result = %*{"start_task_id":id.getStr,"startup_status":state.getStr,"task_completed":false}
  let conv=doc.getOrDefault("app_conversation_id")
  if not conv.isNil and conv.kind == JString and validId(conv.getStr):
    result["conversation_id"] = conv

proc startTask*(keyFile, profile, prompt: string): JsonNode =
  if profile.strip.len==0 or profile.len>128:
    raise newException(ValueError,"set OH_LLM_PROFILE to a verified free profile")
  if prompt.strip.len==0 or prompt.len>65536:
    raise newException(ValueError,"prompt must have 1..65536 bytes")
  let client=makeClient(keyFile)
  defer: client.close()
  let body = %*{"llm_profile":profile,"initial_message":{"role":"user",
    "content":[{"type":"text","text":prompt}]}}
  # No retry on POST failure or ambiguous timeout. No repo mounted.
  let r=client.post(Origin & "/api/v1/app-conversations",body = $body)
  if r.code notin {Http200,Http201,Http202}: raise newException(IOError,"OpenHands HTTP " & $r.code)
  result=summarizeStart(r.body)

proc startStatus*(keyFile,id: string): JsonNode =
  if not validId(id): raise newException(ValueError,"invalid start task ID")
  let client=makeClient(keyFile)
  defer: client.close()
  let r=client.get(Origin & "/api/v1/app-conversations/start-tasks?ids=" & encodeUrl(id))
  if r.code != Http200: raise newException(IOError,"OpenHands HTTP " & $r.code)
  result=summarizeStart(r.body)

when isMainModule:
  let args=commandLineParams()
  try:
    if args.len==2 and args[0]=="start":
      if not fileExists(args[1]) or getFileSize(args[1])>65536:
        raise newException(ValueError,"invalid prompt file")
      echo startTask(getEnv("OH_RUNNER_KEY_FILE"),getEnv("OH_LLM_PROFILE"),readFile(args[1]))
    elif args.len==2 and args[0]=="start-status":
      echo startStatus(getEnv("OH_RUNNER_KEY_FILE"),args[1])
    elif args.len==0 or (args.len==1 and validId(args[0])):
      echo requestStatus(getEnv("OH_KEY_FILE"),if args.len==1:args[0] else:"")
    else:
      stderr.writeLine "Usage: openhands-nim [conversation-id] | start prompt-file | start-status start-task-id"
      quit(2)
  except CatchableError as e:
    stderr.writeLine "OpenHands request failed: " & e.msg
    quit(1)
