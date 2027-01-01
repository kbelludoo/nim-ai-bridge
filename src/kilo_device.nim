## Kilo documented OAuth RFC 8628 flow. Does not invoke any model.
## The provider displays and enforces user consent. Store secrets in a fresh
## private directory; never print device_code, access_token or refresh_token.
import std/[os, json, httpclient, strutils, uri, monotimes, times, base64]
when defined(posix):
  import std/posix
  proc flock(fd, operation: cint): cint {.importc, header:"<sys/file.h>".}
  const LockExclusive = 2.cint
  const LockNonBlocking = 4.cint
const
  Issuer* = "https://uts.kiloapps.io"
  ClientId* = "https://kbelludoo.github.io/nim-ai-bridge/oauth/client.json"
  Scope* = "kilo-gateway:inference"
  Resource* = "https://ai-gateway.kilo.ai"
  Grant* = "urn:ietf:params:oauth:grant-type:device_code"
type
  DeviceInfo* = object
    deviceCode*, userCode*: string
    expiresIn*, interval*: int

proc parseDevice*(x: JsonNode): DeviceInfo =
  if x.kind != JObject: raise newException(ValueError,"invalid device response")
  result.deviceCode=x{"device_code"}.getStr
  result.userCode=x{"user_code"}.getStr
  result.expiresIn=x{"expires_in"}.getInt
  result.interval=x{"interval"}.getInt
  if result.deviceCode.len notin 1..4096 or
    result.userCode.len notin 1..32 or not result.userCode.allCharsInSet({'A'..'Z','a'..'z','0'..'9','-'}) or
    result.expiresIn notin 1..600 or result.interval notin 1..60 or
    x{"verification_uri"}.getStr != Issuer & "/device":
      raise newException(ValueError,"invalid device authorization fields")

proc jwtPayload(token: string): JsonNode =
  let parts=token.split('.')
  if parts.len!=3 or token.len>32768: raise newException(ValueError,"invalid access token")
  var s=parts[1].replace('-','+').replace('_','/')
  while s.len mod 4 != 0: s.add('=')
  parseJson(decode(s))

proc validTokenResponse*(x: JsonNode): bool =
  ## Restrict use to personal inference grant. Issuer TLS is trusted; this
  ## claim check is a local rejection filter, not JWT signature validation.
  try:
    if x.kind!=JObject or x{"token_type"}.getStr!="Bearer" or x{"scope"}.getStr!=Scope or
       x{"expires_in"}.getInt notin 1..3600: return false
    let token=x{"access_token"}.getStr
    let refresh=x{"refresh_token"}.getStr
    if refresh.len notin 1..4096 or not token.allCharsInSet({'A'..'Z','a'..'z','0'..'9','-','_','.'}):
      return false
    let payload=jwtPayload(token)
    if payload.kind != JObject or payload{"iss"}.getStr != Issuer: return false
    if not payload{"org"}.isNil and payload{"org"}.kind!=JNull: return false
    true
  except CatchableError: false

proc pollDecision*(httpCode: int, x: JsonNode): string =
  if httpCode==200:
    return if validTokenResponse(x): "success" else: "stop_invalid_token"
  if httpCode!=400 or x.kind!=JObject: return "stop_http"
  case x{"error"}.getStr
  of "authorization_pending": "pending"
  of "slow_down": "slow_down"
  of "access_denied": "denied"
  of "expired_token": "expired"
  of "invalid_grant": "invalid_grant"
  else: "stop_error"

proc client(): HttpClient =
  let proxyUrl=getEnv("https_proxy",getEnv("HTTPS_PROXY"))
  var useProxy=proxyUrl.len>0
  for raw in getEnv("no_proxy",getEnv("NO_PROXY")).toLowerAscii.split(','):
    if raw.strip.strip(chars={'.'}) in ["*","uts.kiloapps.io","kiloapps.io"]:useProxy=false
  result=newHttpClient(timeout=15000,maxRedirects=0,maxBodySize=131072,
    proxy=if useProxy:newProxy(proxyUrl) else:nil)
  result.headers=newHttpHeaders({"Content-Type":"application/x-www-form-urlencoded","Accept":"application/json"})

