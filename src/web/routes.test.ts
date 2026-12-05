import { describe, expect, it } from 'vitest'
import { parseRouteTargets } from './utils'

describe('parseRouteTargets', () => {
  it('uses per-target models and falls back to the default', () => {
    const ts = parseRouteTargets('p1/model-a, p2, p3/model-c', 'fallback')
    expect(ts.map((t) => [t.provider_id, t.model, t.priority])).toEqual([
      ['p1', 'model-a', 1],
      ['p2', 'fallback', 2],
      ['p3', 'model-c', 3],
    ])
  })

  it('keeps provider-only targets empty when there is no fallback', () => {
    expect(parseRouteTargets('p1', '').map((t) => t.model)).toEqual([''])
  })
})
