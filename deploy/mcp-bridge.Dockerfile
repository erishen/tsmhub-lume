# MCP stdio -> Streamable HTTP 桥接镜像。
# 官方 stdio MCP server（filesystem/memory/sequential-thinking）只讲 stdio，
# tsm-hub 容器里没有 node、也看不到宿主路径，所以由本镜像把 stdio server
# 包成 Streamable HTTP（supergateway），tsm-hub 用 transport=http 远程调用。
# 具体跑哪个 server / 允许哪些目录由 docker-compose.yml 的 command 指定。
FROM node:22-alpine

# 2026-11-09 由 node:20-bookworm-slim 换成 alpine：镜像 266MB → 186MB（现随 Node 22 升至 22-alpine）。
# 所有 MCP server 都是纯 JS（node_modules 从宿主编载），不依赖 glibc，
# 已实测 fs / memory / think / fetch / git 五座桥握手与工具调用均正常。
# 默认走 npm 官方源；国内构建如遇直连 ECONNRESET，可加
# --build-arg NPM_REGISTRY=https://registry.npmmirror.com 覆盖。装完清缓存再压一层。
ARG NPM_REGISTRY=https://registry.npmjs.org
RUN npm install -g supergateway --registry=$NPM_REGISTRY && npm cache clean --force

ENTRYPOINT ["supergateway"]
