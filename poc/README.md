# PoC：Lume 能否承载 tsm-hub 的网关核心？

> 目标：评估「未来 tsm-hub 服务整体下线」的可行性——不是搬控制台（那已由
> tsmhub-lume 完成），而是**网关本体**（鉴权/路由/计费/能力执行）能不能迁到 Lume。

`poc/gateway.lume` 是一个最小网关切片，在 Lume 里实现了 tsm-hub 网关的**骨架职责**，
端到端验证（上游用 tsm-hub 自身当 OpenAI 兼容端点，鉴权/计费/审计在 **Lume 这层**做，
不依赖上游做这些）。

## 怎么跑

```bash
cd work/golang/tsmhub-lume
# 上游默认 http://127.0.0.1:19070/v1（本机 tsm-hub 宿主端口），可用 POC_UPSTREAM 换
POC_UPSTREAM="http://127.0.0.1:19070/v1" \
POC_UPSTREAM_KEY="<tsm-hub 客户端 sk-tr-…key>" \
LUME_PORT=18199 ./vendor/lume/bin/lume poc/gateway.lume
```

```bash
# 发一个管理 key（明文只此一次，库只存 sha256）
curl -s -X POST http://127.0.0.1:18199/api/admin/keys \
  -H 'Content-Type: application/json' -d '{"name":"demo"}'
# 用它调网关：非流式（返回 usage，计费落库）
curl -s http://127.0.0.1:18199/v1/chat/completions \
  -H "Authorization: Bearer <sk-poc-…>" -H 'Content-Type: application/json' \
  -d '{"model":"smart","messages":[{"role":"user","content":"hi"}]}'
# 流式（SSE 逐块，真流式）
curl -N http://127.0.0.1:18199/v1/chat/completions \
  -H "Authorization: Bearer <sk-poc-…>" -H 'Content-Type: application/json' \
  -d '{"model":"smart","stream":true,"messages":[{"role":"user","content":"hi"}]}'
# 用量 / 审计
curl -s http://127.0.0.1:18199/api/admin/usage
curl -s http://127.0.0.1:18199/api/admin/audit
```

## 路由 + 协议适配 PoC（`poc/route-poc.lume` + `poc/mock_providers.py`）

> 目的：验证 Lume 能否承载 tsm-hub 的**价值核心**——路由表（别名→候选，优先级
> failover）+ 协议适配（OpenAI↔Anthropic）。这是「完整取代」的最后一块。
> 用可控 mock 上游（两个 OpenAI 格式 + 一个 Anthropic 格式，可独立开关失败），
> 确定性、免费、无外部依赖。跑法见 `poc/route-poc.lume` 头注释。

**验证结果（2026-11-28，全过）**：

| 用例 | 结果 |
| --- | --- |
| 路由：两候选都健康 → 走 priority 1 | 200，`openai-a` ✓ |
| **Failover**：openai-a 失败 → 自动切 openai-b | 200，`openai-b` ✓ |
| 全部候选失败 → 502 带失败明细 | `[{openai-a,500},{openai-b,500}]` ✓ |
| 恢复后 → 200 | ✓ |
| **协议适配**：OpenAI 请求 → Anthropic 上游 → 响应转回 OpenAI | `object:chat.completion`、content 提取、usage 映射 ✓ |
| Anthropic 失败 → 502 | ✓ |
| 未知模型 → 400 带 known 列表 | ✓ |

结论：**路由 + failover + OpenAI↔Anthropic 适配（非流式 + 流式）都能做**。
流式适配（Anthropic SSE→OpenAI SSE 逐帧改写）已由 `on_chunk` 流拦截验证，见下节。

## 流拦截 PoC（`poc/on-chunk-test.lume` + `poc/mock_sse.py`）

> 目的：验证**新加的 `proxy_stream` 信封 `on_chunk` 字段**（Lume 框架改动，
> 见 `poc/stream-intercept-assessment.md`）——每个上游块回调一次 DSL 函数，可
> **改写**（流式协议适配）或**累加/解析**（流式计费）。这是「完整取代」的
> 最后一块。用 `poc/mock_sse.py`（~62KB SSE，400 content 事件 + usage + [DONE]）
> 测试，确定性、无外部依赖。跑法见 `poc/on-chunk-test.lume` 头注释。

