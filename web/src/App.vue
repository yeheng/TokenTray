<script setup lang="ts">
import { computed, ref, watch, onMounted } from 'vue'
import { invoke } from '@tauri-apps/api/core'
import { listen } from '@tauri-apps/api/event'
import { state, report, error, act, update, loadUsage, time, tool, preferredModel, allTools } from './bridge'
import Icon from './Icon.vue'
import Overview from './Overview.vue'
import Accounts from './Accounts.vue'
import Usage from './Usage.vue'
import Prices from './Prices.vue'

const pages = {
  overview: '额度概览',
  usage: '用量分析',
  prices: '模型价格',
  accounts: '账号管理',
  settings: '设置',
}
const compact = { overview: '概览', usage: '用量', prices: '价格', accounts: '账号', settings: '设置' }
const page = ref<keyof typeof pages>('overview')
const detail = ref('')
const active = ref(true)
const visible = ref(!document.hidden)
const showing = computed(() => active.value && visible.value)
const intervals: Record<number, string> = { 0: '关闭', 10: '10 秒', 30: '30 秒', 60: '1 分钟', 300: '5 分钟' }
const agent = computed(() => report.value?.agent_usage.find((a) => a.source === tool.value))
const updated = computed(() =>
  page.value === 'usage'
    ? tool.value === allTools
      ? report.value?.agent_usage.reduce((n, a) => Math.max(n, a.fetched_at ?? 0), 0) || undefined
      : agent.value?.fetched_at
    : state.value?.updated,
)
const scanning = computed(() => page.value === 'usage' && state.value?.scanning)
const dialog = ref<HTMLDialogElement>()
const field = ref<HTMLInputElement>()
const credentialID = ref('')
const source = computed(() => state.value?.catalog.find(a => a.id === credentialID.value))
function connect(id: string) {
  const entry = state.value?.catalog.find(a => a.id === id)
  if (entry?.loginUrl) return act('connect', { id })
  if (!entry?.secretLabel) return
  credentialID.value = id
  dialog.value?.showModal()
  field.value?.focus()
}
function clearToken() {
  if (field.value) field.value.value = ''
  credentialID.value = ''
  dialog.value?.close()
}
function saveToken() {
  if (!source.value || !field.value?.reportValidity()) return
  act('saveToken', { id: source.value.id, token: field.value.value })
  clearToken()
}
watch(showing, shown => { if (!shown) clearToken() })
function refresh() {
  if (page.value === 'usage') act('scan', { id: tool.value && tool.value !== allTools ? tool.value : undefined })
  else if (page.value === 'overview') act('refresh')
}
function prices(model: string) {
  preferredModel.value = model
  page.value = 'prices'
}
function setting(op: string, event: Event) {
  act(op, { value: Number((event.target as HTMLSelectElement).value) })
}
watch(
  () => state.value?.detailID,
  (id) => {
    if (id) {
      page.value = 'overview'
      detail.value = id
      act('handled')
    }
  },
)
watch(
  () =>
    showing.value && (page.value === 'usage' || page.value === 'prices')
      ? state.value?.usageRevision
      : undefined,
  (revision) => {
    if (revision !== undefined) loadUsage()
  },
)
function layout() {
  if (!state.value) return
  const height =
    document.querySelector('header')!.offsetHeight + document.querySelector<HTMLElement>('.content')!.offsetHeight
  invoke('panel_layout', { page: page.value, height }).catch((e) => (error.value = String(e)))
}
watch(page, layout, { flush: 'post' })
watch(page, () => {
  error.value = ''
  document.querySelector('main')?.scrollTo(0, 0)
})
onMounted(async () => {
  document.addEventListener('visibilitychange', () => {
    visible.value = !document.hidden
    if (showing.value) update()
  })
  window.addEventListener('keydown', (e) => {
    if (e.key === 'Escape' && !e.defaultPrevented && !document.querySelector('dialog[open]')) {
      invoke('dismiss').catch((e) => (error.value = String(e)))
      return
    }
    if (
      e.target instanceof HTMLInputElement ||
      e.target instanceof HTMLSelectElement ||
      e.metaKey ||
      e.ctrlKey ||
      e.altKey
    )
      return
    if (e.key.toLowerCase() === 'r' && !scanning.value) refresh()
  })
  try {
    await listen('changed', () => {
      if (showing.value) update()
    })
    await listen('shown', () => {
      active.value = true
      update()
    })
    await listen('hidden', () => {
      active.value = false
      detail.value = ''
    })
  } catch (e) {
    error.value = String(e)
  }
  await update()
  // Hidden WebKit views can defer ResizeObserver until the panel is visible.
  layout()
  new ResizeObserver(layout).observe(document.querySelector<HTMLElement>('.content')!)
})
</script>
<template>
  <header>
    <div class="brand"><Icon name="logo" />TokenTray</div>
    <nav aria-label="主导航">
      <button
        v-for="(title, key) in pages"
        :key="key"
        :aria-label="title"
        :aria-current="key === page ? 'page' : undefined"
        @click="page = key"
      >
        <Icon :name="key" /><span class="full">{{ title }}</span><span class="short">{{ compact[key] }}</span>
      </button>
    </nav>
  </header>
  <main>
    <section class="content" :class="page">
      <div class="row heading">
        <h1>{{ pages[page] }}</h1>
        <template v-if="page === 'overview' || page === 'usage'">
          <small v-if="scanning">正在扫描本机记录…</small>
          <small v-else-if="state"
            >{{ updated ? time(updated) + ' 更新 · ' : ''
            }}{{
              state.interval
                ? '每 ' + (intervals[state.interval] ?? state.interval + ' 秒') + ' 刷新'
                : '自动刷新已关闭'
            }}</small
          >
          <button :disabled="scanning" @click="refresh" title="刷新 (R)">
            <Icon name="refresh" />{{ page === 'usage' ? '重新扫描' : '刷新额度' }}
          </button>
        </template>
      </div>
      <div v-if="error" class="notice row" role="alert">
        {{ error
        }}<button class="flat" aria-label="关闭提示" @click="error = ''"><Icon name="close" /></button>
      </div>
      <template v-if="state">
        <div class="notice" v-for="message in state.problems" :key="message" role="status">{{ message }}</div>
        <Overview
          v-if="page === 'overview'"
          :s="state"
          v-model:detail="detail"
          @connect="connect"
          @accounts="page = 'accounts'"
          @usage="page = 'usage'"
        />
        <Accounts v-else-if="page === 'accounts'" :s="state" @connect="connect" />
        <div v-else-if="page === 'settings'" class="panel list">
          <label class="row"
            ><span
              ><b>自动刷新</b
              ><small>本机记录按设定间隔扫描。远端查询遵循平台的最小间隔与限流规则。</small></span
            >
            <select :value="state.interval" @change="setting('interval', $event)">
              <option v-if="!intervals[state.interval]" :value="state.interval">
                {{ state.interval }} 秒
              </option>
              <option v-for="n in [10, 30, 60, 300, 0]" :key="n" :value="n">{{ intervals[n] }}</option>
            </select>
          </label>
          <label class="row"
            ><span
              ><b>额度提醒</b><small>用量达到所选比例时通过 macOS 通知提醒，点击通知可查看来源。</small></span
            >
            <select
              :value="state.threshold"
              :disabled="state.requestingAlerts"
              @change="setting('threshold', $event)"
            >
              <option value="0">关闭</option>
              <option value="70">已用 70%</option>
              <option value="90">已用 90%</option>
            </select>
          </label>
          <div class="row">
            <span
              ><b>菜单栏关注</b
              ><small>{{
                state.pin
                  ? '已固定一个额度窗口，可在额度概览中更换。'
                  : '优先显示首个订阅账号，其次显示有读数的来源。'
              }}</small></span
            >
            <button v-if="state.pin" @click="act('unpin')">取消关注</button
            ><button v-else @click="page = 'overview'">查看额度</button>
          </div>
          <div class="row">
            <span><b>TokenTray</b><small>收起面板后，菜单栏与后台刷新继续运行。</small></span
            ><button @click="act('quit')">退出 TokenTray</button>
          </div>
        </div>
        <div v-else-if="!report" class="empty" role="status">正在汇总本机记录…</div>
        <Usage v-else-if="page === 'usage'" :data="report" :active="showing" @prices="prices" />
        <Prices v-else :data="report" :s="state" />
      </template>
    </section>
  </main>
  <dialog ref="dialog" class="token" aria-labelledby="credential-title" @cancel.prevent="clearToken">
    <h2 id="credential-title">{{ source?.label }}</h2>
    <p>凭据在本机加密保存，启动时自动解锁。请优先使用只读权限。</p>
    <label>{{ source?.secretLabel }}
      <input ref="field" type="password" autocomplete="off" autocapitalize="off" spellcheck="false"
        required maxlength="4096" pattern="[!-~]+" title="请填写不含空格的 API Token"
        @keydown.enter.prevent="saveToken" />
    </label>
    <div class="row">
      <button class="push" @click="clearToken">取消</button>
      <button class="primary" @click="saveToken">保存并查询</button>
    </div>
  </dialog>
</template>
