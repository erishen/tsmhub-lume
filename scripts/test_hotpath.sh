#!/usr/bin/env bash
# scripts/test_hotpath.sh -- /v1 hot-path regression (self-contained, no real upstream)
#
# Covers four failure modes that "look fine" until they don't:
#   1) empty health table (fresh deploy / restart) must still select a probe
#      provider instead of returning 502 for every request;
#   2) rewriting config.json on disk must invalidate cfg_cache immediately
#      (disable a key -> next request 401, no restart);
#   3) usage from both streaming and non-streaming responses must land in the
#      billing + edge ledgers without altering the response body;
#   4) read endpoints must not rewrite config.json nor leak internal markers
#      (_sig / _effprio) into responses.
#
# Deps: python3 (stdlib mock), curl. Temp instance + mock are cleaned up.
# Usage: bash scripts/test_hotpath.sh
set -uo pipefail

# Hermetic run: the temp instance must not inherit real credentials from the
# developer shell or CI. client_auth falls back to TSM_CLIENT_KEY, providers
# read TSM_HUB_KEY_*, and admin endpoints honour TSM_ADMIN -- none of them
# should ever reach a mock-upstream test process.
for v in TSM_ADMIN TSM_ADMIN_FILE TSM_CLIENT_KEY TSM_LUME_AUTH LLM_API_KEY \
         PEER_SHARED PEERS HTPASSWD_FILE LUME_SELF_ROUTE_KEYS LUME_STREAM_KEYS; do
  unset "$v" 2>/dev/null || true
done
for v in $(env | sed -n 's/^\(TSM_HUB_KEY_[A-Za-z0-9_]*\)=.*/\1/p'); do
  unset "$v" 2>/dev/null || true
done

# 功能开关必须显式打开：tsm-hub 已下线，流式/工具/管理只读没有可回落的代理路径，
# 开关一旦缺失就是 502。开发机靠 .env（gitignored）提供这几项，CI 是干净
# checkout 没有 .env —— 不显式设置时套件测的是「本机环境」，本地全绿、CI 全红。
export LUME_SELF_ROUTE=on LUME_STREAM_ROUTE=on LUME_TOOLS_ROUTE=on LUME_ADMIN_LOCAL=on

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LUME="$ROOT/vendor/lume/bin/lume"
ENTRY="$ROOT/tsmhub_lume.lume"
TOKEN="sk-tr-hotpathtest"

[ -x "$LUME" ] || { echo "FAIL: missing $LUME (run make vendor first)" >&2; exit 1; }
[ -f "$ENTRY" ] || { echo "FAIL: missing $ENTRY" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "FAIL: python3 required" >&2; exit 1; }

TMPDIR_H="$(mktemp -d)"
LOG="$TMPDIR_H/lume.log"
MOCK_LOG="$TMPDIR_H/mock.log"
LUME_PID=""
MOCK_PID=""
cleanup() {
  [ -n "$LUME_PID" ] && kill "$LUME_PID" 2>/dev/null || true
  [ -n "$MOCK_PID" ] && kill "$MOCK_PID" 2>/dev/null || true
  rm -rf "$TMPDIR_H"
}
trap cleanup EXIT

free_port() {
  python3 - <<'PY'
import socket
s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()
PY
}
MOCK_PORT="$(free_port)"
LUME_PORT="$(free_port)"

DATA_DIR="$TMPDIR_H/tsmhub-data"
mkdir -p "$DATA_DIR"

# Minimal config: one enabled provider (base overridden by LUME_ROUTER_BASE),
# one fallback route, one enabled test key (sha256 only).
TOKEN="$TOKEN" DATA_DIR="$DATA_DIR" python3 - <<'PY'
import hashlib, json, os
token = os.environ["TOKEN"]
cfg = {
  "version": "1",
  "settings": {},
  "providers": [{"id": "mock", "name": "mock", "base_url": "http://127.0.0.1:1/v1",
                 "api_key": "env:TSM_HUB_KEY_MOCK", "enabled": True,
                 "weight": 100, "priority": 1}],
  "routes": [{"model": "", "strategy": "failover", "targets": [
      {"provider_id": "mock", "model": "mock-model", "weight": 100, "priority": 1}]}],
  "keys": [{"id": "hotpath", "name": "hotpath", "prefix": "sk-tr-hot-test",
            "hash": hashlib.sha256(token.encode()).hexdigest(), "enabled": True,
            "models": [], "quota": {"rpm": 0, "daily_tokens": 0, "max_cost_usd": 0},
            "created_at": "2026-01-01T00:00:00Z", "expires_at": "0001-01-01T00:00:00Z"}],
}
json.dump(cfg, open(os.path.join(os.environ["DATA_DIR"], "config.json"), "w"))
PY

