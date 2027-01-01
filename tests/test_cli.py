import json, os, subprocess, tempfile, pathlib, unittest
BIN = pathlib.Path(__file__).resolve().parents[1] / "build/kiro-nim"
with tempfile.TemporaryDirectory() as root:
    root=pathlib.Path(root)
    home=root/"home";home.mkdir(); work=root/"work";work.mkdir()
    fake=root/"kiro-cli";fake.write_text("""#!/usr/bin/env python3
import json,os,sys,time
if sys.argv[1]=='--version': print('kiro-cli mock');sys.exit(0)
assert 'KIRO_API_KEY' not in os.environ
assert '--workspace-trust=untrusted' in sys.argv and '--sandbox' in sys.argv and '--trust-tools=' in sys.argv
assert '--trust-all-tools' not in sys.argv and '--cloud' not in sys.argv
if 'MOCK_TIMEOUT' in sys.argv[-1]:time.sleep(20)
if 'MOCK_FAIL' in sys.argv[-1]:sys.exit(9)
print(json.dumps({'type':'runFinished','data':{'status':'success','finalText':sys.argv[-1]}}))
""");fake.chmod(0o700)
    prompt=root/"prompt.txt"
    env=os.environ|{"KIRO_NIM_CLI":str(fake),"KIRO_NIM_HOME":str(home),"KIRO_API_KEY":"not-propagated"}
    def run(*args):
        return subprocess.run([str(BIN),*args],env=env,text=True,capture_output=True,timeout=12)
    def call(msg, timeout=3):
        prompt.write_text(msg)
        return run("run","--workspace:"+str(work),"--prompt-file:"+str(prompt),"--timeout:"+str(timeout))
    checks=0
    assert run("doctor").returncode==0;checks+=1
    r=call("Olá; $foo && echo 'não shell'")
    assert r.returncode==0 and "Olá; $foo" in json.loads(r.stdout)["data"]["finalText"];checks+=1
    assert call("MOCK_FAIL").returncode==9;checks+=1
    assert call("MOCK_TIMEOUT",1).returncode==124;checks+=1
    assert call("").returncode==2;checks+=1
    assert call("A"*65537).returncode==2;checks+=1
    assert run("run","--workspace:/nonexistent","--prompt-file:"+str(prompt)).returncode==2;checks+=1
    assert run("run","--workspace:"+str(work),"--prompt-file:"+str(prompt),"--trust-all-tools").returncode==2;checks+=1
    print(f"{checks}/{checks} offline CLI checks passed")
