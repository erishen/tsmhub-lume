#!/usr/bin/env bash
# scripts/test_large_body.sh — 回归：>64 KiB 请求体不能被当成空 body。
#
# agent-httpd 会把超过 64 KiB 的 Content-Length body spool 到临时文件，
# 此时 req.body 为 null。网关若只读 req.body，/v1/chat/completions 会直接
# 502 upstream_exhausted（PSE 投资周报的大 prompt 就栽在这里）。
#
# 用法: bash scripts/test_large_body.sh [BASE] [MODEL]
#   BASE  默认 http://127.0.0.1:19070
#   MODEL 默认 agnes-2.0-flash（免费档）—— 回归脚本只验证网关的 body/响应
#         上限，不该默认烧付费模型的 token。需要复现付费链路时再显式传
#         deepseek-v4-flash。
set -uo pipefail

BASE="${1:-http://127.0.0.1:19070}"
MODEL="${2:-agnes-2.0-flash}"
TMP="$(mktemp)"
trap 'rm -f "$TMP" "$TMP.resp"' EXIT

# 80 KiB ASCII padding：JSON body 远超 64 KiB 但仍小于 spool 上限（8 MiB）。
PADDING="$(printf 'x%.0s' $(seq 1 81920))"
python3 - "$MODEL" "$PADDING" <<'PY' >"$TMP"
import json, sys
model, padding = sys.argv[1], sys.argv[2]
print(json.dumps({
    "model": model,
    "messages": [{"role": "user",
                  "content": "只回复两个字：收到。" + padding}],
    "max_completion_tokens": 32,
    "stream": False,
}))
PY

BODY_BYTES="$(wc -c <"$TMP" | tr -d ' ')"
RESP="$(curl -s --noproxy '*' -o "$TMP.resp" -w '%{http_code}' --max-time 120 \
  -H 'Content-Type: application/json' \
  --data-binary @"$TMP" "$BASE/v1/chat/completions" || echo 000)"

if [ "$RESP" = "200" ] && python3 - "$TMP.resp" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    d = json.load(f)
choices = d.get("choices") or []
if not choices:
    raise SystemExit(1)
content = choices[0].get("message", {}).get("content") or ""
usage = d.get("usage") or {}
# fastpath 的 contains:"hi" 规则曾命中长 prompt 里的 this/which，
# 把 PSE 三角色全部变成 canned greeting（usage 为 0）。
if "有什么我可以帮你吗" in content or not usage.get("prompt_tokens"):
    raise SystemExit(1)
raise SystemExit(0)
PY
then
  echo "✓ POST /v1/chat/completions 大请求体（${BODY_BYTES}B）→ 200，真实模型回复且非 fastpath 误命中"
else
  echo "✗ POST /v1/chat/completions 大请求体（${BODY_BYTES}B）→ $RESP" >&2
  head -c 400 "$TMP.resp" >&2 || true
  echo >&2
  exit 1
fi

# 第二关：长响应不能被 http_post 默认的 16 KiB max_bytes 截断（PSE Specialist
# 的完整周报就是被截在 JSON 字符串中间，SDK 报 Unterminated string）。
python3 - "$MODEL" <<'PY' >"$TMP"
import json, sys
print(json.dumps({
    "model": sys.argv[1],
    "messages": [{"role": "user",
                  "content": "请写一段不少于 6000 字的中文风险管理分析，内容要完整，不要省略。"}],
    "max_completion_tokens": 8192,
    "stream": False,
}))
PY
RESP="$(curl -s --noproxy '*' -o "$TMP.resp" -w '%{http_code}' --max-time 300 \
  -H 'Content-Type: application/json' \
  --data-binary @"$TMP" "$BASE/v1/chat/completions" || echo 000)"

if [ "$RESP" = "200" ] && python3 - "$TMP.resp" <<'PY'
import json, sys
with open(sys.argv[1], "rb") as f:
    raw = f.read()
# 16 KiB 是原来的 http_post 默认上限；原始 JSON 超过它且能 parse 成功，
# 才证明上限真的抬起来了。模型字数会波动，不按字数断言。
if len(raw) <= 18000:
    raise SystemExit(1)
d = json.loads(raw)
content = (d.get("choices") or [{}])[0].get("message", {}).get("content") or ""
raise SystemExit(0 if len(content) > 2000 else 1)
PY
then
  echo "✓ POST /v1/chat/completions 长响应 → 200，原始 JSON > 18 KiB 且可解析"
  exit 0
fi

echo "✗ POST /v1/chat/completions 长响应 → $RESP（响应被截断或过短）" >&2
head -c 400 "$TMP.resp" >&2 || true
echo >&2
exit 1
