#!/usr/bin/env python3
"""Mock Google Gemini upstream for the Gemini PoC (poc/gemini-poc.lume).

Serves:
  POST /v1beta/models/{model}:generateContent          -> Gemini 非流式响应
  POST /v1beta/models/{model}:streamGenerateContent    -> Gemini SSE（流式）

两者都先校验 `x-goog-api-key` 头（与网关共享 API key），无/错 → 403。这证明网关
正确转发了 Google 的 API-key 认证。stdlib only。用法：
  POC_GOOGLE_KEY=... python3 poc/mock_gemini.py [port]   (default 18260)
"""
import http.server
import json
import os
import socketserver
import sys

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 18260
API_KEY = os.environ.get("POC_GOOGLE_KEY", "test-google-api-key")


def gemini_response(model):
    return {
        "candidates": [{
            "content": {"role": "model",
                        "parts": [{"text": f"hello from gemini (model {model})"}]},
            "finishReason": "STOP",
        }],
        "usageMetadata": {"promptTokenCount": 10, "candidatesTokenCount": 5,
                          "totalTokenCount": 15},
    }


def gemini_sse(model):
    """Gemini streamGenerateContent?alt=sse 的帧。每帧一个 data: JSON，无 [DONE]
    （Gemini 流以 usageMetadata 帧结束）。"""
    frames = [
        {"candidates": [{"content": {"role": "model",
                                     "parts": [{"text": "hello from gemini "}]},
                         "finishReason": None}]},
        {"candidates": [{"content": {"role": "model",
                                     "parts": [{"text": "(streaming)"}]},
                         "finishReason": None}]},
        {"candidates": [{"content": {}, "finishReason": "STOP"}],
         "usageMetadata": {"promptTokenCount": 10, "candidatesTokenCount": 5,
                           "totalTokenCount": 15}},
    ]
    return "".join("data: " + json.dumps(f) + "\n\n" for f in frames).encode()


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

    def _check_key(self):
        return self.headers.get("x-goog-api-key") == API_KEY

    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0))
        raw = self.rfile.read(n) if n else b""
        try:
            req = json.loads(raw) if raw else {}
        except Exception:
            req = {}
        if not self._check_key():
            return self._send(403, {"error": {"message": "missing/invalid x-goog-api-key"}})
        model = str(req.get("modelId") or req.get("model") or "?").replace("/", "_")
        # 端点: /v1beta/models/{model}:generateContent 或 :streamGenerateContent
        if ":streamGenerateContent" in self.path:
            body = gemini_sse(model)
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if ":generateContent" in self.path:
            return self._send(200, gemini_response(model))
        self.send_response(404); self.end_headers()


class TS(socketserver.ThreadingTCPServer):
    allow_reuse_address = True


if __name__ == "__main__":
    with TS(("127.0.0.1", PORT), H) as srv:
        print(f"mock gemini on 127.0.0.1:{PORT}", flush=True)
        srv.serve_forever()
