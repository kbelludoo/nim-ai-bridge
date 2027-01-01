import std/[unittest,json]
import ../src/kilo_nim
suite "Free model guard":
  let cat = %*{"data":[{"id":AllowedModel,"isFree":true,"pricing":{"prompt":"0","completion":"0","request":"0"}}]}
  test "exact zero price": check isFreeModel(cat, AllowedModel)
  test "no other model": check not isFreeModel(cat, "kilo-auto/free")
  test "reject paid request":
    let x=copy(cat)
    x["data"][0]["pricing"]["request"] = %"0.001"
    check not isFreeModel(x, AllowedModel)
  test "reject missing pricing":
    let x=copy(cat)
    x["data"][0]["pricing"].delete("request")
    check not isFreeModel(x, AllowedModel)
  test "reject duplicate":
    let x=copy(cat)
    x["data"].add(copy(x["data"][0]))
    check not isFreeModel(x, AllowedModel)
  test "reject free false":
    let x=copy(cat)
    x["data"][0]["isFree"] = %false
    check not isFreeModel(x, AllowedModel)
  test "parse actual token counts":
    let doc = %*{"model":AllowedModel,"choices":[{"finish_reason":"stop","message":{"content":"OK"}}],
                 "usage":{"prompt_tokens":7,"completion_tokens":1,"total_tokens":8}}
    check checkResponse(doc)["usage"]["total_tokens"].getInt == 8
  test "reject malformed":
    expect ValueError: discard checkResponse(%*{"choices":[]})
  test "rate limit classification without leaking response bodies":
    check gatewayFailure(429,$(%*{"account_quota":true,"message":"private"}),"false")=="Kilo HTTP 429 rate_limit signed_in_account no_retry"
    check gatewayFailure(429,$(%*{"error":{"code":"PROMOTION_MODEL_LIMIT_REACHED"}}),"false")=="Kilo HTTP 429 rate_limit anonymous_ip no_retry"
    check gatewayFailure(402,"private","")=="Kilo HTTP 402 credit_required"