proc form(fields: openArray[(string,string)]): string =
  for i,f in fields:
    if i>0: result.add('&')
    result.add(encodeUrl(f[0]) & "=" & encodeUrl(f[1]))

proc saveGrant(dir:string,x:JsonNode, name="grant.json") =
  when defined(posix):
    if not dirExists(dir) or symlinkExists(dir) or
      getFilePermissions(dir)*{fpGroupRead,fpGroupWrite,fpGroupExec,
      fpOthersRead,fpOthersWrite,fpOthersExec}!={}:
      raise newException(ValueError,"private regular directory mode 0700 required")
    let path=dir/name
    let fd=posix.open(path.cstring,O_WRONLY or O_CREAT or O_EXCL,Mode(0o600))
    if fd<0:raise newException(IOError,"fresh private grant file required")
    let data = $x
    var n=0
    try:
      while n<data.len:
        let w=posix.write(fd,unsafeAddr data[n],data.len-n)
        if w<=0:raise newException(IOError,"writing grant failed; revoke via provider")
        n+=w
      if fsync(fd)!=0:raise newException(IOError,"grant sync failed; revoke via provider")
    finally:discard posix.close(fd)
  else: raise newException(ValueError,"private POSIX store required")

proc authorize(dir: string) =
  if not dirExists(dir) or symlinkExists(dir) or fileExists(dir/"grant.json") or symlinkExists(dir/"grant.json") or fileExists(dir/"grant.inflight") or symlinkExists(dir/"grant.inflight") or fileExists(dir/"grant.new") or symlinkExists(dir/"grant.new"):
    raise newException(ValueError,"fresh private directory required")
  when defined(posix):
    if getFilePermissions(dir)*{fpGroupRead,fpGroupWrite,fpGroupExec,fpOthersRead,fpOthersWrite,fpOthersExec}!={}:
      raise newException(ValueError,"private directory mode 0700 required")
  let c=client()
  defer:c.close()
  let init=c.post(Issuer&"/device_authorization",body=form([("client_id",ClientId),("scope",Scope),("resource",Resource)]))
  if init.code!=Http200:raise newException(IOError,"device authorization HTTP "& $init.code)
  let started=getMonoTime()
  let info=parseDevice(parseJson(init.body))
  echo $(%*{"verification_uri":Issuer&"/device","user_code":info.userCode,"expires_in":info.expiresIn})
  flushFile(stdout)
  var delay=max(5,info.interval)
  while true:
    let elapsed=(getMonoTime()-started).inSeconds
    if elapsed+delay>=int64(info.expiresIn):raise newException(IOError,"device authorization expired")
    sleep(delay*1000)
    # A lost response or unrecognized terminal error MUST NOT be retried.
    let poll=c.post(Issuer&"/token",body=form([("client_id",ClientId),("grant_type",Grant),("device_code",info.deviceCode)]))
    let x=parseJson(poll.body)
    let decision=pollDecision(int(poll.code),x)
    case decision
    of "pending": discard
    of "slow_down": delay+=5
    of "success":
      saveGrant(dir,x)
      echo "{\"authorization\":\"success\",\"scope\":\"kilo-gateway:inference\",\"personal\":true}"
      return
    else: raise newException(IOError,"OAuth stopped: "&decision)


proc privateDirectory(dir:string): bool =
  if not dirExists(dir) or symlinkExists(dir): return false
  when defined(posix):
    return getFilePermissions(dir)*{fpGroupRead,fpGroupWrite,fpGroupExec,
      fpOthersRead,fpOthersWrite,fpOthersExec}=={}
  else: return false

