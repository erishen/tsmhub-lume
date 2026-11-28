#!/usr/bin/env python3
"""Mock AWS SageMaker Runtime for the SageMaker PoC (poc/sagemaker-poc.lume).

POST /endpoints/{endpoint}/invocations

1) 验证 SigV4（service=sagemaker），与 mock_bedrock.py 同逻辑、共享凭证；
2) 按 endpoint 返回**模型特定**响应形状（SageMaker 没有统一 API）：
   - hf-tgi-endpoint        -> [{generated_text: "..."}]            (HuggingFace TGI)
   - jumpstart-llama-endpoint -> {outputs:[{text:"..."}], ...}       (JumpStart Llama)
   未知 endpoint -> 404。签名错/形状错 -> 403/400。

网关用配置化 adapter（endpoint + request_shape + response_path）适配不同模型，
本 mock 的两个 endpoint 用来证明这套策略能同时驱动两种不同形状。stdlib only。
用法：POC_AWS_SECRET=... python3 poc/mock_sagemaker.py [port]  (default 18290)
"""
import hashlib
import hmac
import http.server
import json
import os
import socketserver
import sys

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 18290
SECRET = os.environ.get("POC_AWS_SECRET", "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY")


def sign(key, msg):
    return hmac.new(key, msg.encode(), hashlib.sha256).digest()


def sha256hex(s):
    if isinstance(s, str):
        s = s.encode()
    return hashlib.sha256(s).hexdigest()


def verify_sigv4(method, path, query, hdrs, body):
    auth = hdrs.get("authorization", "")
    if not auth.startswith("AWS4-HMAC-SHA256 "):
        return "missing authorization"
    parts = {}
    for seg in auth[len("AWS4-HMAC-SHA256 "):].split(","):
        k, _, v = seg.strip().partition("=")
        parts[k] = v
    sig = parts.get("Signature")
    signed = parts.get("SignedHeaders")
    cred = parts.get("Credential")
    if not (sig and signed and cred):
        return "malformed authorization"
    try:
        _, date_stamp, region, service, _ = cred.split("/")
    except ValueError:
        return "malformed credential scope"
    if service != "sagemaker":
        return f"wrong service scope: {service}"
    amz_date = hdrs.get("x-amz-date", "")
    canon_headers = ""
    for k in signed.split(";"):
        v = hdrs.get(k, "")
        if isinstance(v, list):
            v = v[-1]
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
        return f"signature mismatch (expected {expected} got {sig})"
    if payload_hash != sha256hex(body):
        return "payload hash mismatch"
    return "ok"


def _responses(endpoint, req):
    if endpoint == "hf-tgi-endpoint":
        text = str(req.get("inputs", ""))
        return [{ "generated_text": f"hello from sagemaker TGI (input: {text})" }]
    if endpoint == "jumpstart-llama-endpoint":
        prompt = str(req.get("prompt", ""))
        return {
            "outputs": [{"text": f"hello from sagemaker JumpStart (prompt: {prompt})"}],
            "generated_tokens": 12,
        }
    return None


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
        path, _, query = self.path.partition("?")
        hdrs = {k.lower(): v for k, v in self.headers.items()}
        n = int(self.headers.get("Content-Length", 0))
        raw = self.rfile.read(n) if n else b""
        err = verify_sigv4("POST", path, query, hdrs, raw.decode())
        if err != "ok":
            return self._send(403, {"error": "SigV4 " + err})
        prefix = "/endpoints/"
        if not path.startswith(prefix) or not path.endswith("/invocations"):
            return self._send(404, {"error": "not an invocation endpoint"})
        endpoint = path[len(prefix):-len("/invocations")]
        try:
            req = json.loads(raw) if raw else {}
        except Exception:
            return self._send(400, {"error": "invalid json"})
        resp = _responses(endpoint, req)
        if resp is None:
            return self._send(404, {"error": f"unknown endpoint {endpoint}"})
        return self._send(200, resp)


class TS(socketserver.ThreadingTCPServer):
    allow_reuse_address = True


if __name__ == "__main__":
    with TS(("127.0.0.1", PORT), H) as srv:
        print(f"mock sagemaker on 127.0.0.1:{PORT} (SigV4 + 模型特定形状)", flush=True)
        srv.serve_forever()
