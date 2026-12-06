# 阶段 3 切换方案：Lume 成为计费权威，tsm-hub 退居执行面

> 状态：**方案 A 已上线生产容器并通过端到端验证（2026-11-28）**。
> 用户决策：允许重启；当前全部为免费模型（`cost=0`），双重扣费风险不存在。
> 因此选 **A（内部 header）** 而非 B（peer HMAC）——改动最小、回归风险最低；
> 网络隔离（`-no-web`）已具备。
>
> 已实现：`Settings.BillingAuthority` + `LumeInternalSecret`（config.json 热重载），
> `authenticate()` 内部头分支，`X-Lume-Internal` 注入，admin settings 灰度开关（secret 不回显）。
>
> **生产验证**：客户端用无效 tsm-hub key 经 `19070` → `200`（真实模型响应）；
> 同 key 直连 tsm-hub 容器 → `401`。tsm-hub 只做路由/协议/能力执行，鉴权权威已移交给 Lume。
>
> **构建备注**：网络无法拉取 `golang:1.26-alpine` / `node:20-alpine`，且官方 release
> tarball（v0.14.2/v0.15.0）均**不含本仓的 `on_chunk`/`hex_decode` 框架改动**。
> 本次用 `Dockerfile.cutover` 以现有镜像为 base：tsm-hub 侧替换交叉编译二进制，
> tsmhub-lume 侧替换由 arm64 alpine 容器内编译工作树得到的 lume 0.15.0 与新版 `.lume`。
> 因此 `lume.version` 仍锁 v0.14.2（CI/vendor 下载路径），待改动发布到官方 release 后统一。
> `src/shadow.lume` 因此不再静态 import `bedrock`/`sagemaker` 适配器（需 0.15.0），
> 但两文件保留，可在宿主 0.15.0 环境单独使用。
>
> **后续已补并完成上线**：
> - `src/billing.lume`（面向客户端 key 的计费/RPM/日额度，默认免费+不限）；
> - **容器 lume 已从 0.14.2 升级到 0.15.0**（含本次框架改动的 `on_chunk`/`hex_decode`）：
>   因网络无法拉 release tarball，改在 arm64 alpine 容器内编译本仓 lume 工作树
>   （清华 apk 镜像装 gcc/musl-dev/openssl-dev/sqlite-dev；另修 `builtins_fs.c`
>   缺 `<fcntl.h>` 的 Linux 编译问题），产出二进制后用 `Dockerfile.cutover` 替换。
> - 容器内端到端验证：带 usage 的 mock 请求 → `edge_usage_obs`/`lume_usage`/`lume_bill_audit`
>   各落 1 条（1200/340/1540）。生产 fastpath 免费模型响应无 usage 帧，故账本为空属正常。
> - 宿主已验证 `429`(RPM) / `402`(日额度) 拒绝路径。
>
> **全迁移路线（用户确认逐步补齐能力）**：
> - 步骤 1（**已完成**，提交 `4d9d5d4`）：agent 的 `LLM_API_URL`/`ROUTER_API_URL`
>   从 `tsm-hub:9070` 改为 Lume 自身 `127.0.0.1:9070/v1` —— agent LLM 调用经
>   Lume 鉴权/计费/观测链路。端到端验证：`/react/api/chat` 调用后
>   `edge_usage_obs`/`lume_usage`/`edge_audit` 各 +1。
> - 步骤 2（**已产品化并影子验证**，提交见下）：`src/router.lume` + `src/routes_data.lume`
>   （由 `scripts/import_routes.py` 从 tsm-hub config.json 导入 15 provider/17 路由/131 target，
>   只含 `env:` 引用不落明文密钥）；按 priority 升序选候选 + 兜底路由 + model 替换 + key 注入。
>   影子模式 `SHADOW_PROTOCOL=lume-router` 端到端验证：选路→请求构造→响应解析全通，
>   usage 1540/1540 一致（文本差异来自 mock 的 SSE/JSON 端点内容不同）。
> - 步骤 2 补完（`src/health.lume`）：provider 健康状态机（SQLite 共享态），对齐
>   tsm-hub `health.go`：连续失败 failMax→熔断冷却 cool 秒、从未成功过指数退避、
>   failureTTL 惰性衰减、半开 priority 罚分、全熔断时挑一个探测；`router.call_failover`
>   非流式逐候选切换 + 健康上报。验证：3 次失败后主路从 siliconflow 切 modelscope，
>   成功后回切；mock 首候选失败 → `attempts=2, failover=true`；影子端到端记录正常。
>   已切主路径（`LUME_SELF_ROUTE=on`）。流式请求现在由 C 运行时在**写客户端响应头
>   之前**逐个尝试全部候选：连接失败或 401/402/403/408/429/5xx 自动换下一个，
>   每次尝试经 `on_attempt(id, status)` 上报健康状态机。坏 provider 连续失败后熔断，
>   后续请求直接跳过。同时修复：没有任何健康记录的新 provider 视为健康（之前被当成
>   cooling，只有全体熔断时才会被选中）。流式响应写出首块后，若上游中途断流/超时，
>   C 运行时会在 SSE 末尾补一条 OpenAI 兼容的 `data: {"error":...}` 错误帧再关闭，
>   客户端不再只看到半截回答；但已写出的内容不能回滚，**中途断流仍不能透明重试**。
>   **ITPM 预滤仍未实现**。
> - 步骤 3（**部分完成**，提交见下）：核实 Lume **已有** `regex`/`str_match` 内建
>   （POSIX ERE findall → `[{text,index,groups}]`），无需改 lume-core。
>   `src/fastpath.lume` 已实现近期 100% 命中的两个热插件（hi/hey/你好 问候、
>   count N to M）+ 当前时间；POSIX ERE 可选组会截断捕获，已改为独立模式。
>   影子模式 `SHADOW_PROTOCOL=lume-fastpath` 对拍：`match=1`（字节一致）。
>   算术/统计/单位/日期/进制/字数与动态 codegen 仍未实现。
> - 步骤 4（**结论修正：不内建 JS VM，也不走 goja；改为数据驱动规则**）
>   核实 Lume DSL 无 `eval`/动态 import/exec（`interp.c:1568-1630` 内建表），
>   LLM 产出的 Lume/JS 代码都无法在运行时执行。因此把 codegen 的产出从「代码」
>   降级为「声明式规则 JSON」：`src/fastpath.lume` 从 `.data/fastpath-rules.json`
>   读规则，支持 `exact`/`contains`/`prefix`/`regex` 四种匹配 + `{{N}}` 捕获组替换，
>   无任意代码执行面。`GET/POST /api/edge/fastpath/rules`（写操作经 guard.execute
>   闸门）供 LLM/管理端读写规则。内置规则优先，未命中才查数据规则，再未命中回落
>   provider。验证：exact/contains/disabled/regex groups/闸门拦截全通过。
>   **已部署生产容器**（2026-11-28，`e2f69ff`）：规则端点 GET/POST 正常（写经闸门），
>   测试规则已清空。
>
> **步骤 1 真正落地（主路径灰度切换，提交见下）**：
> `LUME_SELF_ROUTE=off|fastpath|canary|on`（默认 off = 全转发 tsm-hub，零变化）。
> - `fastpath`: 仅 fastpath.reply 命中（内置 + LLM 数据规则）由 Lume 直接回答；
> - `canary`: 非流式 + 无 tools + (`LUME_SELF_ROUTE_KEYS` 前缀白名单 或
>   `LUME_SELF_ROUTE_PCT` hash 比例) → Lume 自路由（`router.call_failover` 直连 provider）；
> - 流式 / 带 tools / 自路由失败一律回落 tsm-hub（保证不丢请求）。
> 自路由成功时补 `edge.observe_json` + `billing.account` 落账。
> 验证：off 走 tsm-hub、fastpath 命中数据规则直接回答、canary 白名单命中直连 provider
> （content=FROM-SELF-ROUTE）、观测与计费各 +1、非白名单回落 tsm-hub。
> **生产已启用第 1 档**（`LUME_SELF_ROUTE=fastpath`，提交 `0fbec60`）：
> 验证 `hi` → `id=greeting-…`（Lume 生成，tsm-hub 无请求）、非命中 → `chatcmpl-…`（tsm-hub
> 处理）、LLM 数据规则写入后真实请求 → `data-rule-…`（Lume 生成），测试规则已清空。
> **生产已启用第 2 档**（`LUME_SELF_ROUTE=canary` + `LUME_SELF_ROUTE_KEYS` 白名单）：
> - provider 密钥从 tsm-hub `.env` 同步到 tsmhub-lume `.env`（compose 显式注入，gitignored），
>   否则直连会 401 全部回落；
> - 白名单需用 **12 字符 key_prefix**（`substr(auth,0,12)`），写 14 字符会匹配失败；
> - 验证：白名单 key + 非流式无 tools → Lume 直连 provider（`id=chatcmpl-<uuid>`、
>   `model=Qwen/Qwen3.8-Flash-Next` 真实模型名、账单落 97 tokens），耗时 31s 含一次
>   failover；非白名单 key 仍走 tsm-hub。流式/带 tools 仍全部转发 tsm-hub。
> **生产已启用比例放量**（`LUME_SELF_ROUTE_PCT=10`，提交 `a61ec4d`）：
> ⚠️ 原 hash 用 `int(str(char))`，Lume 对字母返回 0 → 所有 key hash=0 → PCT=10 实际
> 会切 **100%**。已改为 `sha256` + `regex("[0-9]+")` 提取数字聚合，分布均匀。
> 验证：`sk-tr-key*`(hash=3) 自路由（真实模型名 Qwen/Qwen3-8B + 账单落账）；
> `sk-tr-key*`(hash=22) 回落 tsm-hub。当前约 10% 非流式无工具请求由 Lume 直连 provider。
> 下一档：`on`（全量）。流式/带 tools 仍全部转发 tsm-hub。
> - 步骤 5（**已实现 metrics + A2A peer**，提交见下）：
>   - `src/metrics.lume` + `GET /lume/metrics`：输出同名 `tsm_hub_*` family（provider
>     健康/用量/配额拒绝），Prometheus 改 `metrics_path` 即可、告警规则与 Grafana 零改动。
>     ⚠️ 用 `/lume/metrics` 而非 `/metrics`：agent-httpd C 层硬编码占用 `/metrics`
>     并输出 `agenthttpd_*`（实测），DSL 路由无法覆盖。
>   - A2A peer：复用 vendored `lume-core/lib/peer.lume`，加 `/peer/health|tools|invoke|relay`
>     四路由（验签=`verify_get/verify_post`，fail-closed）+ compose 注入 `PEER_*`。
>     验证：无凭据/坏签名 401、有效 derived 签名 200。当前无消费者指向 tsmhub-lume，
>     配置后才成为可签名调用的能力节点。
>   - **步骤 6（已实现并部署，提交 `b17fe7d`）**：`deploy/mcp-sandbox/` —— 独立
>     Go 静态二进制 MCP 服务（MCP over HTTP），复用 tsm-hub `sandbox.go` 全部安全
>    参数（cap-drop/network none/read-only/tmpfs/资源限制/超时清理/双流截断），
>    代码经 stdin 注入（daemon 在服务容器外解析 bind mount 会失效）。独立容器
>    `mcp-sandbox` 是唯一挂 docker.sock 的容器（不发布宿主端口）；tsmhub-lume
>    顶层声明 `execute_code` DSL tool（`http_post` 直调，零 C 改动，避开 stdio
>    并发串扰与 8s 代理上限），`SANDBOX_MCP_URL` 为空时 fail-closed。
>    验证：容器内 `tools/call print(42)` → `[stdout]42[exit=0]`、超时标记+清理、
>    错误语义与 tsm-hub 一致；两容器互通、agent 端到端 200。
>    至此 tsm-hub 不再是"能力执行"的承重墙——但 goja 动态 codegen 仍保留在 tsm-hub
>    （决定不内建 JS VM），且主路径仍未切到 Lume 自路由。
>
> **生产部署（2026-11-28）**：用 `Dockerfile.cutover`（以旧镜像为 base，COPY 最新
> `.lume` 源码，保留已编译 lume 0.15.0）重建并 `--force-recreate tsmhub-lume`，
> 10 个模块全部上线。验证：六个新端点均 200（peer 无凭据 401 为预期 fail-closed）、
> `/lume/metrics` 输出 `tsm_hub_*` family、端到端请求后 `lume_usage 1→3` /
> `edge_usage_obs 1→2`。回滚：旧镜像 ID `sha256:5d08975c…`（tag 回即可）。
> - 不可全量下线的硬约束：goja JS VM、Docker 沙箱、A2A peer 无等价 Lume 能力
>   （详见能力分类）；在步骤 4-5 完成前 tsm-hub 必须保留为能力执行面。

