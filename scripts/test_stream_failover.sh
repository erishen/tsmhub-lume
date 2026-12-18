#!/usr/bin/env bash
# scripts/test_stream_failover.sh -- 流式首帧前 failover 回归（临时实例 + mock 上游）
#
# 覆盖 0.15.3 C 运行时的首帧前 failover 语义：
#   1) 主候选 429 时，客户端仍拿到备候选的 200 SSE（不是 429/空流）；
#   2) 主候选连续失败熔断后，后续请求不再打主候选；
#   3) 全部候选 429 时返回 502 upstream_exhausted，而不是空 200；
#   4) 401 触发备候选，400/404 作为请求/路由错误直接透传；
#   5) 连接失败切备候选；全部连接失败返回 502。
#
# 旧版 lume（如官方 0.15.1）没有 targets/on_attempt，脚本会显式 SKIP；
# 版本下限统一在 lume.version（LUME_STREAM_MIN_VERSION），数字比较，避免升级后静默 SKIP。
# 依赖：python3、curl；临时实例和 mock 自动清理。
set -uo pipefail

for v in TSM_ADMIN TSM_ADMIN_FILE TSM_CLIENT_KEY TSM_LUME_AUTH LLM_API_KEY \
         PEER_SHARED PEERS HTPASSWD_FILE LUME_SELF_ROUTE_KEYS LUME_STREAM_KEYS; do
  unset "$v" 2>/dev/null || true
done
for v in $(env | sed -n 's/^\(TSM_HUB_KEY_[A-Za-z0-9_]*\)=.*/\1/p'); do
  unset "$v" 2>/dev/null || true
done

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$ROOT/scripts/lume_version.sh"
LUME="${LUME:-$ROOT/vendor/lume/bin/lume}"
ENTRY="$ROOT/tsmhub_lume.lume"
TOKEN="sk-tr-streamfailtest"

[ -x "$LUME" ] || { echo "FAIL: missing $LUME (run make vendor first)" >&2; exit 1; }
[ -f "$ENTRY" ] || { echo "FAIL: missing $ENTRY" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "FAIL: python3 required" >&2; exit 1; }

if ! lume_has_stream_failover "$LUME"; then
  echo "SKIP: $(basename "$LUME") $("$LUME" --version 2>/dev/null | head -1) lacks targets/on_attempt (need >= $LUME_STREAM_MIN_VERSION)"
  exit 0
fi

TMPDIR_S="$(mktemp -d)"
LOG="$TMPDIR_S/lume.log"
BAD_LOG="$TMPDIR_S/bad.log"
GOOD_LOG="$TMPDIR_S/good.log"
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
BAD_PORT="$(free_port)"
GOOD_PORT="$(free_port)"
AUTH_PORT="$(free_port)"
BADREQ_PORT="$(free_port)"
NOFOUND_PORT="$(free_port)"
DOWN_PORT="$(free_port)"
LUME_PORT="$(free_port)"

cat > "$TMPDIR_S/mock.py" <<'PY'
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
port, code, log = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
class H(BaseHTTPRequestHandler):
    def do_POST(self):
        with open(log, "a") as f: f.write("1\n")
        if code == 200:
            body = b'data: {"choices":[{"delta":{"content":"ok"}}]}\n\ndata: [DONE]\n\n'
            self.send_response(200); self.send_header("Content-Type", "text/event-stream")
        else:
            body = ('{"error":{"message":"mock upstream %s","type":"mock_error","code":"%s"}}' % (code, code)).encode()
            self.send_response(code); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
HTTPServer(("127.0.0.1", port), H).serve_forever()
PY

for spec in "$BAD_PORT 429 $BAD_LOG" "$GOOD_PORT 200 $GOOD_LOG" \
            "$AUTH_PORT 401 $TMPDIR_S/auth.log" "$BADREQ_PORT 400 $TMPDIR_S/badreq.log" \
            "$NOFOUND_PORT 404 $TMPDIR_S/nofound.log"; do
  set -- $spec
  python3 "$TMPDIR_S/mock.py" "$1" "$2" "$3" >/dev/null 2>&1 &
  MOCK_PIDS+=("$!"); disown "$!" 2>/dev/null || true
done

DATA_DIR="$TMPDIR_S/data"; mkdir -p "$DATA_DIR"
TOKEN="$TOKEN" DATA_DIR="$DATA_DIR" BAD_PORT="$BAD_PORT" GOOD_PORT="$GOOD_PORT" \
AUTH_PORT="$AUTH_PORT" BADREQ_PORT="$BADREQ_PORT" NOFOUND_PORT="$NOFOUND_PORT" DOWN_PORT="$DOWN_PORT" python3 - <<'PY'
import hashlib, json, os
token = os.environ["TOKEN"]
bad = "http://127.0.0.1:%s/v1" % os.environ["BAD_PORT"]
good = "http://127.0.0.1:%s/v1" % os.environ["GOOD_PORT"]
auth = "http://127.0.0.1:%s/v1" % os.environ["AUTH_PORT"]
badreq = "http://127.0.0.1:%s/v1" % os.environ["BADREQ_PORT"]
nofound = "http://127.0.0.1:%s/v1" % os.environ["NOFOUND_PORT"]
down = "http://127.0.0.1:%s/v1" % os.environ["DOWN_PORT"]  # 没有进程监听
MODELS = ["stream-test", "stream-allfail", "stream-auth", "stream-badreq",
          "stream-nofound", "stream-down", "stream-downall"]
