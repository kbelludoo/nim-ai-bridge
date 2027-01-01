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
