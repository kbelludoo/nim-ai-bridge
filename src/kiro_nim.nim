## Minimal Nim adapter for the OFFICIAL Kiro CLI. No private API or quota bypass.
import std/[os, osproc, strutils, strtabs, parseopt, monotimes, times]

const
  MaxPrompt = 64 * 1024
  DefaultTimeout = 300

proc fail(msg: string, code = 2) {.noreturn.} =
  stderr.writeLine("kiro-nim: " & msg)
  quit(code)

proc usage() =
  echo "kiro-nim doctor"
  echo "kiro-nim run --workspace:DIR --prompt-file:FILE [--timeout:SECONDS]"
  echo "Set KIRO_NIM_CLI to the official kiro-cli binary and KIRO_NIM_HOME"
  echo "to a dedicated, authenticated private account directory."
  echo "Run emits native JSONL on stdout. No cloud flag or automatic tool approvals."

proc cliPath(): string =
  let configured = getEnv("KIRO_NIM_CLI")
  result = if configured.len > 0: absolutePath(configured) else: findExe("kiro-cli")
  if result.len == 0 or not fileExists(result):
    fail("official kiro-cli not found")

proc safeEnv(timeout: int): StringTableRef =
  result = newStringTable(modeCaseSensitive)
  # Do not pass arbitrary inherited environment variables or API keys to the agent.
  for key in ["PATH", "LANG", "LC_ALL", "LC_CTYPE", "TZ", "TERM", "TMPDIR",
              "SSL_CERT_FILE", "SSL_CERT_DIR", "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY",
              "https_proxy", "http_proxy", "no_proxy"]:
    if existsEnv(key): result[key] = getEnv(key)
  let home = getEnv("KIRO_NIM_HOME")
  if home.len == 0 or not dirExists(home):
    fail("KIRO_NIM_HOME must be a dedicated existing account directory")
  let resolved = expandFilename(absolutePath(home))
  result["HOME"] = resolved
  result["KIRO_HOME"] = resolved
  for kind in ["data", "config", "cache", "state"]:
    let p = resolved / kind
    createDir(p)
    result["XDG_" & kind.toUpperAscii & "_HOME"] = p
  result["KIRO_HEADLESS_JOB_TIMEOUT_SECS"] = $timeout

proc runChild(cli: string, args: seq[string], cwd: string, timeout: int): int =
  let env = safeEnv(timeout)
  # Argument vector, no shell evaluation. Parent streams preserve JSONL and stderr.
  let p = startProcess(cli, workingDir = cwd, args = args, env = env,
                       options = {poParentStreams})
  defer: p.close()
  let deadline = getMonoTime() + initDuration(seconds = timeout)
  while true:
    result = p.peekExitCode()
    if result != -1: return
    if getMonoTime() >= deadline: break
    sleep(25)
  if p.running:
    p.terminate()
    let grace = getMonoTime() + initDuration(seconds = 2)
    while p.peekExitCode() == -1 and getMonoTime() < grace: sleep(25)
    if p.running:
      p.kill()
      discard p.waitForExit()
  stderr.writeLine("kiro-nim: timed out; no automatic retry")
  result = 124

when isMainModule:
  let args = commandLineParams()
  if args.len == 0 or args[0] in ["--help", "-h", "help"]:
    usage()
    quit(0)
  try:
    let cli = cliPath()
    case args[0]
    of "doctor":
      if args.len != 1: fail("doctor does not accept arguments")
      quit(runChild(cli, @["--version"], getCurrentDir(), 20))
    of "run":
      var workspace, promptFile: string
      var timeout = DefaultTimeout
      var options = initOptParser(args[1..^1])
      for kind, key, value in options.getopt():
        if kind notin {cmdLongOption, cmdShortOption}: fail("unexpected argument")
        case key
        of "workspace": workspace = value
        of "prompt-file": promptFile = value
        of "timeout":
          timeout = parseInt(value)
          if timeout < 1 or timeout > 1800: fail("timeout must be 1..1800 seconds")
        else: fail("unknown option: " & key)
      if workspace.len == 0 or not dirExists(workspace):
        fail("workspace does not exist")
      if promptFile.len == 0 or not fileExists(promptFile):
        fail("prompt file does not exist")
      if getFileSize(promptFile) > MaxPrompt: fail("prompt exceeds 64 KiB")
      let prompt = readFile(promptFile)
      if prompt.strip.len == 0: fail("empty prompt")
      let task = "Tarefa isolada. Não peça acesso fora do sandbox, não toque em credenciais, não faça deploy, gastos ou push/merge. " & prompt
      quit(runChild(cli, @["chat", "--v3", "--sandbox", "--no-interactive",
        "--workspace-trust=untrusted", "--trust-tools=", "--output-format",
        "stream-json", task], expandFilename(absolutePath(workspace)), timeout))
    else:
      fail("unknown command: " & args[0])
  except CatchableError as e:
    fail("execution failed: " & e.msg, 1)
