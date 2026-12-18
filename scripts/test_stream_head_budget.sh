#!/usr/bin/env bash
# scripts/test_stream_head_budget.sh -- 流式候选首字节预算回归（临时实例 + mock 上游）
#
# 覆盖 0.15.3 C 运行时新增的首字节预算：
#   1) 主候选响应头慢于均分份额时，按份额放弃并切备候选，总耗时接近份额；
#   2) 响应头已返回后的慢 body 仍使用总预算，不会被首字节份额提前截断；
#   3) 响应头后上游断流时补 OpenAI 兼容的 data 错误帧，而不是静默半截。
#
# 旧版 lume（无 targets/on_attempt）不支持该路径，脚本显式 SKIP；
# 版本下限统一在 lume.version（LUME_STREAM_MIN_VERSION），数字比较，避免升级后静默 SKIP。
# 依赖：python3、curl；临时实例和 mock 自动清理。
set -uo pipefail

for v in TSM_ADMIN TSM_ADMIN_FILE TSM_CLIENT_KEY TSM_LUME_AUTH LLM_API_KEY \
         PEER_SHARED PEERS HTPASSWD_FILE LUME_SELF_ROUTE_KEYS LUME_STREAM_KEYS; do
  unset "$v" 2>/dev/null || true
done

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$ROOT/scripts/lume_version.sh"
LUME="${LUME:-$ROOT/vendor/lume/bin/lume}"

[ -x "$LUME" ] || { echo "FAIL: missing $LUME (run make vendor first)" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "FAIL: python3 required" >&2; exit 1; }

if ! lume_has_stream_failover "$LUME"; then
  echo "SKIP: $(basename "$LUME") $("$LUME" --version 2>/dev/null | head -1) lacks per-candidate head budget (need >= $LUME_STREAM_MIN_VERSION)"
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

# 端口分配采用"mock 自绑端口 0 后上报"模式：内核在 bind 时原子分配，mock 进程
# 持有到退出，不存在"先抽样、后绑定"的窗口。GH runner 上后台进程（监控
# agent 等）会在窗口期抢走抽样到的 ephemeral 端口：mock bind 失败静默死亡
# （stderr 原来被 /dev/null 吞掉），wait_port 反而连上抢占者照常通过，随后
# lume 连到抢占者被立即重置 -> proxy_stream 秒回 502（2026-12-08 CI 实证，
# 12-06 b0f0bf1 的 hotpath mock 不可达同源）。stderr 一律落盘便于诊断。
wait_mock_port() { # $1=name -> 输出端口
  local name="$1" i
  for i in $(seq 1 50); do
    if [ -s "$TMPDIR_S/$name.port" ]; then
      cat "$TMPDIR_S/$name.port"
      return 0
    fi
    sleep 0.1
  done
  echo "FAIL: $name mock 未绑定端口，stderr：" >&2
  cat "$TMPDIR_S/$name.err" >&2
  return 1
}

cat > "$TMPDIR_S/mock.py" <<'PY'
import sys, time
from http.server import BaseHTTPRequestHandler, HTTPServer
where, delay, log = sys.argv[1], float(sys.argv[2]), sys.argv[3]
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
srv = HTTPServer(("127.0.0.1", 0), H)
print(srv.server_address[1], flush=True)
srv.serve_forever()
PY

launch_mock() { # $1=name 其余=python 参数；stdout=端口上报 stderr=诊断落盘
  local name="$1"; shift
  python3 "$@" > "$TMPDIR_S/$name.port" 2> "$TMPDIR_S/$name.err" &
  MOCK_PIDS+=("$!"); disown "$!" 2>/dev/null || true
}
launch_mock headslow "$TMPDIR_S/mock.py" head 4 "$TMPDIR_S/headslow.log"
launch_mock good     "$TMPDIR_S/mock.py" head 0 "$TMPDIR_S/good.log"
launch_mock bodyslow "$TMPDIR_S/mock.py" body 4 "$TMPDIR_S/bodyslow.log"
HEADS_PORT="$(wait_mock_port headslow)" || exit 1
GOOD_PORT="$(wait_mock_port good)" || exit 1
BODY_PORT="$(wait_mock_port bodyslow)" || exit 1

cat > "$TMPDIR_S/trunc.py" <<'PYX'
import sys, time
from http.server import BaseHTTPRequestHandler, HTTPServer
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
srv = HTTPServer(("127.0.0.1", 0), H)
print(srv.server_address[1], flush=True)
srv.serve_forever()
PYX
launch_mock mid "$TMPDIR_S/trunc.py"
MID_PORT="$(wait_mock_port mid)" || exit 1

# mock 全部绑定后最后抽 lume 端口：不会撞上 mock 已持有的端口。
LUME_PORT="$(free_port)"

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
  echo "--- mock stderr ---"
  for f in "$TMPDIR_S"/*.err; do [ -s "$f" ] && { echo "[$(basename "$f")]"; cat "$f"; }; done
  exit 1
fi
echo "OK: head budget failover + body not truncated + midstream error frame (head ${HEAD_TIME}s, body ${BODY_TIME}s)"
