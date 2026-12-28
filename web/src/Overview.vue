<script setup lang="ts">
import { computed, ref, watch, nextTick } from 'vue'
import { act, busy, local, providers, stamp, time, type State } from './bridge'
import Icon from './Icon.vue'
const props = defineProps<{ s: State }>()
const detail = defineModel<string>('detail', { required: true })
defineEmits(['accounts', 'usage', 'connect'])
function closeMenu(event: KeyboardEvent) {
  if (!menu.value) return
  event.preventDefault()
  menu.value = ''
}
function drag(event: DragEvent, id: string) {
  dragging.value = id
  event.dataTransfer?.setData('text/plain', id)
}
const dragging = ref('')
const menu = ref('')
const remaining = (used: number) => Math.min(100, Math.max(0, 100 - used))
function label(used: number) {
  const value = remaining(used)
  return (value > 0 && value < 0.1 ? '<0.1' : Number(value.toFixed(1))) + '%'
}
function reset(ms: number) {
  return (
    new Date(ms).toLocaleString('zh-CN', {
      month: 'numeric',
      day: 'numeric',
      hour: '2-digit',
      minute: '2-digit',
    }) + ' 重置'
  )
}
const items = computed(() => {
  const s = props.s
  const now = Date.now()
  return s.order.map((key) => {
    const [kind, id] = key.split(':')
    if (kind === 'profile') {
      const profile = s.profiles.find((p) => p.id === id)!
      const sub = s.subscriptions[id]
      const stale = !sub?.observedAt || now - sub.observedAt >= 600000
      return {
        key,
        id,
        title: providers[profile.provider] + ' · ' + profile.name,
        info: '独立登录 · ' + providers[profile.provider] + ' CLI',
        fetched: sub?.fetchedAt,
        action: profile.expired ? 'login' : 'query',
        button: profile.expired ? '重新登录' : '刷新',
        disabled: busy(id),
        message: sub?.status === 'ok' ? '' : (s.messages[id] ?? '刷新查看订阅额度'),
        rows: (sub?.status === 'ok' ? (sub.windows ?? []) : []).map((w) => {
          const expired = w.reset && w.reset * 1000 <= now
          return {
            id: w.id,
            title: w.title,
            used: expired ? undefined : w.used,
            primary: '已重置',
            stale,
            text: w.reset && !expired ? reset(w.reset * 1000) : '',
            observed: sub.observedAt,
            origin: w.derived ? '本地计算' : '平台报告',
          }
        }),
      }
    }
    const src = s.catalog.find((a) => a.id === id)!
    const connect = id !== local && (!s.saved.includes(id) || s.needsAuth.includes(id))
    const scope =
      id === local
        ? '本机记录，不区分账号'
        : src.scope === 'personal'
          ? '个人'
          : src.scope === 'organization'
            ? '组织'
            : '范围未核实'
    return {
      key,
      id,
      title: src.label,
      info: [src.host ?? '~/.codex/sessions', scope, id + ' · v' + src.adapterVersion].join('  /  '),
      fetched: src.fetchedAt,
      console: src.consoleUrl,
      action: connect ? 'connect' : 'fetch',
      button: connect ? (src.loginUrl ? '登录' : '设置密钥') : '刷新',
      disabled:
        src.fetching || s.pending.includes(id) || (!connect && id !== local && !s.refreshable.includes(id)),
      message: src.fetching
        ? '正在读取…'
        : src.retryAt && src.retryAt > now
          ? '查询频繁，' + time(src.retryAt) + ' 后可重试'
          : src.message,
      rows: s.widgets
        .filter((w) => w.source === id)
        .map((w) => {
          const b = src.balances.find((b) => b.id === w.balance)
          const expired = b?.resetsAt && b.resetsAt <= now
          return {
            id: w.balance,
            title: w.title,
            used: expired || w.state === 'no_data' ? undefined : b?.measure?.pct,
            primary: expired ? '已重置' : w.primary,
            stale: w.state === 'stale',
            text: expired ? '' : [w.secondary, w.freshness].filter(Boolean).join(' · '),
            observed: b?.observedAt,
            origin: b?.confidence === 'derived' ? '本地计算' : id === local ? '日志记录' : '平台报告',
          }
        }),
    }
  })
})
function move(id: string, target: string) {
  if (id && target && id !== target) act('move', { id, target })
  menu.value = ''
}
watch(
  detail,
  async (id) => {
    await nextTick()
    document.getElementById(id)?.scrollIntoView({ block: 'nearest' })
  },
  { immediate: true },
)
</script>
<template>
  <div v-if="!items.length" class="panel empty">
    <Icon name="overview" />
    <h2>添加第一个额度来源</h2>
    <p>连接订阅账号或添加余额来源，也可以直接查看本机 Token 用量。</p>
    <div class="row">
      <button class="primary" @click="$emit('accounts')"><Icon name="plus" />添加账号或来源</button>
      <button @click="$emit('usage')">查看本机用量</button>
    </div>
  </div>
  <div v-else class="stack" @keydown.esc="closeMenu">
    <article
      class="panel card"
      v-for="(item, i) in items"
      :key="item.key"
      :id="item.key"
      @dragover.prevent
      @drop.prevent="move(dragging, item.key)"
      @contextmenu.prevent="menu = item.key"
    >
      <div class="row">
        <button
          v-if="items.length > 1"
          class="flat grip"
          draggable="true"
          title="拖动排序或点击调整顺序"
          aria-label="调整顺序"
          @dragstart="drag($event, item.key)"
          @dragend="dragging = ''"
          @click="menu = menu === item.key ? '' : item.key"
        >
          ⠿
        </button>
        <button
          class="flat title"
          :aria-expanded="detail === item.key"
          @click="detail = detail === item.key ? '' : item.key"
        >
          {{ item.title }}<Icon v-if="s.pin?.item === item.key" name="pin" /><Icon
            :name="detail === item.key ? 'up' : 'down'"
          />
        </button>
        <div class="push row" v-if="menu === item.key">
          <button :disabled="!i" @click="move(item.key, s.order[i - 1])">上移</button>
          <button :disabled="i === items.length - 1" @click="move(item.key, s.order[i + 1])">下移</button>
          <button class="flat" @click="menu = ''" aria-label="结束排序"><Icon name="close" /></button>
        </div>
        <small class="push" v-if="!menu && item.fetched">{{ time(item.fetched) }} 读取</small>
        <button
          v-if="menu !== item.key"
          :class="{ push: !item.fetched || menu !== '' }"
          :disabled="item.disabled"
          @click="item.action === 'connect' ? $emit('connect', item.id) : act(item.action, { id: item.id })"
        >
          <Icon v-if="item.button === '刷新'" name="refresh" />{{ item.button }}
        </button>
      </div>
      <p v-if="item.message">{{ item.message }}</p>
      <div class="row details" v-if="detail === item.key">
        <small>{{ item.info }}<br />最近读取　{{ stamp(item.fetched) }}</small>
        <button class="push" v-if="item.console" @click="act('console', { id: item.id })">
          打开平台控制台 ↗
        </button>
      </div>
      <div class="meters">
        <div v-for="r in item.rows" :key="r.id" :class="{ stale: r.stale }">
          <div class="row" :title="r.used != null ? '已用 ' + r.used + '%' : undefined">
            <span>{{ r.title }}</span
            ><small v-if="r.stale">数据陈旧</small>
            <strong
              v-if="r.used != null"
              class="push"
              :class="{ warning: r.used >= 70, critical: r.used >= 90 }"
              >{{ r.used >= 100 ? '已耗尽' : '剩余' }} {{ label(r.used) }}</strong
            >
            <strong v-else class="push">{{ r.primary }}</strong>
          </div>
          <div
            v-if="r.used != null"
            class="meter"
            :class="{ warning: r.used >= 70, critical: r.used >= 90 }"
            :style="{ '--amount': remaining(r.used) + '%' }"
          ></div>
          <small
            ><span v-if="r.used != null && r.used > 100">已用 {{ r.used }}%　</span>{{ r.text }}</small
          >
          <div v-if="detail === item.key" class="row details">
            <small>{{ r.origin }} · 观测于 {{ stamp(r.observed) }}</small>
            <button v-if="s.pin?.item === item.key && s.pin.window === r.id" @click="act('unpin')">
              取消关注
            </button>
            <button v-else @click="act('pin', { id: item.key, target: r.id })">菜单栏关注</button>
          </div>
        </div>
      </div>
    </article>
    <button class="flat" @click="$emit('accounts')"><Icon name="plus" />添加账号或来源</button>
  </div>
</template>
