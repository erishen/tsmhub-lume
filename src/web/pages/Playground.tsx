// src/web/pages/Playground.tsx — Playground 测试页（无状态多轮 chat/completions）
//
// 与 Agent 页的区别：这里走 /api/chat，服务端注入 sk-tr- key 后直接复用进程内
// 自路由（真实计费/额度/故障转移），没有 Agent 的工具调用与会话记忆；因此页面
// 自己维护多轮 messages，并展示每轮耗时、usage 与原始 JSON，便于排查路由。
import { useEffect, useMemo, useRef, useState } from 'react'
import API, { ChatReply, Meta } from '../api'
import { useLoad } from '../hooks'
import { Badge, ErrorBox, Panel } from '../components'
import { MarkdownText } from '../markdown'
import { arr, fmtNum, g } from '../utils'

type Msg = { role: 'user' | 'assistant'; content: string }

type TurnStat = {
  ms: number
  model: string
  finish: string
  prompt: number
  completion: number
}

const PRESETS = [
  '你好，请用三句话介绍你自己。',
  '用 Python 写一个快速排序，并解释复杂度。',
  '把“今天天气很好，适合出门散步”翻译成英文。',
  '给一个 6 人小团队设计周会流程，控制在 30 分钟内。',
]

export function PlaygroundPage({ meta }: { meta: Meta | null }) {
  const { data: modelsData } = useLoad<any>(() => API.listModels())
  const { data: routesData } = useLoad<any>(() => API.listRoutes())
  const clientKey = !!meta?.playground?.client_key

  const [model, setModel] = useState('')
  const [system, setSystem] = useState('')
  const [temperature, setTemperature] = useState('')
  const [maxTokens, setMaxTokens] = useState('')
  const [messages, setMessages] = useState<Msg[]>([])
  const [input, setInput] = useState('')
  const [busy, setBusy] = useState(false)
  const [elapsed, setElapsed] = useState(0)
  const [err, setErr] = useState('')
  const [raw, setRaw] = useState('')
  const [turn, setTurn] = useState<TurnStat | null>(null)
  const [totals, setTotals] = useState({ prompt: 0, completion: 0, requests: 0 })
  const [copied, setCopied] = useState<number | null>(null)
  const bottomRef = useRef<HTMLDivElement | null>(null)

  // 模型候选：路由名（真正可调用的对外模型）+ 目录里的 provider model id。
  // 留空 = auto，由服务端路由表选；旧页面硬编码的 smart/cheap 并不在路由表里。
  const modelOptions = useMemo(() => {
    const routes: string[] = arr(routesData, 'routes')
      .map((r: any) => String(g(r, 'model', '')))
      .filter(Boolean)
    const ids: string[] = arr(modelsData, 'models')
      .map((m: any) => String(typeof m === 'string' ? m : g(m, 'id', '')))
      .filter(Boolean)
    return Array.from(new Set<string>([...routes, ...ids])).sort()
  }, [routesData, modelsData])

  useEffect(() => {
    if (busy) bottomRef.current?.scrollIntoView?.({ block: 'end' })
  }, [messages, busy])

  useEffect(() => {
    if (!busy) {
      setElapsed(0)
      return
    }
    const t = window.setInterval(() => setElapsed((e) => e + 100), 100)
    return () => window.clearInterval(t)
  }, [busy])

  const send = async () => {
    const text = input.trim()
    if (!text || busy || !clientKey) return
    setBusy(true)
    setErr('')
    setRaw('')
    setInput('')
    const started = performance.now()
    const userMsg: Msg = { role: 'user', content: text }
    const history = [...messages, userMsg]
    setMessages(history)
    // system 只进请求，不进对话气泡；每轮都带上，保证多轮行为一致。
    const payload: Array<{ role: string; content: string }> = system.trim()
      ? [{ role: 'system', content: system.trim() }, ...history]
      : history
    const opts: { temperature?: number; max_tokens?: number } = {}
    if (temperature.trim() !== '' && !Number.isNaN(Number(temperature))) opts.temperature = Number(temperature)
    if (maxTokens.trim() !== '' && !Number.isNaN(Number(maxTokens))) opts.max_tokens = Number(maxTokens)
    try {
      const r: ChatReply = await API.chat(model.trim(), payload, opts)
      if (r.error && !r.choices) throw new Error(r.error)
      const content = r.choices?.[0]?.message?.content || '(空响应)'
      setMessages([...history, { role: 'assistant', content }])
      const u = r.usage || {}
      const prompt = Number(u.prompt_tokens || 0)
      const completion = Number(u.completion_tokens || 0)
      setTurn({
        ms: Math.round(performance.now() - started),
        model: String(r.model || model.trim() || 'auto'),
        finish: String(r.choices?.[0]?.finish_reason || ''),
        prompt,
        completion,
      })
      setTotals((t) => ({ prompt: t.prompt + prompt, completion: t.completion + completion, requests: t.requests + 1 }))
      setRaw(JSON.stringify(r, null, 2))
    } catch (e: any) {
      // 失败的一轮不能留在历史里：否则下一次请求会带上一句没有回答的 user，
      // 多轮上下文被污染。回滚气泡并把原文放回输入框，方便重试。
      setMessages(messages)
      setInput(text)
      setErr(String(e?.message || e))
    } finally {
      setBusy(false)
    }
  }

  const copy = async (text: string, i: number) => {
    try {
      if (navigator.clipboard?.writeText) {
        await navigator.clipboard.writeText(text)
      } else {
        const ta = document.createElement('textarea')
        ta.value = text
        document.body.appendChild(ta)
        ta.select()
        document.execCommand('copy')
        document.body.removeChild(ta)
      }
      setCopied(i)
      window.setTimeout(() => setCopied((c) => (c === i ? null : c)), 1500)
    } catch {
      /* 复制失败不打断对话 */
    }
  }

  const reset = () => {
    if (busy) return
    setMessages([])
    setTurn(null)
    setErr('')
    setRaw('')
    setTotals({ prompt: 0, completion: 0, requests: 0 })
    setCopied(null)
  }

  const errHint = err.includes('all providers failed')
    ? '模型名不在路由表或该路由全部熔断：改用留空（auto）或 /api/routes 里存在的路由名。'
    : ''

  return (
    <Panel
      title="Playground"
      extra={
        <Badge
          value={clientKey ? 'ok' : 'err'}
          label={clientKey ? 'sk-tr- 已注入' : '未配置 key'}
        />
      }
    >
      {!clientKey && (
        <div className="notice warn">
          服务端未配置 <code>TSM_CLIENT_KEY</code>（sk-tr-… 客户端 Key），Playground 不可用。
          设置后在容器里可用 <code>TSM_CLIENT_KEY=…</code>（本地 <code>TSM_CLIENT_KEY=… make dev</code>）。
        </div>
      )}
      {err && <ErrorBox error={err} />}
      {errHint && <div className="notice warn">{errHint}</div>}

      <div className="form">
        <label>模型（留空 = auto）
          <input
            list="model-list"
            value={model}
            onChange={(e) => setModel(e.target.value)}
            placeholder="auto / chat / fast / provider-model-id"
          />
          <datalist id="model-list">
            {modelOptions.map((m) => <option key={m} value={m} />)}
          </datalist>
        </label>
        <label>temperature
          <input
            type="number" step="0.1" min="0" max="2"
            value={temperature}
            onChange={(e) => setTemperature(e.target.value)}
            placeholder="默认（上游）"
          />
        </label>
        <label>max tokens
          <input
            type="number" step="1" min="1"
            value={maxTokens}
            onChange={(e) => setMaxTokens(e.target.value)}
            placeholder="默认（上游）"
          />
        </label>
        <label style={{ gridColumn: '1 / -1' }}>system（可选）
          <textarea
            rows={2}
            value={system}
            onChange={(e) => setSystem(e.target.value)}
            placeholder="例如：你是一个严谨的技术助手，回答控制在 200 字以内。"
          />
        </label>
      </div>

      {messages.length === 0 && (
        <div className="chat-suggests">
          {PRESETS.map((p) => (
            <button key={p} className="btn sm" onClick={() => setInput(p)}>{p}</button>
          ))}
        </div>
      )}

      <div className="chat-log">
        {messages.map((m, i) => (
          <div key={i} className={`chat-msg ${m.role === 'user' ? 'user' : 'agent'}`}>
            <div className="chat-head">
              <span className="chat-role">{m.role === 'user' ? 'user' : 'assistant'}</span>
              {m.role === 'assistant' && (
                <div className="chat-actions">
                  <button className="chat-act" onClick={() => copy(m.content, i)}>
                    {copied === i ? '已复制' : '复制'}
                  </button>
                </div>
              )}
            </div>
            <div className="chat-text">
              {m.role === 'assistant' ? <MarkdownText text={m.content} /> : m.content}
            </div>
          </div>
        ))}
        {busy && (
          <div className="chat-msg agent">
            <span className="spin" /> 生成中… {(elapsed / 1000).toFixed(1)}s
          </div>
        )}
        <div ref={bottomRef} />
      </div>

      {(turn || totals.requests > 0) && (
        <div style={{ fontSize: 12, color: 'var(--muted)', marginBottom: 10 }}>
          {turn && (
            <span>
              本轮 {(turn.ms / 1000).toFixed(2)}s · 模型 <code>{turn.model}</code>
              {turn.finish ? ` · finish ${turn.finish}` : ''} · prompt {fmtNum(turn.prompt)} / completion {fmtNum(turn.completion)}
            </span>
          )}
          {totals.requests > 0 && (
            <span>
              {' '}· 会话 {totals.requests} 轮 · 累计 {fmtNum(totals.prompt)} / {fmtNum(totals.completion)} tokens
            </span>
          )}
        </div>
      )}

      <div className="form">
        <label style={{ gridColumn: '1 / -1' }}>消息（Enter 发送，Shift+Enter 换行）
          <textarea
            rows={3}
            value={input}
            onChange={(e) => setInput(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === 'Enter' && !e.shiftKey && !(e.nativeEvent as any).isComposing) {
                e.preventDefault()
                send()
              }
            }}
            placeholder="输入一条消息…"
          />
        </label>
        <div className="row-actions" style={{ gridColumn: '1 / -1' }}>
          <button className="btn primary" disabled={busy || !clientKey || !input.trim()} onClick={send}>
            {busy ? `请求中… ${(elapsed / 1000).toFixed(1)}s` : '发送'}
          </button>
          <button className="btn" disabled={busy || messages.length === 0} onClick={reset}>清空对话</button>
        </div>
      </div>

      {raw && (
        <details style={{ marginTop: 4 }}>
          <summary style={{ cursor: 'pointer', fontSize: 12, color: 'var(--muted)' }}>原始响应 JSON</summary>
          <pre className="reply">{raw}</pre>
        </details>
      )}
    </Panel>
  )
}
