import std/[unittest,json,strutils]
import ../src/openhands_nim
suite "read-only REST parser":
  test "only metadata and statuses, no private content":
    let j=summarize("""{"items":[{"id":"abc-123","sandbox_status":"RUNNING","execution_status":"finished","title":"PRIVATE","selected_repository":"PRIVATE","body":"PRIVATE"}]}""")
    check j["count"].getInt==1
    check j["items"][0]["execution_status"].getStr=="finished"
    check not ($j).contains("PRIVATE")
  test "ready is not completion":
    let j=summarize("""[{"id":"x","sandbox_status":"RUNNING","execution_status":"idle"}]""")
    check j["items"][0]["execution_status"].getStr=="idle"
  test "empty result":
    check summarize("""{"items":[]}""")["count"].getInt==0
  test "invalid schema":
    expect ValueError: discard summarize("""{"items":{"id":"x"}}""")
  test "invalid path id":
    check not validId("../secret")
    expect ValueError: discard summarize("""[{"id":"../secret"}]""")
  test "missing status":
    check summarize("""[{"id":"x"}]""")["items"][0]["execution_status"].getStr=="unknown"
