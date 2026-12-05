# mcp-sandbox 安全边界

## 现状

`mcp-sandbox` 是唯一挂载宿主 `/var/run/docker.sock` 的容器，用来按需
`docker run` 一次性执行容器。它因此**等价于宿主 root**：能调 Docker API 的进程
可以创建挂载宿主目录的容器，这一点不可能靠容器内的 capability 限制消除。

已经做的收紧：

- 服务容器：`read_only` + `cap_drop: ALL` + `no-new-privileges` + `/tmp` noexec
- 执行容器：`--rm`、`--cap-drop ALL`、`--network none`、`--read-only`、
  `--pids-limit`、内存/CPU/nofile 限制、超时 `kill` + `rm -f`
- 不发布宿主端口，只在 `tsm-hub_default` 网络内可达

## 为什么不加 docker-socket-proxy

常见方案是加 `tecnativa/docker-socket-proxy` 只放行 `CONTAINERS/POST`。它能挡住
`exec` 进现有容器、构建镜像等操作，但**挡不住** `POST /containers/create` 里的
`HostConfig.Binds`：攻击者仍可 `-v /:/host` 起容器拿到宿主 root。要真正解决，
需要在代理里解析 create 请求体并做白名单，或换成独立执行面。

## 真正降权的路径（按成本排序）

1. **独立 VM / 独立宿主机**跑 sandbox，只暴露 HTTP；这是唯一边界清晰的方案。
2. **rootless dockerd**（`dockerd-rootless.sh`）单独给 sandbox 用，socket 不接宿主
   的 root daemon；需要单独的 systemd 用户实例与镜像存储。
3. **禁用 execute_code**：`SANDBOX_MCP_URL=` 留空，Lume 回落 tsm-hub 代理；
   本机不需要代码执行时这是最省事的收敛。
4. 若坚持 socket proxy：只放行 create/start/attach/wait/rm，并在代理侧拒绝带
   `Binds`/`Privileged`/`Devices` 的 create 请求；否则只是减少接口面，不是降权。

## 验证

```bash
docker inspect mcp-sandbox --format 'readonly={{.HostConfig.ReadonlyRootfs}} capdrop={{.HostConfig.CapDrop}}'
docker exec tsmhub-lume curl -s -X POST http://mcp-sandbox:8000/mcp \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"execute_code","arguments":{"language":"shell","code":"echo hi","timeout":120}}}'
```

宿主 Docker 本身较慢时（例如 OrbStack 冷启动），默认 30s 超时会先于容器结束；
此时把请求里的 `timeout` 调大，而不是放宽全局默认值。