echo ">> mock SSE upstream 127.0.0.1:$MOCK_PORT"
MOCK_DUMP_BODY="$TMPDIR_H/upstream.log" python3 "$ROOT/scripts/fixtures/mock_sse.py" "$MOCK_PORT" >"$MOCK_LOG" 2>&1 &
MOCK_PID=$!
disown "$MOCK_PID" 2>/dev/null || true

echo ">> temp instance 127.0.0.1:$LUME_PORT (empty health table + temp config)"
TSM_HUB_DATA="$DATA_DIR" \
EDGE_DB="$TMPDIR_H/edge.db" \
LUME_PORT="$LUME_PORT" \
LUME_BIND="127.0.0.1" \
LUME_SELF_ROUTE="on" \
LUME_ROUTER_BASE="http://127.0.0.1:$MOCK_PORT/v1" \
"$LUME" "$ENTRY" >"$LOG" 2>&1 &
LUME_PID=$!
disown "$LUME_PID" 2>/dev/null || true

ready=0
for _ in $(seq 1 20); do
  if curl -s --noproxy '*' -o /dev/null --max-time 1 "http://127.0.0.1:$LUME_PORT/api/health" 2>/dev/null; then
    ready=1; break
  fi
  sleep 0.3
done
if [ "$ready" != "1" ]; then
  echo "FAIL: temp instance not ready" >&2; tail -20 "$LOG" >&2; exit 1
fi

BASE="http://127.0.0.1:$LUME_PORT"
RESP="$TMPDIR_H/resp.json"
fail=0
post() { # $1=json body -> $CODE, body in $RESP
  CODE="$(curl -s --noproxy '*' -o "$RESP" -w '%{http_code}' --max-time 15 \
    -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -d "$1" "$BASE/v1/chat/completions" || echo 000)"
}
tokens() { # $1=billing|usage -> total tokens
  curl -s --noproxy '*' --max-time 8 "$BASE/api/edge/$1" |
    python3 -c 'import json,sys; d=json.load(sys.stdin); print(sum(r["tt"] for r in d["by_key"]))'
}

echo ">> 1) empty health table still routes (regression: 999999 never selected -> 502)"
post '{"model":"x","messages":[{"role":"user","content":"please describe battery voltage"}]}'
if [ "$CODE" = "200" ] && grep -q '"usage"' "$RESP"; then
  echo "OK: non-stream 200, upstream usage passed through"
else
  echo "FAIL: non-stream request failed (HTTP $CODE)" >&2; head -c 300 "$RESP" >&2; echo >&2; fail=1
fi
B="$(tokens billing)"; E="$(tokens usage)"
if [ "$B" = "1540" ] && [ "$E" = "1540" ]; then
  echo "OK: non-stream usage -> billing(1540) + edge(1540)"
else
  echo "FAIL: non-stream ledger mismatch billing=$B edge=$E (want 1540)" >&2; fail=1
fi

echo ">> 2) streaming SSE observation (usage frame at tail, no chunk loss)"
post '{"model":"x","stream":true,"messages":[{"role":"user","content":"please describe battery voltage"}]}'
if [ "$CODE" = "200" ] && tail -c 20 "$RESP" | grep -q '\[DONE\]'; then
  echo "OK: SSE 200, response tail contains [DONE]"
else
  echo "FAIL: stream request failed (HTTP $CODE)" >&2; fail=1
fi
B="$(tokens billing)"; E="$(tokens usage)"
if [ "$B" = "3080" ] && [ "$E" = "3080" ]; then
  echo "OK: stream usage accumulated: billing=3080 edge=3080"
else
  echo "FAIL: stream ledger mismatch billing=$B edge=$E (want 3080)" >&2; fail=1
fi

echo ">> 3) Lume tool type names are normalized before upstream (regression: type=int -> HTTP 400)"
post '{"model":"x","stream":true,"tools":[{"type":"function","function":{"name":"tsm_usage","description":"usage","parameters":{"type":"object","properties":{"days":{"type":"int"}}}}}],"messages":[{"role":"user","content":"how many tokens today"}]}'
if [ "$CODE" = "200" ] && head -c 6 "$RESP" | grep -q 'data: ' && tail -c 20 "$RESP" | grep -qF '[DONE]'; then
  echo "OK: tool request returns synthesized SSE 200 (buffered failover path)"
else
  echo "FAIL: tool schema request failed (HTTP $CODE)" >&2; head -c 300 "$RESP" >&2; echo >&2; fail=1
fi
UP="$TMPDIR_H/upstream.log"
if python3 - "$UP" <<'PY'
import json, sys
lines = [l for l in open(sys.argv[1], "rb").read().splitlines() if l.strip()]
assert lines, "upstream saw no request"
body = json.loads(lines[-1])
props = body["tools"][0]["function"]["parameters"]["properties"]
assert props["days"]["type"] == "integer", props["days"]["type"]
PY
then
  echo "OK: upstream received type=integer (not the invalid int)"
