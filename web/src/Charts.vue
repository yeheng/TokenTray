<script setup lang="ts">
import { ref, onMounted, onBeforeUnmount, watch } from 'vue'
import { init, use, connect, disconnect, type ECharts, type EChartsCoreOption } from 'echarts/core'
import { BarChart, LineChart, PieChart } from 'echarts/charts'
import { GridComponent, TooltipComponent, LegendComponent, TitleComponent } from 'echarts/components'
import { CanvasRenderer } from 'echarts/renderers'
import { labels, compact, hit, money, percent } from './usage'
import { stamp, type Trend, type Period } from './bridge'
use([
  BarChart,
  LineChart,
  PieChart,
  GridComponent,
  TooltipComponent,
  LegendComponent,
  TitleComponent,
  CanvasRenderer,
])
const props = defineProps<{
  tab: string
  trend: Trend
  period: Period
  now: number
  parts: number[]
  partial?: boolean
}>()
const host = ref<HTMLElement>()
const description = ref('')
const dark = matchMedia('(prefers-color-scheme: dark)')
let chart: ECharts
let observer: ResizeObserver
let index = 0
function draw() {
  const { tab, trend, period, now, parts } = props
  const rows = trend.parts
  const cache = tab === '缓存'
  const pie = tab === '饼图'
  const costs = trend.costs
  const css = getComputedStyle(host.value!)
  const color = (key: string) => css.getPropertyValue('--' + key).trim()
  const [jade, blue, gold, purple, cost] = ['jade', 'blue', 'gold', 'purple', 'cost'].map(color)
  const muted = color('muted')
  const step = ((period.hours ?? 0) * 3600000) / rows.length
  const dates = rows.map((_, i) => period.bucket_starts?.[i] ?? now - (rows.length - i) * step)
  const daily = period.period === 'month' || step >= 86400000
  const ticks = dates.map((ms) =>
    new Date(ms).toLocaleString(
      'zh-CN',
      daily ? { month: 'numeric', day: 'numeric' } : { hour: '2-digit', minute: '2-digit' },
    ),
  )
  const axis = {
    type: 'value',
    splitNumber: 4,
    axisLabel: { color: muted, fontSize: 10, formatter: compact },
    splitLine: { lineStyle: { color: color('rule') } },
  }
  const options: EChartsCoreOption = {
    animation: false,
    color: [jade, blue, gold, purple, cost],
    textStyle: { fontFamily: '-apple-system, sans-serif' },
    legend: {
      top: 3,
      itemGap: 11,
      itemWidth: 10,
      itemHeight: 9,
      selectedMode: false,
      textStyle: { fontSize: 11, color: muted },
    },
    tooltip: {
      trigger: pie ? 'item' : 'axis',
      confine: true,
      renderMode: 'richText',
      backgroundColor: color('surface'),
      textStyle: { color: color('ink'), fontSize: 12 },
      borderColor: color('rule'),
      formatter: pie
        ? '{b}  {c} ({d}%)'
        : (points: { dataIndex: number }[]) => readout(points[0]?.dataIndex ?? 0),
    },
  }
  function readout(i: number) {
    if (pie) return labels[i] + '  ' + parts[i].toLocaleString()
    const row = rows[i]
    const lines = [stamp(dates[i]) + ' – ' + stamp(dates[i + 1] ?? now)]
    if (cache) lines.push('缓存命中率  ' + percent(hit(row)))
    else {
      labels.forEach((label, j) => lines.push(label + '  ' + row[j].toLocaleString()))
      if (costs) lines.push((props.partial ? '已计价部分' : '预估费用') + '  ' + money(costs[i]))
    }
    return lines.join('\n')
  }
  if (pie) {
    options.title = {
      text: percent(hit(parts)),
      subtext: '缓存命中率',
      left: 'center',
      top: '47%',
      textStyle: { color: jade, fontSize: 18 },
      subtextStyle: { color: muted },
    }
    options.series = [
      {
        type: 'pie',
        radius: ['37%', '71%'],
        center: ['50%', '56%'],
        label: { formatter: '{b}  {d}%', color: muted },
        data: parts.map((value, i) => ({ value, name: labels[i] })),
      },
    ]
  } else {
    const rates = rows.map((row) => (Number.isFinite(hit(row)) ? Number((hit(row) * 100).toFixed(2)) : null))
    const valid = rates.filter((v) => v != null)
    options.grid = { top: 48, left: 4, bottom: 6, right: 6, containLabel: true }
    options.xAxis = {
      type: 'category',
      data: ticks,
      axisTick: { show: false },
      axisLine: { show: false },
      axisLabel: { color: muted, hideOverlap: true, fontSize: 11, margin: 14 },
    }
    const gap = Math.max(1, Math.ceil((100 - Math.min(100, ...valid)) / 4))
    options.yAxis = cache
      ? [
          {
            ...axis,
            min: 100 - gap * 4,
            interval: gap,
            max: 100,
            axisLabel: { color: muted, formatter: '{value}%' },
          },
        ]
      : [
          axis,
          ...(costs
            ? [
                {
                  ...axis,
                  splitLine: { show: false },
                  axisLabel: { fontSize: 10, color: cost, formatter: (n: number) => '$' + compact(n) },
                },
              ]
            : []),
        ]
    options.series = cache
      ? [
          {
            type: 'line',
            name: '缓存命中率',
            data: rates,
            symbol: 'circle',
            symbolSize: 5,
            areaStyle: { opacity: 0.07 },
            showAllSymbol: true,
          },
        ]
      : [
          ...labels.map((name, i) => ({
            name,
            type: tab === '折线图' ? 'line' : 'bar',
            stack: tab === '折线图' ? undefined : 'tokens',
            symbolSize: 4,
            barMaxWidth: 26,
            data: rows.map((row) => row[i]),
          })),
          ...(costs
            ? [
                {
                  type: 'line',
                  name: props.partial ? '已计价部分' : '预估费用',
                  yAxisIndex: 1,
                  symbol: 'circle',
                  symbolSize: 5,
                  data: costs.map(Number),
                },
              ]
            : []),
        ]
  }
  chart.setOption(options, true)
  const totals = rows.map((row) => row.reduce((a, b) => a + b, 0))
  index = pie
    ? 0
    : tab === '柱状图' || tab === '折线图'
      ? totals.indexOf(Math.max(...totals))
      : rows.length - 1
  description.value = readout(index)
  if (chart.group) disconnect(chart.group)
  chart.group = tab === '总览' || cache ? 'usage' : ''
  if (chart.group) connect(chart.group)
  function highlight(delta: number) {
    index = Math.min(pie ? 3 : rows.length - 1, Math.max(0, index + delta))
    description.value = readout(index)
    chart.dispatchAction({ type: 'showTip', seriesIndex: 0, dataIndex: index })
  }
  host.value!.onfocus = () => highlight(0)
  host.value!.onkeydown = (e) => {
    if (e.key === 'ArrowRight' || e.key === 'ArrowLeft') {
      e.preventDefault()
      highlight(e.key === 'ArrowRight' ? 1 : -1)
    }
    if (e.key === 'Escape') chart.dispatchAction({ type: 'hideTip' })
  }
}
onMounted(() => {
  chart = init(host.value!)
  draw()
  observer = new ResizeObserver(() => chart.resize())
  observer.observe(host.value!)
  dark.addEventListener('change', draw)
})
watch(() => [props.tab, props.trend, props.period], draw, { flush: 'post' })
onBeforeUnmount(() => {
  observer.disconnect()
  dark.removeEventListener('change', draw)
  if (chart.group) disconnect(chart.group)
  chart.dispose()
})
</script>
<template>
  <div
    class="chart"
    ref="host"
    tabindex="0"
    role="group"
    :aria-label="tab + '，使用左右方向键查看数据'"
    @blur="chart.dispatchAction({ type: 'hideTip' })"
  ></div>
  <span class="sr" aria-live="polite">{{ description }}</span>
</template>
