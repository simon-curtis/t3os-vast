"""Talks to the desktop MCP server as an agent does. Runs in the container as `user`."""
import base64, json, os, subprocess, sys, time

p = subprocess.Popen(["/usr/bin/python3", "/usr/local/lib/t3os/desktop_mcp.py"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
ids = iter(range(1, 1000))

def call(method, params):
    n = next(ids)
    p.stdin.write(json.dumps({"jsonrpc": "2.0", "id": n, "method": method, "params": params}) + "\n"); p.stdin.flush()
    for line in p.stdout:
        reply = json.loads(line)
        if reply.get("id") == n:
            assert "error" not in reply, reply
            return reply["result"]
    sys.exit("the server ended")

def tool(name, **args):
    result = call("tools/call", {"name": name, "arguments": args})
    assert not result.get("isError"), result
    return result["content"]

call("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "smoke", "version": "1"}})
p.stdin.write('{"jsonrpc":"2.0","method":"notifications/initialized"}\n'); p.stdin.flush()
print(tool("screen_info")[0]["text"][:300])
print(tool("open_url", url="data:text/html,<title>smoke page</title><h1>t3os on vast.ai</h1>"))
for _ in range(30):
    time.sleep(1)
    text = tool("windows")[0]["text"]
    if "smoke page" in text:
        break
else:
    sys.exit("Chrome did not open: " + text)
time.sleep(2)
shot = next(c for c in tool("screenshot") if c["type"] == "image")
open("/tmp/agent.png", "wb").write(base64.b64decode(shot["data"]))
subprocess.run(["import", "-window", "root", "/tmp/main.png"], env={**os.environ, "DISPLAY": ":99"}, timeout=20)
colors = int(subprocess.run(["magick", "identify", "-format", "%k", "/tmp/agent.png"], capture_output=True, text=True).stdout)
assert colors > 50, f"the screenshot has {colors} colors"
print("launch:", tool("launch", command="echo from-launch; sleep 600")[0]["text"])
p.stdin.close(); p.wait(20)
live = subprocess.run(["t3os-space", "list"], capture_output=True, text=True).stdout
assert live, "the screen must wait 30 minutes for its session"
subprocess.run(["sudo", "-n", "supervisorctl", "restart", "t3os-spaced"], check=True, capture_output=True)
for _ in range(30):
    time.sleep(1)
    left = subprocess.run("pgrep -af 'Xvnc :10|spaces/[0-9]+/chrome' | grep -v pgrep", shell=True, capture_output=True, text=True).stdout
    if not left:
        break
assert not left, "still running after the screen closed: " + left[:500]
print("ok")