def provider(pid, base, prio):
    return {"id": pid, "name": pid, "base_url": base, "api_key": "mock",
            "models": MODELS, "enabled": True,
            "weight": 1, "priority": prio, "timeout_ms": 5000,
            "created_at": "2026-12-05T00:00:00Z", "updated_at": "2026-12-05T00:00:00Z"}
cfg = {
  "version": "1", "settings": {},
  "providers": [provider("bad", bad, 1), provider("good", good, 2),
                provider("dead-a", bad, 1), provider("dead-b", bad, 2),
                provider("auth", auth, 1), provider("badreq", badreq, 1),
                provider("nofound", nofound, 1),
                provider("down-a", down, 1), provider("down-b", down, 2)],
  "routes": [
    {"model": "stream-test", "strategy": "failover", "targets": [
      {"provider_id": "bad", "model": "stream-test", "weight": 1, "priority": 1},
      {"provider_id": "good", "model": "stream-test", "weight": 1, "priority": 2}]},
    {"model": "stream-allfail", "strategy": "failover", "targets": [
      {"provider_id": "dead-a", "model": "stream-allfail", "weight": 1, "priority": 1},
      {"provider_id": "dead-b", "model": "stream-allfail", "weight": 1, "priority": 2}]},
    {"model": "stream-auth", "strategy": "failover", "targets": [
      {"provider_id": "auth", "model": "stream-auth", "weight": 1, "priority": 1},
      {"provider_id": "good", "model": "stream-auth", "weight": 1, "priority": 2}]},
    {"model": "stream-badreq", "strategy": "failover", "targets": [
      {"provider_id": "badreq", "model": "stream-badreq", "weight": 1, "priority": 1},
      {"provider_id": "good", "model": "stream-badreq", "weight": 1, "priority": 2}]},
    {"model": "stream-nofound", "strategy": "failover", "targets": [
      {"provider_id": "nofound", "model": "stream-nofound", "weight": 1, "priority": 1},
      {"provider_id": "good", "model": "stream-nofound", "weight": 1, "priority": 2}]},
    {"model": "stream-down", "strategy": "failover", "targets": [
      {"provider_id": "down-a", "model": "stream-down", "weight": 1, "priority": 1},
      {"provider_id": "good", "model": "stream-down", "weight": 1, "priority": 2}]},
    {"model": "stream-downall", "strategy": "failover", "targets": [
      {"provider_id": "down-a", "model": "stream-downall", "weight": 1, "priority": 1},
      {"provider_id": "down-b", "model": "stream-downall", "weight": 1, "priority": 2}]},
  ],
  "keys": [{"id": "streamfail", "name": "streamfail", "prefix": "sk-tr-stream",
            "hash": hashlib.sha256(token.encode()).hexdigest(), "enabled": True,
            "models": [], "quota": {"rpm": 0, "daily_tokens": 0, "max_cost_usd": 0},
            "created_at": "2026-01-01T00:00:00Z", "expires_at": "0001-01-01T00:00:00Z"}],
}
json.dump(cfg, open(os.path.join(os.environ["DATA_DIR"], "config.json"), "w"))
PY

TSM_HUB_DATA="$DATA_DIR" EDGE_DB="$TMPDIR_S/edge.db" \
LUME_PORT="$LUME_PORT" LUME_BIND="127.0.0.1" LUME_SELF_ROUTE="on" \
"$LUME" "$ENTRY" >"$LOG" 2>&1 &
LUME_PID=$!; disown "$LUME_PID" 2>/dev/null || true

BASE="http://127.0.0.1:$LUME_PORT"
ready=0
for _ in $(seq 1 30); do
  if curl -s --noproxy '*' -o /dev/null --max-time 1 "$BASE/api/health" 2>/dev/null; then ready=1; break; fi
  sleep 0.3
done
if [ "$ready" != "1" ]; then echo "FAIL: temp instance not ready" >&2; tail -20 "$LOG" >&2; exit 1; fi

post() { # $1=model -> $CODE, body in $TMPDIR_S/resp
  curl -s --noproxy '*' -o "$TMPDIR_S/resp" -w '%{http_code}' --max-time 20 \
    -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -d "{\"model\":\"$1\",\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"写一段两百字的自我介绍\"}]}" \
    "$BASE/v1/chat/completions" || echo 000
}
post_plain() { # $1=model（非流式，走 call_failover_with）-> $CODE
  curl -s --noproxy '*' -o "$TMPDIR_S/resp" -w '%{http_code}' --max-time 20 \
    -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -d "{\"model\":\"$1\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}" \
    "$BASE/v1/chat/completions" || echo 000
}
count() { [ -f "$1" ] && wc -l < "$1" | tr -d ' ' || echo 0; }

