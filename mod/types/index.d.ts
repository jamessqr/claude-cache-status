/** The latest diagnosed miss: its causes as a key, and when this mod first saw them. */
export type LastMiss = { key: string; cause: string; at: number }

declare module 'claude-code' {
  interface PluginState {
    'cache-status': {
      lastMiss: LastMiss | null
      compacted: boolean
    }
  }
}
