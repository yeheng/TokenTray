import assert from 'node:assert/strict'
import { readFileSync, mkdirSync } from 'node:fs'
import { webkit } from 'playwright'
import { combineWindows } from './src/usage.ts'

const makeTrend = (parts, extra = {}) => ({ parts, records: 1, ...extra })
const first = {
  hours: 720,
  total: 100,
  estimated_usd: '1',
  partial: true,
  models: [
    {
      name: 'm1',
      tokens: 60,
      basis: 'rates',
      estimated_usd: '1',
      trend: makeTrend([[10, 20, 30, 0]], { costs: ['1'], write_usd: '0.25', sessions: 2, first: 10, last: 20 }),
    },
    { name: 'unknown', tokens: 40, basis: 'unpriced', trend: makeTrend([[0, 0, 40, 0]], { sessions: 1, first: 5, last: 30 }) },
  ],
  trend: makeTrend([[10, 20, 70, 0]], { costs: ['1'], write_usd: '0.25', sessions: 3, first: 5, last: 30 }),
}
const second = {
  hours: 720,
  total: 50,
  estimated_usd: '0.5',
  models: [
    { name: 'm1', tokens: 50, basis: 'log', estimated_usd: '0.5', trend: makeTrend([[0, 50, 0, 0]], { costs: ['0.5'], subagent: 8, first: 15, last: 40 }) },
  ],
  trend: makeTrend([[0, 50, 0, 0]], { costs: ['0.5'], subagent: 8, sessions: 4, first: 15, last: 40 }),
}
const empty = { hours: 720, total: 0, models: [], partial: false, trend: makeTrend([[0, 0, 0, 0]]) }
const merged = combineWindows([first, empty, second])
assert.equal(merged.total, 150)
assert.equal(merged.estimated_usd, '1.5')
assert.equal(merged.partial, true)
assert.deepEqual(merged.models.map((m) => m.name), ['m1', 'unknown'])
assert.deepEqual([merged.models[0].tokens, merged.models[0].basis, merged.models[0].estimated_usd], [110, 'mixed', '1.5'])
assert.deepEqual(merged.models[0].trend.parts, [[10, 70, 30, 0]])
assert.deepEqual(merged.models[0].trend.costs, ['1.5'])
assert.equal(merged.models[0].trend.write_usd, undefined)
assert.equal(merged.models[1].estimated_usd, undefined)
assert.equal(merged.models[1].trend.costs, undefined)
assert.deepEqual(merged.trend.parts, [[10, 70, 70, 0]])
assert.deepEqual(merged.trend.costs, ['1.5'])
assert.equal(merged.trend.write_usd, undefined)
assert.deepEqual(
  [merged.trend.sessions, merged.trend.subagent, merged.trend.first, merged.trend.last],
  [7, 8, 5, 40],
)
assert.equal(combineWindows([empty]), empty)

const sample = JSON.parse(readFileSync('../fixtures/snapshot.json'))
const now = Date.now()
const models = ['claude-opus-4-6', 'claude-sonnet-4-6'].map((name, k) => {
  const parts = Array.from({ length: 30 }, (_, i) => {
    const n = i === 5 || i === 6 ? 0 : Math.round(21 + 13 * Math.sin(i / 2 + k) + 7 * Math.cos(i * 3))
    return [2300 * n, (82000 + 6000 * (i % 5)) * n, 12000 * n, (2400 + i * 70) * n]
  })
  const costs = parts.map(([a]) => (a / 5673).toFixed(4))
  return {
    name,
    tokens: parts.flat().reduce((a, b) => a + b),
    estimated_usd: String(costs.reduce((a, b) => a + Number(b), 0)),
    basis: 'rates',
    trend: {
      parts,
      costs,
      sessions: 24,
      records: 513,
      subagent: 9583000,
      write_usd: '12',
      first: now - 29 * 86400000,
      last: now,
    },
  }
})
const [a, b] = models.map((m) => m.trend)
const windowData = {
  hours: 720,
  models,
  total: models[0].tokens + models[1].tokens,
  estimated_usd: String(Number(models[0].estimated_usd) + Number(models[1].estimated_usd)),
  trend: {
    ...a,
    parts: a.parts.map((row, i) => row.map((n, j) => n + b.parts[i][j])),
    costs: a.costs.map((n, i) => String(Number(n) + Number(b.costs[i]))),
    sessions: 48,
    records: 1026,
  },
}
const report = {
  generated_at: now,
  builtin_prices: Object.fromEntries(
    models.map((m) => [m.name, { standard: [50000, 5000, 250000, 62500, 100000] }]),
  ),
  agent_usage: [
    {
      label: 'Claude Code',
      source: 'claude-code',
      pricing_as_of: '2026-12-25',
      windows: [windowData],
      fetched_at: now,
    },
    { label: 'Codex', source: 'codex-rollout', windows: [], error: 'no_data' },
    { label: 'ZCode', source: 'zcode', windows: [], error: 'read_error' },
    {
      label: 'Grok Build',
      source: 'grok-build',
      pricing_as_of: '2026-12-25',
      windows: [
        {
          hours: 720,
          total: 100,
          estimated_usd: '0.5',
          models: [
            {
              name: 'grok-1',
              tokens: 100,
              estimated_usd: '0.5',
              basis: 'rates',
              trend: {
                parts: Array.from({ length: 30 }, (_, i) => (i === 29 ? [10, 50, 20, 20] : [0, 0, 0, 0])),
                costs: Array.from({ length: 30 }, (_, i) => (i === 29 ? '0.5' : '0')),
                records: 3,
                sessions: 1,
                write_usd: '0.25',
                first: now - 86400000,
                last: now,
              },
            },
          ],
          trend: {
            parts: Array.from({ length: 30 }, (_, i) => (i === 29 ? [10, 50, 20, 20] : [0, 0, 0, 0])),
            costs: Array.from({ length: 30 }, (_, i) => (i === 29 ? '0.5' : '0')),
            records: 3,
            sessions: 1,
            write_usd: '0.25',
            first: now - 86400000,
            last: now,
          },
        },
      ],
      fetched_at: now,
    },
  ],
}
const catalog = sample.accounts
  .flatMap((a) => a.sources)
  .map((s) => ({
    ...s,
    adapterVersion: s.adapter_version,
    secretLabel: s.id === 'credits' ? 'API Token' : undefined,
    fetchedAt: now,
    balances: s.balances.map((b) => ({
      ...b,
      observedAt: now - 60000,
      resetsAt: b.resets_at ? now + 1800000 : undefined,
    })),
  }))
