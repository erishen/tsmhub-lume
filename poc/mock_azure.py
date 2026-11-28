#!/usr/bin/env python3
"""Mock Azure OpenAI upstream for the Azure PoC (poc/azure-poc.lume).

Serves the Azure-style endpoint:
  POST /openai/deployments/{deployment}/chat/completions?api-version=...

Checks (all must pass, else 403/400):
  1. `api-key` header equals POC_AZURE_KEY (Azure 用 api-key，不是 Bearer)
  2. `api-version` query parameter present
  3. deployment path present (客户端 model → Azure deployment 的映射由网关做)

Responses are OpenAI-shaped (Azure OpenAI 的响应/流形状与 OpenAI 一致)，
非流式返回 JSON，流式返回 OpenAI SSE (data: ... + [DONE])。
stdlib only。用法：POC_AZURE_KEY=... python3 poc/mock_azure.py [port]  (default 18270)
"""
import http.server
import json
import os
import socketserver
import sys

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 18270
API_KEY = os.environ.get("POC_AZURE_KEY", "test-azure-api-key")
API_VERSION = os.environ.get("POC_AZURE_APIVER", "2024-10-21")


def _completion(model, deployment):
    return {
        "id": "chatcmpl-azure-mock",
        "object": "chat.completion",
        "created": 1730000000,
        "model": model,
        "choices": [{"index": 0,
                     "message": {"role": "assistant",
                                 "content": f"hello from azure (deployment {deployment}, model {model})"},
                     "finish_reason": "stop"}],
        "usage": {"prompt_tokens": 10, "completion_tokens": 5, "total_tokens": 15},
    }


def _sse(model, deployment):
    frames = [
        {"id": "chatcmpl-azure-mock", "object": "chat.completion.chunk",
         "choices": [{"index": 0, "delta": {"content": "hello from azure "}, "finish_reason": None}]},
        {"id": "chatcmpl-azure-mock", "object": "chat.completion.chunk",
         "choices": [{"index": 0, "delta": {"content": f"(deployment {deployment})"}, "finish_reason": None}]},
        {"id": "chatcmpl-azure-mock", "object": "chat.completion.chunk",
         "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}],
         "usage": {"prompt_tokens": 10, "completion_tokens": 5, "total_tokens": 15}},
    ]
    out = "".join("data: " + json.dumps(f) + "\n\n" for f in frames)
    return (out + "data: [DONE]\n\n").encode()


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
        from urllib.parse import parse_qs
        path, _, qs = self.path.partition("?")
        query = parse_qs(qs)
        # 1) api-key 头（Azure 专属）
        if self.headers.get("api-key") != API_KEY:
            return self._send(403, {"error": {"message": "missing/invalid api-key header"}})
        # 2) api-version query
        if query.get("api-version", [None])[0] != API_VERSION:
            return self._send(400, {"error": {"message": f"api-version mismatch (expected {API_VERSION})"}})
        # 3) deployment path
        prefix = "/openai/deployments/"
        if not path.startswith(prefix) or "/chat/completions" not in path:
            return self._send(404, {"error": {"message": "not an Azure chat endpoint"}})
        deployment = path[len(prefix):path.index("/chat/completions")]

        n = int(self.headers.get("Content-Length", 0))
        raw = self.rfile.read(n) if n else b""
        try:
            req = json.loads(raw) if raw else {}
        except Exception:
            req = {}
        model = str(req.get("model") or deployment)
        want_stream = bool(req.get("stream", False))

        if want_stream:
            body = _sse(model, deployment)
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        return self._send(200, _completion(model, deployment))


class TS(socketserver.ThreadingTCPServer):
    allow_reuse_address = True


if __name__ == "__main__":
    with TS(("127.0.0.1", PORT), H) as srv:
        print(f"mock azure on 127.0.0.1:{PORT} (api-key / api-version verified)", flush=True)
        srv.serve_forever()
