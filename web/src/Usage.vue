<script setup lang="ts">
import { computed, defineAsyncComponent, ref, watch } from 'vue'
import { tool, period, model, stamp, state, allTools, type Report, type Model } from './bridge'
import { labels, compact, money, percent, hit, combineWindows } from './usage'
const Charts = defineAsyncComponent(() => import('./Charts.vue'))
const props = defineProps<{ data: Report; active: boolean }>()
defineEmits<{ prices: [model: string] }>()
const periods: Record<string, string> = {
  '1': '最近 1 小时',
  '3': '最近 3 小时',
  '7': '最近 7 小时',
  '24': '最近 24 小时',
  '168': '最近 7 天',
  '720': '最近 30 天',
  today: '今天',
  month: '本月',
}
const tabs = ['总览', '柱状图', '折线图', '饼图', '模型明细']
const tab = ref('总览')

const agent = computed(() => props.data.agent_usage.find((a) => a.source === tool.value))
const range = computed(() => {
  if (tool.value === allTools) {
    const windows = props.data.agent_usage
      .flatMap((a) => [...(a.windows ?? []), ...(a.calendar_windows ?? [])])
      .filter((w) => String(w.hours ?? w.period) === period.value)
    return windows.length ? combineWindows(windows) : undefined
  }
  return [...(agent.value?.windows ?? []), ...(agent.value?.calendar_windows ?? [])].find(
    (w) => String(w.hours ?? w.period) === period.value,
  )
})
const pricing = computed(
  () => agent.value?.pricing_as_of ?? props.data.agent_usage.find((a) => a.pricing_as_of)?.pricing_as_of,
)
const skipped = computed(() =>
  tool.value !== allTools
    ? ''
    : props.data.agent_usage
        .filter((a) => a.error && a.error !== 'no_data')
        .map(
          (a) =>
            a.label +
            '（' +
            (a.error === 'read_error'
              ? '无法读取本机记录'
              : a.error === 'schema_changed'
                ? '日志格式无法识别'
                : '读取失败') +
            '）',
        )
        .join('、'),
)
const selected = computed(() => range.value?.models.find((m) => m.name === model.value))
watch(tool, () => (model.value = ''))
watch(range, (w) => {
  if (w && !selected.value) model.value = ''
})
const trend = computed(() => selected.value?.trend ?? range.value?.trend)
const total = computed(() => selected.value?.tokens ?? range.value?.total ?? 0)
const amount = computed(() => (selected.value ? selected.value.estimated_usd : range.value?.estimated_usd))
const partial = computed(() => !model.value && range.value?.partial && amount.value != null)
const parts = computed(() =>
  labels.map((_, i) => trend.value?.parts.reduce((sum, row) => sum + row[i], 0) ?? 0),
)
const average = computed(() => {
  const h = range.value?.hours
  const daily = h ? h > 24 : period.value === 'month'
  const count = h ? (daily ? h / 24 : h) : (trend.value?.parts.length ?? 1)
  return (daily ? '日均 ' : '每小时 ') + compact(total.value / count)
})
const metrics = computed(() => {
  const t = trend.value!
  const rows: [string, number, string][] = []
  if (t.sessions != null) rows.push(['会话', t.sessions, periods[period.value]])
  rows.push([t.subagent == null ? '用量记录' : '回复轮次', t.records, periods[period.value]])
  if (t.subagent != null) rows.push(['子代理', t.subagent, '已计入总量'])
  labels.forEach((label, i) =>
    rows.push([label, parts.value[i], '占比 ' + percent(parts.value[i] / total.value)]),
  )
  return rows
})
function basis(m: Model) {
  const custom = state.value?.customPrices[m.name]
  return {
    log: '日志费用',
    rates: custom ? '自定义单价' : '内置单价',
    mixed: custom ? '日志与自定义单价' : '日志与单价',
    unpriced: '未计价',
  }[m.basis]
}
</script>
<template>
  <div class="filters row wrap">
    <label
      >工具<select v-model="tool">
        <option :value="allTools">全部工具</option>
        <option v-for="a in data.agent_usage" :key="a.source" :value="a.source">{{ a.label }}</option>
      </select></label
    >
    <label
      >模型<select v-model="model">
        <option value="">全部模型</option>
        <option v-for="m in range?.models" :key="m.name">{{ m.name }}</option>
      </select></label
    >
    <label
      >时段<select v-model="period">
        <option v-for="(p, key) in periods" :key="key" :value="String(key)">{{ p }}</option>
      </select></label
    >
    <button class="flat push" @click="$emit('prices', model || range?.models[0]?.name || '')">
      配置价格 ↗
    </button>
  </div>
  <div class="tabs row" v-if="range?.total">
    <button class="flat" v-for="name in tabs" :key="name" :aria-pressed="tab === name" @click="tab = name">
      {{ name }}
    </button>
  </div>
  <div v-if="!total || !trend || !range" class="empty panel">
    <h2>
      {{
        agent?.error === 'read_error'
          ? '无法读取本机记录'
          : agent?.error === 'schema_changed'
            ? '日志格式无法识别'
            : '此时段没有用量记录'
      }}
    </h2>
    <p>
      {{
        agent?.error === 'read_error'
          ? '请检查日志和缓存目录的访问权限。'
          : '切换工具或时段，或在使用工具后重新扫描。'
      }}
    </p>
    <p v-if="skipped">未计入：{{ skipped }}</p>
  </div>
  <template v-else>
    <div class="metrics" :class="{ eight: metrics.length === 7 }">
      <div class="panel" v-for="[title, n, hint] in metrics" :key="title" :title="n.toLocaleString()">
        <span>{{ title }}</span
        ><strong>{{ compact(n) }}</strong
        ><small>{{ hint }}</small>
      </div>
      <div class="panel" :title="amount ?? ''">
        <span>{{ partial ? '已计价部分' : '预估费用' }}</span>
        <strong class="jade">{{ money(amount) }}</strong
        ><small>美元 · USD</small>
      </div>
    </div>
    <div v-if="tab === '模型明细'" class="panel card">
      <h2>模型明细</h2>
      <table>
        <thead>
          <tr>
            <th>模型</th>
            <th>Token</th>
            <th>占比</th>
            <th>费用依据</th>
            <th>预估费用</th>
            <th>单价</th>
          </tr>
        </thead>
        <tbody>
          <tr v-for="m in selected ? [selected] : range.models" :key="m.name">
            <td>{{ m.name }}</td>
            <td>{{ m.tokens.toLocaleString() }}</td>
            <td>{{ percent(m.tokens / range.total) }}</td>
            <td>{{ basis(m) }}</td>
            <td>{{ money(m.estimated_usd) }}</td>
            <td>
              <button class="flat" v-if="m.name !== 'unknown'" @click="$emit('prices', m.name)">配置</button>
            </td>
          </tr>
        </tbody>
      </table>
      <details>
        <summary>估价依据</summary>
        <p>
          优先采用日志费用，其余请求按自定义或内置单价估算。单次输入超过 272,000 Token
          时优先使用长上下文价格。缺少单价的模型只统计 Token。占比按本时段全部模型计算。
        </p>
      </details>
    </div>
    <div v-else class="charts" :class="{ split: tab === '总览' }">
      <article class="panel card">
        <div class="row">
          <h2>{{ tab === '饼图' ? 'Token 构成' : 'Token 用量' }} · {{ periods[period] }}</h2>
          <small class="push">{{ average }}</small>
        </div>
        <strong class="big" :title="total.toLocaleString()">{{ compact(total) }} <small>Token</small></strong>
        <Charts
          v-if="active"
          :tab="tab"
          :trend="trend"
          :period="range"
          :now="data.generated_at"
          :parts="parts"
          :partial="!!partial"
        />
      </article>
      <article v-if="tab === '总览'" class="panel card">
        <h2>缓存命中率</h2>
        <div class="row">
          <strong class="big">{{ percent(hit(parts)) }}</strong>
          <small v-if="trend.write_usd != null && Number(amount) > 0"
            >缓存写入费用占比 {{ percent(Number(trend.write_usd) / Number(amount)) }}</small
          >
        </div>
        <Charts
          v-if="active"
          tab="缓存"
          :trend="trend"
          :period="range"
          :now="data.generated_at"
          :parts="parts"
        />
      </article>
    </div>
    <p class="warning" v-if="partial">仅汇总已计价的模型，缺少单价的模型仅统计 Token。</p>
    <p class="warning" v-if="skipped">未计入：{{ skipped }}</p>
    <div class="row wrap footnote">
      <small
        >本机日志 · 可能包含多个账号<span v-if="trend.first"
          >　{{ stamp(trend.first) }} — {{ stamp(trend.last) }}</span
        ></small
      >
      <small class="push">内置价格 {{ pricing }} · 估算仅供参考</small>
    </div>
  </template>
</template>
