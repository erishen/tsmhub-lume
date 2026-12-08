#!/usr/bin/env bash
# scripts/test_stream_head_budget.sh -- 流式候选首字节预算回归（临时实例 + mock 上游）
#
# 覆盖 0.15.3 C 运行时新增的首字节预算：
#   1) 主候选响应头慢于均分份额时，按份额放弃并切备候选，总耗时接近份额；
#   2) 响应头已返回后的慢 body 仍使用总预算，不会被首字节份额提前截断；
#   3) 响应头后上游断流时补 OpenAI 兼容的 data 错误帧，而不是静默半截。
#
# 旧版 lume（无 targets/on_attempt）不支持该路径，脚本显式 SKIP。
# 依赖：python3、curl；临时实例和 mock 自动清理。
set -uo pipefail

for v in TSM_ADMIN TSM_ADMIN_FILE TSM_CLIENT_KEY TSM_LUME_AUTH LLM_API_KEY \
         PEER_SHARED PEERS HTPASSWD_FILE LUME_SELF_ROUTE_KEYS LUME_STREAM_KEYS; do
  unset "$v" 2>/dev/null || true
done

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LUME="${LUME:-$ROOT/vendor/lume/bin/lume}"

[ -x "$LUME" ] || { echo "FAIL: missing $LUME (run make vendor first)" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "FAIL: python3 required" >&2; exit 1; }

if ! "$LUME" --version 2>/dev/null | grep -q '0\.15\.3'; then
  echo "SKIP: $(basename "$LUME") lacks per-candidate head budget"
  exit 0
fi

TMPDIR_S="$(mktemp -d)"
LUME_PID=""; MOCK_PIDS=()
cleanup() {
  [ -n "$LUME_PID" ] && kill "$LUME_PID" 2>/dev/null || true
  for p in "${MOCK_PIDS[@]}"; do kill "$p" 2>/dev/null || true; done
  rm -rf "$TMPDIR_S"
}
trap cleanup EXIT

free_port() {
  python3 - <<'PY'
import socket
s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()
PY
}

# mock 是后台 python 进程，启动到真正 bind 需要时间；不等就绪就发请求，
# 慢机器（CI runner）上会连到未监听端口，proxy_stream 立刻 502 并断定为失败。
wait_port() { # $1=port $2=label
  local p="$1" label="$2" i
  for i in $(seq 1 40); do
    if python3 -c 'import socket,sys
s=socket.socket(); s.settimeout(0.5)
sys.exit(0 if s.connect_ex(("127.0.0.1", int(sys.argv[1]))) == 0 else 1)' "$p" 2>/dev/null; then
      return 0
    fi
    sleep 0.25
  done
  echo "FAIL: $label mock (127.0.0.1:$p) 未就绪" >&2
  return 1
}

HEADS_PORT="$(free_port)"
GOOD_PORT="$(free_port)"
BODY_PORT="$(free_port)"
MID_PORT="$(free_port)"
LUME_PORT="$(free_port)"

cat > "$TMPDIR_S/mock.py" <<'PY'
import sys, time
from http.server import BaseHTTPRequestHandler, HTTPServer
port, delay, where, log = int(sys.argv[1]), float(sys.argv[2]), sys.argv[3], sys.argv[4]
class H(BaseHTTPRequestHandler):
    def do_POST(self):
        with open(log, "a") as f: f.write("1\n")
        if where == "head" and delay:
            time.sleep(delay)
        body = b'data: {"choices":[{"delta":{"content":"ok"}}]}\n\ndata: [DONE]\n\n'
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if where == "body" and delay:
            time.sleep(delay)
        self.wfile.write(body)
    def log_message(self, *a): pass
HTTPServer(("127.0.0.1", port), H).serve_forever()
PY

for spec in "$HEADS_PORT 4 head $TMPDIR_S/headslow.log" \
            "$GOOD_PORT 0 head $TMPDIR_S/good.log" \
            "$BODY_PORT 4 body $TMPDIR_S/bodyslow.log"; do
  set -- $spec
  python3 "$TMPDIR_S/mock.py" "$1" "$2" "$3" "$4" >/dev/null 2>&1 &
  MOCK_PIDS+=("$!"); disown "$!" 2>/dev/null || true
done
for p in "$HEADS_PORT" "$GOOD_PORT" "$BODY_PORT"; do
  wait_port "$p" mock || exit 1
done

cat > "$TMPDIR_S/trunc.py" <<'PYX'
import sys, time
from http.server import BaseHTTPRequestHandler, HTTPServer
port = int(sys.argv[1])
body = b'data: {"choices":[{"delta":{"content":"partial"}}]}\n\n' \
       b'data: {"choices":[{"delta":{"content":"never"}}]}\n\n' \
       b'data: [DONE]\n\n'
