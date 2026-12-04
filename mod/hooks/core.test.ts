import { expect, test } from 'claude-code/testing'

import { centsAtRisk, formatLeft, formatTokens, missLabel, nextTickMs, render, resolvePrice } from './core'

// The shell suite's pricing vectors: [model, ttl, tokens, pricing, fast, cents].
const VECTORS: [string, '5m' | '1h', number, string, boolean, number][] = [
  ['claude-opus-5', '1h', 700_000, 'api', false, 665],
  ['claude-opus-5', '5m', 700_000, 'api', false, 402],
  ['claude-sonnet-5', '1h', 700_000, 'api', false, 266],
  ['claude-sonnet-4-6', '1h', 700_000, 'api', false, 399],
  ['claude-sonnet-4-5-20250929', '1h', 700_000, 'api', false, 399],
  ['claude-opus-4-5-20251101', '1h', 700_000, 'api', false, 665],
  ['claude-haiku-4-5', '1h', 700_000, 'api', false, 133],
  ['claude-fable-5', '1h', 700_000, 'api', false, 1330],
  ['claude-fable-5', '1h', 1_000_000, 'api', false, 1900],
  ['claude-future-9', '1h', 700_000, '5', false, 665],
  ['claude-future-9', '1h', 700_000, '12.50', false, 1662],
  ['claude-opus-5', '1h', 700_000, 'api', true, 1330],
  ['claude-opus-5', '5m', 700_000, 'api', true, 805],
  ['claude-opus-4-8', '1h', 700_000, 'api', true, 665],
  ['claude-opus-4-7', '1h', 700_000, 'api', true, 665],
  ['claude-sonnet-5', '1h', 700_000, 'api', true, 266],
  ['claude-fable-5', '1h', 700_000, 'api', true, 1330],
  ['claude-opus-5', '1h', 700_000, '5', true, 665],
  ['claude-opus-5-5', '1h', 700_000, 'api', false, 546],
  ['claude-opus-5-5', '5m', 700_000, 'api', false, 336],
  ['claude-opus-5-5', '1h', 700_000, 'api', true, 1092],
  ['claude-opus-5-5', '1h', 700_000, '4', false, 546],
  ['claude-sonnet-5-5', '1h', 700_000, 'api', false, 273],
  ['claude-sonnet-5-5', '1h', 700_000, 'api', true, 273],
  ['claude-fable-5-1', '1h', 700_000, 'api', false, 1382],
  ['claude-mythos-5-1', '1h', 700_000, 'api', false, 1382],
  ['claude-fable-5-1', '5m', 700_000, 'api', false, 857],
  ['claude-fable-5-1', '1h', 700_000, '10', false, 1382],
  ['claude-fable-5-2', '1h', 700_000, 'api', false, 1106],
  ['claude-mythos-5-2', '1h', 700_000, 'api', false, 1106],
  ['claude-fable-5-2', '5m', 700_000, 'api', false, 686],
  ['claude-fable-5-2', '1h', 700_000, 'api', true, 2212],
  ['claude-fable-5-2', '1h', 700_000, '8', false, 1106],
  ['claude-haiku-5-5', '1h', 700_000, 'api', false, 66],
  ['claude-haiku-5-5', '1h', 200_000, 'api', false, 19],
  ['claude-haiku-5-5', '1h', 100_000, 'api', false, 1],
  ['claude-haiku-5-5', '1h', 700_000, 'api', true, 66],
]

test('every shell pricing vector gives the same cents', () => {
  for (const [model, ttl, tokens, pricing, fast, cents] of VECTORS) {
    const price = resolvePrice(pricing, model, fast, tokens)
    expect([model, ttl, pricing, fast, price === undefined ? -1 : centsAtRisk(price, ttl, model, tokens)])
      .toEqual([model, ttl, pricing, fast, cents])
  }
})

test('US-only inference is 1.1x', () => {
  expect(centsAtRisk(500, '1h', 'claude-opus-5', 700_000, 110)).toBe(731)
  expect(centsAtRisk(200, '5m', 'claude-sonnet-5', 700_000, 110)).toBe(177)
  expect(centsAtRisk(1000, '1h', 'claude-fable-5-1', 700_000, 110)).toBe(1520)
})

test('no price for unknown models, garbage, zero, negative or off', () => {
  expect(resolvePrice('api', 'claude-future-9', false, 700_000)).toBe(undefined)
  for (const p of ['garbage', '0', '-5', 'off', '', '5.123']) {
    expect(resolvePrice(p, 'claude-opus-5', false, 700_000)).toBe(undefined)
  }
})

test('countdown granularity and the dime floor', () => {
  expect(formatLeft(3599)).toBe('59m')
  expect(formatLeft(600)).toBe('10m')
  expect(formatLeft(599)).toBe('9:59')
  expect(formatLeft(60)).toBe('1:00')
  expect(formatLeft(59)).toBe('59s')
  const base = { ttl: '1h' as const, isPriced: true, isCompacted: false }
  expect(render({ ...base, left: 3570, cents: 665 })).toBe('cache 59m $6.65')
  expect(render({ ...base, left: 3570, cents: 9 })).toBe('cache 59m')
  expect(render({ ...base, left: 0, cents: 665 })).toBe('cache cold $6.65')
  // Clamped to the tier: clock skew cannot read as more than a full TTL.
  expect(render({ ...base, ttl: '5m', left: 900 })).toBe('cache 5:00')
})

test('cold and unpriced shows the re-write size', () => {
  const base = { ttl: '1h' as const, isPriced: false, isCompacted: false }
  expect(render({ ...base, left: 0, recacheTokens: 412_300 })).toBe('cache cold 412k')
  expect(render({ ...base, left: 0, recacheTokens: 999_500 })).toBe('cache cold 1.0M')
  expect(render({ ...base, left: 0, recacheTokens: 999 })).toBe('cache cold')
  expect(render({ ...base, left: 120, recacheTokens: 412_300 })).toBe('cache 2:00')
  expect(formatTokens(1_250_000)).toBe('1.3M')
})

test('compaction, idle compaction and misses', () => {
  const base = { ttl: '1h' as const, isPriced: false, isCompacted: false }
  expect(render({ ...base, isCompacted: true, left: 3000 })).toBe('cache compacted')
  expect(render({ ...base, isCompacted: true, left: 3000, recacheTokens: 40_000 })).toBe('cache 50m')
  expect(render({ ...base, left: 3000, compactIn: 2640 })).toBe('cache 44m to compact')
  expect(render({ ...base, left: 300, compactIn: -60 })).toBe('cache 5:00')
  expect(render({ ...base, left: 3000, miss: 'tools changed' })).toBe('cache 50m (miss: tools changed)')
  expect(missLabel('ttl_expired_5m')).toBe('idle past 5m')
  expect(missLabel('effort_changed')).toBe('effort changed')
  expect(missLabel('bad;$(rm)_x')).toBe('badrm x')
})

test('the next tick lands on the next visible change', () => {
  expect(nextTickMs(0)).toBe(undefined)
  expect(nextTickMs(-5)).toBe(undefined)
  expect(nextTickMs(1_830_500)).toBe(30_501)
  expect(nextTickMs(1_800_000)).toBe(1)
  expect(nextTickMs(125_400)).toBe(401)
})