**验证结果（2026-11-28，lume 0.15.0，workers=2，全过）**：

| 用例 | 结果 |
| --- | --- |
| **流式计费**：透传原流 + 逐块累加 + 末尾解析 `usage` 落盘 | ✓ `{chunks:4, bytes:62528, usage:{total_tokens:1540}}`（4 块回调，完整流） |
| **流式改写**：每块 `hello`→`HELLO-ONCHUNK` | ✓ 400 处替换、0 残留（逐块协议适配可行） |
| 状态重置 + 多 worker | ✓ 每请求重置、workers=2 下正确 |
| 无 `on_chunk` 透传回归 | ✓ 62528 字节 + `[DONE]` + `usage` 完整（字节级不变） |

**端到端接入两个 PoC 重跑（均通过）**：

| PoC | 接入点 | 结果 |
| --- | --- | --- |
| `gateway.lume` | 流式 `usage` **计费**：`stream:true` 透传 + 逐块累积 + `[DONE]` 时解析落库 | ✓ 非流式 1540 + 流式 1540 都计费（`tt=3080, n=2`），SSE 完整透传 |
| `route-poc.lume` | **Anthropic SSE→OpenAI SSE** 逐帧改写 | ✓ `content_block_delta` 内容增量转 `choices[].delta.content`；`message_delta` 的 `output_tokens`→`usage`（`input=10→prompt=10, output=5→completion=5, total=15`）；`message_stop`→`[DONE]`；`content_block_start/stop` 丢弃；非流式 failover 回归正常 |

关键语义：**Lume 闭包不捕获外层 `let` 绑定**，跨块累积要用**顶层 map + `put`
原地突变**（闭包捕获的是引用）。`poc/on-chunk-test.lume` 是参考写法。

```lume
return { proxy_stream: {
  url, method, headers, body, timeout, allow_private,
  on_chunk: func(chunk) {      // 每个上游块回调一次
    return chunk;              // 原样写回；返回改写串则写改写串
  },
}};
```

## Bedrock + SigV4 PoC（`poc/bedrock-poc.lume` + `poc/mock_bedrock.py`）

> 目的：验证 tsm-hub 的**非 OpenAI 协议**里最难的一类——AWS Bedrock，它需要
> **SigV4 签名**（HMAC-SHA256 派生密钥链 + canonical request）+ **Converse API 形状**
> （与 OpenAI 完全不同）。SigV4 需新增 `hex_decode` 内建（见
> `poc/stream-intercept-assessment.md`）。mock 上游**重算并校验 SigV4**，签名对才返回。
> 跑法见 `poc/bedrock-poc.lume` 头注释。

**验证结果（2026-11-28，全过）**：

| 用例 | 结果 |
| --- | --- |
| **SigV4 签名正确性**（`poc/sigv4-test.lume` vs `poc/sigv4_test.py`） | ✓ 签名**逐字节一致**（`fc8aa2bb…`） |
| `hex_decode`：原始字节 / 含 NUL / odd 长度报错 / 非法报错 | ✓（`"68656c6c6f"→"hello"`、`len=4`、error） |
| **协议适配**：OpenAI 请求 → Bedrock Converse → 响应转回 OpenAI | ✓ `object:chat.completion`、`content:"hello from bedrock…"`、`usage:{prompt:10,completion:5,total:15}`（映射自 `inputTokens/outputTokens/totalTokens`）、`finish:"end_turn"`（映射自 `stopReason`） |
| **验签失败**：secret 不符 → mock 拒签 → 网关 502 带 mismatch | ✓ |

结论：**SigV4 + OpenAI↔Bedrock Converse 非流式适配，Lume 都能做**。这意味着 tsm-hub
的 AWS 协议族（Bedrock/SageMaker，都走 SigV4）有可行路径。
（⚠️ Converse **流式**（`converseStream`）事件流改写与 Anthropic SSE 同类，`on_chunk`
已具备逐帧改写能力，未单独 PoC。）

