import { shallowRef, ref } from 'vue'
import { invoke } from '@tauri-apps/api/core'

export interface Profile {
  id: string
  name: string
  provider: string
  automatic: boolean
  connected: boolean
  expired: boolean
}
interface Subscription {
  status: string
  fetchedAt?: number
  observedAt?: number
  windows?: { id: string; title: string; used: number; reset?: number; derived: boolean }[]
}
export interface Source {
  id: string
  label: string
  message: string
  fetching: boolean
  health: string
  host?: string
  secretLabel?: string
  loginUrl?: string
  consoleUrl?: string
  scope: string
  adapterVersion: number
  fetchedAt?: number
  staleAfterMs?: number
  retryAt?: number
  balances: {
    id: string
    measure?: { pct?: number }
    resetsAt?: number
    observedAt?: number
    confidence: string
  }[]
}
interface Widget {
  source: string
  balance: string
  title: string
  primary: string
  secondary: string
  state: string
  freshness: string
  severity: string
  a11ySummary: string
}
export interface Price {
  standard: (number | null)[]
  long?: (number | null)[] | null
}
export interface State {
  profiles: Profile[]
  subscriptions: Record<string, Subscription>
  messages: Record<string, string>
  sourceIDs: string[]
  catalog: Source[]
  order: string[]
  widgets: Widget[]
  saved: string[]
  importable: string[]
  needsAuth: string[]
  pending: string[]
  refreshable: string[]
  pin?: { item: string; window: string }
  detailID?: string
  updated?: number
  interval: number
  threshold: number
  requestingAlerts: boolean
  problems: string[]
  customPrices: Record<string, Price>
  usageRevision: number
  scanning: boolean
}
export interface Trend {
  parts: number[][]
  costs?: string[]
  write_usd?: string
  records: number
  sessions?: number
  subagent?: number
  first?: number
  last?: number
}
export interface Model {
  name: string
  tokens: number
  basis: 'rates' | 'log' | 'mixed' | 'unpriced'
  trend: Trend
  estimated_usd?: string
}
export interface Period {
  hours?: number
  period?: string
  bucket_starts?: number[]
  total: number
  models: Model[]
  trend: Trend
  estimated_usd?: string
  partial?: boolean
}
interface Agent {
  source: string
  label: string
  error?: string
  fetched_at?: number
  pricing_as_of?: string
  windows: Period[]
  calendar_windows?: Period[]
}
export interface Report {
  generated_at: number
  agent_usage: Agent[]
  builtin_prices: Record<string, Price>
}
export const state = shallowRef<State>()
export const report = shallowRef<Report>()
export const error = ref('')
export const tool = ref('')
export const period = ref('720')
export const model = ref('')
export const preferredModel = ref('')
export const providers: Record<string, string> = { codex: 'Codex', claude: 'Claude Code', grok: 'Grok Build' }
export const stamp = (ms?: number) =>
  ms ? new Date(ms).toLocaleString('zh-CN', { hour12: false }) : '暂无记录'
export const time = (ms?: number) => (ms ? new Date(ms).toLocaleTimeString('zh-CN', { hour12: false }) : '—')
export const busy = (id: string) =>
  ['login', 'refresh', 'logout'].includes(state.value?.subscriptions[id]?.status ?? '')
export const local = 'codex-rollout'
export const allTools = '*'

async function request(input: object) {
  const result = JSON.parse(await invoke<string>('action', { input }))
  if (result.error) throw new Error(result.error)
  return result
}
let revision = 0
export async function update() {
  const id = ++revision
  try {
    const data = await request({ op: 'state' })
    if (id === revision) state.value = data
  } catch (e) {
    error.value = String(e)
  }
}
export async function act(op: string, fields: object = {}) {
  error.value = ''
  try {
    await request({ op, ...fields })
    await update()
    return true
  } catch (e) {
    error.value = e instanceof Error ? e.message : String(e)
    return false
  }
}
let query = 0
export async function loadUsage() {
  const id = ++query
  try {
    const data = await invoke<Report>('usage_report', { prices: state.value?.customPrices ?? {} })
    if (id !== query) return
    if (!tool.value)
      tool.value = (data.agent_usage.find((a) => a.windows.some((w) => w.total)) ?? data.agent_usage[0])
        ?.source
    report.value = data
  } catch (e) {
    if (id === query) error.value = String(e)
  }
}