## 1. 目标与边界

| 项 | 内容 |
| --- | --- |
| **目标** | 翻转当前假设「tsm-hub 是唯一鉴权/计费权威」→ **Lume 是唯一鉴权/计费权威** |
| **tsm-hub 保留** | 路由、13+ 协议适配、能力执行、provider 健康 — 承重不变，15 provider 不断 |
| **tsm-hub 让出** | per-key 鉴权、限流/额度、per-key 计费（逐步，靠开关灰度） |
| **硬约束** | 任何会重启 tsm-hub 容器的动作都需用户明确批准；灰度期保持双跑可比对、可回滚 |

## 2. 现状锚点（tsm-hub）

| 链路 | 位置 | 说明 |
| --- | --- | --- |
| 主鉴权 | `internal/api/api.go:696-725` `authenticate()` | Bearer/X-Api-Key → 前缀校验 → hash 查库 → enabled/expired；**无 bypass/白名单分支** |
| 限流/额度 | `api.go:599-618` + `internal/quota/limiter.go:134-175` | RPM 滑窗 + token/cost/daily；依赖 `Recorder` 内存聚合 |
| 计费 | `internal/proxy/proxy.go:1048-1090` `account()` | 按真实上游模型查价 → 免费模型 cost=0（仍记流水）→ `rec.Record()` |
| 服务间身份 | `internal/a2a/peer.go:187-231` `Peer.Verify()` | HMAC + query(node/ts/nonce/sig)，注册表可热撤销；**仅覆盖 `/peer/*` 能力面，不走 `/v1`** |
| Key 结构 | `internal/store/model.go:322-348` | 无 role/scope/internal 字段；ID/Models/Quota/InjectSkills 被下游大量使用 |
| 配置热重载 | `cmd/server/main.go:310-373` `watchConfig()` | 300ms debounce，仅 `config.json`；env/flag 固定 |