## Gemini PoC（`poc/gemini-poc.lume` + `poc/mock_gemini.py`）

> 目的：验证 Google 这一族——Gemini `generateContent`/`streamGenerateContent`，
> 认证用 `x-goog-api-key`（非 SigV4），请求/响应形状与 OpenAI 完全不同
> （`contents[].parts[].text` / `candidates[].content.parts` / `usageMetadata`）。
> 流式用 `on_chunk` 做 Gemini SSE→OpenAI SSE 逐帧改写（证明 on_chunk 不限于 Anthropic）。
> mock 校验 `x-goog-api-key`，无/错 → 403。跑法见 `poc/gemini-poc.lume` 头注释。

**验证结果（2026-11-28，全过）**：

| 用例 | 结果 |
| --- | --- |
| **非流式适配**：OpenAI → Gemini `generateContent` → OpenAI | ✓ `object:chat.completion`、`content:"hello from gemini…"`、`usage:{prompt:10,completion:5,total:15}`（映射自 `usageMetadata`）、`finish:"stop"`（映射自 `STOP`） |
| **流式适配**：Gemini `streamGenerateContent` SSE → OpenAI SSE | ✓ `on_chunk` 逐帧改写：内容增量（`hello from gemini `、`(streaming)`）→ `choices[].delta.content`；末尾 `usageMetadata` → `usage` + `finish:"stop"` + `[DONE]` |
| **认证**：`x-goog-api-key` 正确 → 200；错误 → mock 403 → 网关 502 | ✓ |

结论：**Gemini（非流式 + 流式）Lume 都能做**。`on_chunk` 流拦截对 Google 的
SSE 帧格式同样有效（不止 Anthropic）。

## Azure OpenAI PoC（`poc/azure-poc.lume` + `poc/mock_azure.py`）

> 目的：验证 Microsoft 这一族——Azure OpenAI。它是**最接近 OpenAI 的协议**
> （响应/流形状一致），但有三个真实差异必须适配：**认证用 `api-key` 头**（非 Bearer）、
> **模型走 URL path 的 deployment**（`/openai/deployments/{dep}/chat/completions`，body 无 model）、
> **必带 `api-version` query**。流式形状与 OpenAI 一致 → `on_chunk` 轻量改 `model` 后透传
> （证明 on_chunk 也可做精细字段改写，不只是整块替换）。mock 校验 api-key / api-version /
> deployment。跑法见 `poc/azure-poc.lume` 头注释。

**验证结果（2026-11-28，全过）**：

| 用例 | 结果 |
| --- | --- |
| **非流式适配**：OpenAI → Azure → OpenAI | ✓ `object:chat.completion`、`content:"hello from azure (deployment gpt4o-deploy, …)"`（证明 model→deployment 映射 + path 生效）、响应 `model` 改回客户端 `gpt-4o`、`usage:{10,5,15}`、`finish:"stop"` |
| **流式适配**：Azure SSE → OpenAI SSE | ✓ `on_chunk` 逐帧把 `model` 从 deployment 改回 `gpt-4o`，内容增量两段 + 末尾 `usage` + `[DONE]` 完整 |
| **认证**：`api-key` 错误 → mock 403 → 网关 502 | ✓ |
| **`api-version` 不符** → mock 400 → 网关 502 | ✓ |

结论：**Azure OpenAI（非流式 + 流式）Lume 都能做**。Azure 适配量最小（形状与 OpenAI
一致），主要工作是 `api-key` 头 + deployment 映射 + `api-version`。

## Cohere Chat v2 PoC（`poc/cohere-poc.lume` + `poc/mock_cohere.py`）

