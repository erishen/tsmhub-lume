#!/usr/bin/env python3
"""影子比对对拍夹具：同一端口同时提供主路径 /v1/chat/completions（SSE）和
影子路径 /anthropic/v1/messages（非流式 JSON），两者返回**相同**的
content / usage，用来验证影子比对能输出 match=1（确认一致）。

用法：python3 scripts/fixtures/mock_shadow_match.py [port]   (default 18225)
然后：
  TSM_BASE=http://127.0.0.1:18225 \
  SHADOW_PROTOCOL=anthropic SHADOW_UPSTREAM=http://127.0.0.1:18225/anthropic \
  ... lume tsmhub_lume.lume
  POST /v1/chat/completions {model:match-model,stream:true,...}
  → GET /api/edge/shadow 的 match 应为 1
"""
import http.server
import json
import socketserver
import sys

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 18225
TEXT = "MATCH-CONTENT"
PT, CT = 10, 5


def sse():
    frames = [
        {"object": "chat.completion.chunk",
         "choices": [{"index": 0, "delta": {"content": TEXT}, "finish_reason": None}]},
        {"object": "chat.completion.chunk",
         "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}],
         "usage": {"prompt_tokens": PT, "completion_tokens": CT, "total_tokens": PT + CT}},
    ]
    return ("".join("data: " + json.dumps(f) + "\n\n" for f in frames)
            + "data: [DONE]\n\n").encode()


def anthropic_json():
    return json.dumps({
        "content": [{"type": "text", "text": TEXT}],
        "stop_reason": "end_turn",
        "usage": {"input_tokens": PT, "output_tokens": CT},
    }).encode()


def anthropic_sse():
    frames = [
        {"type": "message_start", "message": {"usage": {"input_tokens": PT}}},
        {"type": "content_block_delta", "delta": {"text": TEXT}},
        {"type": "message_delta", "delta": {"stop_reason": "end_turn"},
         "usage": {"output_tokens": CT}},
        {"type": "message_stop"},
    ]
    return "".join("data: " + json.dumps(f) + "\n\n" for f in frames).encode()


class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _send(self, body, ctype):
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0))
        raw = self.rfile.read(n) if n else b""
        want_stream = False
        try:
            want_stream = bool(json.loads(raw).get("stream", False)) if raw else False
        except Exception:
            pass
        if self.path == "/v1/chat/completions":
            return self._send(sse(), "text/event-stream")
        if self.path == "/anthropic/v1/messages":
            if want_stream:
                return self._send(anthropic_sse(), "text/event-stream")
            return self._send(anthropic_json(), "application/json")
        self.send_response(404); self.end_headers()


class TS(socketserver.ThreadingTCPServer):
    allow_reuse_address = True


if __name__ == "__main__":
    with TS(("127.0.0.1", PORT), H) as srv:
        print(f"mock shadow-match on 127.0.0.1:{PORT}", flush=True)
        srv.serve_forever()