**关键结论**：没有现成的「跳过鉴权/计费」开关；`key` 不能简单置零（ID/Models/Quota 被 `proxy.go:277`、`agent.go:140`、`limiter.go` 等使用），必须构造显式合成 key。

## 3. 前置条件：网络隔离（需批准重启）

现有的 `-no-web` 未应用 diff 已把 tsm-hub 的宿主端口 `19070` 注释掉，只留容器网络 `http://tsm-hub:9070`。这是「Lume 成为唯一外部入口」的前提——任何内部凭据方案都依赖「攻击者无法直连 tsm-hub」。

⚠️ 应用该 diff **需要重启 tsm-hub 容器**。若用户不允许，则方案退化为「Lume 与 tsm-hub 都暴露」，内部 token 可被绕过，不建议切换。

## 4. 切换点选型

| 方案 | 做法 | 优点 | 风险 | 结论 |
| --- | --- | --- | --- | --- |
| A | 内部 header `X-Lume-Internal: <secret>`，常量时间比较 | 改动最小 | 静态 bearer，容器网内可伪造；泄漏即全量免费 | 备选 |
| **B** | **复用 peer HMAC 给 `/v1` 请求签名** | 无新密钥、注册表可撤销节点、derived 模式防冒充 | 需重排 `handleOpenAI` 提前读 body；签名 scope 字节级一致 | **推荐** |
| C | 全局 `config.json` 开关跳过鉴权/计费 | 热重载、无需改 Lume | 粒度粗，对所有来源生效 | 仅作灰度/回滚开关 |
| D | `APIKey` 加 `Scope`/`BillingMode`，签发内部 key | 复用 key 生命周期、可精细控制 | 改动文件最多；丢失原 key 归因（需另加 header） | 后续可选 |
| E | 新增无鉴权内部端点 | 语义清晰 | 新开无认证 HTTP 面，**风险最大** | 不推荐 |
| F | 维持观测/影子（现状） | 零风险 | 不满足目标 | 当前状态 |

**推荐组合 = B（身份）+ C-1（config.json 灰度开关）+ BilledBy 标记（对账）**。

## 5. 详细设计

### 5.1 身份：复用 peer HMAC 签 `/v1`

Lume 侧（tsmhub-lume `src/api.lume` 转发 `/v1/*` 时）：

```
/v1/chat/completions?node=lume-gw&ts=<unix>&nonce=<rand>&sig=<hex>
```

- `sig = HMAC(peer_key, "POST "+path+"\n"+body)` — 与 `peer.go:175-178` 的 `scopePOST` **字节级一致**
- `peer_key = HMAC(PEER_ROOT, "peer:lume-gw")`（derived 模式）或直接 `PEER_SHARED`
- 复用 `a2a/peer.go:187-231` 的 `Verify(r, "POST", scope)`

tsm-hub 侧改动：
- `handleOpenAI`（`api.go:513`）**把读 body 提前到鉴权之前**（现为 627-638），否则无法验 body 签名
- 在 `authenticate()` 之前加验签分支；通过后走 5.2 的合成 key

> 备选 A：若担心 body 重排风险，改用 `X-Lume-Internal` header + `auth.ConstantTimeEqual`（`internal/auth/key.go:56-59`），代码量更小，但需更严格的网络隔离。

### 5.2 合成内部 key（不可置零）

