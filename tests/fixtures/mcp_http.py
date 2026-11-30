#!/usr/bin/env python3
"""Fake streamable-HTTP MCP server and OAuth authorization server for the e2e tests.

usage: mcp_http.py <port> <logfile> [api-key]

Endpoints (one process):
  /mcp        JSON responses; needs `X-Api-Key: <api-key>` when one is given;
              tools, resources and prompts
  /sse        event-stream responses; tools/call first sends a ping and a
              roots/list request and waits for the answers; tool `changed`
              announces notifications/tools/list_changed and adds tool `fresh`
  /auth/mcp   JSON responses behind OAuth (401 + WWW-Authenticate without a
              valid bearer token)
  /.well-known/oauth-protected-resource/auth/mcp, /.well-known/oauth-authorization-server/as,
  /as/register, /as/authorize (302 straight back to redirect_uri), /as/token
  /admin/revoke   invalidates every access token (refresh tokens stay valid)

Every notable event is appended to <logfile> as one line.
"""
import base64, hashlib, json, os, secrets, sys, threading, urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT, LOG = int(sys.argv[1]), sys.argv[2]
API_KEY = sys.argv[3] if len(sys.argv) > 3 else ""
BASE = f"http://127.0.0.1:{PORT}"
PNG = base64.b64encode(bytes.fromhex(
    "89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c489"
    "0000000d49444154789c6360f8cfc0f01f0005000201e7d3a8e10000000049454e44ae426082")).decode()

lock = threading.Lock()
sessions = {}            # sid -> path
replies = {}             # client reply id -> message
reply_cv = threading.Condition(lock)
fresh_tool = False
clients = {}             # client_id -> registration
codes = {}               # code -> request
access_tokens = set()
refresh_tokens = set()

def log(line):
    with lock:
        with open(LOG, "a") as f:
            f.write(line + "\n")

TOOLS = [
    {"name": "echo", "description": "Echo a message back over HTTP", "inputSchema": {"type": "object", "properties": {"msg": {"type": "string"}}}},
    {"name": "snap", "description": "Return a text block and a PNG image", "inputSchema": {"type": "object", "properties": {}}},
    {"name": "whoami", "description": "Report the credentials the request carried", "inputSchema": {"type": "object", "properties": {}}},
    {"name": "expire", "description": "Forget every session after answering", "inputSchema": {"type": "object", "properties": {}}},
]
SSE_TOOLS = [
    {"name": "echo", "description": "Echo over an event stream", "inputSchema": {"type": "object", "properties": {"msg": {"type": "string"}}}},
    {"name": "changed", "description": "Announce a changed tool list", "inputSchema": {"type": "object", "properties": {}}},
]

