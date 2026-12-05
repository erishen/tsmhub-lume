# mcp-sandbox 安全边界

## 现状

`mcp-sandbox` 本身不再挂载宿主 `/var/run/docker.sock`。它通过内网
`sandbox-proxy:2375` 访问 Docker，由代理逐请求校验后再转发到宿主 dockerd。

- `mcp-sandbox`：`read_only` + `cap_drop: ALL` + `no-new-privileges` + `/tmp`
  noexec；无任何宿主目录挂载；只监听 `tsm-hub_default` 内网。
- `sandbox-proxy`：`read_only` + `cap_drop: ALL` + `no-new-privileges`；只读挂
  `/var/run/docker.sock`；只监听内网 `:2375`，不发布宿主端口。
- 执行容器：`--rm`、`--cap-drop ALL`、`--network none`、`--read-only`、
  `--pids-limit`、内存/CPU/nofile 限制、超时 `kill` + `rm -f`。

## sandbox-proxy 做了什么

`deploy/socket-proxy` 是一个零依赖 Go 程序，**不是**通用的 Docker socket
代理。它只放行 mcp-sandbox 真正用到的端点：

- `GET /_ping`、`/version`、`/info`、`/containers/{id}/json`、`/images/{name}/json`
- `POST /containers/create`、`/containers/{id}/start|wait|attach|resize`
- `DELETE /containers/{id}`
- `POST /images/create`（仅允许白名单镜像，防止借 daemon 拉任意镜像）

`POST /containers/create` 的请求体会被完整解析，以下任一条件直接 403：

- 容器名不以 `llm-sb-` 开头
- 镜像不在 `ALLOWED_IMAGES`（与 `deploy/mcp-sandbox/main.go` 的
  `languages[].image` 保持一致）
- `HostConfig.Binds` 或 `Mounts` 非空（挡 `-v /:/host`）
- `Privileged`、`Devices`、`DeviceRequests`、`VolumesFrom`、`CapAdd`
- `ReadonlyRootfs != true`
- `NetworkMode != "none"`（连 `container:<id>` 也不行）
- `PidMode` / `IpcMode` / `UTSMode` / `UsernsMode` / `CgroupnsMode` 为 `host`
- `SecurityOpt` 里出现除 `no-new-privileges` 之外的项
- `Tmpfs` 路径不以 `/tmp` 开头
- `RestartPolicy` 非 `no`，或 `AutoRemove=false`
- 资源上限：`Memory` 不在 1–2048 MiB、`NanoCpus` 不在 1m–2 核、`PidsLimit`
  不在 1–256

create 返回的容器 ID 和 `name` 会登记在代理内存里，之后 `start` / `attach` /
`wait` / `resize` / `rm` / inspect 只允许碰这些容器；否则拿到 socket 的进程可以
`docker attach tsmhub-lume` 读别人的输出。代理重启会丢掉登记表，正在执行的
容器会失去后续操作权限，但沙箱容器本来就是一次性的，影响可接受。

每个客户端连接只处理一个 HTTP 请求（强制 `Connection: close`），避免在同一
连接上流水线夹带第二个未校验的 create。`attach` 的 101 升级按原始字节双向
转发，stdin/stdout 不被缓冲。

## 仍然存在的风险

这层代理把“拿到 socket = 宿主 root”收敛为“拿到 socket = 只能起受限的一次性
容器”，但**不是**内核级隔离：

- 代理自身有 bug 时仍可能被绕过；它运行在独立容器里，权限已降到最低。
- 宿主 dockerd 的漏洞、镜像内核漏洞仍可能逃逸；需要及时升级 Docker/内核。
- 能调 `attach` 的进程可以向执行容器写 stdin，这是 execute_code 的预期能力。
- 如果不需要代码执行，最彻底的收敛仍是 `SANDBOX_MCP_URL=` 留空。

需要更强边界时按成本排序：独立 VM / 独立宿主机 > 单独 rootless dockerd >
当前代理 > 直接挂 socket（已不再使用）。

## 构建与验证

```bash
# 交叉编译代理二进制（按本机 GOARCH），再重建镜像
make sandbox-proxy
# 只重建 mcp-sandbox（代理已存在时）
make sandbox

docker inspect sandbox-proxy --format 'readonly={{.HostConfig.ReadonlyRootfs}} capdrop={{.HostConfig.CapDrop}}'
docker inspect mcp-sandbox --format '{{range .Mounts}}{{.Source}}->{{.Destination}} {{end}}'  # 应为空

# 正常执行
docker exec tsmhub-lume curl -s -X POST http://mcp-sandbox:8000/mcp \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"execute_code","arguments":{"language":"shell","code":"echo hi","timeout":120}}}'

# 越权应被拒：host mounts are forbidden
docker exec mcp-sandbox docker run --rm --name llm-sb-evil -v /:/host alpine:3.19 true
```

宿主 Docker 本身较慢时（例如 OrbStack 冷启动），默认 30s 超时会先于容器结束；
此时把请求里的 `timeout` 调大，而不是放宽全局默认值。
