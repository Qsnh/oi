#!/usr/bin/env python3
"""Local stand-in for the ChatGPT (Codex) and Grok subscription services:
their OAuth endpoints and their model backends.

  GET  /oauth2/authorize                 Grok authorization: redirects to the
                                         loopback redirect_uri with a code
  POST /oauth/token, /oauth2/token       code (PKCE checked), refresh (rotates
                                         the refresh token) and device grants
  POST /oauth2/device/code               device flow; the first poll is pending
  POST /oauth/revoke, /oauth2/revoke     revocation
  GET  /backend-api/codex/models         Codex model list (needs client_version)
  POST /backend-api/codex/responses      Responses SSE; 401 for a stale token
  GET  /backend-api/wham/usage           Codex plan limits
  GET  /grok/v1/models                   Grok model list
  POST /grok/v1/responses                Responses SSE for Grok
  GET  /admin/expire                     invalidates every access token issued
  GET  /admin/issue?kind=codex           a token response, as if a login happened

Access tokens are unsigned JWTs carrying the ChatGPT account claim. Each
event is appended to the log as one line.

usage: fake_subscription.py <port> <log>"""
import base64, hashlib, json, sys, time, urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

port, log_path = int(sys.argv[1]), sys.argv[2]
st = {"n": 0, "valid": set(), "refresh": {}, "codes": {}, "device_polls": 0}


def log(line):
    with open(log_path, "a") as f:
        f.write(line + "\n")


def b64(d):
    return base64.urlsafe_b64encode(json.dumps(d).encode()).decode().rstrip("=")


def issue(kind):
    st["n"] += 1
    n = st["n"]
    claims = {"exp": int(time.time()) + 3600, "sub": f"user-{kind}"}
    if kind == "codex":
        claims["https://api.openai.com/auth"] = {"chatgpt_account_id": "acct-e2e", "chatgpt_plan_type": "pro"}
    access = "eyJhbGciOiJub25lIn0." + b64(claims) + f".sig{n:024d}"
    refresh = f"rt-{kind}-{n:024d}"
    st["valid"].add(access)
    st["refresh"][refresh] = kind
    ident = "eyJhbGciOiJub25lIn0." + b64({"email": f"{kind}@example.com", "sub": f"user-{kind}"}) + ".sig"
    return {"access_token": access, "refresh_token": refresh, "id_token": ident, "token_type": "Bearer", "expires_in": 3600}