```go
// 在 authenticate() 的验签成功分支返回
store.APIKey{
    ID: "lume-internal", Name: "Lume gateway", Prefix: "sk-tr-",
    Enabled: true,
    Models: nil,               // nil = 不限制模型（由 Lume 侧限制）
    Quota: store.Quota{},      // 0 = 不限；Lume 接管额度
    InjectSkills: "off",       // 明确关闭，避免 agent 注入影响上游行为
    AgentDisabled: true,       // agent 循环由 Lume 决定，tsm-hub 不再二次执行
}
```

原客户端 key 通过 `X-Lume-Client-Key: sk-tr-xxxx…`（前缀）传给 tsm-hub，仅用于流水归因，不参与鉴权。

### 5.3 鉴权/限流跳过

- `api.go:595-598`：验签分支已替代 `authenticate()`，不再查库
- `api.go:599-618`：跳过 `limiter.Check`（由 Lume 接管 RPM/额度）
- `api.go:621-625`：跳过 `CheckWarn`

### 5.4 计费跳过 + 对账标记

`proxy.go:1048-1090` `account()` 开头分支：

```go
if key.ID == "lume-internal" {
    // 保留 Record（token 统计与对账可用），但 cost=0，并标记由 Lume 计费
    billedBy = "lume"
    cost = 0
}
```

给 `store.UsageRecord`（`model.go:373-401`）加 `BilledBy string`，聚合 `usage.go:184` 不受影响（新字段向后兼容）。这样：
- tsm-hub admin 用量页仍能看到流量（token 维度）
- Lume 的 `edge_usage_obs` 记真实计费
- 双跑比对可按 `BilledBy` 区分，不会把「Lume 计费」误认为「免费模型 cost=0」

⚠️ 若选完全不写 `Record`，`limiter.go` 的额度判断将永不触发，且 tsm-hub 用量页变空、失去对账数据源——**不推荐**。

### 5.5 灰度开关（热重载）

`store.Settings`（`internal/store/model.go:46-89`）加：

```go
BillingAuthority string `json:"billing_authority"` // "tsm-hub"(默认) | "lume"
```

- 管理台 `GET/POST /api/admin/settings` 白名单加该字段（`admin.go:342-392`）
- `watchConfig()` 300ms 内生效，可灰度/秒级回滚
- **不用 env/flag**（需重启，且 `api.Options`/`proxy.New` 装配只在启动执行）

## 6. 灰度策略

| 阶段 | 配置 | 行为 | 验证点 | 回滚条件 |
| --- | --- | --- | --- | --- |
| 0 影子（**已完成**） | 默认 | tsm-hub 全权；Lume 只观测+影子比对 | `stream_totals.all_matched` 达标 | — |
| 1 标记 | `billing_authority=shadow` | 双侧都记真实账，Lume 侧记 `BilledBy=shadow` | 连续 24h 对账零差异 | 任一差异 > 0.1% |
| 2 计费迁移 | `billing_authority=lume` | tsm-hub `cost=0, BilledBy=lume`；Lume 真实计费 | Lume 账单与阶段 1 基线一致 | 账单偏差或 5xx 上升 |
| 3 鉴权迁移 | 同阶段 2 + 验签分支生效 | tsm-hub 不再 per-key 鉴权/限流 | 原 key 直连返回 401（网络隔离生效） | provider 异常 |

每阶段至少观察 24h，且**先在单个低流量 key 上灰度**（config.json 不支持按 key 的话，用内部 key 的 Models 白名单限制到一个模型）。

## 7. 回滚

- 把 `billing_authority` 切回 `"tsm-hub"` → 300ms 热重载恢复
- ⚠️ 阶段 2/3 期间 Lume 已记的账单需做**冲正/对账标记**，否则用户看到双份或缺失
- 网络隔离 diff 如需撤回，需重启容器（另行批准）

## 8. 风险清单

| 风险 | 缓解 |
| --- | --- |
| 静态内部凭据伪造（方案 A） | 优先 B（HMAC + 可撤销注册表）；配合网络隔离 |
| 灰度期双重计费 / 零计费窗口 | 阶段 1 双侧真实记账 + `BilledBy` 标记 + 24h 对账 |
| 额度语义漂移（token 额度仍卡、金额额度不卡） | 明确 Lume 接管额度；tsm-hub 侧 `limiter.Check` 一并跳过 |
| `agent.go:97-100` 既有漏记 | 切换前补 `p.account()`，或明确接受该差异 |
| 免费模型 `cost=0` 与「跳过计费 `cost=0`」不可区分 | `BilledBy` 字段区分 |
| body 重排引入行为差异 | 用现有 `proxy_test.go` / `e2e_test.go` 回归；签名 scope 单测覆盖 |
| 热重载边界（装配期配置） | 新开关只放 `Settings`，不进 `api.Options` |

## 9. 需用户拍板的决策点

1. **是否允许重启 tsm-hub 容器**以应用 `-no-web` + 新代码？（不允许则只能停在阶段 0）
2. 身份方案：**B（peer HMAC，推荐）** 还是 **A（内部 header，改动最小）**？
3. 计费跳过时是否**保留 `Record` + `BilledBy` 标记**？（推荐保留，用于对账）
4. Lume 是否**接管额度/限流**？（推荐是；否则「计费权威」名不副实）
5. 是否一并修复 `agent.go:97-100` 的既有漏记？

## 10. 预估改动量

| 仓库 | 文件 | 改动 |
| --- | --- | --- |
| tsm-hub | `internal/api/api.go` | 验签分支 + body 提前 + 跳过限流 |
| tsm-hub | `internal/proxy/proxy.go` | `account()` 计费分支 + `BilledBy` |
| tsm-hub | `internal/store/model.go` | `Settings.BillingAuthority` + `UsageRecord.BilledBy` |
| tsm-hub | `internal/api/admin.go` | settings 白名单字段 |
| tsm-hub | `internal/a2a/peer.go`（若需 `/v1` scope） | 复用现有 `Verify`，可能小改 |
| tsmhub-lume | `src/api.lume` | `/v1/*` 转发注入 peer 签名 query |
| 双方 | tests / docs | 单测 + e2e + 文档 |

**全部改动预计 7-9 个文件，比前几阶段小；风险集中在灰度策略而非代码量。**

