// Pure logic for the cache-status mod: pricing and the text it shows.
// Nothing here touches `$`, so the tests call it directly. The arithmetic is
// ported from claude-cache-status.sh and kept integer, step for step, so the
// shell suite's figures hold here too.

/** Whole cents per million input tokens, or undefined for an unlisted model. */
export function priceCentsPerMtok(
  model: string,
  isFast: boolean,
  tokens: number,
): number | undefined {
  const m = model.toLowerCase()
  const has = (...ids: string[]) => ids.some(id => m.includes(id))

  // Point releases before the family they also match: Fable / Mythos 5.2 are
  // $8, not 5.1's $10; Opus 5.5 is $4, not Opus 5's $5.
  if (has('fable-5-2', 'mythos-5-2')) return isFast ? 1600 : 800
  if (has('fable-5', 'mythos-5')) return 1000
  if (has('opus-5-5')) return isFast ? 800 : 400
  if (has('opus-5')) return isFast ? 1000 : 500
  if (has('opus-4-8', 'opus-4-7', 'opus-4-6', 'opus-4-5')) return 500
  if (has('sonnet-5-5', 'sonnet-5')) return 200
  if (has('sonnet-4-6', 'sonnet-4-5')) return 300
  // Haiku 5.5 has two rate cards chosen by prompt length.
  if (has('haiku-5-5')) return tokens > 100_000 ? 50 : 10
  if (has('haiku-4-5')) return 100
  return undefined
}

/** Cache-read price as per-mille of the base input price. */
export function readPermille(model: string): number {
  const m = model.toLowerCase()
  if (['fable-5-2', 'mythos-5-2', 'fable-5-1', 'mythos-5-1'].some(id => m.includes(id))) return 25
  if (['opus-5-5', 'sonnet-5-5'].some(id => m.includes(id))) return 50
  return 100
}

/**
 * The `pricing` option as cents per Mtok: 'off' or '' is no pricing, 'api' the
 * built-in table, otherwise dollars per million with up to two decimals.
 */
export function resolvePrice(
  pricing: string,
  model: string,
  isFast: boolean,
  tokens: number,
): number | undefined {
  const p = pricing.trim()
  if (p === '' || p === 'off') return undefined
  if (p === 'api') return priceCentsPerMtok(model, isFast, tokens)
  const match = /^(\d{1,6})(?:\.(\d{1,2}))?$/.exec(p)
  if (!match) return undefined
  const cents = Number(match[1]) * 100 + Number((match[2] ?? '').padEnd(2, '0'))
  return cents > 0 ? cents : undefined
}

/**
 * What expiry costs, in whole cents: writing the prefix again instead of
 * reading it. `geo` is 100, or 110 for US-only inference.
 */
export function centsAtRisk(
  priceCents: number,
  ttl: '5m' | '1h',
  model: string,
  tokens: number,
  geo = 100,
): number {
  const write = ttl === '1h' ? 2000 : 1250
  const mult = write - readPermille(model)
  const loss = Math.trunc((Math.trunc((priceCents * mult) / 1000) * geo) / 100)
  return Math.trunc((Math.trunc(tokens / 1000) * loss) / 1000)
}

const LABELS: Record<string, string> = {
  tools_changed: 'tools changed',
  system_prompt_changed: 'system prompt changed',
  ttl_expired_5m: 'idle past 5m',
  ttl_expired_1h: 'idle past 1h',
  likely_server_side: 'server side',
}

/** Short label for a miss cause; an unknown one shows as itself. */
export function missLabel(cause: string): string {
  return LABELS[cause] ?? cause.replace(/[^a-z0-9_]/gi, '').slice(0, 32).replace(/_/g, ' ')
}

/** "47m", "4:30" or "42s". */
export function formatLeft(seconds: number): string {
  if (seconds >= 600) return `${Math.floor(seconds / 60)}m`
  if (seconds >= 60) return `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, '0')}`
  return `${seconds}s`
}

/** "412k" or "1.2M". */
export function formatTokens(tokens: number): string {
  if (tokens >= 999_500) {
    const tenths = Math.floor((tokens + 50_000) / 100_000)
    return `${Math.floor(tenths / 10)}.${tenths % 10}M`
  }
  return `${Math.floor((tokens + 500) / 1000)}k`
}

export type View = {
  ttl: '5m' | '1h'
  /** Seconds until expiry; 0 or less is cold. Absent when nothing is cached. */
  left?: number
  recacheTokens?: number
  /** Cents at risk when pricing is on, else undefined. */
  cents?: number
  /** Whether pricing is on (decides the cold token-count suffix). */
  isPriced: boolean
  /** The last compaction rewrote the conversation and no response has told its new size. */
  isCompacted: boolean
  /** Seconds until idle compaction, when it will run before the cache expires. */
  compactIn?: number
  /** Label of a miss in the last ten minutes. */
  miss?: string
}

/** The status text, the shell segment's words. */
export function render(v: View): string {
  let text: string
  if (v.isCompacted && v.recacheTokens === undefined) {
    text = 'cache compacted'
  } else if (v.compactIn !== undefined && v.compactIn > 0) {
    // Idle compaction runs before expiry, so expiry is not what is at risk.
    text = `cache ${formatLeft(v.compactIn)} to compact`
  } else {
    const ttlSecs = v.ttl === '1h' ? 3600 : 300
    const left = Math.min(v.left ?? 0, ttlSecs)
    text = left > 0 ? `cache ${formatLeft(left)}` : 'cache cold'
    if (v.cents !== undefined && v.cents >= 10) {
      text += ` $${Math.floor(v.cents / 100)}.${String(v.cents % 100).padStart(2, '0')}`
    } else if (!v.isPriced && left <= 0 && v.recacheTokens !== undefined && v.recacheTokens >= 1000) {
      text += ` ${formatTokens(v.recacheTokens)}`
    }
  }
  if (v.miss) text += ` (miss: ${v.miss})`
  return text
}

/**
 * Milliseconds until the text next changes: the next whole minute while ten
 * or more are left, the next second below that.
 */
export function nextTickMs(leftMs: number): number | undefined {
  if (leftMs <= 0) return undefined
  if (leftMs >= 600_000) return (leftMs % 60_000) + 1 || 60_000
  return (leftMs % 1000) + 1 || 1000
}

/** Idle compaction fires about 54 minutes into an idle 1-hour cache. */
export const IDLE_COMPACT_BEFORE_EXPIRY_S = 6 * 60
export const IDLE_COMPACT_MIN_TOKENS = 200_000
export const MISS_SHOWN_S = 600