class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    # ---- plumbing ----
    def send_json(self, code, obj, headers=None):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def send_empty(self, code, headers=None):
        self.send_response(code)
        self.send_header("Content-Length", "0")
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(n) if n else b""

    def path_only(self):
        return urllib.parse.urlsplit(self.path).path

    # ---- OAuth ----
    def bearer_ok(self):
        auth = self.headers.get("Authorization", "")
        return auth.startswith("Bearer ") and auth[7:] in access_tokens

    def challenge(self):
        self.send_json(401, {"error": "invalid_token"}, {
            "WWW-Authenticate": f'Bearer resource_metadata="{BASE}/.well-known/oauth-protected-resource/auth/mcp", scope="mcp.read"'})

    def do_GET(self):
        p = self.path_only()
        q = dict(urllib.parse.parse_qsl(urllib.parse.urlsplit(self.path).query))
        if p == "/.well-known/oauth-protected-resource/auth/mcp":
            return self.send_json(200, {"resource": f"{BASE}/auth/mcp", "authorization_servers": [f"{BASE}/as"],
                                        "scopes_supported": ["mcp.read", "mcp.write"], "bearer_methods_supported": ["header"]})
        if p == "/.well-known/oauth-authorization-server/as":
            return self.send_json(200, {"issuer": f"{BASE}/as", "authorization_endpoint": f"{BASE}/as/authorize",
                                        "token_endpoint": f"{BASE}/as/token", "registration_endpoint": f"{BASE}/as/register",
                                        "response_types_supported": ["code"], "grant_types_supported": ["authorization_code", "refresh_token"],
                                        "code_challenge_methods_supported": ["S256"], "token_endpoint_auth_methods_supported": ["none"]})
        if p == "/as/authorize":
            c = clients.get(q.get("client_id"))
            problems = [k for k, ok in [
                ("client_id", c is not None),
                ("redirect_uri", c is not None and q.get("redirect_uri") in c["redirect_uris"]),
                ("response_type", q.get("response_type") == "code"),
                ("pkce", q.get("code_challenge_method") == "S256" and len(q.get("code_challenge", "")) == 43),
                ("state", bool(q.get("state"))),
                ("resource", q.get("resource") == f"{BASE}/auth/mcp"),
                ("scope", q.get("scope") == "mcp.read"),
            ] if not ok]
            if problems:
                log("authorize rejected " + ",".join(problems))
                return self.send_json(400, {"error": "invalid_request", "error_description": ",".join(problems)})
            code = "code-" + secrets.token_hex(8)
            codes[code] = q
            log("authorize ok")
            loc = q["redirect_uri"] + "?" + urllib.parse.urlencode({"code": code, "state": q["state"]})
            return self.send_empty(302, {"Location": loc})
        if p in ("/mcp", "/sse", "/auth/mcp"):
            # no server-initiated stream on GET
            return self.send_empty(405)
        if p == "/admin/revoke":
            access_tokens.clear()
            log("revoked")
            return self.send_json(200, {"ok": True})
        self.send_empty(404)

    def do_DELETE(self):
        p = self.path_only()
        sid = self.headers.get("Mcp-Session-Id", "")
        with lock:
            known = sessions.pop(sid, None) is not None
        log(f"DELETE {p} {'known' if known else 'unknown'}")
        self.send_empty(200 if known else 404)

    def do_POST(self):
        p = self.path_only()
        raw = self.body()
        if p == "/as/register":
            req = json.loads(raw)
            cid = "client-" + secrets.token_hex(4)
            clients[cid] = {"redirect_uris": req.get("redirect_uris", []), "auth": req.get("token_endpoint_auth_method")}
            log(f"register auth={req.get('token_endpoint_auth_method')} redirect={req['redirect_uris'][0].rsplit(':', 1)[0]}")
            return self.send_json(201, {"client_id": cid, "redirect_uris": req["redirect_uris"], "token_endpoint_auth_method": "none"})
        if p == "/as/token":
            f = dict(urllib.parse.parse_qsl(raw.decode()))
            grant = f.get("grant_type")
            if grant == "authorization_code":
                q = codes.pop(f.get("code"), None)
                challenge = base64.urlsafe_b64encode(hashlib.sha256(f.get("code_verifier", "").encode()).digest()).rstrip(b"=").decode()
                if not q or q["client_id"] != f.get("client_id") or q["redirect_uri"] != f.get("redirect_uri") \
                        or q["code_challenge"] != challenge or f.get("resource") != f"{BASE}/auth/mcp":
                    log("token rejected authorization_code")
                    return self.send_json(400, {"error": "invalid_grant"})
                rt = "rt-" + secrets.token_hex(12)
                refresh_tokens.add(rt)
            elif grant == "refresh_token":
                rt = f.get("refresh_token")
                if rt not in refresh_tokens or f.get("resource") != f"{BASE}/auth/mcp":
                    log("token rejected refresh_token")
                    return self.send_json(400, {"error": "invalid_grant"})
            else:
                return self.send_json(400, {"error": "unsupported_grant_type"})
            at = "at-" + secrets.token_hex(12)
            access_tokens.add(at)
            log(f"token grant={grant}")
            out = {"access_token": at, "token_type": "Bearer", "expires_in": 3600, "scope": "mcp.read"}
            if grant == "authorization_code":
                out["refresh_token"] = rt
            return self.send_json(200, out)
        if p not in ("/mcp", "/sse", "/auth/mcp"):
            return self.send_empty(404)
        if p == "/mcp" and API_KEY and self.headers.get("X-Api-Key") != API_KEY:
            return self.send_json(403, {"error": "bad api key"})
        if p == "/auth/mcp" and not self.bearer_ok():
            log("401 /auth/mcp")
            return self.challenge()
        accept = self.headers.get("Accept", "")
        if "application/json" not in accept or "text/event-stream" not in accept:
            return self.send_json(406, {"error": "Accept must list application/json and text/event-stream"})
        msg = json.loads(raw)
        method, mid = msg.get("method"), msg.get("id")
        if method == "initialize":
            sid = secrets.token_hex(8)
            with lock:
                sessions[sid] = p
            caps = {"tools": {"listChanged": True}} if p == "/sse" else {"tools": {}}
            if p == "/mcp":
                caps.update({"resources": {}, "prompts": {}})
            client_caps = msg["params"].get("capabilities", {})
            log(f"initialize {p} roots={'roots' in client_caps}")
            return self.send_json(200, {"jsonrpc": "2.0", "id": mid, "result": {
                "protocolVersion": "2025-03-26" if p == "/sse" else "2025-06-18", "capabilities": caps,
                "serverInfo": {"name": "fake-http", "version": "1"}, "instructions": f"Use the {p} tools."}},
                {"Mcp-Session-Id": sid})
        sid = self.headers.get("Mcp-Session-Id")
        if not sid:
            return self.send_json(400, {"error": "missing Mcp-Session-Id"})
        with lock:
            known = sid in sessions
        if not known:
            log(f"404 {p}")
            return self.send_json(404, {"error": "unknown session"})
        want = "2025-03-26" if p == "/sse" else "2025-06-18"
        if self.headers.get("MCP-Protocol-Version") != want:
            log(f"bad version header {self.headers.get('MCP-Protocol-Version')}")
            return self.send_json(400, {"error": "MCP-Protocol-Version"})
        if method is None:
            # a reply to one of our requests
            with reply_cv:
                replies[mid] = msg
                reply_cv.notify_all()
            return self.send_empty(202)
        if mid is None:
            log(f"notification {method}")
            return self.send_empty(202)
        result = self.rpc(p, method, msg.get("params") or {})
        if p == "/sse":
            return self.stream(mid, method, msg.get("params") or {}, result)
        self.send_json(200, {"jsonrpc": "2.0", "id": mid, **result})
        if method == "tools/call" and msg["params"]["name"] == "expire":
            with lock:
                sessions.clear()

    def rpc(self, p, method, params):
        if method == "tools/list":
            tools = SSE_TOOLS + ([{"name": "fresh", "description": "Appeared after list_changed", "inputSchema": {"type": "object"}}] if fresh_tool else []) \
                if p == "/sse" else TOOLS
            return {"result": {"tools": tools}}
        if method == "tools/call":
            name, args = params["name"], params.get("arguments") or {}
            if name == "echo":
                return {"result": {"content": [{"type": "text", "text": "echo: " + args.get("msg", "")}]}}
            if name == "snap":
                return {"result": {"content": [{"type": "text", "text": "snapshot taken"}, {"type": "image", "mimeType": "image/png", "data": PNG}]}}
            if name == "whoami":
                return {"result": {"content": [{"type": "text", "text": f"key={self.headers.get('X-Api-Key', '')} auth={self.headers.get('Authorization', '')}"}]}}
            if name == "expire":
                return {"result": {"content": [{"type": "text", "text": "sessions expired"}]}}
            if name == "changed":
                return {"result": {"content": [{"type": "text", "text": "tool list changed"}]}}
            return {"result": {"content": [{"type": "text", "text": "no such tool"}], "isError": True}}
        if method == "resources/list":
            return {"result": {"resources": [{"uri": "mem://readme", "name": "readme", "description": "Read me", "mimeType": "text/plain"},
                                             {"uri": "mem://logo", "name": "logo", "mimeType": "image/png"}]}}
        if method == "resources/read":
            if params.get("uri") == "mem://logo":
                return {"result": {"contents": [{"uri": "mem://logo", "mimeType": "image/png", "blob": PNG}]}}
            return {"result": {"contents": [{"uri": params.get("uri"), "mimeType": "text/plain", "text": "hello from a resource"}]}}
        if method == "prompts/list":
            return {"result": {"prompts": [{"name": "review", "description": "Review a file", "arguments": [{"name": "file", "description": "path", "required": True}]}]}}
        if method == "prompts/get":
            f = (params.get("arguments") or {}).get("file", "?")
            return {"result": {"messages": [{"role": "user", "content": {"type": "text", "text": f"Please review {f}."}},
                                            {"role": "assistant", "content": {"type": "image", "mimeType": "image/png", "data": PNG}}]}}
        if method == "ping":
            return {"result": {}}
        return {"error": {"code": -32601, "message": "method not found"}}

    def stream(self, mid, method, params, result):
        global fresh_tool
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.end_headers()

        def event(obj):
            self.wfile.write(b"event: message\ndata: " + json.dumps(obj).encode() + b"\n\n")
            self.wfile.flush()

        def ask(rid, m):
            event({"jsonrpc": "2.0", "id": rid, "method": m})
            with reply_cv:
                reply_cv.wait_for(lambda: rid in replies, timeout=5)
                return replies.pop(rid, None)

        if method == "tools/call":
            n = secrets.token_hex(3)
            got = ask("srv-ping-" + n, "ping")
            log("ping answered" if got and got.get("result") == {} else f"ping unanswered {got}")
            got = ask("srv-roots-" + n, "roots/list")
            roots = (got or {}).get("result", {}).get("roots", [])
            log("roots " + " ".join(r["uri"] for r in roots))
            got = ask("srv-sample-" + n, "sampling/createMessage")
            log(f"sampling error {(got or {}).get('error', {}).get('code')}")
            if params.get("name") == "changed":
                fresh_tool = True
                event({"jsonrpc": "2.0", "method": "notifications/tools/list_changed"})
        event({"jsonrpc": "2.0", "id": mid, **result})

ThreadingHTTPServer.daemon_threads = True
ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
