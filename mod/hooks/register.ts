import { atom, read, update } from 'claude-code'
import type { EngineInterface as Engine, Register } from 'claude-code'

import type { LastMiss } from '../types'
import {
  IDLE_COMPACT_BEFORE_EXPIRY_S,
  IDLE_COMPACT_MIN_TOKENS,
  MISS_SHOWN_S,
  centsAtRisk,
  missLabel,
  nextTickMs,
  render,
  resolvePrice,
} from './core'

const lastMiss = atom({ plugin: 'cache-status', key: 'lastMiss' } as const, null as LastMiss | null)
const compacted = atom({ plugin: 'cache-status', key: 'compacted' } as const, false)

// Module variables start over on a reload; the state atoms above do not.
let timer: { cancel: () => void } | undefined
let warnedFor: number | undefined
let surface = 'terminal'
let hasMeasured = false

let cfg = { pricing: 'off', showMiss: true, warnSeconds: 0 }

async function isFastMode($: Engine): Promise<boolean> {
  return (await $.settings.read({ key: 'fastMode' })) === true
}

async function idleCompactionApplies($: Engine, tokens: number): Promise<boolean> {
  if (surface !== 'terminal') return false
  if ((await $.settings.read({ key: 'idleCompaction' })) === false) return false
  const min = Number(await $.env.get('CLAUDE_CODE_IDLE_COMPACT_MIN_TOKENS'))
  return tokens >= (Number.isFinite(min) && min > 0 ? min : IDLE_COMPACT_MIN_TOKENS)
}

async function draw($: Engine): Promise<void> {
  timer?.cancel()
  timer = undefined

  const pc = (await $.session.usage()).promptCache
  if (!pc) {
    $.ui.status(undefined)
    return
  }

  const now = await $.clock.now()
  const leftMs = pc.expiresAt === undefined ? 0 : pc.expiresAt - now
  const left = Math.max(0, Math.floor(leftMs / 1000))
  const tokens = pc.recacheTokens

  // A response after a compaction tells the new size; the rewrite is over.
  let isCompacted = await read($, compacted)
  if (isCompacted && tokens !== undefined) {
    await update($, compacted, () => false)
    isCompacted = false
  }

  let compactIn: number | undefined
  if (pc.ttl === '1h' && tokens !== undefined && leftMs > 0 && (await idleCompactionApplies($, tokens))) {
    compactIn = left - IDLE_COMPACT_BEFORE_EXPIRY_S
  }

  let cents: number | undefined
  const isPriced = cfg.pricing.trim() !== '' && cfg.pricing.trim() !== 'off'
  if (isPriced && tokens !== undefined && tokens > 0 && !(compactIn !== undefined && compactIn > 0)) {
    const model = await $.session.model()
    const price = resolvePrice(cfg.pricing, model, await isFastMode($), tokens)
    if (price !== undefined) cents = centsAtRisk(price, pc.ttl, model, tokens)
  }

  let miss: string | undefined
  const stored = cfg.showMiss ? await read($, lastMiss) : null
  const missAgeS = stored && stored.at > 0 ? Math.floor((now - stored.at) / 1000) : undefined
  if (stored && missAgeS !== undefined && missAgeS < MISS_SHOWN_S) miss = stored.cause

  $.ui.status(render({ ttl: pc.ttl, left, recacheTokens: tokens, cents, isPriced, isCompacted, compactIn, miss }))

  if (cfg.warnSeconds > 0 && leftMs > 0 && leftMs <= cfg.warnSeconds * 1000 && warnedFor !== pc.expiresAt) {
    warnedFor = pc.expiresAt
    $.ui.toast(`Prompt cache expires in ${left}s`)
  }

  // Wake when the text next changes: the countdown's next step, the miss
  // note's end, or the warning.
  const waits = [
    nextTickMs(compactIn !== undefined && compactIn > 0 ? leftMs - IDLE_COMPACT_BEFORE_EXPIRY_S * 1000 : leftMs),
    missAgeS !== undefined && missAgeS < MISS_SHOWN_S ? (MISS_SHOWN_S - missAgeS) * 1000 : undefined,
    cfg.warnSeconds > 0 && leftMs > cfg.warnSeconds * 1000 ? leftMs - cfg.warnSeconds * 1000 : undefined,
  ].filter((w): w is number => w !== undefined && w > 0)
  if (waits.length > 0) timer = $.clock.after(Math.min(...waits), () => void draw($))
}

export const register: Register = (on, options) => {
  cfg = {
    pricing: String(options.pricing ?? 'off'),
    showMiss: options.showMiss !== false,
    warnSeconds: Math.max(0, Number(options.warnSeconds ?? 0) || 0),
  }

  on('session.start', async ($, e, next) => {
    surface = e.surface ?? 'terminal'
    await $.command.register({
      name: 'cache-status',
      description: 'Show the prompt cache figures behind the cache-status line',
    })
    const result = await next(e)
    await draw($)
    return result
  })

  on('session.measure', { changed: 'promptCache' }, async ($, e, next) => {
    const result = await next(e)
    const causes = e.promptCache?.lastMissCauses
    if (causes && causes.length > 0) {
      const key = causes.join(',')
      const stored = await read($, lastMiss)
      if (!stored || stored.key !== key) {
        // The first reading after a load is history, not a new miss.
        const at = stored || hasMeasured ? await $.clock.now() : 0
        await update($, lastMiss, () => ({ key, cause: missLabel(causes[0] ?? key), at }))
      }
    }
    hasMeasured = true
    await draw($)
    return result
  })

  on('session.compact', async ($, e, next) => {
    const result = await next(e)
    if (e.trigger !== 'precompute' && result.messages !== undefined) {
      await update($, compacted, () => true)
      await draw($)
    }
    return result
  }).catch(($, e, next) => next(e))

  on('command.run', { command: 'cache-status' }, async $ => {
    const pc = (await $.session.usage()).promptCache
    const now = await $.clock.now()
    const lines = [
      `model: ${await $.session.model()}`,
      `surface: ${surface}`,
      `fastMode setting: ${JSON.stringify(await $.settings.read({ key: 'fastMode' }))}`,
      `idleCompaction setting: ${JSON.stringify(await $.settings.read({ key: 'idleCompaction' }))}`,
      `pricing: ${cfg.pricing}`,
      pc
        ? `promptCache: warm=${pc.isWarm} ttl=${pc.ttl} left=${pc.expiresAt === undefined ? '-' : Math.round((pc.expiresAt - now) / 1000) + 's'} recacheTokens=${pc.recacheTokens ?? '-'} lastMissCauses=${pc.lastMissCauses?.join(',') ?? '-'}`
        : 'promptCache: none yet',
      `last miss seen: ${JSON.stringify(await read($, lastMiss))}`,
    ]
    return { text: lines.join('\n') }
  })
}
