// src/web/pages/Routes.tsx — 路由表页
import React, { useState } from 'react'
import API from '../api'
import { useAction, useLoad } from '../hooks'
import { Badge, ErrorBox, Panel, Spinner, Table } from '../components'
import { arr, g, parseRouteTargets } from '../utils'

export function RoutesPage({ role }: { role: string }) {
  const { data, error, loading, reload } = useLoad<any>(() => API.listRoutes())
  const act = useAction(role)
  const [form, setForm] = useState(false)
  const [editing, setEditing] = useState('')
  const [editTargets, setEditTargets] = useState<any[]>([])
  const [formErr, setFormErr] = useState('')
  const [f, setF] = useState({ model: '', strategy: 'failover', targets: '', target_model: '', remark: '' })
  const set = (k: keyof typeof f) => (e: React.ChangeEvent<HTMLInputElement | HTMLSelectElement>) =>
    setF({ ...f, [k]: e.target.value })

  if (loading && !data) return <Spinner />
  if (error) return <ErrorBox error={error} onRetry={reload} />
  const rows = arr(data, 'routes')

  const resetForm = () => {
    setEditing('')
    setEditTargets([])
    setFormErr('')
    setF({ model: '', strategy: 'failover', targets: '', target_model: '', remark: '' })
  }

  const submit = (e: React.FormEvent) => {
    e.preventDefault()
    const targets = parseRouteTargets(f.targets, f.target_model).map((t) => {
      const old = editTargets.find(
        (x) => String(g(x, 'provider_id', '')) === t.provider_id && String(g(x, 'model', '')) === t.model,
      )
      return old ? { ...t, weight: Number(g(old, 'weight', 1)), priority: Number(g(old, 'priority', t.priority)) } : t
    })
    if (!targets.length || targets.some((t) => !t.provider_id || !t.model)) {
      setFormErr('每个目标都需要 provider 或 provider/model，且上游模型名不能为空')
      return
    }
    setFormErr('')
    act.run(
      () =>
        API.createRoute(
          {
            model: f.model.trim(),
            strategy: f.strategy,
            targets,
            remark: f.remark,
          },
          role,
        ),
      () => {
        setForm(false)
        resetForm()
        reload()
      },
    )
  }

  const startEdit = (r: any) => {
    const model = String(g(r, 'model', ''))
    const targets = arr(r, 'targets')
      .map((t: any) => {
        const pid = String(g(t, 'provider_id', ''))
        const tm = String(g(t, 'model', ''))
        return tm ? `${pid}/${tm}` : pid
      })
      .filter(Boolean)
      .join(', ')
    setEditing(model)
    setEditTargets(arr(r, 'targets'))
    setFormErr('')
    setF({
      model,
      strategy: String(g(r, 'strategy', 'failover')),
      targets,
      target_model: '',
      remark: String(g(r, 'remark', '')),
    })
    setForm(true)
  }

  return (
    <Panel
      title={`路由表 (${rows.length})`}
      extra={
        <button
          className="btn"
          onClick={() => {
            if (form) {
              setForm(false)
              resetForm()
            } else {
              resetForm()
              setForm(true)
            }
          }}
        >
          {form ? '取消' : '+ 新增'}
        </button>
      }
    >
      {act.msg && <div className={act.msg.startsWith('操作失败') ? 'notice err' : 'notice ok'}>{act.msg}</div>}
      {form && (
        <form className="form" onSubmit={submit}>
          <label>对外模型名 / 别名<input value={f.model} onChange={set('model')} readOnly={!!editing} required placeholder="smart" /></label>
          <label>策略
            <select value={f.strategy} onChange={set('strategy')}>
              <option value="failover">failover</option>
              <option value="weighted">weighted</option>
              <option value="smart">smart</option>
            </select>
          </label>
          <label>目标（逗号分隔，可写 provider/model）<input value={f.targets} onChange={set('targets')} placeholder="p1/model-a, p2/model-b" /></label>
          <label>默认上游模型名<input value={f.target_model} onChange={set('target_model')} placeholder="targets 未写 /model 时使用" /></label>
          <label>备注<input value={f.remark} onChange={set('remark')} /></label>
          {formErr && <div className="notice err">{formErr}</div>}
          <button className="btn primary" disabled={act.busy} type="submit">{editing ? '保存修改' : '保存'}</button>
        </form>
      )}
      <Table
        columns={[
          { title: '模型', render: (r) => <code>{String(g(r, 'model', '—'))}</code> },
          { title: '策略', render: (r) => <Badge value={g(r, 'strategy')} /> },
          {
            title: '目标',
            render: (r) =>
              arr(r, 'targets')
                .map((t: any) => `${g(t, 'provider_id', '?')}${g(t, 'model') ? '/' + g(t, 'model') : ''}(w${g(t, 'weight', 0)},p${g(t, 'priority', 0)})`)
                .join(', ') || '—',
          },
          { title: '备注', render: (r) => String(g(r, 'remark', '—')) },
          {
            title: '操作',
            render: (r) => (
              <div className="row-actions">
                <button className="btn sm" disabled={act.busy} onClick={() => startEdit(r)}>
                  编辑
                </button>
                <button
                  className="btn danger sm"
                  disabled={act.busy}
                  onClick={() => {
                    if (window.confirm(`删除路由 ${g(r, 'model')}？`))
                      act.run(() => API.deleteRoute(String(g(r, 'model')), role), reload)
                  }}
                >
                  删除
                </button>
              </div>
            ),
          },
        ]}
        rows={rows}
        empty="尚未配置路由"
      />
    </Panel>
  )
}
