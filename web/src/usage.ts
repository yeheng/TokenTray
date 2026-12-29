import type { Model, Period, Trend } from './bridge'

export const labels = ['未缓存输入', '缓存读取', '输出', '缓存写入']
export function compact(n: number) {
  const index = Math.min(4, Math.floor(Math.log10(Math.max(1, n)) / 3))
  return (
    Number((n / 1000 ** index).toFixed(index ? 2 : Number.isInteger(n) ? 0 : 2)) +
    ['', 'K', 'M', 'B', 'T'][index]
  )
}
export function money(amount?: string) {
  if (amount == null) return '未计价'
  const n = Number(amount)
  if (n > 0 && n < 0.0001) return '<$0.0001'
  return '$' + n.toLocaleString('en-US', { minimumFractionDigits: 2, maximumFractionDigits: n < 1 ? 4 : 2 })
}
export function percent(n: number) {
  return Number.isFinite(n) ? (n * 100).toFixed(1) + '%' : '—'
}
export function hit([fresh, cached, , writes]: number[]) {
  return cached / (fresh + cached + writes)
}
function add(a: number[], b: number[]) {
  const out = a.slice()
  b.forEach((n, i) => (out[i] = (out[i] ?? 0) + n))
  return out
}
const usd = (n: number) => String(Number(n.toFixed(10)))
function total(values: (number | undefined)[]) {
  const used = values.filter((n): n is number => n != null)
  return used.length ? used.reduce((a, b) => a + b, 0) : undefined
}
function edge(values: (number | undefined)[], pick: (...n: number[]) => number) {
  const used = values.filter((n): n is number => n != null)
  return used.length ? pick(...used) : undefined
}
function mergeTrend(list: Trend[]): Trend {
  return {
    parts: list.reduce<number[][]>((rows, t) => {
      t.parts.forEach((row, i) => (rows[i] = add(rows[i] ?? [], row)))
      return rows
    }, []),
    costs: list.some((t) => t.costs)
      ? list.reduce<number[]>((sum, t) => add(sum, (t.costs ?? []).map(Number)), []).map(usd)
      : undefined,
    write_usd:
      list.length > 0 && list.every((t) => t.write_usd != null)
        ? usd(list.reduce((n, t) => n + Number(t.write_usd), 0))
        : undefined,
    records: list.reduce((n, t) => n + t.records, 0),
    sessions: total(list.map((t) => t.sessions)),
    subagent: total(list.map((t) => t.subagent)),
    first: edge(list.map((t) => t.first), Math.min),
    last: edge(list.map((t) => t.last), Math.max),
  }
}
function mergeModel(models: Model[]): Model {
  const priced = models.every((m) => m.basis !== 'unpriced' && m.estimated_usd != null)
  const basis: Model['basis'] = !priced
    ? 'unpriced'
    : models.every((m) => m.basis === 'log')
      ? 'log'
      : models.every((m) => m.basis === 'rates')
        ? 'rates'
        : 'mixed'
  const trend = mergeTrend(models.map((m) => m.trend))
  if (!priced) {
    delete trend.costs
    delete trend.write_usd
  }
  return {
    name: models[0].name,
    tokens: models.reduce((n, m) => n + m.tokens, 0),
    basis,
    trend,
    estimated_usd: priced ? usd(models.reduce((n, m) => n + Number(m.estimated_usd), 0)) : undefined,
  }
}
export function combineWindows(windows: Period[]): Period {
  const active = windows.filter((w) => w.total > 0)
  if (active.length === 0) return windows[0]
  if (active.length === 1) return active[0]
  const models = new Map<string, Model[]>()
  for (const w of active)
    for (const m of w.models) models.set(m.name, [...(models.get(m.name) ?? []), m])
  const priced = active.every((w) => w.estimated_usd != null)
  return {
    hours: active[0].hours,
    period: active[0].period,
    bucket_starts: active[0].bucket_starts,
    total: active.reduce((n, w) => n + w.total, 0),
    models: [...models.values()].map(mergeModel).sort((a, b) => b.tokens - a.tokens),
    trend: mergeTrend(active.map((w) => w.trend)),
    estimated_usd: priced ? usd(active.reduce((n, w) => n + Number(w.estimated_usd), 0)) : undefined,
    partial: active.some((w) => w.partial || w.estimated_usd == null),
  }
}
