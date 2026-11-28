# 流拦截（stream interception）框架改动评估

> 目的：解决「流式计费」和「流式协议适配」这两个让 tsm-hub 无法下线的缺口。
> 两者根因相同：`proxy_stream` 是**不透明透传**，DSL 拿不到/改不了上游 SSE 帧。
> 本评估：给 Lume 加一个逐块回调，让 DSL 能**看到并改写**每个上游块。

## ✅ 已实现并验证（2026-11-28，lume 0.15.0）

`proxy_stream` 信封新增可选字段 **`on_chunk`**（DSL 函数，每个上游块回调一次），
改动落在**宿主树** `lume/lang/` 的两个 `host_owned` 文件（见下）——**on_chunk 是
HTTP 层宿主专属，lume-core 无需为此改**。

| 文件 | 改动 |
| --- | --- |
| `lume/lang/builtins_http.c` | `stream_write_chunk()` 助手（调 `call_function` 回调 DSL、改写或透传）+ `relay_body()` 三个写点接入 + `lume_http_relay()` 加 `hook_vm/hook_fn` 参数 |
| `lume/lang/bridge.c` | `ProxyStreamPayload` 加 `vm`/`on_chunk`；`proxy_stream_flush()` 压栈根住函数（flush 时栈已被 `vm_after_request` 清空，任何分配都可能 GC 回收未根函数）；`try_proxy_stream()` 读 `on_chunk` 键；extern 声明同步 |

### 另一个内建：`hex_decode`（2026-11-28，SigV4 支撑，**lume-core 需改**）

SigV4 派生密钥链需要「上一轮 HMAC 的**原始字节**」作下一轮 key，而 `hmac_sha256`
只返回 hex——缺一个 hex→原始字节解码。新增 `hex_decode(s)` 内建（复用 ed25519 的
`ed25519_unhex`，长度精确校验、含 NUL 的原始字节串可作 HMAC key）：

| 文件 | 改动 |
| --- | --- |
| `lume-core/src/builtins_crypt.c` + `lume/lang/builtins_crypt.c` | `native_hex_decode` + `b_hex_decode`（两棵树都加，源在 lume-core） |
| `lume-core/src/builtins.h` + `lume/lang/builtins.h` | 声明 |
| `lume-core/src/interp.c` + `lume/lang/interp.c` | 注册 `{"hex_decode", b_hex_decode}` |
| `lume-core/src/typecheck.c` + `lume/lang/typecheck.c` | 内建名表 + 参数表（`{"hex_decode",1,1}`） |

**这是本次唯一需要动 lume-core 的改动**——它确实是语言级内建（crypto），
与 on_chunk（HTTP 层宿主专属）不同。已与 Python 参考对拍：SigV4 签名**逐字节一致**。

**验证（`poc/on-chunk-test.lume` + `poc/mock_sse.py`，workers=2，62KB SSE）：**

| 用例 | 结果 |
| --- | --- |
| 流式计费：透传 + 逐块累加 + 末尾解析 `usage` 落盘 | ✓ `{chunks:4, bytes:62528, usage:{total_tokens:1540}}`（4 块回调，完整流） |
| 流式改写：每块 `hello`→`HELLO-ONCHUNK` | ✓ 400 处替换、0 残留（逐块协议适配可行） |
| 状态重置 + 多 worker | ✓ 每请求重置、workers=2 下正确 |
| 无 `on_chunk` 透传回归 | ✓ 62528 字节 + `[DONE]` + `usage` 完整（字节级不变） |

**关键语义**：Lume 闭包**不捕获外层 `let` 绑定**（`let n=0; func(){n=n+1}` 不改外层），
跨块累积要用**顶层 map + `put` 原地突变**（闭包捕获的是引用）。`poc/on-chunk-test.lume`
已按此模式实现，是流式计费/适配的参考写法。

**DSL 用法：**

```lume
return { proxy_stream: {
  url: "...", method: "POST", headers: {...}, body: "...",
  timeout: 300, allow_private: true,
  on_chunk: func(chunk) {          // 每个上游块回调一次
    // 可累加 SSE 帧 → 末尾解析 usage → sql_write 计费（流式计费）
    // 或改写 Anthropic SSE 帧 → OpenAI SSE 帧（流式协议适配）
    return chunk;                  // 原样写回；返回改写串则写改写串
  },
}};
```

---

## 现状（lume 0.14.2，源码定位）

| 组件 | 位置 | 作用 |
| --- | --- | --- |
| `proxy_stream` 信封 | `lang/bridge.c:553` `try_proxy_stream()` | 解析 `{proxy_stream:{...}}` → 填 `ProxyStreamPayload` → 设 `res->stream_fn` |
| 流式转发 | `lang/builtins_http.c:928` `lume_http_relay()` | 连上游、读响应头、`relay_body()` 逐块 `write()` 到 client fd |
| 逐块循环 | `lang/builtins_http.c` `relay_body()` | `conn_read_*` 读块 → `write(out_fd, buf, got)`（**钩子点在这里**） |
| `stream_fn` 调用 | `agent-httpd/src/http/http_route.c:507` | `process_request()` 内就地调用，与 DSL 路由同栈 |
| VM 可达性 | `lang/bridge.c:36` `static VM *g_vm` | **进程级全局**，`bridge_init()` 设置 |
| 并发模型 | `agent-httpd/src/core/worker.c` | **prefork worker 池**：每 worker 独立进程、**一次只处理一个连接**（串行，无线程） |
| C→DSL 调用 | `lang/builtins_hof.c:18` `call_dsl_fn()` | 已有成熟机制（`static`，需导出） |