fail=0
die() { echo "FAIL: $*" >&2; fail=1; }

# 1) 全部候选 429 -> 502，不允许空 200。
CODE="$(post stream-allfail)"
[ "$CODE" = "502" ] || die "allfail expected 502, got $CODE"
grep -q 'upstream_exhausted' "$TMPDIR_S/resp" || die "allfail body missing upstream_exhausted"

# 2) 主候选 429、备候选 200：前 3 次客户端仍应拿到 200 SSE。
for i in 1 2 3; do
  CODE="$(post stream-test)"
  [ "$CODE" = "200" ] || die "failover request $i expected 200, got $CODE"
done
grep -q '\[DONE\]' "$TMPDIR_S/resp" || die "failover response missing [DONE]"

# 3) 主候选已熔断：第 4 次不再打它。
BEFORE="$(count "$BAD_LOG")"
CODE="$(post stream-test)"
[ "$CODE" = "200" ] || die "post-circuit request expected 200, got $CODE"
AFTER="$(count "$BAD_LOG")"
[ "$AFTER" = "$BEFORE" ] || die "cooled-down primary was called again ($BEFORE -> $AFTER)"

# 统计：allfail 打了 2 次 429；failover 前 3 次各打 1 次 429；第 4 次不再打。
[ "$(count "$BAD_LOG")" = "5" ] || die "bad_hits expected 5, got $(count "$BAD_LOG")"
[ "$(count "$GOOD_LOG")" = "4" ] || die "good_hits expected 4, got $(count "$GOOD_LOG")"

# 4) 401 属于可重试：客户端仍拿备候选 200，auth 只被打一次。
GOOD_BEFORE="$(count "$GOOD_LOG")"
CODE="$(post stream-auth)"
[ "$CODE" = "200" ] || die "401 failover expected 200, got $CODE"
grep -q '\[DONE\]' "$TMPDIR_S/resp" || die "401 failover response missing [DONE]"
[ "$(count "$TMPDIR_S/auth.log")" = "1" ] || die "auth_hits expected 1, got $(count "$TMPDIR_S/auth.log")"
[ "$(count "$GOOD_LOG")" = "$((GOOD_BEFORE + 1))" ] || die "401 did not fall through to backup"

# 5) 400/404 是请求/路由错误：直接透传，不应再打备候选。
GOOD_BEFORE="$(count "$GOOD_LOG")"
CODE="$(post stream-badreq)"
[ "$CODE" = "400" ] || die "400 expected passthrough, got $CODE"
grep -q 'mock upstream 400' "$TMPDIR_S/resp" || die "400 body not passed through"
CODE="$(post stream-nofound)"
[ "$CODE" = "404" ] || die "404 expected passthrough, got $CODE"
grep -q 'mock upstream 404' "$TMPDIR_S/resp" || die "404 body not passed through"
[ "$(count "$GOOD_LOG")" = "$GOOD_BEFORE" ] || die "400/404 unexpectedly hit backup"
[ "$(count "$TMPDIR_S/badreq.log")" = "1" ] || die "badreq_hits expected 1"
[ "$(count "$TMPDIR_S/nofound.log")" = "1" ] || die "nofound_hits expected 1"

# 5b) 非流式 400/404 只换候选，不把 provider 记失败/熔断。
CODE="$(post_plain stream-badreq)"
[ "$CODE" = "200" ] || die "non-stream 400 failover expected 200, got $CODE"
CODE="$(post_plain stream-nofound)"
[ "$CODE" = "200" ] || die "non-stream 404 failover expected 200, got $CODE"
python3 - "$TMPDIR_S/edge.db" <<'PY' || die "400/404 polluted lume_health"
import sqlite3, sys
try:
    db = sqlite3.connect(sys.argv[1])
    rows = db.execute("select provider_id, errors from lume_health "
                      "where provider_id in ('badreq','nofound')").fetchall()
except Exception:
    rows = []
if rows:
    print("health rows for client errors: %s" % rows, file=sys.stderr)
    sys.exit(1)
PY

# 6) 连接失败（端口无人监听）也切备候选。
GOOD_BEFORE="$(count "$GOOD_LOG")"
CODE="$(post stream-down)"
[ "$CODE" = "200" ] || die "connect-fail failover expected 200, got $CODE"
[ "$(count "$GOOD_LOG")" = "$((GOOD_BEFORE + 1))" ] || die "connect failure did not fall through"

# 7) 全部候选连接失败 -> 502 upstream_exhausted。
CODE="$(post stream-downall)"
[ "$CODE" = "502" ] || die "all-connect-fail expected 502, got $CODE"
grep -q 'upstream_exhausted' "$TMPDIR_S/resp" || die "all-connect-fail missing upstream_exhausted"

if [ "$fail" = "0" ]; then echo "OK: stream failover (429/401/connect -> 200, 400/404 passthrough, non-stream 400/404 no health trip, circuit break, all-fail 502)"; fi
exit "$fail"