> **生产已全切**（`LUME_SELF_ROUTE=on`，2026-11-29）：所有非流式且无 tools 的
> `/v1/chat/completions` 请求由 Lume 自路由直连 provider。验证：普通 key（此前回落）
> 现在 `id=chatcmpl-<uuid>`、`model=Qwen/Qwen3.8-Flash-Next`、`tsm-hub delta=0`、
> 账单落账。**流式与带 tools 请求仍转发 tsm-hub**（delta=1 each）——因为流式 failover
> 未实现、工具执行面（MCP/沙箱/技能）部分仍在 tsm-hub，强切会丢能力。
> 用户决策："先全切，有问题再处理 tsmhub-lume"。回滚：设 `LUME_SELF_ROUTE=off`
> 并重建容器（秒级，无需重建镜像）。

> **流式 failover（已实现，2026-12-05）**：C 运行时新增 `proxy_stream.targets`
> 多候选信封与 `on_attempt` 回调。Lume 在读到上游响应头后、写客户端响应头前判断状态：
> 连接/读头失败或 401/402/403/408/429/5xx 关闭当前连接并换下一个候选；400/404 等
> 请求/路由错误直接透传；全部候选失败写 502 JSON，避免客户端收到空 200 流。
> 与 tsm-hub 语义一致的部分是"写头后不重试"；首帧前的 failover 现在由 Lume 自己做。
> 验证：mock 主候选 429 → 备候选 200；3 次 429 后主候选熔断，第 4 次不再打主候选；
> 两候选全 429 → 502 `upstream_exhausted`；401 也切备候选，400/404 直接透传；
> 连接失败切备候选，全部连接失败 502。回归脚本 `scripts/test_stream_failover.sh`
> （`make test-stream-failover`，已纳入 `test-local`）覆盖这些分支；旧版 lume 无
> `targets/on_attempt` 时自动 SKIP。`api.lume` 同时保留单 url 字段，保证旧版
> lume 走首候选不 500（但不会 failover）。仓库自带静态 `lume-0.15.3-amd64`，
> Linux x86 的 `make vendor` / CI 优先用它，因此 CI 也能实跑 failover，而不再
> 落到官方 0.15.1 的降级路径。
>
> **工具执行面迁移（已部署，提交 `b921765`/`019788c`）**：
> 实抓 `/v1/tools` 37 项，但真正被 agent-httpd router 代理的只有 4 项
> （`echo`/`query_exchange_rate`/`system_info`/`__nope__`）——
> `get_time`/`calc`/`fetch_url`/`remember`/`recall` 被 agent-httpd 内建拦截，
> `execute_code` 被 DSL 工具拦截，所有 `mcp:*` 被 router.c:633 跳过。
> 已本地实现并部署 10 个 DSL tool：`calc`（递归下降表达式求值）、`echo`、`get_time`
> （UTC+8）、`query_exchange_rate`（open.er-api.com，外网不可达时优雅返回 error）、
> 5 个只读 `tsm_*`、`execute_code`（mcp-sandbox）。`system_info`（Go 运行时信息无等价）
> 与 `__nope__`（占位）不迁。`ROUTER_API_URL` 仍指自身，空目录方案待定。

> **管理面 52 API 产品化分析（2026-11-29，结论：写 API 不做）**：
> 52 处代理 = 26 GET + 26 写，覆盖 admin mux 全部端点（仅 login 未消费）。
> **写 API 产品化会引入双写冲突 + 静默语义退化**：tsm-hub `store.Update` 基于内存
> cfg 做「读-改-写」、flock 只在 saveLocked 最后一步，`watchConfig` 300ms 重载，
> Lume 直接写文件必丢更新；且 `ResetMCP`/`audit.SetRetentionDays`/skills_dir 等
> 运行时副作用会被绕过。跨容器 uid 不同（100 vs 10001）+ config.json 0600。
> 已本地化 `/api/health`（提交 `3c2743d`），去掉 30s 轮询对 admin/health 的依赖；
> `/api/overview` 仍调 admin/health（前端依赖 providers_health 展示，保留）。
> R1 只读 8 端点（routes/settings/audit-logs/usage/skills/memory/upstream-platforms）
> 可零冲突本地化但需挂载 tsm-hub data + 权限调整；写 API 终局方案是 tsm-hub 暴露
> 受 X-Lume-Internal 保护的内部 patch API（单写者），需改 tsm-hub 并重启（待批准）。

> **流式自路由已灰度启用**（`14c8010`，2026-11-29）：`LUME_STREAM_ROUTE=on` +
> `LUME_STREAM_KEYS` 白名单（12 字符 key 前缀，为空=全部流式切）。命中时
> `proxy_stream` 直连 provider 单候选（不做中途 failover——tsm-hub 自身写头后也不重试），
> on_chunk 照常观测/计费。生产验证：白名单 key 494 帧+[DONE]+真实模型名
> `Qwen/Qwen3-8B`、tsm-hub delta=0（22s 含 failover）；非白名单仍走 tsm-hub。
> 回滚：清空 `LUME_STREAM_KEYS` 或设 `LUME_STREAM_ROUTE=off`。
> **向全量替换推进**：当前非流式全切 + 流式白名单切 + 带 tools/管理面仍依赖 tsm-hub。
> 下一步：扩大 `LUME_STREAM_KEYS`（或清空=全部）→ 带 tools 只用本地 DSL tool
> → 管理面本地化 → 停 tsm-hub。

> **流式已全量切**（2026-11-29，清空 `LUME_STREAM_KEYS` = 全部流式走 Lume）：
> 任意 key 流式请求 → 452 帧+[DONE]+真实模型名 `Qwen/Qwen3-8B`、`tsm-hub delta=0`；
> 30s 观察期内 tsm-hub **零 chat 请求**。当前仅 agent 带 tools 请求（`/react/api/chat`）
> 仍命中 tsm-hub（delta=2）——这是 tsm-hub 唯一剩余的聊天链路。
> 回滚：设 `LUME_STREAM_KEYS=<白名单>` 或 `LUME_STREAM_ROUTE=off`。