## 可行性结论：**可行，成本中等且有界** ✅

三个关键事实让「逐块回调 DSL」安全可行：

1. **单连接串行**：prefork worker 每进程一次只处理一个连接（无线程）→ 在
   `relay_body` 里回调 `g_vm` **无并发重入风险**（worker 单线程）。
2. **VM 进程全局可达**：`g_vm` 在 bridge.c 设置，builtins_http.c 可经 getter 拿到。
3. **C→DSL 调用已成熟**：`call_dsl_fn(vm, fn, &args, argc)` 已在用（map/filter）。

## 设计（最小改动）

信封新增可选键 `on_chunk`（一个 DSL 函数）：

```lume
// DSL 侧：每个上游块回调一次，返回改写后的块（null/空串 = 原样透传）
return { proxy_stream: {
  url: "...", method: "POST", headers: {...}, body: "...",
  timeout: 300, allow_private: true,
  on_chunk: func(chunk) {           // 新增
    // 这里可：累加 SSE 帧 → 末尾解析 usage → sql_write 计费
    //         或：改写 Anthropic SSE 帧 → OpenAI SSE 帧（协议适配）
    return chunk;                    // 原样写回；返回改写串则写改写串
  },
}};
```

C 侧改动（3 处）：

1. **`lang/bridge.c`** `ProxyStreamPayload` 加 `Value on_chunk` + `VM *vm`；
   `try_proxy_stream()` 读 `on_chunk` 键，把函数 Value **GC 根住**（vm_push）直到
   stream_fn 完成；`proxy_stream_flush` 把回调传给 relay。
   （~40-60 行）
2. **`lang/builtins_http.c`** `lume_http_relay()` / `relay_body()` 加回调参数；
   `relay_body` 在 `conn_read_*` 拿到块后、`write()` 前调用回调：
   传入块串 → 返回改写串 → 写改写串；`vm->error` 置位则中止流。
   （~50-70 行）
3. **`lang/builtins_hof.c`** 把 `call_dsl_fn` 从 `static` 改为导出（或新增
   `lume_dsl_call()` 薄封装）。（~5 行）

**预估**：净 ~100-150 行 C 改动 + 一个示例 + 测试。风险集中在 **GC 根**与
**流中止/错误处理**，都在单连接串行上下文里，可控。

## 风险与注意

| 风险 | 说明 | 缓解 |
| --- | --- | --- |
| GC 根 | `on_chunk` 函数 Value 须在 relay 期间存活 | `vm_push` 根住，stream_fn 完成后 `vm_pop` |
| 流中止 | 回调出错（vm->error）不能把半截流写给客户端 | `relay_body` 检查 `vm->error` 即停，返回已发字节 |
| 性能 | 每块一次 VM 调用有开销 | SSE 块小（~百字节），开销可忽略；可加「块缓冲」批量 |
| 阻塞 | 回调慢会拖慢流（tsm-hub 解析 SSE 同理） | 由用户回调复杂度决定，属预期行为 |
| 多实例 | workers>1 是进程，各回调独立 | 计费用 SQLite 共享态（PoC 已验证） |

## 备选（更简单但受限）

`{ sse: [...] }` 预生成事件：DSL 先构造事件数组（**可解析/改写**），再交给框架
伪流式发出。**但非真流式**（全缓冲）：
- ✅ 解决**流式计费**（usage 在末尾，可先缓冲全流再解析计费——计费不需要实时）
- ❌ **流式协议适配**会失去实时性（等上游结束才发），长生成体验差

所以：**若只为了计费，`sse` 缓冲就够；若要真流式协议适配，必须加 `on_chunk`。**

## 建议

1. ✅ **`on_chunk` 已实现并验证**（见文档顶部）。同时解决「流式计费」和
   「流式协议适配」两个缺口。
2. ✅ **两个 PoC 已端到端接上 `on_chunk` 并重跑通过**（2026-11-28）：
   - `poc/gateway.lume`：流式 `usage` 计费——`stream:true` 请求透传 SSE 的同时
     逐块累积，`[DONE]` 时解析 `usage` 落库（非流式 + 流式两笔都计费，聚合正确）。
   - `poc/route-poc.lume`：Anthropic SSE→OpenAI SSE 逐帧改写——`content_block_delta`
     内容增量转 `choices[].delta.content`，`message_delta` 的 `output_tokens` 转
     OpenAI `usage`（`input=10→prompt=10, output=5→completion=5, total=15`），
     `message_stop`→`[DONE]`，`content_block_start/stop` 丢弃。非流式 failover 回归正常。
3. 若只急着补「流式计费」，可退而用 `{ sse: [...] }` 缓冲方案（不动框架），
   但会失去流式适配的实时性。