const state = {
  updated: now,
  profiles: [],
  subscriptions: {},
  messages: {},
  catalog,
  sourceIDs: catalog.map((s) => s.id),
  order: catalog.map((s) => 'source:' + s.id),
  widgets: sample.dashboard.widgets,
  saved: [],
  importable: ['credits'],
  refreshable: [],
  pending: [],
  needsAuth: [],
  interval: 30,
  threshold: 0,
  problems: [],
  customPrices: {},
  usageRevision: 0,
}
const browser = await webkit.launch()
try {
  const page = await browser.newPage({
    viewport: { width: 380, height: 560 },
    colorScheme: 'dark',
    locale: 'zh-CN',
  })
  page.setDefaultTimeout(5000)
  const errors = []
  page.on('pageerror', (e) => errors.push(e.message))
  await page.route('**/*', (route) => {
    const path = new URL(route.request().url()).pathname
    return route.fulfill({ path: 'dist' + (path === '/' ? '/index.html' : path) })
  })
  await page.addInitScript(
    ({ state, report }) => {
      window.events = {}
      window.reports = 0
      window.__TAURI_INTERNALS__ = {
        transformCallback: (fn) => fn,
        invoke: async (cmd, { input, event, handler, page, height }) => {
          if (cmd === 'panel_layout') { window.layout = { page, height }; return }
          if (cmd === 'dismiss') { window.dismissed = true; return }
          if (cmd === 'plugin:event|listen') return (window.events[event] = handler)
          if (cmd === 'usage_report') {
            window.reports++
            return report
          }
          if (input.op === 'state') return JSON.stringify(state)
          if (input.op === 'saveToken') {
            window.accepted = input.id === 'credits' && input.token === 'test-only-token'
            return '{}'
          }
          window.command = input
          if (input.op === 'importLegacy') {
            state.saved = state.refreshable = [input.id]
            state.importable = []
          }
          if (input.op === 'interval') state.interval = input.value
          if (input.op === 'pin') state.pin = { item: input.id, window: input.target }
          if (input.op === 'price') {
            state.customPrices[input.id] = {
              standard: input.standard.map((n) => (n === '' ? null : Number(n) * 10000)),
            }
            state.usageRevision++
          }
          return '{}'
        },
      }
    },
    { state, report },
  )
  await page.goto('https://tokentray.test/')
  const click = (name) => page.getByRole('button', { name, exact: true }).first().click()
  const shot = async (name) => {
    await page.waitForFunction(() =>
      [...document.querySelectorAll('.chart canvas')].every(canvas =>
        Math.abs(canvas.clientWidth - canvas.closest('.chart').clientWidth) <= 1,
      ),
    )
    mkdirSync('test-results', { recursive: true })
    await page.screenshot({ path: 'test-results/' + name + '.png' })
    const overflow = await page.evaluate(() =>
      [...document.querySelectorAll('main *')].filter(el => el.getBoundingClientRect().right > innerWidth + 1)
        .map(el => el.tagName + '.' + el.className),
    )
    assert.deepEqual(overflow, [], name)
  }
  await page.getByText('剩余 22%').waitFor()
  await shot('tray')
  await page.keyboard.press('Escape')
  await page.waitForFunction(() => window.dismissed)
  await click(catalog[0].label)
  await click('菜单栏关注')
  await page.getByText('取消关注').waitFor()
  assert.equal(await page.evaluate(() => window.reports), 0)
  await shot('overview')
  await click('用量分析')
  await page.waitForFunction(() => document.querySelectorAll('canvas').length === 2)
  await page.waitForFunction(() => window.layout.page === 'usage')
  await page.setViewportSize({ width: 1060, height: 640 })
  await shot('usage')
  await page.locator('.chart').first().press('ArrowLeft')
  await page.selectOption('.filters label:nth-child(2) select', models[1].name)
  await page.getByText('513', { exact: true }).waitFor()
  for (const tab of ['柱状图', '折线图', '饼图', '总览']) await click(tab)
  await page.evaluate(() => window.events.hidden())
  await page.waitForFunction(() => !document.querySelector('canvas'))
  await page.evaluate(() => window.events.shown())
  await page.waitForFunction(() => document.querySelectorAll('canvas').length === 2)
  await page.setViewportSize({ width: 760, height: 600 })
  await page.emulateMedia({ colorScheme: 'light' })
  await shot('small')
  await click('模型明细')
  await click('配置')
  await page.getByLabel('未缓存输入标准单价').fill('0.3456')
  await page.getByLabel('缓存读取标准单价').fill('0')
  await page.getByLabel('输出标准单价').fill('')
  await click('保存价格')
  await page.getByText('价格已保存').waitFor()
  const edit = await page.evaluate(() => window.command)
  assert.deepEqual([edit.id, ...edit.standard.slice(0, 3)], [models[1].name, '0.3456', '0', ''])
  await page.getByRole('checkbox').check()
  await page.setViewportSize({ width: 860, height: 620 })
  await shot('prices')
  await click('账号管理')
  await page.waitForFunction(() => window.layout.page === 'accounts')
  await page.setViewportSize({ width: 380, height: 560 })
  await click('导入旧凭据')
  await click('取消')
  assert.notEqual(await page.evaluate(() => window.command?.op), 'importLegacy')
  await click('导入旧凭据')
  await click('确认')
  await page.getByText('已在本机加密保存').waitFor()
  assert.deepEqual(await page.evaluate(() => window.command), { op: 'importLegacy', id: 'credits' })
  await shot('accounts')
  const field = page.locator('input[type=password]')
  await click('更新密钥')
  await field.fill('test-only-token')
  await page.keyboard.press('Escape')
  await page.waitForFunction(() => !document.querySelector('dialog[open]'))
  assert.equal(await field.inputValue(), '')
  await click('更新密钥')
  await shot('token')
  await field.fill('test-only-token')
  await page.evaluate(() => window.events.hidden())
  await page.waitForFunction(() => !document.querySelector('dialog[open]'))
  assert.equal(await field.inputValue(), '')
  await page.evaluate(() => window.events.shown())
  await click('更新密钥')
  await field.fill('test-only-token')
  await click('保存并查询')
  assert.equal(await field.inputValue(), '')
  assert.equal(await page.evaluate(() => window.accepted), true)
  await click('移除')
  await click('取消')
  assert.equal(await page.locator('dialog[open]').count(), 0)
  await click('设置')
  await shot('settings')
  await page.locator('select').first().selectOption('0')
  assert.equal((await page.evaluate(() => window.command)).value, 0)
  await click('用量分析')
  await page.locator('select').first().selectOption('codex-rollout')
  await page.getByText('此时段没有用量记录').waitFor()
  await page.locator('select').first().selectOption('*')
  await page.locator('.metrics .panel', { hasText: '回复轮次' }).getByText('1.03K', { exact: true }).waitFor()
  assert.equal(
    await page.locator('.card strong.big').first().getAttribute('title'),
    (windowData.total + 100).toLocaleString(),
  )
  await page.getByText('未计入：ZCode（无法读取本机记录）').waitFor()
  await click('模型明细')
  await page.getByRole('cell', { name: 'grok-1' }).waitFor()
  await page.emulateMedia({ colorScheme: 'dark' })
  await page.setViewportSize({ width: 1060, height: 640 })
  await click('总览')
  await shot('usage-all')
  await page.emulateMedia({ colorScheme: 'light' })
  await page.setViewportSize({ width: 760, height: 600 })
  await page.evaluate(() => window.events.hidden())
  await page.evaluate(() => window.events.shown())
  await shot('small-all')
  assert.deepEqual(errors, [])
  console.log('WebKit navigation, charts, filters, lifecycle, prices and settings passed')
} finally {
  await browser.close()
}
