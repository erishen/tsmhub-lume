#!/usr/bin/env python3
"""SSE/JSON upstream fixture for the on_chunk / shadow-protocol regressions.

Serves:
  GET  /sse                                  -> OpenAI-style SSE stream (~46KB,
                                                400 content events + usage + [DONE])
  POST /v1/chat/completions                  -> if body.stream=true: same SSE;
                                                else: OpenAI chat.completion JSON
                                                 (with usage) 

Content-Length is set so Lume's relay_body reads in 16384-byte blocks and calls
the on_chunk DSL hook once per block (~3-4 blocks). Deterministic, stdlib only.
Usage: python3 scripts/fixtures/mock_sse.py [port]  (default 18221)
"""
import http.server
import json
import os
import socketserver
import sys

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 18221


def sse():
    events = []
    for i in range(400):
        d = {"id": f"c{i}", "object": "chat.completion.chunk", "model": "mock",
             "choices": [{"delta": {"content": "hello "}, "index": 0,
                          "finish_reason": None}]}
        events.append("data: " + json.dumps(d) + "\n\n")
    events.append("data: " + json.dumps({
        "id": "c-final", "object": "chat.completion.chunk", "model": "mock",
        "choices": [{"delta": {}, "index": 0, "finish_reason": "stop"}],
        "usage": {"prompt_tokens": 1200, "completion_tokens": 340,
                  "total_tokens": 1540}}) + "\n\n")
    events.append("data: [DONE]\n\n")
    return "".join(events).encode()


def completion_json():
    return json.dumps({
        "id": "chatcmpl-poc", "object": "chat.completion", "created": 0,
        "model": "mock",
        "choices": [{"index": 0, "message": {"role": "assistant", "content": "hi"},
                     "finish_reason": "stop"}],
        "usage": {"prompt_tokens": 1200, "completion_tokens": 340,
                  "total_tokens": 1540}}).encode()


class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _send(self, ctype, body):
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-cache")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.startswith("/sse"):
            return self._send("text/event-stream", sse())
        self.send_response(404); self.end_headers()

    def do_POST(self):
        if not self.path.endswith("/chat/completions"):
            self.send_response(404); self.end_headers(); return
        n = int(self.headers.get("Content-Length", 0))
        raw = self.rfile.read(n) if n else b""
        try:
            req = json.loads(raw) if raw else {}
        except Exception:
            req = {}
        dump = os.environ.get("MOCK_DUMP_BODY")
        if dump:
            # 回归用：把上游真实收到的请求体落盘（仅测试环境，内容不含凭据）
            with open(dump, "ab") as f:
                f.write(raw + b"\n")
        if req.get("stream"):
            return self._send("text/event-stream", sse())
        return self._send("application/json", completion_json())


class TS(socketserver.ThreadingTCPServer):
    allow_reuse_address = True


if __name__ == "__main__":
    with TS(("127.0.0.1", PORT), H) as srv:
        print(f"mock SSE/JSON on 127.0.0.1:{PORT}", flush=True)
        srv.serve_forever()