> 目的：验证「**认证与 OpenAI 相同（Bearer）、但形状完全不同**」的协议——Cohere。
> 请求：OpenAI `messages[]` → Cohere `message`（最后一条 user）+ `chat_history`（历史，
> role 映射 user→USER / assistant→CHATBOT）+ `preamble`（system）；响应：`text` /
> `meta.tokens.{input_tokens,output_tokens}` / `finish_reason:COMPLETE` → OpenAI 形状。
> 流式是**事件型 SSE**（stream-start / text-generation / stream-end，无 `[DONE]`）→
> OpenAI delta SSE + `[DONE]`，验证 `on_chunk` 能按事件 type 分发改写（不只是内容增量帧）。
> mock 校验 Bearer + Cohere message 形状。跑法见 `poc/cohere-poc.lume` 头注释。

**验证结果（2026-11-28，全过）**：

| 用例 | 结果 |
| --- | --- |
| **非流式适配**：OpenAI（含 system + 多轮 history）→ Cohere → OpenAI | ✓ `content:"hello from cohere (model command-r-plus, you said: hi)"`（证明最后一条 user → `message`、历史/系统正确映射）、`usage:{prompt:10,completion:5,total:15}`（映射自 `meta.tokens`）、`finish:"stop"`（映射自 `COMPLETE`） |
| **流式适配**：Cohere 事件型 SSE → OpenAI SSE | ✓ `stream-start` 忽略；两段 `text-generation` → `delta.content`；`stream-end` → `usage` + `finish:"stop"` + 网关补 `[DONE]` |
| **认证**：Bearer 错误 → mock 403 → 网关 502 | ✓ |

结论：**Cohere（非流式 + 流式）Lume 都能做**。`on_chunk` 的事件分发能力对 Cohere
的 `text-generation`/`stream-end` 同样有效，`[DONE]` 可由网关补齐。

## SageMaker Runtime PoC（`poc/sagemaker-poc.lume` + `poc/mock_sagemaker.py`）

> 目的：验证最后一个协议族——AWS SageMaker，它的根本区别是**没有统一 API 形状**
> （模型特定 payload）。策略：**配置化 adapter**——`ADAPTERS` 里每种模型配
> `{endpoint, request_shape, response_path}`，网关按 `request_shape` 构造请求、按
> `response_path`（点分路径，支持数组下标）从模型响应取文本。新增模型 = 加配置 +
> 一个构造分支，核心代码不动。认证复用 SigV4（service=sagemaker，机制见 Bedrock PoC）。
> 用两个形状截然不同的模型验证同一套框架。mock 验 SigV4 + 按 endpoint 返回模型形状。

**验证结果（2026-11-28，全过）**：

| 用例 | 结果 |
| --- | --- |
| **hf-tgi**：请求 `{inputs, parameters:{max_new_tokens}}`，响应 `[{generated_text}]` | ✓ `content:"hello from sagemaker TGI (input: hello-tgi)"`（`response_path:"0.generated_text"` 生效） |
| **js-llama**：请求 `{prompt, max_tokens, temperature}`，响应 `{outputs:[{text}]}` | ✓ `content:"hello from sagemaker JumpStart (prompt: hello-llama)"`（`response_path:"outputs.0.text"` 生效）——同一套框架驱动第二种形状 |
| **未知 model**（无 adapter）→ 400 | ✓ |
| **SigV4 错误**：secret 不符 → mock 拒签 → 网关 502 | ✓ |

结论：**SageMaker 的模型特定适配，Lume 能用配置化框架承载**。诚实缺口：
SageMaker 模型响应**无统一 usage 字段** → OpenAI `usage` 报 0；**流式是模型特定的**
（非统一 SSE）→ 本 PoC 只覆盖非流式，流式需按模型单独适配。

## 验证结果（2026-11-28，lume 0.14.2）

### ✅ 能做（已在 Lume 端到端验证）

