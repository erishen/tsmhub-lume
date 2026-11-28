#!/usr/bin/env python3
"""Mock upstream providers for the route+adapter PoC (poc/route-poc.lume).

Serves three independent "providers" on one port, each toggleable to fail:
  POST /openai-a/v1/chat/completions   OpenAI 格式（或 500，若 .fail-a 存在）
  POST /openai-b/v1/chat/completions   OpenAI 格式（或 500，若 .fail-b 存在）
  POST /anthropic/v1/messages          Anthropic 格式（或 500，若 .fail-anthro 存在）

失败开关：在 --state-dir 下创建/删除对应 marker 文件（touch .fail-a / rm .fail-a）。
只依赖 Python 标准库，无第三方包。用法：
  python3 poc/mock_providers.py <state-dir> <port>
"""
import http.server
import json
import os
import socketserver
import sys

STATE_DIR = sys.argv[1] if len(sys.argv) > 1 else "/tmp/poc-state"
PORT = int(sys.argv[2]) if len(sys.argv) > 2 else 18210
os.makedirs(STATE_DIR, exist_ok=True)


def failed(name):
    return os.path.exists(os.path.join(STATE_DIR, f".fail-{name}"))


def openai_response(model, content):
    return {
        "id": "chatcmpl-poc", "object": "chat.completion", "created": 0, "model": model,
        "choices": [{"index": 0, "message": {"role": "assistant", "content": content},
                     "finish_reason": "stop"}],
        "usage": {"prompt_tokens": 10, "completion_tokens": 5, "total_tokens": 15},
    }


def anthropic_response(model, content):
    return {
        "id": "msg_poc", "type": "message", "role": "assistant", "model": model,
        "content": [{"type": "text", "text": content}],
        "stop_reason": "end_turn",
        "usage": {"input_tokens": 10, "output_tokens": 5},
    }


def anthropic_sse(model):
    """Anthropic 格式的 SSE（stream:true）。每帧一个 data: JSON（无 event: 行，
    便于网关按 \\n\\n 切帧后直接 json() 解析）。"""
    frames = [
        {"type": "message_start", "message": {
            "id": "msg_poc", "type": "message", "role": "assistant", "model": model,
            "content": [], "usage": {"input_tokens": 10, "output_tokens": 1}}},
        {"type": "content_block_start", "index": 0,
         "content_block": {"type": "text", "text": ""}},
        {"type": "content_block_delta", "index": 0,
         "delta": {"type": "text_delta", "text": "hello from anthropic "}},
        {"type": "content_block_delta", "index": 0,
         "delta": {"type": "text_delta", "text": "(streaming)"}},
        {"type": "content_block_stop", "index": 0},
        {"type": "message_delta", "delta": {"stop_reason": "end_turn"},
         "usage": {"output_tokens": 5}},
        {"type": "message_stop"},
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

    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0))
        raw = self.rfile.read(n) if n else b""
        try:
            req = json.loads(raw) if raw else {}
        except Exception:
            req = {}
        model = str(req.get("model", "?"))
        if self.path.startswith("/openai-a/v1/chat/completions"):
            if failed("a"):
                return self._send(500, {"error": {"message": "upstream a failed", "type": "server_error"}})
            return self._send(200, openai_response("openai-a", "hello from openai-a (model " + model + ")"))
        if self.path.startswith("/openai-b/v1/chat/completions"):
            if failed("b"):
                return self._send(500, {"error": {"message": "upstream b failed", "type": "server_error"}})
            return self._send(200, openai_response("openai-b", "hello from openai-b (model " + model + ")"))
        if self.path.startswith("/anthropic/v1/messages"):
            if failed("anthro"):
                return self._send(500, {"error": {"message": "anthropic failed", "type": "server_error"}})
            if req.get("stream"):
                body = anthropic_sse("claude-3-5-haiku")
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Cache-Control", "no-cache")
                self.end_headers()
                self.wfile.write(body)
                return
            return self._send(200, anthropic_response("claude-3-5-haiku",
                                                      "hello from anthropic (model " + model + ")"))
        return self._send(404, {"error": {"message": "unknown path " + self.path}})


class ThreadingServer(socketserver.ThreadingTCPServer):
    allow_reuse_address = True


if __name__ == "__main__":
    with ThreadingServer(("127.0.0.1", PORT), H) as srv:
        print(f"mock providers on 127.0.0.1:{PORT} (state dir {STATE_DIR})", flush=True)
        srv.serve_forever()
