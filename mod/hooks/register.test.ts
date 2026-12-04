import { expect, test } from 'claude-code/testing'

const NOW = 1_800_000_000_000

// Stands in for the engine: the figures a session would report.
function engine(on: any, promptCache: object | undefined, model = 'claude-opus-5-5', shown: string[] = []) {
  on('session.usage', () => ({ value: { context: {}, rateLimits: [], promptCache } }))
  on('session.model', () => ({ value: model }))
  on('clock.now', () => ({ value: NOW }))
  on('clock.after', () => ({ deny: 'no timers in tests' }))
  on('settings.read', () => ({ value: {} }))
  on('env.get', () => ({ value: undefined }))
  on('command.register', () => ({ value: { command: 'cache-status' } }))
  on('ui.status', (_: unknown, e: any) => {
    shown.push(e.text ?? e)
    return { value: undefined }
  })
  on('session.start', (_: unknown, e: any) => ({ cwd: e.cwd }))
  on('session.measure', (_: unknown, e: any) => ({ changed: e.changed }))
  return shown
}

async function settle() {
  for (let i = 0; i < 20; i++) await Promise.resolve()
}

test('a warm 1h cache shows its countdown', async ($, on) => {
  const shown = engine(on, { isWarm: true, ttl: '1h', expiresAt: NOW + 47 * 60_000 + 5_000, recacheTokens: 150_000 })
  await $.session.start({ cwd: '/', surface: 'terminal', isInteractive: true })
  await settle()
  expect(shown.at(-1)).toBe('cache 47m')
})

test('a large 1h session in the terminal counts down to idle compaction', async ($, on) => {
  const shown = engine(on, { isWarm: true, ttl: '1h', expiresAt: NOW + 50 * 60_000, recacheTokens: 412_000 })
  await $.session.start({ cwd: '/', surface: 'terminal', isInteractive: true })
  await settle()
  expect(shown.at(-1)).toBe('cache 44m to compact')
})

test('the same session in VS Code counts down to expiry', async ($, on) => {
  const shown = engine(on, { isWarm: true, ttl: '1h', expiresAt: NOW + 50 * 60_000, recacheTokens: 412_000 })
  await $.session.start({ cwd: '/', surface: 'vscode', isInteractive: true })
  await settle()
  expect(shown.at(-1)).toBe('cache 50m')
})

test('cold shows the re-write size', async ($, on) => {
  const shown = engine(on, { isWarm: false, ttl: '5m', expiresAt: NOW - 1000, recacheTokens: 412_300 })
  await $.session.start({ cwd: '/', surface: 'terminal', isInteractive: true })
  await settle()
  expect(shown.at(-1)).toBe('cache cold 412k')
})

test('a miss seen after the first reading is shown with its cause', async ($, on) => {
  const pc = { isWarm: true, ttl: '5m', expiresAt: NOW + 270_000, recacheTokens: 50_000 }
  const shown = engine(on, pc)
  await $.session.start({ cwd: '/', surface: 'terminal', isInteractive: true })
  await $.session.measure({ context: {}, rateLimits: [], promptCache: pc, changed: ['promptCache'] } as any)
  await $.session.measure({
    context: {}, rateLimits: [], changed: ['promptCache'],
    promptCache: { ...pc, lastMissCauses: ['tools_changed'] },
  } as any)
  await settle()
  expect(shown.at(-1)).toBe('cache 4:30 (miss: tools changed)')
})

test('a miss already there at the first reading is history', async ($, on) => {
  const pc = { isWarm: true, ttl: '5m', expiresAt: NOW + 270_000, recacheTokens: 50_000, lastMissCauses: ['tools_changed'] }
  const shown = engine(on, pc)
  await $.session.start({ cwd: '/', surface: 'terminal', isInteractive: true })
  await $.session.measure({ context: {}, rateLimits: [], promptCache: pc, changed: ['promptCache'] } as any)
  await settle()
  expect(shown.at(-1)).toBe('cache 4:30')
})
