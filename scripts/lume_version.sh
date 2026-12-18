#!/usr/bin/env bash
# scripts/lume_version.sh -- lume 运行时版本能力判定（流式回归/CI 共用）
#
# 流式首帧前 failover 与首字节预算是 0.15.3 起由仓内自定义运行时提供的能力。
# 旧脚本用 `grep -q 0\.15\.3` 判断版本，升级到 0.16.x 后会静默 SKIP 并返回 0，
# 回归就此消失。这里改成数字版本下限判定：下限从 lume.version 读取，
# 只要运行时 >= 下限就实跑，让版本升级真正受到回归保护。
#
# 用法：
#   . scripts/lume_version.sh
#   lume_has_stream_failover "$LUME" || echo SKIP
set -uo pipefail

_LV_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ -f "$_LV_ROOT/lume.version" ]; then
  . "$_LV_ROOT/lume.version"
fi
: "${LUME_STREAM_MIN_VERSION:=0.15.3}"

lume_version_string() { # $1=二进制路径 -> 输出 "0.15.3"（去掉 "lume " 前缀）
  [ -n "${1:-}" ] || return 1
  "$1" --version 2>/dev/null | head -1 | sed 's/^lume //'
}

lume_version_ge() { # $1=实际版本 $2=最低版本；数字逐段比较，0/1
  python3 - "$1" "$2" <<'PY'
import sys
def parse(s):
    core = s.strip().split('-', 1)[0]
    out = []
    for part in core.split('.'):
        try:
            out.append(int(part))
        except ValueError:
            out.append(0)
    return tuple(out)
actual, floor = parse(sys.argv[1]), parse(sys.argv[2])
sys.exit(0 if actual >= floor else 1)
PY
}

lume_has_stream_failover() { # $1=二进制路径 -> 0/1
  local ver
  ver="$(lume_version_string "$1")" || return 1
  [ -n "$ver" ] || return 1
  lume_version_ge "$ver" "$LUME_STREAM_MIN_VERSION"
}