class H(BaseHTTPRequestHandler):
    def do_POST(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body[:40]); self.wfile.flush()
        time.sleep(0.2)
        self.close_connection = True
        self.connection.close()
    def log_message(self, *a): pass
HTTPServer(("127.0.0.1", port), H).serve_forever()
PYX
python3 "$TMPDIR_S/trunc.py" "$MID_PORT" >/dev/null 2>&1 &
MOCK_PIDS+=("$!"); disown "$!" 2>/dev/null || true
wait_port "$MID_PORT" trunc || exit 1

cat > "$TMPDIR_S/app.lume" <<LUME
get "/head", (req) => {
  return { proxy_stream: { targets: [
    { id: "headslow", url: "http://127.0.0.1:$HEADS_PORT/v1", method: "POST", body: "{}" },
    { id: "good", url: "http://127.0.0.1:$GOOD_PORT/v1", method: "POST", body: "{}" }
  ], timeout: 6, allow_private: true } };
};
get "/body", (req) => {
  return { proxy_stream: { targets: [
    { id: "bodyslow", url: "http://127.0.0.1:$BODY_PORT/v1", method: "POST", body: "{}" }
  ], timeout: 6, allow_private: true } };
};
get "/mid", (req) => {
  return { proxy_stream: { targets: [
    { id: "mid", url: "http://127.0.0.1:$MID_PORT/v1", method: "POST", body: "{}" }
  ], timeout: 6, allow_private: true } };
};
run();
LUME

(cd "$TMPDIR_S" && PORT="$LUME_PORT" LUME_BIND=127.0.0.1 "$LUME" "$TMPDIR_S/app.lume") \
  >"$TMPDIR_S/lume.log" 2>&1 &
LUME_PID=$!
disown "$LUME_PID" 2>/dev/null || true

for _ in $(seq 1 40); do
  curl -s --noproxy '*' -o /dev/null "http://127.0.0.1:$LUME_PORT/" && break
  sleep 0.25
done

curl_one() {
  local path="$1" out="$2"
  curl -sS --noproxy '*' --max-time 12 -o "$out" -w '%{http_code} %{time_total}' \
    "http://127.0.0.1:$LUME_PORT$path"
}

read -r HEAD_CODE HEAD_TIME <<<"$(curl_one /head "$TMPDIR_S/head.out")"
read -r BODY_CODE BODY_TIME <<<"$(curl_one /body "$TMPDIR_S/body.out")"
read -r MID_CODE MID_TIME <<<"$(curl_one /mid "$TMPDIR_S/mid.out")"

fail=0
check() { if ! eval "$1"; then echo "FAIL: $2"; fail=1; fi; }

check '[ "$HEAD_CODE" = 200 ]' "head route returned $HEAD_CODE"
check 'grep -q "\[DONE\]" "$TMPDIR_S/head.out"' "head response incomplete"
check 'python3 -c "import sys; sys.exit(0 if 2.5 <= float(sys.argv[1]) <= 5.0 else 1)" "$HEAD_TIME"' "head failover took ${HEAD_TIME}s (want 2.5-5.0s)"
check '[ "$(wc -l < "$TMPDIR_S/headslow.log" 2>/dev/null || echo 0)" -eq 1 ]' "slow head candidate hit count"
check '[ "$(wc -l < "$TMPDIR_S/good.log" 2>/dev/null || echo 0)" -eq 1 ]' "backup candidate hit count"
check '[ "$BODY_CODE" = 200 ]' "body route returned $BODY_CODE"
check 'grep -q "\[DONE\]" "$TMPDIR_S/body.out"' "slow body response incomplete"
check 'python3 -c "import sys; sys.exit(0 if 3.5 <= float(sys.argv[1]) <= 6.0 else 1)" "$BODY_TIME"' "body deadline took ${BODY_TIME}s (want 3.5-6.0s)"
check '[ "$(wc -l < "$TMPDIR_S/bodyslow.log" 2>/dev/null || echo 0)" -eq 1 ]' "slow body candidate hit count"
check '[ "$MID_CODE" = 200 ]' "midstream route returned $MID_CODE"
check 'grep -q "upstream_interrupted" "$TMPDIR_S/mid.out"' "midstream error frame missing"

if [ "$fail" -ne 0 ]; then
  echo "--- lume log ---"; tail -30 "$TMPDIR_S/lume.log"
  exit 1
fi
echo "OK: head budget failover + body not truncated + midstream error frame (head ${HEAD_TIME}s, body ${BODY_TIME}s)"