else
  echo "FAIL: tool schema was not normalized" >&2; fail=1
fi

echo ">> 4) read endpoints must not persist or leak internal markers"
SNAP_BEFORE="$(shasum -a 256 "$DATA_DIR/config.json" | cut -d' ' -f1)"
READ_CODES=""
for ep in overview settings providers routes keys mcps external-tools; do
  READ_CODES="$READ_CODES $(curl -s --noproxy '*' --max-time 8 -o "$TMPDIR_H/r_$ep.json" \
    -w "$ep:%{http_code}" "$BASE/api/$ep")"
done
echo "  read codes:$READ_CODES"
SNAP_AFTER="$(shasum -a 256 "$DATA_DIR/config.json" | cut -d' ' -f1)"
if [ "$SNAP_BEFORE" != "$SNAP_AFTER" ]; then
  echo "FAIL: a read endpoint rewrote config.json" >&2; fail=1
else
  echo "OK: read sweep left config.json byte-identical"
fi
if grep -q '"_sig"\|_effprio' "$TMPDIR_H"/r_*.json 2>/dev/null; then
  echo "FAIL: internal markers leaked in a read response" >&2; fail=1
else
  echo "OK: no _sig/_effprio in read responses"
fi

echo ">> 5) key model allowlist is enforced on /v1"
TOKEN2="sk-tr-hotpath-restricted"
TOKEN="$TOKEN" TOKEN2="$TOKEN2" DATA_DIR="$DATA_DIR" python3 - <<'PY'
import hashlib, json, os
p = os.path.join(os.environ["DATA_DIR"], "config.json")
c = json.load(open(p))
c["keys"].append({
  "id": "restricted", "name": "restricted", "prefix": "sk-tr-hot-res",
  "hash": hashlib.sha256(os.environ["TOKEN2"].encode()).hexdigest(), "enabled": True,
  "models": ["x"], "quota": {"rpm": 0, "daily_tokens": 0, "max_cost_usd": 0},
  "created_at": "2026-01-01T00:00:00Z", "expires_at": "0001-01-01T00:00:00Z",
})
json.dump(c, open(p, "w"))
PY
post_as() { # $1=token $2=json -> $CODE, body in $RESP
  CODE="$(curl -s --noproxy '*' -o "$RESP" -w '%{http_code}' --max-time 15 \
    -H "Authorization: Bearer $1" -H 'Content-Type: application/json' \
    -d "$2" "$BASE/v1/chat/completions" || echo 000)"
}
post_as "$TOKEN2" '{"model":"y","messages":[{"role":"user","content":"hi"}]}'
if [ "$CODE" = "403" ] && grep -q 'model_not_allowed' "$RESP"; then
  echo "OK: restricted key rejected for model y (403 model_not_allowed)"
else
  echo "FAIL: expected 403 model_not_allowed for y, got HTTP $CODE" >&2; fail=1
fi
post_as "$TOKEN2" '{"messages":[{"role":"user","content":"hi"}]}'
if [ "$CODE" = "403" ]; then
  echo "OK: restricted key rejected for auto-routing (empty model)"
else
  echo "FAIL: expected 403 for empty model, got HTTP $CODE" >&2; fail=1
fi
post_as "$TOKEN2" '{"model":"x","messages":[{"role":"user","content":"hi"}]}'
if [ "$CODE" = "200" ]; then
  echo "OK: restricted key still allows whitelisted model x"
else
  echo "FAIL: expected 200 for whitelisted x, got HTTP $CODE" >&2; head -c 300 "$RESP" >&2; echo >&2; fail=1
fi

echo ">> 6) config.json rewrite invalidates cache immediately"
TOKEN="$TOKEN" DATA_DIR="$DATA_DIR" python3 - <<'PY'
import json, os
p = os.path.join(os.environ["DATA_DIR"], "config.json")
c = json.load(open(p))
c["keys"][0]["enabled"] = False
json.dump(c, open(p, "w"))
PY
post '{"model":"x","messages":[{"role":"user","content":"what time is it"}]}'
if [ "$CODE" = "401" ]; then
  echo "OK: disabled key rejected with 401 without restart (content-hash cache)"
else
  echo "FAIL: expected 401 after disabling key, got HTTP $CODE" >&2; fail=1
fi

echo ">> 7) no temp markers written back into config.json"
if grep -q '_effprio' "$DATA_DIR/config.json"; then
  echo "FAIL: _effprio leaked into config.json" >&2; fail=1
else
  echo "OK: config.json clean"
fi

if [ "$fail" = "0" ]; then
  echo "OK: /v1 hot-path regression passed"
else
  echo "FAIL: /v1 hot-path regression has failures" >&2
  echo "--- lume log tail ---" >&2; tail -20 "$LOG" >&2 || true
fi
exit "$fail"
