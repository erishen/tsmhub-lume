#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
arch="$(go env GOARCH)"
GOWORK=off GOOS=linux GOARCH="$arch" CGO_ENABLED=0 \
  go build -trimpath -ldflags='-s -w' -o socket-proxy .
echo "✓ socket-proxy built for linux/$arch"
