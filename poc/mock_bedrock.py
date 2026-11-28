#!/usr/bin/env python3
"""Mock AWS Bedrock Runtime upstream for the SigV4 PoC (poc/bedrock-poc.lume).

POST /model/{modelId}/converse —— 先**验证 SigV4 签名**（用与网关共享的 secret
重算，从 Authorization 的 SignedHeaders 取实际收到的头），再返回 Bedrock Converse
响应。签名错误 → 403。这证明网关在 Lume 里算的 SigV4 是正确的。

共享凭证：POC_AWS_SECRET / POC_AWS_ACCESS（默认 AWS 文档测试向量）。stdlib only。
用法：python3 poc/mock_bedrock.py [port]  (default 18250)
"""
import hashlib
import hmac
import http.server
import json
import os
import socketserver
import sys

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 18250
SECRET = os.environ.get("POC_AWS_SECRET", "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY")
ACCESS = os.environ.get("POC_AWS_ACCESS", "AKIDEXAMPLE")


def sign(key, msg):
    return hmac.new(key, msg.encode(), hashlib.sha256).digest()


def sha256hex(s):
    if isinstance(s, str):
        s = s.encode()
    return hashlib.sha256(s).hexdigest()


def verify_sigv4(method, path, query, hdrs, body):
    auth = hdrs.get("authorization", "")
    if not auth.startswith("AWS4-HMAC-SHA256 "):
        return None, "missing authorization"
    parts = {}
    for seg in auth[len("AWS4-HMAC-SHA256 "):].split(","):
        k, _, v = seg.strip().partition("=")
        parts[k] = v
    sig = parts.get("Signature")
    signed = parts.get("SignedHeaders")
    cred = parts.get("Credential")
    if not (sig and signed and cred):
        return None, "malformed authorization"
    try:
        _, date_stamp, region, service, _ = cred.split("/")
    except ValueError:
        return None, "malformed credential scope"
    amz_date = hdrs.get("x-amz-date", "")
    canon_headers = ""
    for k in signed.split(";"):
        v = hdrs.get(k, "")
        if isinstance(v, list):
            v = v[-1]  # 重复头取最后一个（与网关一致）
        canon_headers += k + ":" + v.strip() + "\n"
    payload_hash = hdrs.get("x-amz-content-sha256", sha256hex(body))
    canon_req = "\n".join([method, path, query, canon_headers, signed, payload_hash])
    scope = f"{date_stamp}/{region}/{service}/aws4_request"
    sts = "\n".join(["AWS4-HMAC-SHA256", amz_date, scope, sha256hex(canon_req)])
    kDate = sign(("AWS4" + SECRET).encode(), date_stamp)
    kRegion = sign(kDate, region)
    kService = sign(kRegion, service)
    kSigning = sign(kService, "aws4_request")
    expected = hmac.new(kSigning, sts.encode(), hashlib.sha256).hexdigest()
    if expected != sig:
        return None, f"signature mismatch (expected {expected} got {sig})"
    if payload_hash != sha256hex(body):
        return None, "payload hash mismatch"
    return {"scope": scope, "signed": signed}, "ok"


class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _send(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0))
        raw = self.rfile.read(n) if n else b""
        try:
            req = json.loads(raw) if raw else {}
        except Exception:
            req = {}
        path, _, query = self.path.partition("?")
        hdrs = {k.lower(): v for k, v in self.headers.items()}
        info, err = verify_sigv4("POST", path, query, hdrs, raw.decode())
        if err != "ok":
            return self._send(403, {"error": {"message": "SigV4 " + err, "type": "unauthorized"}})
        # 网关传的 modelId
        model_id = str(req.get("modelId", "?")).replace("/", "_")
        resp = {
            "output": {"message": {"role": "assistant",
                                   "content": [{"text": f"hello from bedrock (model {model_id})"}]}},
            "stopReason": "end_turn",
            "usage": {"inputTokens": 10, "outputTokens": 5, "totalTokens": 15},
        }
        return self._send(200, resp)


class TS(socketserver.ThreadingTCPServer):
    allow_reuse_address = True


if __name__ == "__main__":
    with TS(("127.0.0.1", PORT), H) as srv:
        print(f"mock bedrock on 127.0.0.1:{PORT}", flush=True)
        srv.serve_forever()
