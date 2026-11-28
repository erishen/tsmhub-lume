#!/usr/bin/env python3
"""Mock Cohere Chat v2 upstream for the Cohere PoC (poc/cohere-poc.lume).

Serves POST /v2/chat.

Checks:
  1. `Authorization: Bearer <POC_COHERE_KEY>` (Cohere 与 OpenAI 同用 Bearer，但形状不同)
  2. body 有 `message` (Cohere 把当前轮放 message，历史放 chat_history；无 OpenAI 的 messages[])

Responses are Cohere-shaped:
  - 非流式: {text, finish_reason, meta.tokens.{input_tokens,output_tokens}}
  - 流式: **事件型 SSE** —— stream-start / text-generation / stream-end
    (不是 OpenAI 的 choices[].delta.content，且无 [DONE]；以 stream-end 结束)
stdlib only。用法：POC_COHERE_KEY=... python3 poc/mock_cohere.py [port]  (default 18280)
"""
import http.server
import json
import os
import socketserver
import sys

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 18280
API_KEY = os.environ.get("POC_COHERE_KEY", "test-cohere-api-key")


def _chat_resp(model, message):
    return {
        "id": "cohere-mock-1",
        "text": f"hello from cohere (model {model}, you said: {message})",
        "chat_history": [],
        "finish_reason": "COMPLETE",
        "meta": {
            "api_version": {"version": "2"},
            "tokens": {"input_tokens": 10, "output_tokens": 5},
        },
    }


def _sse(model, message):
    frames = [
        {"type": "stream-start", "generation_id": "gen-cohere-1"},
        {"type": "text-generation", "text": "hello from cohere "},
        {"type": "text-generation", "text": f"(model {model})"},
        {"type": "stream-end", "finish_reason": "COMPLETE",
         "response": {"meta": {"tokens": {"input_tokens": 10, "output_tokens": 5}}}},
    ]
    # Cohere 事件型 SSE：每帧一个 data: JSON，无 [DONE]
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

    def do_POST(self):
        if self.headers.get("Authorization") != "Bearer " + API_KEY:
            return self._send(403, {"error": "missing/invalid Bearer token"})
        if self.path.split("?")[0] != "/v2/chat":
            return self._send(404, {"error": "not a Cohere chat endpoint"})

        n = int(self.headers.get("Content-Length", 0))
        raw = self.rfile.read(n) if n else b""
        try:
            req = json.loads(raw) if raw else {}
        except Exception:
            req = {}
        if "message" not in req:
            return self._send(400, {"error": "missing Cohere `message` field"})
        model = str(req.get("model", "command-r-plus"))
        message = str(req.get("message", ""))

        if req.get("stream", False):
            body = _sse(model, message)
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        return self._send(200, _chat_resp(model, message))


class TS(socketserver.ThreadingTCPServer):
    allow_reuse_address = True


if __name__ == "__main__":
    with TS(("127.0.0.1", PORT), H) as srv:
        print(f"mock cohere on 127.0.0.1:{PORT} (Bearer + Cohere chat shape)", flush=True)
        srv.serve_forever()
