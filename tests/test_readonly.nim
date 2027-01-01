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
  test "startup READY is NOT task completion":
    let j=summarizeStart("""[{"id":"task-1","status":"READY","app_conversation_id":"conv-1"}]""")
    check j["conversation_id"].getStr=="conv-1"
    check not j["task_completed"].getBool
  test "startup WORKING without conversation id":
    let j=summarizeStart("""{"id":"task-1","status":"WORKING","app_conversation_id":null}""")
    check not j.hasKey("conversation_id") and not j["task_completed"].getBool
  test "malformed or ambiguous task response":
    expect ValueError: discard summarizeStart("""{"status":"READY"}""")
    expect ValueError: discard summarizeStart("""[]""")
