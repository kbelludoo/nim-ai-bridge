## Kilo AI Gateway client. Public/synthetic prompts only; explicit free model.
import std/[httpclient,json,os,strutils,times,base64]
import kilo_device

const Origin* = "https://ai-gateway.kilo.ai/api/v1"
const MaxBody = 8 * 1024 * 1024
const AllowedModel* = "upstage/solar-mini-4-5-free"

proc isFreeModel*(catalog: JsonNode, model: string): bool =
  if model != AllowedModel or catalog.kind != JObject: return false
  let rows = catalog.getOrDefault("data")
  if rows.isNil or rows.kind != JArray: return false
  var count = 0
  for row in rows:
    if row.kind != JObject or row{"id"}.getStr != model: continue
    inc count
    if not row{"isFree"}.getBool: return false
    let pricing = row.getOrDefault("pricing")
    if pricing.isNil or pricing.kind != JObject: return false
    for k in ["prompt", "completion", "request"]:
      if not pricing.hasKey(k): return false
    for _, charge in pricing:
      if charge.kind != JString or charge.getStr != "0": return false
  count == 1

proc privateAccessToken(path: string): string =
  let dir=parentDir(path)
  if fileExists(dir/"grant.inflight") or symlinkExists(dir/"grant.inflight") or
     fileExists(dir/"grant.new") or symlinkExists(dir/"grant.new"):
    raise newException(ValueError,"grant transaction pending; stop")
  if not fileExists(path) or symlinkExists(path) or getFileSize(path)>65536:
    raise newException(ValueError,"valid private grant file required")
  when defined(posix):
    if getFilePermissions(path)*{fpGroupRead,fpGroupWrite,fpGroupExec,
      fpOthersRead,fpOthersWrite,fpOthersExec}!={}:
      raise newException(ValueError,"private grant file mode 0600 required")
  let grant=parseJson(readFile(path))
  if not validTokenResponse(grant):
    raise newException(ValueError,"personal inference grant required")
  result=grant["access_token"].getStr
  var frag=result.split('.')[1].replace('-','+').replace('_','/')
  while frag.len mod 4 != 0:frag.add('=')
  let claims=parseJson(decode(frag))
  if claims{"exp"}.getInt <= getTime().toUnix+30:
    raise newException(ValueError,"access token expired or too close to expiry; refresh explicitly")

proc gatewayFailure*(code:int, body:string, retryHeader:string): string =
  result="Kilo HTTP " & $code
  if code==429:
    result.add(" rate_limit")
    try:
      let d=parseJson(body)
      if d{"account_quota"}.getBool:result.add(" signed_in_account")
      elif not d{"error"}.isNil and d{"error"}.kind==JObject and
           d{"error"}{"code"}.getStr=="PROMOTION_MODEL_LIMIT_REACHED":
        result.add(" anonymous_ip")
    except CatchableError:discard
    if retryHeader.toLowerAscii=="false":result.add(" no_retry")
  elif code==401:result.add(" authorization_required")
  elif code==403:result.add(" access_denied")
  elif code==402:result.add(" credit_required")
  elif code==503:result.add(" service_unavailable")

proc makeClient(accessToken=""): HttpClient =
  let proxyUrl = getEnv("https_proxy", getEnv("HTTPS_PROXY"))
  var useProxy = proxyUrl.len > 0
  for raw in getEnv("no_proxy", getEnv("NO_PROXY")).toLowerAscii.split(','):
    if raw.strip.strip(chars={'.'}) in ["*", "ai-gateway.kilo.ai", "kilo.ai"]:
      useProxy = false
  result = newHttpClient(timeout=30000,maxRedirects=0,maxBodySize=MaxBody,
    proxy=if useProxy: newProxy(proxyUrl) else: nil)
  result.headers=newHttpHeaders({"Accept":"application/json","Content-Type":"application/json"})
  if accessToken.len>0:result.headers["Authorization"]="Bearer "&accessToken

proc checkResponse*(doc: JsonNode): JsonNode =
  let choices=doc.getOrDefault("choices")
  let usage=doc.getOrDefault("usage")
  if choices.isNil or choices.kind != JArray or choices.len != 1 or
     usage.isNil or usage.kind != JObject:
    raise newException(ValueError,"invalid result or missing usage")
  let msg=choices[0]{"message"}
  if msg.isNil or msg.kind != JObject or (msg{"content"}.isNil or msg{"content"}.kind != JString) or
     choices[0]{"finish_reason"}.getStr != "stop":
    raise newException(ValueError,"incomplete or non-text response")
  var counts = newJObject()
  for k in ["prompt_tokens","completion_tokens","total_tokens"]:
    let n=usage.getOrDefault(k)
    if n.isNil or n.kind != JInt or n.getInt < 0:
      raise newException(ValueError,"invalid token counts")
    counts[k]=n
  result = %*{"content":msg["content"],"model":doc{"model"}.getStr,"usage":counts}

proc verifyFree(c: HttpClient) =
  let catalog = c.get(Origin & "/models")
  if catalog.code != Http200: raise newException(IOError,"Kilo catalog HTTP " & $catalog.code)
  if not isFreeModel(parseJson(catalog.body), AllowedModel):
    raise newException(ValueError,"model is missing or price cannot be verified; request blocked")

proc preflight*(accessToken=""): JsonNode =
  let c = makeClient(accessToken)
  defer: c.close()
  verifyFree(c)
  %*{"model":AllowedModel,"catalog_verified_free":true,"model_called":false}

proc runFree*(publicPrompt: string, accessToken=""): JsonNode =
  if publicPrompt.strip.len < 1 or publicPrompt.len > 4096:
    raise newException(ValueError,"public prompt must be 1..4096 bytes")
  let c=makeClient(accessToken)
  defer: c.close()
  verifyFree(c)
  let payload = %*{"model":AllowedModel, "messages":[{"role":"user","content":publicPrompt}],
    "stream":false, "max_tokens":256}
  # Explicit free model only, no tools, no auto route, no retry or paid fallback.
  let r=c.post(Origin & "/chat/completions",body = $payload)
  if r.code != Http200: raise newException(IOError,gatewayFailure(int(r.code),r.body,r.headers.getOrDefault("x-should-retry")))
  checkResponse(parseJson(r.body))

when isMainModule:
  try:
    let a=commandLineParams()
    let grantPath=getEnv("KILO_GRANT_FILE")
    let accessToken=if grantPath.len>0: privateAccessToken(grantPath) else: ""
    if a == @["preflight"]:
      echo preflight(accessToken)
      quit(0)
    if a.len!=2 or a[0]!="public-prompt" or not fileExists(a[1]) or
       symlinkExists(a[1]) or getFileSize(a[1])>4096:
      stderr.writeLine "Usage: kilo-nim preflight | public-prompt <public-or-synthetic-text-file>"
      quit(2)
    echo runFree(readFile(a[1]),accessToken)
  except IOError as e:
    if e.msg.startsWith("Kilo HTTP ") or e.msg.startsWith("Kilo catalog HTTP "):
      stderr.writeLine e.msg & " (no automatic retry)."
    else:
      stderr.writeLine "Kilo I/O failure (no automatic retry)."
    quit(1)
  except CatchableError:
    stderr.writeLine "Kilo request or validation failed (no automatic retry)."
    quit(1)
