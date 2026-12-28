<script setup lang="ts">
import { computed, ref, watch } from 'vue'
import { act, preferredModel, type Report, type State } from './bridge'
const props = defineProps<{ data: Report; s: State }>()
const labels = ['未缓存输入', '缓存读取', '输出', '缓存写入', '缓存写入 · 1 小时']
const models = computed(() => {
  const seen = props.data.agent_usage.flatMap((a) =>
    [...a.windows, ...(a.calendar_windows ?? [])].flatMap((w) => w.models.map((m) => m.name)),
  )
  return [
    ...new Set([...seen, ...Object.keys(props.s.customPrices), ...Object.keys(props.data.builtin_prices)]),
  ].filter((m) => m !== 'unknown')
})
const model = ref(models.value.includes(preferredModel.value) ? preferredModel.value : models.value[0])
const filter = ref('')
const filtered = computed(() =>
  models.value.filter((m) => m.toLowerCase().includes(filter.value.trim().toLowerCase())),
)
const standard = ref<string[]>([])
const long = ref<string[]>([])
const extended = ref(false)
const saved = ref('')
function fields(rates?: (number | null)[] | null) {
  return labels.map((_, i) => (rates?.[i] == null ? '' : String(rates[i]! / 10000)))
}
function fill() {
  const price = props.s.customPrices[model.value] ?? props.data.builtin_prices[model.value]
  standard.value = fields(price?.standard)
  long.value = fields(price?.long)
  extended.value = !!price?.long
}
watch(
  model,
  () => {
    saved.value = ''
    fill()
  },
  { immediate: true },
)
async function save(reset = false) {
  const id = model.value
  if (
    (await act(reset ? 'resetPrice' : 'price', {
      id,
      standard: standard.value,
      long: extended.value ? long.value : undefined,
    })) &&
    model.value === id
  ) {
    fill()
    saved.value = reset ? '已恢复默认' : '价格已保存'
  }
}
</script>
<template>
  <div class="panel pricing">
    <aside>
      <input type="search" aria-label="搜索模型" placeholder="搜索模型" v-model="filter" />
      <div class="modelList">
        <button v-for="m in filtered" class="flat" :key="m" :aria-pressed="model === m" @click="model = m">
          {{ m }}<small v-if="s.customPrices[m]">自定义</small
          ><small v-else-if="!data.builtin_prices[m]">未计价</small>
        </button>
        <p v-if="!filtered.length">没有匹配的模型</p>
      </div>
    </aside>
    <form class="card" @input="saved = ''" @submit.prevent="save()">
      <div class="row wrap">
        <h2>{{ model }}</h2>
        <small>{{
          s.customPrices[model] ? '自定义单价' : data.builtin_prices[model] ? '内置单价' : '未设置'
        }}</small>
      </div>
      <p>美元 / 百万 Token。留空表示未定价，填 0 表示免费，支持四位小数。</p>
      <label
        ><input type="checkbox" v-model="extended" />单独设置长上下文价格（输入超过 272,000 Token）</label
      >
      <table class="rates">
        <thead>
          <tr>
            <th>计费项</th>
            <th>标准</th>
            <th v-if="extended">长上下文</th>
          </tr>
        </thead>
        <tbody>
          <tr v-for="(label, i) in labels" :key="label">
            <td>{{ label }}</td>
            <td>
              <input
                v-model="standard[i]"
                inputmode="decimal"
                maxlength="16"
                :aria-label="label + '标准单价'"
                placeholder="未设置"
              />
            </td>
            <td v-if="extended">
              <input
                v-model="long[i]"
                inputmode="decimal"
                maxlength="16"
                :aria-label="label + '长上下文单价'"
                placeholder="未设置"
              />
            </td>
          </tr>
        </tbody>
      </table>
      <div class="row">
        <button class="primary">保存价格</button>
        <button type="button" :disabled="!s.customPrices[model]" @click="save(true)">恢复默认</button>
        <span role="status">{{ saved }}</span>
      </div>
      <small class="footnote"
        >日志已记录费用时优先采用日志值。修改仅影响本机历史与后续用量的估算，实际费用以平台账单为准。</small
      >
    </form>
  </div>
</template>
