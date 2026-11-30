#!/usr/bin/env python3
"""Drives `oi rpc` like an ACP v2 client: prompt (messageId, then state
updates), answer a permission request, spawn a sub-agent (child session),
resume with history replay, config options, error codes."""
import json, subprocess, sys

oi, cwd = sys.argv[1], sys.argv[2]
p = subprocess.Popen([oi, "rpc"], cwd=cwd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
nid = 0
log = []  # every notification, in order: (outer sessionId, update)

def send(obj):
    p.stdin.write(json.dumps(obj) + "\n"); p.stdin.flush()

def pump_until(pred):
    """Reads messages until pred(msg) is true; records updates, answers permissions."""
    while True:
        msg = json.loads(p.stdout.readline())
        if msg.get("method") == "session/update":
            log.append((msg["params"]["sessionId"], msg["params"]["update"]))
        elif msg.get("method") == "session/request_permission":
            print("permission asked:", msg["params"]["title"], "| subject:", msg["params"]["subject"]["type"])
            send({"jsonrpc": "2.0", "id": msg["id"], "result": {"outcome": {"outcome": "selected", "optionId": "allow"}}})
        if pred(msg):
            return msg

def call(method, params):
    global nid
    nid += 1; my = nid
    send({"jsonrpc": "2.0", "id": my, "method": method, "params": params})
    return pump_until(lambda m: m.get("id") == my and "method" not in m)

def idle(sid):
    return lambda m: m.get("method") == "session/update" and m["params"]["sessionId"] == sid \
        and m["params"]["update"].get("sessionUpdate") == "state_update" and m["params"]["update"]["state"] == "idle"

r = call("session/new", {"cwd": cwd})
print("before initialize:", r["error"]["code"])
r = call("initialize", {"protocolVersion": 1, "info": {"name": "t", "version": "0"}})
print("v1 initialize:", r["error"]["code"], r["error"]["data"])
r = call("initialize", {"protocolVersion": 2, "info": {"name": "t", "version": "0"}, "capabilities": {}})
print("initialize:", r["result"]["protocolVersion"], r["result"]["info"]["name"], "session" in r["result"]["capabilities"])
r = call("session/new", {"cwd": cwd})
sid = r["result"]["sessionId"]
print("config options:", [c["configId"] for c in r["result"]["configOptions"]])

start = len(log)
r = call("session/prompt", {"sessionId": sid, "prompt": [{"type": "text", "text": "write a file"}], "idempotencyKey": "k-1"})
mid = r["result"]["messageId"]
pump_until(idle(sid))
ups = [u for s, u in log[start:] if s == sid]
kinds = [u["sessionUpdate"] for u in ups]
states = [u["state"] for u in ups if u["sessionUpdate"] == "state_update"]
print("messageId:", mid.startswith("e_"), "| states:", states, "| stop:", [u.get("stopReason") for u in ups if u["sessionUpdate"] == "state_update"][-1])
print("updates:", sorted(set(kinds)), "chunks:", kinds.count("agent_message_chunk"))
print("tool statuses:", [u.get("status") for u in ups if u["sessionUpdate"] == "tool_call_update"])
print("user_message:", any(u["sessionUpdate"] == "user_message" and u["messageId"] == mid for u in ups))
print("usage:", [("cost" in u and "size" in u) for u in ups if u["sessionUpdate"] == "usage_update"])
print("titles:", [u.get("title") for u in ups if u["sessionUpdate"] == "session_info_update"])
r = call("session/prompt", {"sessionId": sid, "prompt": [{"type": "text", "text": "write a file"}], "idempotencyKey": "k-1"})
print("idempotent retry:", r["result"]["messageId"] == mid)

# a sub-agent: announced on the parent before any update carries its id
start = len(log)
call("session/prompt", {"sessionId": sid, "prompt": [{"type": "text", "text": "ask an explorer"}]})
pump_until(idle(sid))
child = None; order_ok = True; child_kinds = []; link = False
for s, u in log[start:]:
    if u["sessionUpdate"] == "subagent_update" and s == sid and child is None:
        child = u["sessionId"]
    elif s not in (sid,):
        if child is None or s != child: order_ok = False
        child_kinds.append(u["sessionUpdate"])
    if s == sid and u["sessionUpdate"] == "tool_call_update" and any(c.get("type") == "session" for c in u.get("content") or []):
        link = True
print("subagent announced first:", child is not None and order_ok)
print("child updates:", sorted(set(child_kinds)))
print("parent links child:", link)
r = call("session/prompt", {"sessionId": child, "prompt": [{"type": "text", "text": "x"}]})
print("prompt to child:", r["error"]["code"])

start = len(log)
r = call("session/resume", {"sessionId": sid, "cwd": cwd, "replayFrom": {"type": "start"}})
print("replayed:", [u["sessionUpdate"] for s, u in log[start:] if s == sid][:3], "complete:", any(u["sessionUpdate"] == "replay_complete" for s, u in log[start:]))
r = call("session/resume", {"sessionId": "s_nope", "cwd": cwd})
print("resume unknown:", r["error"]["code"])
r = call("session/list", {})
ids = [s["sessionId"] for s in r["result"]["sessions"]]
print("list:", sid in ids and child not in ids)
print("listed title:", [x.get("title") for x in r["result"]["sessions"] if x["sessionId"] == sid])
r = call("_oi/tree", {"sessionId": sid})
print(r["result"]["tree"].strip().splitlines()[-1])
r = call("session/set_config_option", {"sessionId": sid, "configId": "model", "type": "id", "value": "openai/gpt-6.2-sol"})
print("set model:", [c["currentValue"] for c in r["result"]["configOptions"] if c["configId"] == "model"][0])
r = call("session/set_config_option", {"sessionId": sid, "configId": "model", "type": "id", "value": "nope/x"})
print("set model bad:", r["error"]["code"])
r = call("nope", {})
print("unknown method error:", r["error"]["code"])
p.stdin.close(); p.wait(timeout=10)
print("exit:", p.returncode)
