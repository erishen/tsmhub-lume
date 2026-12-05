# tsmhub-lume — Makefile
#
#   make vendor      同步 lume 二进制 + lume-core/lib 到 vendor/
#   make check       lume --check 语法/类型校验
#   make typecheck   tsc 前端类型检查
#   make ui          esbuild 打包 React 控制台（→ www/app.js）
#   make test        静态门禁 = check + typecheck + ui（无需运行环境）
#   make test-local  静态门禁 + 自包含冒烟 + /v1 热路径回归（不依赖上游）
#   make test-hotpath 只跑 /v1 热路径回归（临时实例 + mock 上游，自动清理）
#   make dev         test + 前台启动（http://127.0.0.1:8097）
#   make run         只启动（假定 ui 已构建）
#   make stop        停掉本端口上的服务
#   make smoke       对运行中的服务做一次只读 HTTP 冒烟
#   make docker      构建镜像并起容器（127.0.0.1:19070）
#
# 网关接管原 tsm-hub 端口：容器内 9070 / 宿主 19070；管理口令用 TSM_ADMIN 环境变量传入
# （不能叫 TOKEN —— Lume 的 env() 会屏蔽那类变量名）。

SHELL := /bin/bash
LUME     ?= vendor/lume/bin/lume
PORT     ?= 8097
# make smoke / test-large-body 默认打 Docker 发布端口；本地 dev 用
# `make smoke SMOKE_BASE=http://127.0.0.1:8097` 覆盖。
SMOKE_BASE ?= http://127.0.0.1:19070
TSM_BASE ?= http://127.0.0.1:9070

# lume 版本/SHA 的唯一数据源（lume.version），供 Makefile / shell / CI / Dockerfile 共用。
# 升级 lume：只改 lume.version 两行，删掉 tarball 重跑 make docker。
include lume.version
export LUME_VERSION LUME_SHA256

# docker 构建用的 lume release tarball：宿主侧下载 + SHA256 校验（宿主网络可控、
# 可走代理），Dockerfile 只 COPY + 二次校验 —— 构建期不再访问网络（VM 内 apk
# CDN 与 GitHub 都可能被重置）。
LUME_LINUX_TGZ := vendor/lume/lume-linux-x64-static.tar.gz

# Dockerfile.clean 的 lume 二进制来源（只作 COPY 源）。
# 官方 tarball 是 linux-x64-static，arm64 本机无法执行，因此 arm64 用本地
# 编译的 0.15.3 打一个诚实的基础镜像（运行时由 Dockerfile.clean 覆盖）。
ARCH := $(shell uname -m)
ifeq ($(ARCH),arm64)
LUME_BIN_IMAGE ?= lume-bin:0.15.3-arm64
DOCKER_PREREQ :=
DOCKER_LUME_BASE = bash scripts/build_lume_base.sh lume-0.15.3-arm64 $(LUME_BIN_IMAGE)
else
LUME_BIN_IMAGE ?= lume-bin:0.15.1
DOCKER_PREREQ := $(LUME_LINUX_TGZ)
DOCKER_LUME_BASE = docker build --target lume-bin -t $(LUME_BIN_IMAGE) --build-arg LUME_SHA256=$(LUME_SHA256) .
endif
export LUME_BIN_IMAGE

# vendor/lume/ 下的文件全部 gitignored，fresh checkout 里目录不存在；
# 不先建目录 curl 会以 error 23（写文件失败）退出。
$(LUME_LINUX_TGZ):
	@echo "▶ 下载 lume $(LUME_VERSION) linux-x64-static（宿主侧）"
	@mkdir -p "$(dir $@)"
	curl -fsSL --http1.1 --retry 3 --retry-all-errors -C - -o $@ \
	  "https://github.com/erishen/lume/releases/download/$(LUME_VERSION)/lume-linux-x64-static.tar.gz"
	@echo "$(LUME_SHA256)  $@" | \
	  if command -v sha256sum >/dev/null 2>&1; then sha256sum -c -; else shasum -a 256 -c -; fi

.PHONY: vendor auth check typecheck ui node_modules test-fe test test-local test-hotpath test-stream-failover test-large-body run dev stop smoke clean logs-clean docker docker-logs docker-down sandbox-proxy sandbox sandbox-proxy-test

vendor:
	@bash scripts/vendor_lume.sh

# 交互式生成 Basic Auth 账号（bcrypt + 角色列）到 .data/htpasswd；
# 启用方式见脚本末尾提示，默认不启用（本机 loopback 用法不变）。
auth:
	@bash scripts/gen_htpasswd.sh

