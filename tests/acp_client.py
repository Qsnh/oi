#!/usr/bin/env python3
"""Drives `oi rpc` like an ACP client: prompt, stream updates, answer a
permission request, then session/load to replay history."""
import json, subprocess, sys

oi, cwd = sys.argv[1], sys.argv[2]
p = subprocess.Popen([oi, "rpc"], cwd=cwd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
nid = 0

def send(obj):
    p.stdin.write(json.dumps(obj) + "\n"); p.stdin.flush()

def call(method, params):
    global nid
    nid += 1; my = nid
    send({"jsonrpc": "2.0", "id": my, "method": method, "params": params})
    updates = []
    while True:
        msg = json.loads(p.stdout.readline())
        if msg.get("method") == "session/update":
            updates.append(msg["params"]["update"])
        elif msg.get("method") == "session/request_permission":
            title = msg["params"]["toolCall"]["title"]
            print("permission asked:", title)
            send({"jsonrpc": "2.0", "id": msg["id"], "result": {"outcome": {"outcome": "selected", "optionId": "allow"}}})
        elif msg.get("id") == my:
            return msg, updates

r, _ = call("initialize", {"protocolVersion": 1, "clientCapabilities": {}})
print("initialize:", r["result"]["protocolVersion"], r["result"]["agentCapabilities"]["loadSession"])
r, _ = call("session/new", {"cwd": cwd, "mcpServers": []})
sid = r["result"]["sessionId"]
r, ups = call("session/prompt", {"sessionId": sid, "prompt": [{"type": "text", "text": "write a file"}]})
print("stopReason:", r["result"]["stopReason"])
kinds = [u["sessionUpdate"] for u in ups]
print("updates:", sorted(set(kinds)), "chunks:", kinds.count("agent_message_chunk"))
print("tool statuses:", [u.get("status") for u in ups if u["sessionUpdate"].startswith("tool_call")])
r, ups = call("session/load", {"sessionId": sid, "cwd": cwd, "mcpServers": []})
print("replayed:", [u["sessionUpdate"] for u in ups])
r, _ = call("oi/tree", {"sessionId": sid})
print(r["result"]["tree"].strip().splitlines()[-1])
r, _ = call("session/set_model", {"sessionId": sid, "modelId": "openai/gpt-6.2-sol"})
print("set_model:", r["result"]["modelId"])
r, _ = call("session/set_model", {"sessionId": sid, "modelId": "nope/x"})
print("set_model bad:", r["error"]["code"])
r, _ = call("nope", {})
print("unknown method error:", r["error"]["code"])
p.stdin.close(); p.wait(timeout=5)
print("exit:", p.returncode)
