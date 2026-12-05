#!/usr/bin/env bash
# scripts/build_lume_base.sh -- build the tiny lume base image used as a COPY
# source by Dockerfile.clean.
#
# Usage: bash scripts/build_lume_base.sh <lume-binary> <image-tag>
#
# The image contains nothing but the binary: Dockerfile.clean copies it.
# Keep the tag honest about the binary version -- never tag a 0.15.0 build as
# 0.15.1. The base platform is derived from the binary itself so an explicit
# LUME_BIN override cannot silently pair an x86 binary with an arm64 base.
set -euo pipefail

BIN="${1:?usage: build_lume_base.sh <lume-binary> <image-tag>}"
TAG="${2:?usage: build_lume_base.sh <lume-binary> <image-tag>}"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN_PATH="$ROOT/$BIN"
[ -f "$BIN_PATH" ] || { echo "FAIL: missing $BIN_PATH" >&2; exit 1; }

case "$(file -b "$BIN_PATH")" in
  *x86-64*) PLATFORM=linux/amd64 ;;
  *aarch64*|*ARM64*) PLATFORM=linux/arm64 ;;
  *) echo "FAIL: cannot determine architecture of $BIN_PATH" >&2; exit 1 ;;
esac

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cp "$BIN_PATH" "$TMP/lume"
cat > "$TMP/Dockerfile" <<'EOF'
FROM alpine:3.20
COPY lume /usr/local/bin/lume
RUN chmod 755 /usr/local/bin/lume
EOF

docker build -q --platform "$PLATFORM" -t "$TAG" "$TMP"
echo ">> base image $TAG ($PLATFORM) built from $BIN"
