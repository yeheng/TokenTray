<script setup lang="ts">
import { computed, ref } from 'vue'
import { act, busy, local, providers, type State } from './bridge'
defineEmits<{ connect: [id: string] }>()
const props = defineProps<{ s: State }>()
const choice = ref('codex')
const name = ref('')
const automatic = ref(false)
const editing = ref('')
const draft = ref('')
const sending = ref(false)
const sources = computed(() => props.s.catalog.filter((a) => props.s.sourceIDs.includes(a.id)))
const available = computed(() => props.s.catalog.filter((a) => !props.s.sourceIDs.includes(a.id)))
const source = computed(() => available.value.find((a) => a.id === choice.value))
function edit(id: string, name: string) {
  editing.value = id
  draft.value = name
}
async function rename(id: string) {
  if (await act('rename', { id, name: draft.value })) editing.value = ''
}
async function add() {
  sending.value = true
  const ok = source.value
    ? await act('add', { id: choice.value })
    : await act('create', { provider: choice.value, name: name.value, enabled: automatic.value })
  if (ok) {
    name.value = ''
    choice.value = 'codex'
    automatic.value = false
  }
  sending.value = false
}
const dialog = ref<HTMLDialogElement>()
const pending = ref({ op: '', id: '', message: '' })
function confirmAction(op: string, id: string, message: string) {
  pending.value = { op, id, message }
  dialog.value?.showModal()
}
</script>
<template>
  <form class="panel card" @submit.prevent="add">
    <h2>添加账号或来源</h2>
    <div class="row wrap fields">
      <select aria-label="平台" v-model="choice">
        <optgroup label="订阅登录">
          <option v-for="(label, key) in providers" :value="key" :key="key">{{ label }}</option>
        </optgroup>
        <optgroup v-if="available.length" label="其他来源">
          <option v-for="a in available" :value="a.id" :key="a.id">{{ a.label }}</option>
        </optgroup>
      </select>
      <template v-if="!source">
        <input aria-label="账号备注" v-model="name" placeholder="账号备注，如工作账号" required />
        <label><input type="checkbox" v-model="automatic" />每 5 分钟查询</label>
      </template>
      <button class="primary push" :disabled="sending">
        {{ source ? '添加来源' : '登录 ' + providers[choice] }}
      </button>
    </div>
    <small>{{
      !source
        ? '登录会打开浏览器。每个账号使用独立的 CLI 目录，终端中的登录保持不变。'
        : source.id === local
          ? '读取本机 Codex 日志中的额度，无法区分登录账号。'
          : source.loginUrl
            ? '添加后在独立窗口登录，仅保存该平台声明的 Cookie。'
            : '添加后设置 API Token，凭据仅在本机加密保存。'
    }}</small>
  </form>
  <h2 class="section">订阅账号</h2>
  <div v-if="s.profiles.length" class="panel list">
    <div v-for="p in s.profiles" :key="p.id" class="row wrap">
      <form v-if="editing === p.id" class="row" @submit.prevent="rename(p.id)">
        <input v-model="draft" @keydown.esc.stop="editing = ''" aria-label="新备注" required /><button>保存</button
        ><button type="button" @click="editing = ''">取消</button>
      </form>
      <template v-else>
        <div>
          <b>{{ providers[p.provider] }} · {{ p.name }}</b>
          <small>{{
            s.subscriptions[p.id]?.status === 'ok'
              ? '已连接'
              : (s.messages[p.id] ?? (p.expired ? '登录已失效' : p.connected ? '已连接' : '未登录'))
          }}</small>
        </div>
        <label class="push"
          ><input
            type="checkbox"
            :checked="p.automatic"
            :disabled="busy(p.id)"
            @change="act('automatic', { id: p.id, enabled: !p.automatic })"
          />每 5 分钟查询</label
        >
        <button
          :disabled="busy(p.id)"
          @click="edit(p.id, p.name)"
        >
          改名
        </button>
        <button :disabled="busy(p.id)" @click="act('login', { id: p.id })">
          {{ p.connected ? '重新登录' : '登录' }}
        </button>
        <button
          class="danger"
          :disabled="busy(p.id)"
          @click="confirmAction('remove', p.id, '移除 ' + p.name + ' 并退出其独立登录？')"
        >
          移除
        </button>
      </template>
    </div>
  </div>
  <p v-else>尚未连接订阅账号。</p>
  <h2 class="section">其他来源</h2>
  <div v-if="sources.length" class="panel list">
    <div class="row wrap" v-for="a in sources" :key="a.id">
      <div>
        <b>{{ a.label }}</b
        ><small>{{
          a.id === local
            ? '本机日志'
            : s.needsAuth.includes(a.id)
              ? '请重新授权'
              : s.saved.includes(a.id)
                ? '已在本机加密保存'
                : '等待授权'
        }}</small>
      </div>
      <template v-if="a.id !== local">
        <button
          class="push"
          :disabled="a.fetching || s.pending.includes(a.id)"
          @click="$emit('connect', a.id)"
        >
          {{
            a.loginUrl
              ? s.saved.includes(a.id)
                ? '重新登录'
                : '网页登录'
              : s.saved.includes(a.id)
                ? '更新密钥'
                : '设置密钥'
          }}
        </button>
        <button
          v-if="s.importable.includes(a.id)"
          :disabled="a.fetching"
          @click="confirmAction('importLegacy', a.id, '从旧版钥匙串导入此来源并查询？原条目会保留。')"
        >导入旧凭据</button>
        <button v-if="s.saved.includes(a.id)" @click="confirmAction('forget', a.id, '清除此来源的本机凭据？')">
          清除凭据
        </button>
      </template>
      <button class="danger" @click="confirmAction('drop', a.id, '移除 ' + a.label + ' 并清除对应的本机凭据？')">
        移除
      </button>
    </div>
  </div>
  <p v-else>可添加本机 Codex 记录或平台余额来源。</p>
  <dialog ref="dialog" aria-labelledby="confirm">
    <h2 id="confirm">{{ pending.message }}</h2>
    <form method="dialog" class="row">
      <button autofocus class="push">取消</button>
      <button :class="pending.op === 'importLegacy' ? 'primary' : 'danger'" @click="act(pending.op, { id: pending.id })">确认</button>
    </form>
  </dialog>
</template>