| 能力 | 验证 | 用到的 Lume 内建 |
| --- | --- | --- |
| Key 鉴权 | 无 key / 坏 key → 401；正确 key → 200 | `sha256` + `const_time_eq`（常量时间，防时序侧信道） |
| Key 生命周期 | 发 key 只存 hash、明文只回一次 | `sql_write` + `?` 绑定 |
| OpenAI 兼容转发 | `/v1/chat/completions`、`/v1/models` 透传真上游 | `http_post` / `http_get` |
| **真流式** | `stream:true` → SSE `data:` 逐块 + `[DONE]` | `proxy_stream` 信封 |
| 用量计费 | 解析 `usage` → 算 `cost_usd` → SQLite 持久化 | `json` / `stringify` / `sql_write` |
| 审计 | 鉴权失败/发 key/代理成功全落库 | `sql_write` |
| **限流（RPM）** | `rpm=1` 连打 → **200/429/429**（workers=2 下仍正确） | **SQLite 共享态**（关键：workers>1 是多进程，内存不互通） |
| 持久化 | SQLite 建表/写入/聚合查询 | `sql_query` / `sql_write` |

关键结论：**Lume 能承载网关的骨架**——鉴权、转发、流式、计费、审计、限流、持久化都能做。

### ⚠️ 缺口 / 注意（诚实评估）

1. ~~**流式响应的用量计费**~~：**已解决**（`on_chunk` 流拦截，见上节）——DSL 能
   逐块看到/改写上游 SSE，流式计费（累加→末尾解析 `usage`）与流式协议适配
   （Anthropic SSE→OpenAI SSE 逐帧改写）都可行，`poc/on-chunk-test.lume` 已验证。
   - 注意：这是 **Lume 框架改动**（`lume/lang/` 两个 host_owned 文件），
     需随宿主树发布；lume-core 无需改。

2. **多 worker 共享状态**：`workers>1` = 多个独立进程，进程内存不互通。任何跨请求状态
   （限流/配额/会话）**必须放 SQLite/文件**，不能放内存（PoC 已用 SQLite 验证正确）。
   - 高并发下 SQLite 写需再加 `lock_file` 串行化（PoC 单实例未压测）。

3. **SQLite 不自动建库**：Lume sqlite 只打开已存在文件。先 `write_file(path,"")` 引导
   0 字节空库再建表（PoC 已处理）。

4. **路由表 / 多 provider 故障转移 / 13+ 协议适配**：failover + OpenAI↔Anthropic + AWS
   Bedrock（含 SigV4）+ Gemini + Azure OpenAI + Cohere + SageMaker（配置化适配）
   已验；主流协议族已覆盖，tsm-hub 的长尾协议仍未逐一验证，需按实际情况补 PoC。

5. **上游 key 静态加密（AES-256-GCM）**：tsm-hub 的 `TSM_HUB_MASTER_KEY` 特性。
   Lume **无 AES/GCM 内建**（只有 sha256/hmac/ed25519/base64/bcrypt）。
   - 可退路：用 `env:` 引用上游 key（tsm-hub 自身也支持，替代静态加密）。

### 🎯 总体结论

- **网关骨架**（鉴权/转发/流式/计费/审计/限流/持久化）：**Lume 可承载** ✅
- **路由 + failover + OpenAI↔Anthropic 适配**：**Lume 可承载** ✅（见上两节）
- **流式计费 + 流式协议适配**（`on_chunk` 流拦截）：**Lume 可承载** ✅（框架已加）
- **完整取代 tsm-hub**：**接近可行** ⚠️——剩余障碍主要是
  1. **协议覆盖广度**：Anthropic + AWS Bedrock（SigV4）+ Gemini + Azure OpenAI +
     Cohere + SageMaker 已验证，主流协议族已覆盖；长尾协议未逐一验（按实际补 PoC）；
  2. **AES-256-GCM 静态加密**：Lume 无 AES 内建（可 `env:` 替代）；
  3. **SageMaker 类模型特定 shape**：无统一 usage/流式协议，需按模型单独适配
     （本 PoC 用配置化框架覆盖非流式）。
- **务实路径**：tsm-hub 短期继续当「上游路由器/协议适配器」（它的真价值），
  Lume 在其上做鉴权/计费/审计（≈现状 tsmhub-lume + 扩展）。真要下线 tsm-hub，
  长尾协议按模型补适配器，再决定 AES 用 `env:` 还是加内建。
