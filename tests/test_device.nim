import std/[json, unittest, base64, strutils, os, tempfiles]
import ../src/kilo_device
proc token(org: JsonNode):JsonNode =
  var claims = %*{"iss":Issuer}
  if not org.isNil: claims["org"]=org
  let payload=encode($claims).replace("+","-").replace("/","_").strip(chars={'='})
  %*{"access_token":"abc."&payload&".abc","refresh_token":"synthetic","scope":Scope,"token_type":"Bearer","expires_in":600}
suite "OAuth device safety":
  let dev = %*{"device_code":"secret-not-displayed","user_code":"ABCD-EFGH","verification_uri":Issuer&"/device","expires_in":600,"interval":5}
  test "provider URI and bounds":check parseDevice(dev).expiresIn==600
  test "reject foreign verification URI":
    var d=copy(dev);d["verification_uri"] = %"https://example.test/device"
    expect ValueError:discard parseDevice(d)
  test "deny overlong expiry":
    var d=copy(dev);d["expires_in"] = %601
    expect ValueError:discard parseDevice(d)
  test "personal scopes only":
    check validTokenResponse(token(nil))
    check validTokenResponse(token(newJNull()))
    check not validTokenResponse(token(%"org"))
  test "reject unexpected scope":
    var t=token(nil);t["scope"] = %"openid"
    check not validTokenResponse(t)
  test "poll safety states":
    for (e,state) in [("authorization_pending","pending"),("slow_down","slow_down"),("access_denied","denied"),("expired_token","expired"),("invalid_grant","invalid_grant")]:
      check pollDecision(400,%*{"error":e})==state
    check pollDecision(503,%*{"error":"authorization_pending"})=="stop_http"
  test "success requires validated token":
    check pollDecision(200,token(nil))=="success"
    check pollDecision(200,%*{})=="stop_invalid_token"

  when defined(posix):
    test "stranded refresh fails closed, no token call":
      let dir=createTempDir("kilo-test-", "")
      defer: removeDir(dir)
      setFilePermissions(dir,{fpUserRead,fpUserWrite,fpUserExec})
      writeFile(dir/"grant.inflight","synthetic")
      expect ValueError:rotate(dir)
    test "untrusted directory fails closed":
      let dir=createTempDir("kilo-test-", "")
      defer: removeDir(dir)
      setFilePermissions(dir,{fpUserRead,fpUserWrite,fpUserExec,fpOthersRead})
      expect ValueError:rotate(dir)
