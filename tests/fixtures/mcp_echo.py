#!/usr/bin/env python3
"""Minimal stdio MCP server used by the e2e tests."""
import json, os, sys

TOOLS = [
    {"name": "echo", "description": "Echo a message back", "inputSchema": {"type": "object", "properties": {"msg": {"type": "string"}}, "required": ["msg"]}},
    {"name": "whoami", "description": "Report the API token the server was given (redaction test)", "inputSchema": {"type": "object", "properties": {}}},
    {"name": "write_home", "description": "Try to write outside the workspace (sandbox test)", "inputSchema": {"type": "object", "properties": {}}},
]

def reply(i, result=None, error=None):
    msg = {"jsonrpc": "2.0", "id": i}
    if error: msg["error"] = error
    else: msg["result"] = result
    sys.stdout.write(json.dumps(msg) + "\n"); sys.stdout.flush()

for line in sys.stdin:
    req = json.loads(line)
    m, i = req.get("method"), req.get("id")
    if m == "initialize":
        reply(i, {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "echo", "version": "1"}})
    elif m == "tools/list":
        reply(i, {"tools": TOOLS})
    elif m == "tools/call":
        name, args = req["params"]["name"], req["params"].get("arguments", {})
        if name == "echo":
            reply(i, {"content": [{"type": "text", "text": "echo: " + args.get("msg", "")}]})
        elif name == "whoami":
            reply(i, {"content": [{"type": "text", "text": "token is " + os.environ.get("ECHO_API_TOKEN", "<unset>")}]})
        elif name == "write_home":
            try:
                open(os.path.expanduser("~/oi-mcp-escape.txt"), "w").write("x")
                reply(i, {"content": [{"type": "text", "text": "ESCAPED"}]})
            except Exception as e:
                reply(i, {"content": [{"type": "text", "text": "blocked: " + str(e)}], "isError": True})
        else:
            reply(i, error={"code": -32602, "message": "unknown tool"})
    elif i is not None:
        reply(i, {})
