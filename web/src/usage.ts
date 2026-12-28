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