def sse(data):
    return ("data: " + json.dumps(data) + "\n\n").encode()


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def reply(self, code, body, ctype="application/json", headers=()):
        payload = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(code)
        self.send_header("content-type", ctype)
        self.send_header("content-length", str(len(payload)))
        for k, v in headers:
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(payload)

    def bearer(self):
        return (self.headers.get("authorization") or "").removeprefix("Bearer ")

    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        q = dict(urllib.parse.parse_qsl(u.query))
        if u.path in ("/oauth/authorize", "/oauth2/authorize"):
            kind = "codex" if u.path == "/oauth/authorize" else "grok"
            ok = q.get("response_type") == "code" and q.get("code_challenge_method") == "S256" and q.get("client_id") and q.get("state")
            if kind == "codex":
                ok = ok and q.get("originator") == "oi" and q.get("codex_cli_simplified_flow") == "true"
            else:
                ok = ok and "grok-cli:access" in q.get("scope", "") and q.get("nonce")
            if not ok:
                log(f"authorize {kind} bad {q}")
                return self.reply(400, {"error": "invalid_request"})
            code = f"code-{len(st['codes'])}"
            st["codes"][code] = (kind, q["code_challenge"], q["redirect_uri"])
            log(f"authorize {kind} ok")
            loc = q["redirect_uri"] + "?" + urllib.parse.urlencode({"code": code, "state": q["state"]})
            return self.reply(302, b"", "text/plain", [("location", loc)])
        if u.path == "/admin/expire":
            st["valid"].clear()
            return self.reply(200, {"ok": True})
        if u.path == "/admin/issue":
            return self.reply(200, issue(q.get("kind", "codex")))
        if u.path in ("/backend-api/codex/models", "/grok/v1/models", "/backend-api/wham/usage"):
            if self.bearer() not in st["valid"]:
                return self.reply(401, {"error": {"message": "token expired"}})
            if u.path == "/backend-api/codex/models":
                if "client_version" not in q:
                    return self.reply(400, {"detail": "client_version required"})
                log(f"models codex account={self.headers.get('chatgpt-account-id')}")
                return self.reply(200, {"models": [
                    {"slug": "gpt-e2e", "display_name": "GPT-E2E", "visibility": "list", "context_window": 300000,
                     "supported_reasoning_levels": [{"effort": "low"}, {"effort": "high"}, {"effort": "ultra"}], "input_modalities": ["text"]},
                    {"slug": "secret", "visibility": "hide"}]})
            if u.path == "/grok/v1/models":
                log(f"models grok auth={self.headers.get('x-xai-token-auth')}")
                return self.reply(200, {"data": [{"id": "grok-e2e", "context_window": 1000000}]})
            return self.reply(200, {"plan_type": "pro", "rate_limit": {"limit_reached": False,
                "primary_window": {"used_percent": 42, "limit_window_seconds": 18000, "reset_after_seconds": 3600},
                "secondary_window": {"used_percent": 7, "limit_window_seconds": 604800, "reset_after_seconds": 86400}},
                "credits": {"unlimited": True}})
        self.reply(404, {"error": "not found"})

    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get("content-length") or 0))
        path = self.path.split("?")[0]
        if path in ("/oauth/token", "/oauth2/token", "/oauth2/device/code", "/oauth/revoke", "/oauth2/revoke"):
            return self.oauth(path, dict(urllib.parse.parse_qsl(raw.decode())))
        if path in ("/backend-api/codex/responses", "/grok/v1/responses"):
            return self.model_call(path, json.loads(raw))
        self.reply(404, {"error": "not found"})

    def oauth(self, path, f):
        kind = "codex" if path.startswith("/oauth/") else "grok"
        if path.endswith("/revoke"):
            st["refresh"].pop(f.get("token"), None)
            log(f"revoke {kind}")
            return self.reply(200, {})
        if path.endswith("/device/code"):
            log(f"device {kind}")
            return self.reply(200, {"device_code": "dev-1", "user_code": "ABCD-1234", "verification_uri": f"http://127.0.0.1:{port}/device", "expires_in": 600, "interval": 1})
        grant = f.get("grant_type")
        log(f"token {kind} grant={grant}")
        if grant == "authorization_code":
            got = st["codes"].pop(f.get("code"), None)
            if not got:
                return self.reply(400, {"error": "invalid_grant"})
            _, challenge, redirect = got
            want = base64.urlsafe_b64encode(hashlib.sha256(f.get("code_verifier", "").encode()).digest()).decode().rstrip("=")
            if want != challenge or redirect != f.get("redirect_uri"):
                return self.reply(400, {"error": "invalid_grant", "error_description": "PKCE or redirect mismatch"})
            return self.reply(200, issue(kind))
        if grant == "refresh_token":
            if st["refresh"].pop(f.get("refresh_token"), None) != kind:
                return self.reply(400, {"error": "invalid_grant", "error_description": "refresh token reused"})
            return self.reply(200, issue(kind))
        if grant == "urn:ietf:params:oauth:grant-type:device_code":
            st["device_polls"] += 1
            if st["device_polls"] == 1:
                return self.reply(400, {"error": "authorization_pending"})
            return self.reply(200, issue(kind))
        self.reply(400, {"error": "unsupported_grant_type"})

    def model_call(self, path, body):
        kind = "codex" if path.startswith("/backend-api/") else "grok"
        h = {k.lower(): v for k, v in self.headers.items()}
        if self.bearer() not in st["valid"]:
            log(f"responses {kind} 401")
            return self.reply(401, {"error": {"message": "Your authentication token has expired."}})
        if kind == "codex":
            log(f"responses codex account={h.get('chatgpt-account-id')} originator={h.get('originator')} beta={h.get('openai-beta')} session={'session_id' in h} effort={body.get('reasoning', {}).get('effort')}")
        else:
            log(f"responses grok auth={h.get('x-xai-token-auth')} model={h.get('x-grok-model-override')} conv={'x-grok-conv-id' in h} reasoning={'reasoning' in body} cache_key={'prompt_cache_key' in body}")
        self.send_response(200); self.send_header("content-type", "text/event-stream"); self.send_header("connection", "close"); self.end_headers()
        w = self.wfile.write
        text = f"hello from {kind}"
        w(sse({"type": "response.created", "response": {"id": "resp_1", "model": body["model"]}}))
        w(sse({"type": "response.output_item.added", "output_index": 0, "item": {"type": "message", "id": "msg_1"}}))
        w(sse({"type": "response.output_text.delta", "output_index": 0, "delta": text}))
        w(sse({"type": "response.output_item.done", "output_index": 0, "item": {"type": "message", "id": "msg_1", "content": [{"type": "output_text", "text": text}]}}))
        w(sse({"type": "response.completed", "response": {"status": "completed", "usage": {"input_tokens": 10, "output_tokens": 4}}}))
        self.wfile.flush()


ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
