# mcp-sandbox —— 独立 Docker 沙箱执行服务（MCP over HTTP）
# 挂 docker.sock 于独立容器，tsmh ub-lume 不提权。
FROM alpine:3.20
RUN sed -i 's#https://dl-cdn.alpinelinux.org#https://mirrors.tuna.tsinghua.edu.cn#g' /etc/apk/repositories \
 && apk add --no-cache docker-cli ca-certificates
COPY mcp-sandbox-linux-arm64 /usr/local/bin/mcp-sandbox
RUN chmod 755 /usr/local/bin/mcp-sandbox
ENV SANDBOX_ADDR=:8000 \
    SANDBOX_TIMEOUT_SECONDS=30 \
    SANDBOX_MEMORY_MB=512 \
    SANDBOX_CPUS=1 \
    SANDBOX_MAX_OUTPUT_KB=100
EXPOSE 8000
CMD ["/usr/local/bin/mcp-sandbox"]