> **带 tools 链路已切**（2026-11-29，`8e7c8bf`/`e77eac8`，`LUME_TOOLS_ROUTE=on`）：
> - `/v1/tools|mcps|skills` 精确路由返回空目录 → agent-httpd 不再从 tsm-hub 同步代理工具，
>   只用 10 个本地 DSL tool（get_time/echo/calc/query_exchange_rate/execute_code + 5 tsm_*）
> - 带 tools 的 LLM 调用也走 Lume 自路由（`to_request` 保留 tools 字段，
>   provider 的 tool_calls 原样透传给 agent-httpd 执行本地工具）
> - 生产验证：agent 请求 `tool get_time(...)`/`tool calc(...)` note 可见（本地执行），
>   `tsm-hub chat delta=0` —— **所有聊天请求（流式/非流式/带tools）已完全不碰 tsm-hub**。
> 回滚：`LUME_TOOLS_ROUTE=off` + 恢复 /v1/tools 代理路由。
> **tsm-hub 当前仅剩管理面（BFF 代理）依赖**——停它只影响控制台，不影响 LLM 服务。

> **管理面本地化进度（2026-11-29）**：
> - 16 个只读端点全本地化（`LUME_ADMIN_LOCAL=on`，30s 零 tsm-hub 请求）
> - 9 个写路由本地化（route/key/provider/settings/memory 全部审计中 8 类写操作）
> - rw 挂载 tsm-hub data（Lume 唯一写者，无双写冲突）
> - 验证：route/provider 增改删落盘 + 审计写入 + config 完整性（env: 引用/secret 保留）
> **停 tsm-hub 的剩余阻碍**：7 个低频操作端点仍代理
> （fastpath/generate、tools/invoke、a2a/invoke、external-mcps/suggest、usage/clear、
> models/refresh、providers/probe）——前端定义了这些调用，用户点击时才触发。
> 这些要么本地化（工作量大：涉及 LLM 生成/MCP 执行/外部探测），要么接受功能缺失。
> 其余全部能力（聊天/agent/工具/管理 CRUD）已不依赖 tsm-hub。

> **最后 3 个低频端点已本地化**（`8cb1b5e`，2026-11-29）：usage/clear（清空 JSONL）、
> providers/probe、models/refresh（http_get 探测各 provider /v1/models）。
> 验证：probe 返回 12 provider 状态、refresh 12 状态、tsm-hub 零请求。

## 最终状态（2026-11-29，tsm-hub 已删除）

- **端口接管**：tsmhub-lume 监听 9070、宿主映射 19070，并在 `tsm-hub_default`
  网络挂 `tsm-hub` alias。原调用方（`http://tsm-hub:9070` / `localhost:19070`）
  零改动；tsm-hub 容器已物理删除。
- **能力覆盖**：28 个管理端点 + 聊天（流式/非流式）+ agent 工具 + LLM 生成
  全部本地化，回归全 200。低频写端点返回 `ok + note`（运行时效果缺失，已明示）。
- **监控**：Prometheus/blackbox 目标为 `tsm-hub:9070`，指标走 `/lume/metrics`。
  已补齐告警依赖的 4 个 family：
  `upstream_error_classes_total`（provider×class，来自 router 失败路径）、
  `http_first_byte_seconds_bucket/count/sum`（首 chunk 到达时间直方图，毫秒精度）。
  另修复 `usage_cost_usd_total` 指标名（原误写 `_micro_total`，Grafana 读不到）。
- **支撑服务**：10 个 MCP/监控容器迁入本项目，用 `include` 合并为单 compose 项目；
  named volume 用 `name: tsm-hub_*` 复用原数据（Prometheus 30 天历史保留）。
- **实现说明**：首字节时间戳用 SQLite `strftime('%f','now')` 取毫秒
  （不依赖框架改动），已验证输出为小数秒（如 sum=16.302），无需重编 lume 二进制。
- **监控修复**：`/api/health` 补 `"status":"ok"` 以匹配 blackbox `http_healthz`
  模块；`TSMHubHealthzProbeFailed` 告警已解除（probe_success=1）。
  自路由 `on` 模式若全部 provider 失败，直接返回 502，不再回落到 `base()` 自代理。
- **已知差异（不影响 tsm-hub 下线）**：`keys/:id/plaintext` 返回 404 —— 与 tsm-hub
  重启后行为一致（服务端只存哈希、明文仅创建时返回一次）；仅「创建后 2 分钟内回看」
  因 Lume 无跨请求可变内存态而不可用，且不应把明文落盘。
- **回滚**：先停 tsmhub-lume，再启动 tsm-hub 容器；把 `.env` 的
  `LUME_SELF_ROUTE` / `LUME_STREAM_ROUTE` / `LUME_TOOLS_ROUTE` / `LUME_ADMIN_LOCAL`
  置 off；Prometheus 目标改回 `tsm-hub:9070/metrics`。

## 安全 / 合规审计（2026-11-29）

已修复：

- **key 生成**：原 `now()+计数器` 可预测，改为内核 CSPRNG
  （`/proc/sys/kernel/random/uuid` ×2 → sha256），读取失败即 fail-closed。
- **指标注入**：`metrics.q()` 转义 `\ " \n \r`；model/provider/route 增加白名单
  与长度上限，异常归为 `other`，防止客户端伪造样本行。
- **对话内容落库**：影子比对只存正文 `sha256` 与 token 数，不再落原文；
  `/api/edge/shadow` 增加审批闸门。
- **凭据外带**：`probe_providers` 的 `base_url` 必须命中静态路由源登记的 host，
  否则跳过（不发请求、不带 Bearer）；拒绝 IP 字面量与 userinfo。
- **fetch MCP SSRF**：逐跳手动跟随并校验重定向；拒绝 IP/数字型主机/IPv6 私有段；
  DNS 结果 pin 到 agent 防重绑定；流式读取按 max_bytes 截断；错误码不含 URL。
- **文件与权限**：`config.json` 临时文件写后清空；`.env`/audit.db/memory.db 等
  收紧到 0600；git 身份改由 gitignored `.env` 注入；文档示例 key 占位化。

已完成的三项加固：