proc syncDir(dir:string) =
  when defined(posix):
    let fd=posix.open(dir.cstring,O_RDONLY)
    if fd<0:raise newException(IOError,"directory sync open failed")
    try:
      if fsync(fd)!=0:raise newException(IOError,"directory sync failed")
    finally:discard posix.close(fd)

proc rotate*(dir:string, revoke=false) =
  ## A transaction stages the old token as in-flight BEFORE the request.
  ## On any ambiguous response, no accessible active token remains, and the
  ## retired value is never sent again. Reconnect via user consent.
  when defined(posix):
    if not privateDirectory(dir):raise newException(ValueError,"private directory required")
    let lockPath=dir/"grant.lock"
    if symlinkExists(lockPath):raise newException(ValueError,"lock must not be a symlink")
    let fd=posix.open(lockPath.cstring,O_WRONLY or O_CREAT,Mode(0o600))
    if fd<0:raise newException(IOError,"cannot acquire grant lock")
    defer:discard posix.close(fd)
    if flock(fd,LockExclusive or LockNonBlocking)!=0:
      raise newException(IOError,"grant lock busy")
    let active=dir/"grant.json"
    let retired=dir/"grant.inflight"
    let tmp=dir/"grant.new"
    if fileExists(retired) or symlinkExists(retired) or fileExists(tmp) or symlinkExists(tmp):
      raise newException(ValueError,"previous grant outcome ambiguous; reconnect, never retry")
    if not fileExists(active) or symlinkExists(active) or getFileSize(active)>65536 or
       getFilePermissions(active)*{fpGroupRead,fpGroupWrite,fpGroupExec,
         fpOthersRead,fpOthersWrite,fpOthersExec}!={}:
      raise newException(ValueError,"valid private grant file required")
    let old=parseJson(readFile(active))
    if not validTokenResponse(old):raise newException(ValueError,"personal inference grant required")
    # After this durable rename, no new refresh can use the old grant.
    moveFile(active,retired)
    syncDir(dir)
    let c=client()
    defer:c.close()
    try:
      if revoke:
        let r=c.post(Issuer&"/revoke",body=form([("client_id",ClientId),("token",old["refresh_token"].getStr)]))
        if r.code!=Http200:raise newException(IOError,"revocation uncertain; check provider consents")
        removeFile(retired)
        syncDir(dir)
        echo "{\"revoked\":true}"
      else:
        let r=c.post(Issuer&"/token",body=form([("client_id",ClientId),("grant_type","refresh_token"),("refresh_token",old["refresh_token"].getStr),("scope",Scope)]))
        if r.code!=Http200:
          if r.code==Http400:
            let error=parseJson(r.body)
            if error{"error"}.getStr=="invalid_grant":
              removeFile(retired); syncDir(dir)
          raise newException(IOError,"refresh stopped; reconnect if needed")
        let fresh=parseJson(r.body)
        if not validTokenResponse(fresh) or fresh["refresh_token"].getStr==old["refresh_token"].getStr:
          raise newException(ValueError,"rotation did not return a new personal token")
        saveGrant(dir,fresh,"grant.new")
        moveFile(tmp,active)
        syncDir(dir)
        removeFile(retired)
        syncDir(dir)
        echo "{\"refreshed\":true}"
    except CatchableError:
      # Do not retry a retired or ambiguous refresh. Keep no usable active
      # old token; a stranded inflight file is a fail-closed marker.
      raise newException(IOError,"grant operation failed; no automatic retry")
  else: raise newException(ValueError,"POSIX grant store required")

when isMainModule:
  try:
    let a=commandLineParams()
    if a.len!=2 or a[0] notin ["authorize","refresh","revoke"]:
      stderr.writeLine "Usage: kilo-device authorize|refresh|revoke <private-dir>"
      quit(2)
    if a[0]=="authorize": authorize(a[1])
    else: rotate(a[1],a[0]=="revoke")
  except CatchableError:
    stderr.writeLine "OAuth operation stopped. No automatic retry."
    quit(1)