check: vendor
	@$(LUME) --check tsmhub_lume.lume
	@echo "✓ lume 脚本校验通过"

node_modules: package.json
	@npm ci --no-audit --no-fund

typecheck: node_modules
	@npm run typecheck

ui: node_modules
	@./node_modules/.bin/esbuild src/web/main.tsx --bundle --minify --format=esm --jsx=automatic --outfile=www/app.js
	@echo "✓ www/app.js 已构建"

test-fe: node_modules
	@npm run test-fe

# 静态门禁：lume 语法/类型 + tsc + esbuild + 前端单测 + socket 代理单测。
test: check typecheck ui test-fe sandbox-proxy-test
	@echo "✓ 静态门禁通过（lume --check + tsc + esbuild + vitest）"

# /v1 热路径回归：空健康表选路、config 缓存失效、流式/非流式账本。
# 自带 mock 上游与临时实例，测完自动清理。
test-hotpath:
	@bash scripts/test_hotpath.sh

# 流式首帧前 failover：429 切备候选、连续失败熔断、全失败 502。
# 旧版 lume（无 targets/on_attempt）自动 SKIP。
test-stream-failover:
	@bash scripts/test_stream_failover.sh

# sandbox-proxy 的 linux 二进制必须在 docker build 前生成；build.sh 会按本机
# GOARCH 交叉编译（arm64 Mac / x86 CI 都适用）。
sandbox-proxy:
	@bash deploy/socket-proxy/build.sh
	@docker build -t sandbox-proxy:local deploy/socket-proxy

sandbox: sandbox-proxy
	@docker compose up -d --force-recreate sandbox-proxy mcp-sandbox
	@echo "▶ sandbox 已改走 sandbox-proxy（不再直接挂 docker.sock）"

# 纯逻辑单测，不需要 Docker；CGO_ENABLED=0 让 macOS 测试二进制不再走外部链接。
sandbox-proxy-test:
	@cd deploy/socket-proxy && GOWORK=off CGO_ENABLED=0 go test ./... && GOWORK=off CGO_ENABLED=0 go vet ./...

# 静态门禁 + 自包含运行时冒烟 + /v1 热路径回归（不要求上游在线）。
test-local: test
	@bash scripts/smoke_local.sh
	@bash scripts/test_hotpath.sh
	@bash scripts/test_stream_failover.sh

run: ui
	@bash scripts/guard_expose.sh local
	@echo "▶ http://127.0.0.1:$(PORT)  (上游 $(TSM_BASE))"
	@LUME_PORT=$(PORT) TSM_BASE=$(TSM_BASE) $(LUME) tsmhub_lume.lume

dev: test
	@bash scripts/guard_expose.sh local
	@echo "▶ http://127.0.0.1:$(PORT)  (上游 $(TSM_BASE))"
	@LUME_PORT=$(PORT) TSM_BASE=$(TSM_BASE) $(LUME) tsmhub_lume.lume

stop:
	@pids=$$(lsof -ti tcp:$(PORT) 2>/dev/null || true); \
	if [ -n "$$pids" ]; then kill $$pids && echo "已停 $(PORT)"; else echo "$(PORT) 无监听进程"; fi

smoke:
	@bash scripts/smoke.sh $(SMOKE_BASE)

# 运行时回归：>64 KiB 请求体（agent-httpd spool 路径）必须能正常路由。
test-large-body:
	@bash scripts/test_large_body.sh http://127.0.0.1:19070

# 容器：http://127.0.0.1:19070（容器内 9070，并挂 tsm-hub 网络 alias）。
docker: $(DOCKER_PREREQ)
	@bash scripts/guard_expose.sh docker
	# 基础镜像（COPY 源）：x86 从 release tarball 构建，arm64 从本地二进制构建
	@$(DOCKER_LUME_BASE)
	# 只重建网关自身：mcp-sandbox 等支撑服务需要各自的 arm64 产物，
	# 缺失时会让整仓 --build 失败，与网关发布无关。
	@docker compose up -d --build tsmhub-lume
	@echo "▶ http://127.0.0.1:19070"

docker-logs:
	@docker compose logs -f --tail=100

docker-down:
	@docker compose down

clean:
	@rm -f www/app.js
	@rm -rf node_modules

# Lume 把访问日志写进 logs/access.log，长期运行会增长（默认安全：0600、
# 不记录 query string 与请求体）。手动截断即可，无需引入 logrotate。
logs-clean:
	@rm -f logs/*.log 2>/dev/null || true
	@echo "✓ 已清空 logs/（Lume 下次写访问日志会重建）"
