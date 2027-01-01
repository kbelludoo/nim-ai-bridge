## Read-only OpenHands Cloud V1 client, official REST API. No browser cookie use.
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

proc requestStatus*(keyFile: string, id = ""): JsonNode =
  if id.len > 0 and not validId(id): raise newException(ValueError, "invalid ID")
  let key = loadKey(keyFile)
  # Honor the execution environment's normal HTTPS proxy if configured.
  let proxyUrl = getEnv("https_proxy", getEnv("HTTPS_PROXY"))
  let exclusion = getEnv("no_proxy", getEnv("NO_PROXY")).toLowerAscii
  var useProxy = proxyUrl.len > 0
  for raw in exclusion.split(','):
    let host = raw.strip.strip(chars={'.'})
    if host in ["*", "app.all-hands.dev", "all-hands.dev"]: useProxy = false
  let proxy = if useProxy: newProxy(proxyUrl) else: nil
  var client = newHttpClient(timeout=10000,maxRedirects=0, maxBodySize=MaxBody, proxy=proxy)
  defer: client.close()
  client.headers = newHttpHeaders({"Authorization": "Bearer " & key,
                                   "Accept": "application/json"})
  let path = if id.len == 0: "/api/v1/app-conversations/search?limit=1"
             else: "/api/v1/app-conversations?ids=" & encodeUrl(id)
  let resp = client.get(Origin & path)
  if resp.code != Http200: raise newException(IOError, "OpenHands HTTP " & $resp.code)
  result = summarize(resp.body)

when isMainModule:
  let args = commandLineParams()
  if args.len > 1 or (args.len == 1 and not validId(args[0])):
    stderr.writeLine "Usage: OH_KEY_FILE=/private/key openhands-nim [conversation-id]"
    quit(2)
  try: echo requestStatus(getEnv("OH_KEY_FILE"), if args.len == 1: args[0] else: "")
  except CatchableError as e:
    stderr.writeLine "OpenHands request failed: " & e.msg
    quit(1)