1. **管理面来源限制**：不启用全站 `HTPASSWD_FILE`（会让所有 `/v1/*` LLM 调用方
   必须带 Basic Auth）。改为 `guard.mgmt_allowed(req)` 只允许回环地址 +
   `.env` 的 `LUME_MGMT_ALLOWED_IPS`（Docker 发布端口显示为网桥网关）。
   `/api/health`、`/api/meta`、`/api/edge/health` 例外，供监控探针使用；
   `/v1/*`、`/peer/*`、`/lume/metrics` 不受限。验证：跨容器 `/api/keys` 403、
   `/api/health` 200、跨容器 LLM 调用正常。写闸门当前为 `execute`（execute 类需 agent_operator，approve 类需 human_admin），
   管理面同时限制来源 IP；如需更严格的多级审批可切 `approve`。
2. **Grafana 口令**：已用 `grafana cli admin reset-admin-password` 重置为强随机口令，
   写入 gitignored `.env` 的 `GRAFANA_ADMIN_PASSWORD`；compose 去掉 `:-admin`
   弱默认。验证新口令 200、旧 `admin` 401。（口令不在仓库，也不在本文档中。）
3. **工作区挂载**：新增 `MCP_FS_ROOT`（默认等于 `WORKSPACE`），mcp-fs 的根目录
   可独立收窄；当前仍指向整个工作区，因为 agent 的读写工具依赖该范围。
   `agent-httpd` 的 `mcp_call` 对所有 `fs__*` 工具做最后一道路径闸门：
   `path`/`paths`/`source`/`destination` 中只要出现 `.env`、`.env.*`
   （示例/模板除外）、`.data`、`.npmrc`/`.netrc`/`.git-credentials`、
   `config.json`、`credentials*.json`/`secret*.json`、`*.pem`/`*.key`/
   `*.p12`/`*.pfx`/`*.token`、`id_rsa*`/`id_ed25519*` 等凭据文件名，就直接返回
   `access denied - MCP filesystem refuses credential or state files`，不把请求送到
   `server-filesystem`。因此模型仍可读写普通项目文件，但读不到这些凭据、
   Lume 会话/备份目录；目录列表仍可能显示这些名字。
   要彻底隔离，仍需把 `MCP_FS_ROOT` 收窄到具体任务目录。

## 热路径优化与回归（2026-12-05）

- **配置缓存**（`src/cfg_cache.lume`）：`config.json` 约 105 KB，原 `/v1` 每请求在
  `key_record` 与 `router.load_cfg` 各解析一次（实测 0.8 ms/次）。改为按内容 sha256
  指纹缓存，命中后只剩一次读盘 + 哈希（0.2 ms/次），配置改动仍在下一请求生效。
  写路径切到 `admin.config_fresh()` 重新解析，避免把缓存对象原地改写。
- **选路 bug**：`sort_by_effprio` 初值也是 999999，而「全熔断挑一个探测」把候选
  标记为 999999，严格小于比较永远选不出人 —— 空健康表（全新部署/重启后）下
  所有请求直接 502。初值改为 1000000，回归测试覆盖空表首请求。
- **观测/计费**：流式块不再逐块尝试解析半截 SSE（按 `usage`/`[DONE]` 标记门控），
  尾部窗口 64 KB → 16 KB；非流式整块 JSON 先直接解析，避免大响应被窗口截断后丢账。
- **回归**：新增 `scripts/test_hotpath.sh`（`make test-hotpath`，已并入 `make test-local`
  与 CI）：空健康表选路、config 外部改写即时失效、流式/非流式双账本、读端点不写盘
  且不回显 `_sig`/`_effprio`。脚本启动前会清掉 `TSM_ADMIN`/`TSM_CLIENT_KEY`/
  `TSM_LUME_AUTH`/`TSM_HUB_KEY_*` 等真实凭据，避免测试进程继承开发者环境。
- **首字节预算**：`lang/builtins_http.c` 的 `relay_target` 拆成
  `head_deadline`/`body_deadline`；`lume_http_relay_multi` 对第 i 个候选取
  `share = remaining/(ntargets-i)`，下限 2s；仅当后面还有候选时封顶 60s，
  单候选/最后候选直接拿剩余全部预算。生产 234 个首字节样本中最大 35.8s
  （2 个 >30s），30s 会误杀正常慢模型，故上限调到 60s。响应头前用
  `now+share`，响应头后仍用总 deadline。回归 `scripts/test_stream_head_budget.sh`：
  6s 总预算下 4s 慢主候选在 3s 让位、备候选 200；4s 慢 body 完整读到
  `[DONE]` 而非在 3s 截断。已并入 `make test-local`。
- **响应头后中途断流**：`relay_body` 区分上游失败与客户端断开；上游在
  `Content-Length` 未读满、chunked 短块、读超时/错误时，若响应是 SSE，会补
  一条 `data: {"error":{"type":"upstream_stream_error",...}}` 再关闭，并补记一次
  provider 失败，避免客户端只看到半截回答。已写出的内容不能回滚，因此**不重放请求**；非 SSE 响应仍
  只能直接断开。回归加入 `scripts/test_stream_head_budget.sh` 的 `/mid` 用例。
- **客户端断线续传**：`agent-httpd` 聊天输出层新增事件日志。初次请求由服务端生成
  128-bit `streamId`，以 `meta` 事件下发；每个 SSE 事件带 `id: N`，并先追加到
  `/tmp/lume-chat-<streamId>.sse`（0600、`O_EXCL|O_NOFOLLOW`、TTL 15min、
  单条日志上限 8MiB）再写客户端。
  客户端断线后带 `streamId` + `after` 重连，服务端只回放 `id > after` 的事件并
  继续 tail 到 `done`（tail 最长 180s，与客户端总预算对齐），不会重新请求模型。上游模型断流仍写入明确 `error` 帧，
  重连只回放错误，不会无损续写。前端 `agent.ts` 自动重连 5 次（300ms 指数退避），
  整体仍受 180s 上限约束；`done` 后客户端主动 cancel 连接。
- **显式停止**：用户点「停止」、切会话或页面卸载时，前端优先用
  `navigator.sendBeacon`、回退 `fetch keepalive` 发送
  `{"streamId":"<id>","cancel":true}`。网关只创建
  `/tmp/lume-chat-<streamId>.cancel`（0600），不调用模型；活动 SSE 线程每
  4 个事件和每次心跳检查该标记，命中后关闭并删除 `.sse`、置 `ok=0`，
  ReAct 循环随之停止；之后的 replay 返回 `stream canceled` + `done`。
  普通网络断线不发 cancel，因此仍可续传——这就是“断线”和“主动停止”的
  区分点。cancel 标记同 `.sse` 一样由 15min TTL 清理。
- **部署状态（2026-12-06 MCP 路径闸门 + 日志上限版）**：`tsmhub-lume:dev` =
  `d60b05f65495`，容器 `bab52fbdfe9d` healthy，`make smoke` 全 200；
  arm64 hash `688fd856172b7bed6262c47d3b54fe8e41d88954bed6db8a880d8efc064739c9`，
  amd64 hash `6d0b90d6fc825c25dc31352406011f18f57dc006e59752935090ab4e5bd50695`。
  本版新增 `fs__*` 路径闸门（`.env`/`.data` 及 `.npmrc`/`config.json`/私钥等
  凭据文件名直接拒绝，工具 API 也走同一道
  `mcp_call` 检查）、SSE 日志 8MiB 上限、TTL 15min；`/tmp` 改为
  64MiB tmpfs（`noexec,nosuid,nodev`），容器停止即不留 transcript。
  本地 19080 用临时
  `server-filesystem` 实测：`.env`/`.data`/`.npmrc`/`id_rsa`/`.pem`/`config.json` 读写均返回 access denied，
  普通源码可读，`.env.example` 可读；路径组件大小写不敏感（`.ENV`/`.DATA` 同样拒绝）。
  上一版 `aa9d50c99d9b` / `3cb55974e54f`、`99b4820a3449` / `19b30775788c`、`a3ad4cf9a47f` / `54eb64f36b9d`
  及 `b020f4c89080` / `9e0547d438fd` 保留为回滚点。
- **部署状态（2026-12-06 续传 + 显式停止版）**：`tsmhub-lume:dev` =
  `b020f4c89080`，容器 `9e0547d438fd` healthy，`make smoke` 全 200；
  arm64 二进制 `lume-0.15.3-arm64` hash
  `0d92626feab788df231dc854bb3f0ce8fa6c429ddde639fd0bc28e4a43401834`，
  amd64 hash `705982920798222a64e0f608525bf520559f0bf00534b0a41e02edf2a916668b`。
  上一版 `d39db29d1480` / `e15a9734ea29`、`844da5a25326` / `bb216a9c9f8d`、
  `b238f81531b7` / `16b44d16811c`、`2eb714dfcf24` / `474c334ceb5f`
  保留为回滚点。
- **部署状态（上一版，中途断流错误帧）**：2026-12-06 中途断流错误帧版本重建
  （`tsmhub-lume:dev` = `2eb714dfcf24`），容器 `474c334ceb5f` healthy，
  `make smoke` 全 200。上一版 `ad7e95b7b7b6` / `177a194a3580` 保留为回滚点。
- **部署状态（上一版）**：2026-12-05 首字节预算 + `LUME_STREAM_TIMEOUT` 版本重建
  （`tsmhub-lume:dev` = `ad7e95b7b7b6`），容器 `177a194a3580` healthy，
  `make smoke` 全 200；compose 已把 `LUME_STREAM_TIMEOUT` 默认 300 注入。
  该版还把流式/非流式观测写入包进 `try`：SQLite/审计失败只丢统计，
  不会让已成功的上游响应变成 500 或截断 SSE。上一版为
  `0646127031ed` / `61cf2cf47c57` / `71831eb8c9a0...`（均保留为回滚点）。以下为更早的构建链状态：
  已于 2026-12-05 重建生效（`tsmhub-lume:dev` = `b6096d0e3a20`，
  容器内 `lume 0.15.3`；arm64 基础镜像由 `scripts/build_lume_base.sh` 从仓库
  自带 `lume-0.15.3-arm64` 构建）。该次重建同时启用了校验响应正文
  `"ok":true` 的 healthcheck。生产流式冒烟 `agnes-2.5-flash` 返回 200 SSE，
  `/api/health` = 18 providers / 15 enabled / 14 observed，容器 healthy。
  上一版镜像保留为 `tsmhub-lume:pre-refactor`（`db7d678a5d09`），更早的
  回滚点为 `tsmhub-lume:pre-healthcheck`（`82c6dac41fb7`）和
  `tsmhub-lume:pre-hotpath`（`e3404dc76d3e`）。
- **构建来源**：`Dockerfile.clean` 不再按 `TARGETARCH` 覆盖二进制，也不再下载
  release tarball；Makefile 按宿主架构（`arm64`/`aarch64` 与其它）选择
  `lume-0.15.3-arm64` 或 `lume-0.15.3-amd64`，由
  `scripts/build_lume_base.sh` 打成 `lume-bin:0.15.3-{arm64,amd64}` 作为唯一
  COPY 源。CI 的 docker job 同样先构建 amd64 基础镜像，并断言镜像内
  `lume --version` 为 `0.15.3`。`vendor/lume/*.tar.gz` 仍保留给旧的
  `Dockerfile`（已不在 `make docker` / CI 路径），不再影响 x86 发布。

- **x86 容器 0.15.3 验证**：在 arm64 Docker Desktop 的 amd64 模拟环境
  （`tsmhub-lume:amd64-check`）曾出现 `/api/*`、`/health` 301 到根路径。把该
  镜像 rootfs 导出到真实 x86_64 Ubuntu 云主机，用 `chroot --userspec=10001`
  以镜像内 uid 运行同一二进制与 `/app`，`/health`、`/api/health`、`/api/meta`
  均返回 200，`/api/providers` 因无上游返回预期 502。结论：301 只出现在
  qemu 模拟层；真实 x86 上镜像内容与运行方式正常，x86 Docker 不再保留
  0.15.1 兜底。
