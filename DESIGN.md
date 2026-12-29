# TokenTray 设计计划 v2.3（工作名）

点击菜单栏图标查看各平台的**订阅额度窗口**与**按量消耗**。Rust 核心、Tauri 2 窗口和本地 Vue 3 页面共用一个应用进程，系统 WebKit 负责页面渲染。
**先做 macOS**，AppKit 负责菜单栏，Rust 负责跨平台凭据存储。Windows、Linux 的接入边界见 §12。

调研核实日期：2026-12-24。来源标记：**[P]** 官方文档/仓库，**[S]** 二手来源，实现前需用真实账号复核。

**v2 变更（相对 v1）**
| 变化 | 原因 |
|---|---|
| 引入 tokio + reqwest（async, rustls, cookies） | 多账号 × 多源 × 定期 + 手动刷新，v1 的「4 线程 + ureq」不成立 |
| 新增 **脚本层（QuickJS）**，v2.3 收窄职责 | 用户要求统一处理返回内容 + 自定义查询；高权限操作由 core 控制 |
| 新增 **会话/cookie 认证** | 部分接口只能带网页 cookie/session 调用 |
| 新增 **可定制 dashboard（widget）** | 用户要求饼图/柱图/纯数字、剩多少/用多少 |
| 顺序改为 macOS 优先 | 用户要求 |
| 采纳 v1 评审的阻断项 | core 校验脚本输出（范围断言），语义漂移不再靠「解析失败」识别 |
| **v2.1**：逐条核对 `REVIEW.md` 后修订 | 校验加语义检查，放行合法超额（§6.1）；分级按凭证敏感度（§6.4）；`manual` 入契约（§5）；M0 含真实订阅窗口，去掉趋势线/预测/导出（§10）；补 Claude、Codex、Anthropic Analytics 的核实结果（§2） |
| **v2.2**：修复审查 v2 时发现的问题 | 数据时间与读取时间分开，重置改存绝对时刻（§3、§5）；多步请求改为逐步，本地文件按字段读取（§6.1）；堵住重定向、响应头、URL 三处凭证泄漏（§6.2）；GLM、Kimi 不再标「官方」（§6.4）；Claude 窗口走 statusline 转发（§6.6） |
| **v2.3**：无为 / 有为复审 | 账号按来源拆分，完整观测驱动快照（§5、§8）。按操作授权，复核窗口身份，限制求和。先打通两个内置源，后开放脚本（§6、§7、§10）。 |

## 复审结论与验收

| 问题 | 设计决定与回归场景 |
|---|---|
| 一个账号同时有个人订阅和组织账单，单一来源与状态会互相覆盖 | 来源拥有作用域和连接状态，数值拥有有效期。组织认证失败时个人窗口仍可见。 |
| 仅存 measure 无法恢复来源与失效时间，缓存倒计时会失真 | 保留完整观测，重读、重启、唤醒均按绝对时刻重算。过期显示无数据，隐藏旧数值。 |
| 同站点管理密钥可以执行查询以外的操作 | 凭证绑定方法、目标和用途。拒绝同域其他路径、重定向、未批准的字段，脚本拿不到原始日志或会话头。 |
| 脚本可能选错窗口，统一回落阈值会误杀合法变化 | 交换窗口顺序应得到同一结果。缺失或重复窗口身份要有明确处理，回落只作特定源的诊断信号。 |
| 同单位未必可加 | 禁止求和 5h 与周百分比、总额与明细。 |
| 取消与销毁期间结果可能迟到 | 变更配置后丢弃旧结果，销毁后不得回调。 |

---

## 1. 目标与非目标

**定位**：同类菜单栏工具已经不少（CodexBar、OpenUsage 等）。TokenTray 的不同在两点：每个数字都标明来源和可信度；不同平台的数字不混在一起比较。这两点必须在面板上直接看得见，否则用户没有理由换过来。

**目标**
1. 一眼看到「还剩多少、什么时候重置」。
2. 每个数字可追到来源：哪个内置读取器或脚本、哪个主机、数据是什么时候的、是不是官方接口。
3. 订阅与按量都覆盖，语义不混。
4. **用户能自己加数据源**（写一个脚本），不用等发版。
5. **面板可定制**：数字 / 环形图 / 条形图，显示「用多少」或「剩多少」。

**非目标**
- 不做网关/代理，不拦截请求，不代发推理请求。
- 不做团队账单系统。
- **不做跨账号合计**（不同来源量纲不可加，见 §2.3）。
- 不做 Linux、移动端。
- 不从浏览器数据库里偷 cookie（见 §6.3）。
- 不做远程脚本市场、不自动下载脚本。

---

## 2. 事实基础

### 2.1 订阅额度（plan）

| 平台 | 窗口 | 读取方式 | 证据 |
|---|---|---|---|
| Claude Pro/Max | 5h 滚动 + 周（+模型级周限） | ① Claude Code statusline stdin 的 `rate_limits`：仅订阅用户、会话首次响应后才有，`used_percentage` 为 0–100，`resets_at` 为 epoch 秒。会话 JSONL 里**没有**额度字段。接入见 §6.6 ② `api.anthropic.com/api/oauth/usage`（未文档化）③ 手动 | ① [P] ② [S] |
| ChatGPT Plus/Pro（Codex） | 5h + 周，**以 `window_minutes` 为准** | ① [Codex App Server](https://developers.openai.com/codex/app-server/) 的 `account/rateLimits/read` 与 `account/rateLimits/updated`，按 `limitId` 和 `windowDurationMins` 区分。② `~/.codex/sessions/**/rollout-*.jsonl` 中含额度的 token_count 事件。本机 2026-12-14 起 `primary` 由 300 分钟变为 10080 分钟、`secondary` 变空，字段结构未变 ③ `chatgpt.com/backend-api/wham/usage`（内部） | ① [P] 客户端协议 ② 本机实测 ③ [S] |
| GLM Coding Plan | 5h/周/月 | `GET {host}/api/monitor/usage/quota/limit`，`Authorization` 直接放 key（不带 Bearer）。窗口按 `limits[]` 里的 `type` + `unit` + `number` 认；`percentage` 是已用 0–100，`nextResetTime` 是 epoch 毫秒 | [官方插件](https://github.com/zai-org/zai-coding-plugins)在用，接口文档未收录；[ZCode 窗口匹配规则](https://github.com/zai-org/zcode/blob/main/docs/coding-plan-quota-remaining-api.md)；`nextResetTime` [S] |
| Kimi Code | 5h/周 | `GET https://api.kimi.com/coding/v1/usages`。返回结构有两种说法，其中一种的 `usedRatio` 是 **0–1** | [S]，官方 CLI 在用，接口文档未收录 |
| MiniMax Token Plan（M Plan） | 5h/周 | `GET https://api.minimax.cn/backend/account/token_plan/remains_percent`，Bearer 订阅 Key（与按量 key 不通用）。返回**已用**百分比，是 `"8%"` 这样的字符串；`end_time` 为 epoch 毫秒。旧路径 `coding_plan/remains` 不再使用 | [P] |
| 火山方舟 Coding Plan | 5h/周/月 | 控制面 OpenAPI `GetCodingPlanUsage`（AK/SK V4 签名）；控制台接口另需 CSRF + 登录态 | [S] |
| 阿里百炼 Coding Plan | 5h/周/月（按调用次数） | `bl usage coding-plan --output json` 或 OpenAPI | [P] |
| GitHub Copilot 个人 | — | 无官方个人用量接口；`api.github.com/copilot_internal/user` 为内部接口 | [S] |
| Cursor | — | 只有逆向 cookie 接口（`cursor.com/api/usage-summary`，`WorkosCursorSessionToken`） | [S] |

### 2.2 按量付费

| 平台 | 给什么 | 读取方式 | 证据 |
|---|---|---|---|
| Anthropic API | 组织级用量 + 成本 | Usage and Cost Analytics API（beta，须带 `anthropic-beta` 头）：`/v1/organizations/analytics/usage`、`/analytics/cost`。Console 组织用 Admin key 或 `org:admin` OAuth，Enterprise 用 `read:analytics` key；**个人 Console 账号建不了 Admin key**。旧 `usage_report` 已标 **[Legacy]** | [P] |
| OpenAI API | 组织级用量 + 成本 | `/v1/organization/usage/completions`、`/v1/organization/costs`，必须 Admin key | [P] |
| OpenRouter | 总额度/总消耗 | `GET /api/v1/credits`（[细粒度管理密钥](https://openrouter.ai/docs/guides/overview/auth/fine-grained-management-keys)，仅 Billing → Read Only） | [P] |
| DeepSeek | 余额，无用量 | `GET /user/balance` | [P] |
| Moonshot / SiliconFlow | 余额 | `/v1/users/me/balance`、`/v1/user/info`。返回里没有币种，国内站按人民币、国际站按美元 [S] | [P] |

### 2.3 三条硬约束

1. **按实际读取通道分级**。官方客户端协议、本机历史日志、公开 HTTP 接口和内部接口分别标注。Codex 的客户端能力需要单独验证安装、登录和版本条件。
2. **用量接口是组织级的**（Anthropic/OpenAI），个人看到的可能是全团队数字，必须标作用域。
3. **订阅百分比是黑盒**：78% 对应多少 token 未知，跨平台的 5h 窗口不同量纲。**禁止跨账号合计、跨账号排序。**「剩多少」在只有百分比的平台上只能给百分比，给不出 token 数。

---

## 3. 核心不变量

1. **UI 是不可变快照的纯函数**。core 产出 `Snapshot`（含已解析好的 widget 视图），shell 只画。
2. **每个数字自带出处**：`source.kind` + 内置读取器版本或脚本 id/哈希 + `fetched_at`（读取时间）+ `observed_at`（数据产生时间）。无出处的数字不上屏。
3. **不同量纲不相加**：默认禁止求和，仅开放 §7.3 允许的金额分组。
4. **陈旧必须可见**：按 `observed_at` 判断，不看 `fetched_at`，因为刚读到的日志里可能是三天前的数据。超过 `stale_after_ms`（默认 2 倍周期）→ 降级显示，绝不把旧值当现值。
5. **脚本提议，core 校验**：脚本输出的数值必须过 schema + 范围断言，越界按 `schema_changed` 停止显示该 balance。解析成功 ≠ 语义正确，范围正确也 ≠ 语义正确，所以另有语义检查（§6.1）。
6. **API Token 与 Cookie 只以密文持久化**。设备密钥单独存放，程序启动后可自动刷新。
7. **能力最小化**：脚本只能访问它声明过、且用户授权过的操作、字段和密钥；core 强制执行。

---

## 4. 目标架构

下图包含尚未交付的 Windows、部件配置与离线观测存储。当前实现见 §4.1、§8 和 §10。

```
┌────────────────────────── core (Rust) ────────────────────────────────┐
│  model      Snapshot / AccountView / BalanceView / WidgetView          │
│  script     QuickJS：request() → core 执行 → parse() → 校验         │
│  policy     能力执行器：操作白名单、字段白名单、密钥注入、超时、退避   │
│  session    每来源 cookie jar（Rust 加密持久化）+ 过期检测              │
│  runtime    tokio：每 (账号,源) 一个任务；信号量限流；手动刷新合并       │
│  store      最近有效观测 + 前一条观测                            │
│  widget     读配置 → 解析成 WidgetView（图表类型、降级、severity 都在这） │
│  ffi        C ABI：new / snapshot_json / subscribe / command_json / free│
└───────────────▲────────────────────────────────────▲──────────────────┘
                │ JSON + schema_version             │
┌───────────────┴────────────────────────────────────┴──────────────────┐
│ macOS  AppKit / 菜单栏 / 通知 / CLI 账号 / 独立网页登录窗口        │
│ Tauri 2  本地页面命令 / 变更通知 / WKWebView 按需创建和回收          │
│ Vue 3 + TypeScript  额度概览 / 用量分析 / 模型价格 / 账号管理 / 设置  │
└───────────────────────────────────────────────────────────────────────┘
```

### 4.1 当前运行时与并发

- Swift 按下一个到期时间调度本机扫描、远程来源与 CLI 查询。Rust 的 Tokio 运行时执行来源请求，阻塞工作线程负责日志读取与 QuickJS。CLI 使用独立的后台调用。
- 同一远程来源同时最多一个请求。本机统计共用一次扫描，重复命令返回 `busy`。读取凭据期间也合并同一来源的刷新。
- 移除来源使排队中的凭据回调失效，关闭对应登录窗。命令 `reset_source` 只接受内置远程来源 ID，不接受密钥。核心取消该来源的任务并清除结果、会话与重试时间，任务提交前核对身份。取消无法撤回已发出的请求。
- 观测更新后核心通知 Swift 读取新快照。面板打开、唤醒、陈旧和重置边界都会重新计算显示状态。关闭自动刷新仍会读取内存快照。
- AppKit 使用 `tm_overview_json` 获取轻量快照。Tauri 复用引擎的 Tokio 运行时。`usage_report` 在锁内只克隆共享历史引用，随后在阻塞工作线程按时段与模型汇总。完整快照接口仍可用于离线自检。
- Tauri 启动时没有窗口。首次点击菜单栏图标时按需创建无边框置顶 WebviewWindow。Swift 提供图标和当前屏幕工作区坐标，Rust 在 `src/tray_panel.rs` 计算面板位置并管理显示与回收。首次显示等待 Vue 回报内容高度，最迟 600 ms 后尝试显示。收起时隐藏并停止绘图，30 秒内重开会使旧回收任务失效。延时结束且仍隐藏时销毁面板，保留菜单栏调度。独立的网页登录窗口只在授权时存在。
- Vite 构建静态资源并嵌入应用，运行时无需 HTTP 服务。图表模块仅在绘图时加载。面板只接受本地导航，默认禁止新窗口。网页通过 `action` 发出固定操作，Swift 验证来源、账号、价格与设置。本地面板通过 `saveToken` 提交新密钥。返回值只包含凭据状态，面板无法读取已保存的密钥。控制台地址由原生端根据来源 ID 查找和验证。

### 4.2 边界

[头文件](macos/TokenTray.h) 声明引擎、快照、通知、命令、会话、加密凭据、CLI 订阅和字符串释放接口。查询密钥单独借用 C 字符串，核心在函数返回前复制。命令和快照使用 JSON 和 `schema_version`，版本错误返回 `version_mismatch`。当前契约见[快照 Schema](snapshot.schema.json)和[示例快照](fixtures/snapshot.json)。

引擎指针由 shell 独占。快照与命令响应由 core 分配，调用方复制后各调一次 `tm_string_free`。订阅仅发送无参数通知，回调不得等待主线程或重入销毁。shell 在主线程串行调用，销毁先停止入口、等待在途回调退出，返回后不再回调。已排到主线程的通知须检查引擎仍存在。shell 在后台队列访问加密凭据，结果按来源和 generation 提交。

---

## 5. 数据模型（契约 v4）

账号包含多个来源，每个来源有独立 `scope`、`health` 和 `fetched_at`。每个 balance 独立保存 `observed_at`、可选 `resets_at` 和有效状态。Widget 的 `account`、`source`、`balance` 共同指向一条观测。组合图保留全部输入引用。无值时仍展示错误或无数据原因。

完整 M0 示例见 [快照 fixture](fixtures/snapshot.json)。同一份 fixture 用于 Rust 输出比对与 Swift 解码。v2 没有已发布客户端或持久数据，版本不符直接报错，不猜测缺失来源。

- 快照中的 `balance.kind` 区分 `quota` 与 `credit`，`measure` 使用百分比或十进制金额。重置后值为空。空字段、布尔值与空字符串不能转换为零。Cursor 可从有效的已用量和上限计算比例。
- 来源新增可选的 `cadence_ms`、`stale_after_ms` 和 `retry_at`。前两项为毫秒时长，最后一项为服务端要求的最早重试时间戳（毫秒）。保留 `dashboard.token_usage`，新客户端优先读 `dashboard.agent_usage`。
- CLI 订阅走独立的 `tm_subscription_json`。成功响应提供毫秒级 `observed_at` 和 `fetched_at`，原窗口的 `reset` 仍以秒表示。Claude 使用缓存产生时间，Codex 与 Grok 使用收到结果的时间。观测满 10 分钟后标陈旧，菜单栏停止显示旧比例。窗口重置优先于陈旧提示。
- 每个订阅窗口的 `id` 来自窗口时长或平台字段，独立于展示标题与返回顺序。`derived` 标记本地计算的比例。快照中的余额与额度通过 `confidence` 区分平台原值和本地计算结果。
- **两个时间分开**：`fetched_at` 是读取时间，`observed_at` 是数据产生时间。面板上的「2 分钟前」指后者。
- **`resets_at` 存绝对时刻**：相对值离开读取时刻就没有意义。Codex、Claude、GLM、MiniMax 给的都是绝对时刻，本机 84 个 5h 窗口里同一窗口的重置时刻最多相差 85 秒。倒计时文字由 core 生成快照时现算。

---

## 6. 数据源与权限

内置读取器负责敏感 I/O、专有协议和原始窗口身份验证。脚本负责声明查询、处理授权后的响应，不能直接执行文件、网络、登录或签名操作。自定义脚本统一显示「用户定义」，不得靠自行声明获得官方徽章或 B 级文件权限。

### 6.1 脚本契约

```js
// ~/.config/tokentrays/scripts/glm-coding-plan.js
export const meta = {
  id: "glm-coding-plan", name: "GLM Coding Plan", version: 3,
  kind: "internal",                    // official | local | internal | manual（§6.4）
  operations: [{ origin: "https://open.bigmodel.cn", method: "GET",
                 path: "/api/monitor/usage/quota/limit", secret: "api_key" }],
  paths: [],                           // 能力声明：允许读的本地文件，只取哪些行和字段
  secrets: [{ id: "api_key", label: "API Key", kind: "api_key" }],
  cadence_ms: 90_000,
  stale_after_ms: 180_000,             // 可省略，默认 2 倍周期
  console_url: "https://open.bigmodel.cn/console/usage"
};

export function request(ctx) {          // 阶段一：描述请求，core 执行
  return { method: "GET",
           url: "https://open.bigmodel.cn/api/monitor/usage/quota/limit",
           headers: { Authorization: "{{secrets.api_key}}" } };   // 占位符由 core 替换
}

export function parse([res], ctx) {     // 阶段二：只处理响应
  const matches = JSON.parse(res.body).data.limits   // 按字段认窗口，不按位置
    .filter(l => l.type === "TOKENS_LIMIT" && l.unit === 3 && l.number === 5);
  if (matches.length !== 1) throw new Error("5 小时窗口缺失或重复");
  const [w] = matches;
  return { balances: [{
    id: "5h", kind: "quota", label: "5 小时窗口", window: "rolling_5h",
    identity: { type: w.type, unit: w.unit, number: w.number },
    measure: { type: "percent", pct: w.percentage },
    observed_at: ctx.now,               // 接口实时返回，数据时间就是收到响应的时刻
    resets_at: w.nextResetTime }] };
}
```

- **两阶段，脚本不做 I/O**：`request()` 返回请求描述，`parse()` 只拿响应。核心负责密钥、Cookie、TLS、超时和白名单，Swift 负责调度重试，core 注入的凭证不进 JS 堆。平台在响应体里返回的短期 token（如 CSRF）脚本看得到，但只能用于该来源获准的下一步操作。
- **余额精度**：直接报告的余额用十进制字符串 `measure.amount`。需相减时，脚本返回 `amount: { total, spent }`，两项均为十进制字符串。OpenRouter 用 `JSON.parse` 回调的 `context.source` 保留原始数字，Rust 验证消耗非负并用 `Decimal` 计算差额，标记为 `derived`。
- **多步请求**：后一步要用前一步的结果时（先取 CSRF 再调接口），脚本另外导出 `next(responses, ctx)`。core 每收到一个响应就调用一次：返回请求就继续，返回 `null` 就进入 `parse()`。最多 5 步，超过按 `script_error`。`next()` 和 `parse()` 的第一个参数都是响应数组 `[{status, headers, body}]`，单步脚本就是只有一项的数组。
- **本地文件源**：`request()` 返回 `{ type: "file", glob }`，`glob` 必须在 `meta.paths` 里声明过。声明里同时写明只取哪些行和字段，core 逐行筛选后才交给脚本，日志里的对话内容不进 JS。内置读取器对路径、事件和字段设硬上限，脚本只能收窄。拒绝符号链接和越界路径。

  ```js
  paths: [{ glob: "~/.codex/sessions/**/rollout-*.jsonl",
            where: { "/payload/type": "token_count" },     // 只要这类事件
            pick: ["/timestamp", "/payload/rate_limits"],  // 只要这些字段；没写 pick 就拒绝
            last: 20 }]                                    // 从最新的文件往回找，凑够 20 条为止
  ```

  `res.body` 是筛选后的 JSONL，每行形如 `{"/timestamp": …, "/payload/rate_limits": …}`。`last` 不要写 1：最新一条可能不带窗口（本机 1.1 万条里有 2 条）。
- **无时钟**：`ctx.now` 注入，`parse()` 里是收到响应的时刻；沙箱里 `Date.now()` 被固定为 `ctx.now`，保证可复现。
- **脚本给出数据时间，core 对照事件或响应时间复核**：每个 balance 必须带 `observed_at`。接口实时返回的用 `ctx.now`；文件来源取事件自带的时间戳，不能用 `ctx.now`。平台只给剩余时长的，用 `ctx.now + 剩余毫秒` 换算成 `resets_at`。
- **陈旧阈值由脚本声明**：`stale_after_ms` 默认 2 倍周期。日志这类只在用户使用时才更新的来源要自己写大一些（Codex 取 1 小时），否则停用一分钟就会全部标陈旧。
- **core 校验脚本输出**（v1 评审的阻断项），依次过三层：
  - schema：字段类型、id 唯一且稳定、`label ≤ 40` 字、每账号 ≤ 12 个 balance；
  - 范围：数值有限、`pct ≥ 0`、`resets_at − observed_at ≤ 窗口上限`、`observed_at` 最多比当前时间晚 5 分钟（容许时钟误差）、花费非负；
  - 语义由 core 对照原始响应的窗口身份和数值复核，不能只相信脚本返回的标签。Codex 先区分额度组，再按时长识别窗口。GLM 按 `type/unit/number` 匹配。单个值有误时隐藏该值；窗口身份冲突或结构无法解析时整个来源标 `schema_changed`，保留其他有效来源。
  - 本机 Codex 约 1.9 万对相邻采样中同窗口最大回落 9 个百分点。超过 10 个百分点只作该来源的诊断信号；返还额度、套餐变化也会使比例下降，不据此停显。
- **三种值合法，不算越界**：超额（`pct > 100` 或 `used > limit`，如 Claude 的 `spend_limit`）按 `exhausted` 显示；余额为负（如 OpenRouter 欠费）照常显示；`resets_at` 已过表示窗口已重置，旧值作废，显示「无数据」。
- **查不出来的情况**：首次取数时语义就已经变了，或用量很低时换量纲（5% → 0.05）。靠 fixture 和接入时对照控制台兜底。

### 6.2 沙箱与能力

- **QuickJS**：当前使用 `rquickjs` 0.14。Rust 通过 `include_str!` 内嵌额度与余额脚本 `scripts/*.js`（在 `src/lib.rs` 的 `BUILTINS` 注册）以及本机用量解析脚本 `scripts/usage/*.js`。查询期间各阶段在阻塞工作线程中创建独立运行时，跨阶段数据通过参数传递。
- 关闭：`fetch`、文件系统、定时器、`os`/`std` 原生模块、动态库模块（`dyn-load` 不启用）。只暴露 `JSON`、`Math`、`String`、`RegExp`、以及 `ctx`。
- 限制：内存上限（`set_memory_limit`；启用 `rust-alloc` 或 `allocator` 特性时它不起作用，所以两个都不启用）、栈上限（`set_max_stack_size`）、**墙钟 200ms**（`set_interrupt_handler` 到期中断）、输入体积上限 2MB。
  - 大文件（rollout JSONL 几十 MB）不能整份丢给 JS：core 按 `meta.paths` 的声明流式筛选，只交出选中的字段（§6.1）。
- **能力授权**：首次运行前展示操作、字段和凭证引用。授权绑定脚本哈希、账号与来源、规范化 HTTPS origin（含端口）、方法、精确路径、允许的参数与注入位置、凭证引用、本地文件与字段。任何扩大或代码变更均重新授权。每一步都与 core 允许的操作及用户授权取交集。
- **最小权限**：OpenRouter 仅能发送 `GET https://openrouter.ai/api/v1/credits`，凭证仅注入 Authorization。禁用自动重定向；后续确有需要才对每一跳重新授权。禁止同域改路径、改方法、跨目标复用密钥。
- **脚本来源**：随 app 分发的内置脚本（只读）+ 用户目录脚本。**不远程下载、不自动更新**。改内置脚本 = 复制到用户目录另存。
- **防泄漏**：
  - 占位符只能用在请求头和请求体，出现在 URL 里就拒绝执行。诊断只记操作名与状态码。
  - 响应头默认不交给脚本，只允许明确批准的字段，永不返回 `Set-Cookie`。CSRF 值放在 cookie 里的平台，用 `{{cookies.<名>}}` 占位符让 core 填。
  - 脚本抛错、超时、输出里都不允许出现密钥/cookie；错误信息经 core 清洗后再进日志与 UI。

### 6.3 会话 / cookie 认证

三种获取方式：

| 方式 | 说明 | 评价 |
|---|---|---|
| **内嵌登录（推荐）** | shell 开 `WKWebView` 到脚本声明的 `meta.login.url`，用户正常登录（含 2FA），shell 监听 `WKHTTPCookieStore`，只收集声明域名的 cookie 交给 core | 不碰其他应用的数据库；用户看到真实登录页 |
| **手动粘贴** | 用户粘贴 cookie 串或 token | 兜底；已有凭证的人最快 |
| 从浏览器导入 | 读 Chrome/Safari cookie 库 | **不做**：要访问「Chrome Safe Storage」钥匙串条目，弹窗形同钓鱼，且各浏览器加密格式易变 |

core 侧：
- **每来源独立 cookie jar**，整体加密保存；`Set-Cookie` 就地更新。当前实现内嵌登录，手动粘贴暂未提供；shell 把登录域内的 Cookie 交给 core，由 core 按 `meta.cookies` 过滤，快照与日志不包含 Cookie。
- cookie 只发给该来源获准的操作；账号之间 jar 不共享。
- **401/403 → `session_expired`**（与 `auth_required` 区分），UI 给「重新登录」按钮 → shell 重开登录窗。
- 登录窗规则：显示当前 URL；不注入 JS、不读页面内容、不捕获密码；只收声明域名的 cookie；每个账号独立 `WKWebsiteDataStore`（避免会话串号）。

**这是本产品持有的最高价值凭证**（等于用户账号的活会话），获取路径比存储更关键——所以不做浏览器导入，登录必须由用户亲眼完成。

### 6.4 分级与首批脚本

| 级别 | 含义 | 默认 | 首批 |
|---|---|---|---|
| A `official` | 官方文档接口 + 用户 key | 开 | OpenRouter、DeepSeek、Anthropic Analytics、OpenAI Admin、MiniMax、SiliconFlow |
| B `local` | 只读本机日志里的**用量字段**，不碰任何凭证文件 | 开 | Codex rollout、Claude Code JSONL、Claude statusline 转发（须主动开启，§6.6） |
| C `internal` | 未文档化接口，**或**要读会话 / OAuth token（文件或钥匙串，不论是否出网） | **关，逐源授权** | GLM、Kimi（只用用户自己填的 key）、Claude oauth usage、ChatGPT wham、Copilot internal |
| D `manual` | 用户手填 | 开 | Copilot、Cursor、Gemini 订阅 |

**注意分级轴是「凭证敏感度 × 出网目标」，不是「走不走网络」**（v1 评审项）：读 `~/.codex/auth.json` 这种含会话 token 的文件按 C 级对待。Codex rollout、Claude JSONL 里混有完整对话，靠 `pick` 只取用量字段才算 B 级（§6.1）。

**读其他应用的钥匙串条目**（如 Claude Code 在 macOS 上的登录凭证）会触发系统弹窗，看起来和恶意软件的弹窗一样。处置：只在用户启用对应的 C 级源时才读；弹窗之前先用自己的界面说明要读哪一条、用来做什么；用户拒绝后该源标 `auth_required`，改提供手动录入，不自动重试。

**新增脚本的准入清单**：`meta` 完整、fixture 测试通过、沙箱测试通过、能力声明最小化、`console_url`、rate-limit 行为、作用域标注、窗口类型与金额单位取自哪个字段。

### 6.5 脚本开发体验

```
tokentrays script test glm.js --fixture fixtures/glm.json   # 离线：跑 request+parse+校验
tokentrays script test glm.js --live                         # 真打一次，输出归一化结果
tokentrays script lint glm.js                                # 能力声明、沙箱禁用项检查
```

没有这个反馈闭环，「支持自定义查询」就是一句空话。

### 6.6 Claude 订阅窗口：statusline 转发

Claude Code 只把 `rate_limits` 传给用户配置的 statusline 命令，会话日志里没有。要拿到它，就得让 `tokentrays statusline` 成为那个命令：

- **用户主动开启**。先展示将对 Claude Code 的 `settings.json` 做的改动，确认后才写入，并备份原来的 `statusLine`；关闭时还原。
- **先落盘，再转发**。命令从 stdin 读 JSON，只保存 `rate_limits` 和时间，然后用同样的输入运行用户原来的 statusline 命令，原样输出。顺序不能反：新的更新到来时，Claude Code 会取消还在运行的脚本。
- **每个会话写自己的文件**：`~/.config/tokentrays/state/claude-statusline/<session_id>.jsonl`，不用加锁，7 天后清理。
- **`observed_at` 只在 `rate_limits` 内容变化时更新**。切换权限模式、定时刷新也会触发 statusline，那时传来的是旧额度。
- **拿不到就显示「无数据」**：用户近期没跑 Claude Code、工作区未受信任，或组织的托管设置禁用了自定义 statusline。
- 用 `CLAUDE_CONFIG_DIR` 区分的多个账号，要分别开启。

---

## 7. 可定制 dashboard

### 7.1 配置（规划）

```toml
# ~/.config/tokentrays/config.toml
[dashboard]
columns = 2

[[widget]]
id = "w1"
type = "donut"                 # number | donut | bar
title = "Claude · 5 小时"
account = "acct_01"
source = "claude-statusline"
balance = "b_5h"
show = "used"                  # used | remaining

[[widget]]
id = "w2"
type = "bar"
title = "本月花费（按模型）"
account = "acct_02"
source = "analytics"
group_by = "model"

[[widget]]
id = "w3"
type = "number"
account = "acct_02"
source = "credits"
balance = "b_credit"
show = "remaining"
```

### 7.2 三种部件（v1）

| 类型 | 适用 | 规则 |
|---|---|---|
| `number` | 单个最关键的值 | 大数字 + 单位 + 副标题（重置倒计时 / 来源）；等宽数字，避免刷新抖动 |
| `donut` | **构成**：一个窗口的已用/剩余，或按模型的花费占比 | **≤5 类，超过自动降级为 `bar`**；必须直接标注百分比；提供列表等价（无障碍）；不靠颜色区分 |
| `bar` | **比较**：同账号多个窗口（5h/周/月），或按模型排行 | 直接标注数值；不画坐标轴（340pt 放不下）；按值排序 |

**对饼图的一点保留意见**：单个额度窗口的「已用 vs 剩余」只有两段，条形/数字表达得更准；环形图真正有价值的是**构成**（按模型/按来源的花费占比）。默认模板里单个窗口用 `number` 或 `bar`，`donut` 留给构成类数据。依据：ui-ux-pro-max 的 chart 规则——饼/环 ≤5 类、精确值优先时不用饼图、无障碍风险高（需标签 + 表格兜底）。

**`show = used | remaining` 是显示选项，不是数据源**：对只给百分比的平台（Claude/Codex/GLM/Kimi），「剩多少」只能是百分比，给不出 token 数——UI 不允许编造绝对值。

### 7.3 约束（把不变量落到配置上）

- 只允许加总同账号、同来源、同作用域、同币种、同统计周期、由来源明确标为互斥明细的金额。总额与明细、窗口百分比只可并列展示。违规配置 → 配置校验失败，面板显示「配置有误」并指出是哪一条，不静默忽略。
- 引用不存在的 balance / 已删账号 → widget `state: misconfigured`，不显示 0。
- 可定制面板计划限制为 8 个部件。
- **解析在 core**：`WidgetView` 由 core 生成（含降级判定、severity、a11y 摘要、格式化所需结构），shell 只负责画。两个 shell 不重复实现「超过 5 类降级成条形」这类规则（v1 评审项）。

### 7.4 编辑体验

- 面板右上角「编辑」→ 编辑模式：拖拽排序、点部件换类型/数据源/used-remaining、增删。
- 设置窗口里同一份配置，可视化编辑与手改 TOML 等价。
- 编辑模式下的可点区域 ≥44×44pt；只读态不要求。

---

## 8. 刷新、存储、凭证

- **周期**　默认每 30 秒扫描本机日志。MiniMax、GLM、Kimi 的查询周期为 90 秒，其余内置远程来源为 300 秒。远程自动查询取用户设定间隔与来源周期的较长者。开启自动查询的 CLI 账号按 300 秒调度。全局关闭时暂停全部自动查询，仍允许登录后查询和手动刷新。
- **Anthropic Analytics 例外**：官方数据通常延迟 4 小时内、最长 24 小时，周期放宽到 1h，`observed_at` 取响应里的 `data_refreshed_at`，`stale_after_ms` 设为 24 小时。金额是**以美分计的字符串**；默认每页只有 20 行，取 `limit=1000`，仍有 `has_more` 就报错，不显示不完整的合计。
- **退避**　按来源或 CLI 账号独立计时。HTTP 429 优先读取 `Retry-After` 的秒数或日期。无有效指示时，限流、断网或超时按来源周期指数退避并加入抖动，最长 30 分钟。限流等待期间暂停普通手动重试，网络错误可手动重试。成功后恢复常规周期。退避记录仅驻留内存。
- **订阅额度与余额存储**：目前只驻留内存，启动重读。需要离线恢复时，SQLite 以 `(account_id, source_id, balance_id, observed_at)` 去重，保留最近有效观测及前一条。写入完整来源身份、版本、作用域、读取与观测时间、窗口身份、重置时间、measure、可信度和校验结果。失效标记与更新同事务保存，重启时校验配置和来源版本并重算状态，不复用缓存文案。暂不做 90 天历史和降采样。
- **凭据存储**　[跨平台 Rust 模块](credentials/src/lib.rs) 按 `secret:<source_id>` 和 `session:<source_id>` 保存 API Token 与 Cookie。首次保存时生成 32 字节随机密钥，写入当前用户的 `~/.tokentray/device.key`。密文文件为 `TokenTray/Credentials/tokens.enc`，位于 macOS 的 `~/Library/Application Support`、Windows 的 `%LOCALAPPDATA%` 或 Linux 的 `$XDG_DATA_HOME`（默认 `~/.local/share`）。
- **文件格式**　使用 [ring 的 AES-256-GCM](https://docs.rs/ring/latest/ring/aead/struct.LessSafeKey.html)。文件包含带版本的标头、每次写入新生成的 12 字节随机 nonce、密文和认证标签。标头参与认证。读写加文件锁，先验证旧文件，再通过临时文件原子替换。密钥丢失或认证失败时保留原文件，停止写入。删除最后一项时移除密文，保留设备密钥。
- **自动解锁**　macOS 和 Linux 限制目录和文件权限为 `0700` 和 `0600`，Windows 继承用户目录权限。设备密钥与密文[分开存储](https://cheatsheetseries.owasp.org/cheatsheets/Cryptographic_Storage_Cheat_Sheet.html#separation-of-keys-and-data)。能同时读取两份文件的程序也能解密。偏好、SQLite、日志和快照均不保存 Token 或 Cookie。
- **旧版导入**　启动和刷新仅使用加密文件。升级前已添加的来源可在「账号管理」确认「导入旧凭据」，单次读取 macOS 钥匙串中 `local.tokentray.app` 对应条目，保存并查询。旧条目保留，也可跳过导入直接重新授权。CLI 登录状态仍由各 CLI 管理。
- **授权恢复**　401/403 后暂停自动请求。概览提供「更新密钥」或「重新登录」，账号页的「管理」也可更换或移除凭据。偏好只记录需要重新授权的来源标记，重启时跳过失效或已移除的凭据。网页会话按声明域名筛选后交给 Rust 校验。服务端撤销最后一个 Cookie 时同步清理加密文件中的会话。保存或删除失败会提示用户。
- **Admin key 权限过大**：接入文案要求最小权限；UI 标「组织级」。是否有只读变体需核实（见 §13）。

---

## 9. macOS 菜单栏面板「刻度表」

在「概览」从平台和备注找到账号，沿同一行读出窗口、重置时间和剩余额度。下方刻度便于比较各窗口。「用量」单独展示按工具统计的本机 Token，日志可能覆盖多个账号。

### 9.1 颜色与排版

页面与图表跟随系统外观，配色统一定义在 `web/src/style.css`。

| 令牌 | 浅色 | 深色 | 用途 |
|---|---|---|---|
| `paper` | #F6F8F7 | #141918 | 窗口底色 |
| `ink` | #172721 | #F0F6F4 | 主文字 |
| `muted` | #56645F | #ACBDB7 | 备注、时间、陈旧读数 |
| `rule` | #DCE4E0 | #35423E | 分隔线、图表网格 |
| `track` | #DFE7E4 | #3E4D49 | 刻度底色 |
| `jade` | #007564 | #60D6BF | 选中项、操作、正常读数、时序图、未缓存输入 |
| `warn` | #995300 | #FFC074 | 额度预警 |
| `danger` | #B0431E | #FF9779 | 即将耗尽、已耗尽、错误提示 |
| `blue` | #4863A1 | #8EAFF3 | 缓存读取 |
| `gold` | #BC801E | #F4B762 | 输出 |
| `purple` | #925598 | #CA94D4 | 缓存写入 |

使用系统字体，读数使用等宽数字。

### 9.2 菜单栏图标

默认取概览中顺序最靠前的订阅账号的首个窗口。没有订阅账号时，取概览中顺序最靠前的已添加来源的部件。悬停提示与辅助功能共用摘要，订阅摘要包含平台、备注和有效窗口的剩余百分比。

点概览中的平台名展开来源详情，可查看统计范围、观测时间、读取时间和各项读数的来源。来源提供控制台链接时可直接打开。点某个窗口或余额旁的「菜单栏关注」，在本机保存条目和窗口 ID。改备注、调整顺序和重启都保留选择。读数暂缺时显示虚线环，等原窗口恢复。在详情或「设置」中取消关注，或移除对应条目后，恢复默认选择。

单色系统图标用形状传达状态。正常为空环，预警为半环，严重或耗尽为实心感叹号圆标，无有效读数为虚线环。订阅窗口的预警和严重阈值与面板一致。

### 9.3 面板与交互

面板贴在菜单栏图标下方，靠近屏幕边缘时在工作区内平移。概览、账号和设置宽 340 pt，高度按内容调整，上限 420 pt。用量分析和模型价格分别展开到 1060 × 640 pt 和 860 × 620 pt，尺寸受当前屏幕工作区限制。五个页面共用导航、配色和控件。再次点击图标、按 Esc 或失焦时收起。输入密钥时按 Esc 先取消输入。按 R 可刷新当前额度或所选工具的用量。

**额度概览**　仅显示已连接的订阅账号与手动添加的来源。点击标题展开详情。拖动把手或右键展开排序操作。剩余比例用 34 格刻度显示，按已用 70%、90% 分别预警。剩余量小于 0.1% 且非零时显示 `<0.1%`。已重置时隐藏旧值，过期数据标明陈旧。

**用量分析**　默认最近 30 天，工具、模型、时段共同控制指标和明细；工具选「全部工具」时按同一时段汇总各来源的指标与模型明细。总览左侧堆叠四类 Token，费用折线使用右侧刻度。右图为缓存命中率，没有输入时留空。可以悬停、用方向键读数，或切换柱状图、折线图、饼图和模型明细。模型明细可直接进入相应价格编辑页。

**模型价格**　按模型搜索并修改或恢复单价。保留日志已有费用，其他请求按本机价格估算。未计价部分不计入美元合计。

**账号管理**　添加账号、修改备注、授权、设置订阅自动刷新或移除来源。账号使用独立 CLI 登录目录。API Token 与网页会话由 Rust 加密保存。

### 9.4 设置

选择自动刷新间隔、提醒阈值、管理菜单栏关注或退出应用。

### 9.5 额度提醒

在「设置 → 额度提醒」选择关闭、已用 70% 或已用 90%。默认关闭，用户开启时才请求 macOS 通知权限。拒绝或撤回权限后关闭提醒，并在面板提示系统设置入口。提醒只使用现有刷新结果，关闭自动刷新时可由手动刷新触发。

- 概览中订阅账号、API 和本机日志的百分比窗口分别判断。金额余额、过期登录、刷新中的来源、陈旧或已重置的读数不触发。通知显示平台、窗口、已用比例及已知的重置时间，省略账号备注。点击通知打开对应条目的详情。
- 开启、切换阈值、重新授权或进入新周期后，第一条有效读数只建立基准。后续从低于阈值升至等于或高于阈值才提醒。按条目与窗口 ID 保存最近观测时间、重置时间和是否已达阈值，忽略重复或倒序观测。改名、排序、重启保留状态。
- 已知重置时间时，每周期最多提交一次通知，读数回落不重复提醒。缺少重置时间时，以较新的低于阈值的读数重新启用提醒。移除条目清理对应状态，关闭提醒清理全部状态。系统投递报错时面板提示，同一次跨越不会自动重发。

---

## 10. 里程碑（macOS 优先）

### 当前可运行范围

在安装 Rust、Node.js（22.12+）与 Xcode 命令行工具的 macOS 上运行 `make run`。首次构建按锁文件安装前端依赖。也可直接打开构建产物 `target/TokenTray.app`。应用仅出现在菜单栏。本地构建使用临时签名，尚未公证。

- 「概览」只显示登录成功过的订阅账号和在「账号」中手动添加的来源。没有条目时只显示添加入口。菜单栏图标也只取已添加的条目。移除后立即隐藏，重启后保留选择和手动排序。
- 「概览」手动刷新已连接的订阅账号，添加过「Codex · 本机日志」时也刷新该来源。本机额度按修改时间选取最近 12 个 rollout，每个最多读取末尾 2 MiB。取各文件最后一个包含默认额度组的事件，再按观测时间选最新一条。只识别 300 / 10080 分钟的窗口。超过一小时标陈旧，重置后隐藏数值。很长的非额度事件可能把有效记录挤出扫描范围。
- 本机记录不区分登录账号。「用量」可选择 Codex、Claude Code、Grok Build、Pi、mcode 或 ZCode，查看今天、本月、最近 1、3、7、24 小时或 7、30 天的本机 Token 增量。各平台分别展示，不跨平台加总。切换图表不会联网。
- 在「账号管理」添加来源后点「设置密钥」，在面板的密码框中保存并查询。提交后保留来源 ID，每个接口最多一项；密钥由 Rust 加密保存，再次在「概览」点刷新图标会直接使用已保存密钥刷新，无需二次确认；可在「账号管理」粘贴新密钥或移除已保存的密钥。两处都调用 `refresh_source`。OpenRouter、DeepSeek、SiliconFlow、Moonshot、MiniMax M Plan、GLM Coding Plan、Kimi Coding 共用 QuickJS 请求和解析流程。Rust 校验每步的 HTTPS 目标、方法和路径，向 Authorization 注入密钥，再用 reqwest 发送请求。提交、取消或收起面板时清空密码框。OpenRouter 仅应使用 Billing 只读管理密钥，客户端无法核实实际权限。旧命令 `query_credits` 仍映射到 `credits`。
- 当前仅加载内置脚本（额度/余额脚本与 `scripts/usage/` 下的本机用量解析脚本）。Cursor 使用内嵌 `WKWebView` 登录窗口：每次登录使用独立非持久数据存储，只把该来源声明域名的 Cookie 交给 core，core 按 `meta.cookies` 的名称和域名过滤校验。会话加密保存，启动时恢复，刷新后的 `Set-Cookie` 同步加密回写；移除来源时清除凭据。WKWebView 没有通行密钥所需的 `com.apple.developer.web-browser.public-key-credential` entitlement（需 Apple 批准和描述文件），依赖通行密钥的 Google 账号会退回密码页而无法在登录窗完成验证；手动粘贴 Cookie 与用户脚本、持久化授权仍在规划中。
- `make test-web` 在 Playwright WebKit 中测试前端，结果截图位于 `web/test-results/`。首次可在 `web` 目录运行 `npm ci` 和 `npx playwright install webkit`。
- `make test` 构建应用并执行 Rust、Swift 离线测试。已有有效本机额度记录时，可运行 `target/TokenTray.app/Contents/MacOS/TokenTray --check-codex` 检查从读取、异步回调到 Swift 解码的完整路径，结果不打印个人用量。
- 额度刻度显示剩余比例，超额时另列实际已用百分比，窗口重置后隐藏刻度。

### 本机 Token 统计（P0）

本机 Token 统计独立于概览选择。启用自动刷新时，启动、唤醒及定时扫描发送 `refresh_local`。在「设置 → 自动刷新」或本机偏好 `refreshInterval`（秒）调整，0 关闭。「用量」手动刷新只查询选中的来源，其余来源保留上次结果。`refresh_codex` 只读取 Codex。

#### 通用统计接口

- `tm_command_json` 接受 `{"schema_version":4,"command":"refresh_local","source":"pi"}`。省略 `source` 刷新全部，给定来源时只接受注册表中的 ID。调用方不能传入日志路径、SQL、密钥或命令。刷新异步执行，收到回调后用 `tm_snapshot_json` 读取结果。
- `dashboard.agent_usage` 按注册顺序返回来源数组，每项包含 `source`、`label` 和 `windows`。成功时带 `fetched_at`，窗口按 1、3、7、24、168、720 小时排列。缺少记录时对应窗口总量为 0。读取失败只为该来源返回 `error` 和空数组。`dashboard.usage_fetching` 表示本机统计正在刷新。旧版 `dashboard.token_usage` 保留原有三来源结构。
- `calendar_windows` 是 `agent_usage` 的可选扩展，按 `today`、`month` 返回。每项用 `period` 和 `bucket_starts` 表示自然时段和逐段起始毫秒时间戳，其他统计字段与滚动窗口一致。旧快照仍可显示原有时段。
- 窗口和模型的可选 `trend` 只在 `agent_usage` 中返回。`parts` 按时段列出未缓存输入、缓存读取、输出、缓存写入，与 `buckets` 逐段对齐。`costs` 按时段列出已计价模型费用，`write_usd` 是可拆分的缓存写入费用。金额以十进制美元字符串表示。`records` 统计去重后的用量记录，模型行按该模型明细计数。`first` 和 `last` 为首末记录的毫秒时间戳。
- 本机用量的来源声明、行筛选字段和解析都在 `scripts/usage/*.js`。脚本导出 `meta` 与 `decode(state, row, ctx)`：`meta` 声明根目录、文件名、预筛标签、允许交给脚本的字段、时间字段以及是否用完整记录替换部分记录；JSONL 来源由 `store.rs` 逐行预筛并按 `pick` 裁剪后再交给 JS，日志里的对话内容不进 JS。`state` 是逐文件持久的扫描游标，`decode` 返回新的游标和归一化事件或 `null`。Rust 校验事件结构、时间范围、模型名和四类互斥 Token 计数，再交给 `store.rs` 做滚动扫描、去重和增量缓存。ZCode 的 SQLite 查询仍由 Rust 只读执行，列映射和校验在同样接口的 JS 中完成。菜单、图表、八档统计和估价逻辑共用同一份结果。
- `target/TokenTray.app/Contents/MacOS/TokenTray --check-local` 检查所有注册来源的刷新、回调和窗口解码。
- JSONL 扫描仍检查路径、文件大小、修改时间和已读尾部。若文件游标、可见事件数和最新可见事件时间均未变化，复用内存中的去重结果。过期和未来记录同时改变可见范围时，即使总条数不变也会重新计算。时间窗口随当前时刻移动。

| 来源 | 默认路径 | 计数规则 |
|---|---|---|
| Codex | `~/.codex/{sessions,archived_sessions}/**/rollout-*.jsonl` | `scripts/usage/codex.js`：去掉重复快照，优先使用 `last_token_usage`，缺失时只计算超过此前累计最高值的增量。分叉先按截止序号、再按子线程创建时间排除继承记录。 |
| Claude Code | `~/.claude/projects/**/*.jsonl` | `scripts/usage/claude-code.js`：按 assistant 消息 ID 去重，完成记录优先，其次取输出较大的记录。每条计一次回复。会话数按非空 `sessionId` 的摘要去重。带 `isSidechain: true` 或非空 `agentId` 的消息计入子代理用量，已包含在总量内。缓存只保存会话摘要和子代理标记。 |
| Grok Build | `~/.grok/{sessions,archived_sessions}/**/updates.jsonl` | `scripts/usage/grok-build.js`：每条 `turn_completed` 按会话和 prompt ID 计一次，缺少 ID 时使用文件偏移。优先合计各模型明细，缺失时取整轮总量。 |
| Pi | `~/.pi/agent/sessions/**/*.jsonl` | `scripts/usage/pi.js`：读取 assistant 的 `message.usage`。按提供商与响应 ID 去重，缺响应 ID 时使用记录 ID 和时间。输入、读缓存、写缓存和输出分列，校验 `totalTokens`。 |
| mcode | `~/.minimax/v2/sessions/**/messages.jsonl` | `scripts/usage/mcode.js`：读取 assistant 的 `message.usage`，时间取消息内的毫秒时间戳。按提供商与响应 ID 去重，缺响应 ID 时使用外层消息 ID 和时间。字段和校验同 Pi。 |
| ZCode | `~/.zcode/cli/db/db.sqlite` | `scripts/usage/zcode.js`：只读查询 `model_usage`，按 `completed_at` 筛选，基于 `computed_total_tokens` 核对输入中的缓存，不叠加 `turn_usage` 或内嵌 agent 日志。 |

- 「今天」从本机当天零点开始，每小时一段。「本月」从本机月初开始，每个自然日一段。每段包含起点，恰好落在分界处的记录归入新段。最后一段包含快照生成时刻，均值按已开始的分段数计算，包含当前段和空段。夏令时切换时按实际经过的小时数分段。
- 其余六个窗口从当前时刻向前滚动，左开右闭。1、3、7 小时分别按 5、15、30 分钟分段，24 小时按小时分段，7、30 天按连续 24 小时分段。总量为未缓存输入、缓存读取、缓存写入和输出之和。缓存命中率为缓存读取占全部输入的比例。推理 Token 已包含在输出里。
- 滚动窗口的平均速率按所选时段的总时长计算，包含无记录时段。1、3 小时显示每分钟均值，7、24 小时显示每小时均值，7、30 天显示日均值和首末记录日期。日志缺失会低估总量与平均速率。
- 统计缓存位于 `~/Library/Caches/TokenTray/usage-v1.sqlite3`。只存来源、摘要标识、规范化模型名、计数、日志费用、时间和脚本返回的扫描游标。JSONL 文件标识包含来源 ID、解析器 `meta.version`、缓存保留期与文件路径。此次升级首次扫描会重读现存日志。以后变更计数规则或游标语义时须递增受影响脚本的版本，仅对应来源重新扫描，旧记录随事务一起清理。每个来源单独提交事务，按字节偏移续读，校验已读尾部摘要。截断或摘要变化时重建该文件的统计。升级后首次从现存日志回填，刷新时清理满 32 天的事件，覆盖 31 天月份和时钟回拨，退出后删除缓存可在下次启动时重建。
- 使用默认目录下的普通 JSONL 文件和 ZCode 用量库，不跟随符号链接。JSONL 按文件增量扫描，ZCode 只查询时间戳、模型名和计数字段。单行读取上限 2 MiB，未换行的末条等待下次扫描。超长行、压缩文件、缺失的日志或分叉标识可能导致统计不完整。未将 CLI 的本机用量映射到订阅账号或折算为额度百分比。

### 账号与订阅额度（P1）

在「账号 → 添加账号或来源」选择平台、填写备注，点登录后在浏览器完成官方 CLI 授权。可重复添加同平台账号，概览按备注分别显示剩余百分比和重置时间。首次登录未完成的账号只在「账号」中显示。曾登录成功的账号失效后仍可在概览重新登录。登录成功立即查询，全局刷新开启且勾选自动查询的账号每 5 分钟刷新一次，也可以单独刷新或点面板右上角刷新全部已连接账号。自动查询可在账号菜单中暂停。

| 平台 | 独立配置 | 额度来源 |
|---|---|---|
| Codex | `CODEX_HOME` | [App Server](https://developers.openai.com/codex/app-server/) 的 `account/read` 和 `account/rateLimits/read`，按窗口时长标注，只接受默认 Codex 额度组。 |
| Claude Code | `CLAUDE_CONFIG_DIR` | [CLI 登录状态](https://code.claude.com/docs/en/cli-reference) 和 [`/usage`](https://code.claude.com/docs/en/commands)。按账号目录读取 `.claude.json` 中的 `cachedUsageUtilization`，核对账号 UUID，拒绝超过 5 分钟的缓存。该字段依赖 CLI 版本。 |
| Grok Build | `GROK_HOME` | 通过 [ACP 标准输入输出](https://github.com/xai-org/grok-build/blob/main/crates/codegen/xai-grok-pager/docs/user-guide/15-agent-mode.md) 调用 [billing 扩展](https://github.com/xai-org/grok-build/blob/main/crates/codegen/xai-grok-shell/src/extensions/billing.rs)，优先读取当前周期的用量百分比，兼容旧版已用与月限额。 |

- macOS 在 `/opt/homebrew/bin`、`/usr/local/bin`、`~/.local/bin`、`~/.bun/bin` 中查找 CLI。后台调用 `tm_subscription_json`，只接受固定平台、32 位十六进制 ID 和登录、查询、退出操作。每个账号使用独立的 `HOME` 和配置目录，位于 `~/Library/Application Support/TokenTray/Accounts/`。CLI 负责凭证存储与续期，应用偏好只保存 ID、平台、备注、登录标记和自动刷新选项。
- 同一账号一次只执行一个操作。请求失败时隐藏旧值，失效时暂停自动查询并显示重新登录。移除已连接账号时先调用对应 CLI 退出，失败会保留账号。成功后保留 CLI 配置目录，不删除本机原有配置或日志。
- `make test` 使用临时目录和模拟 CLI。若已在默认目录登录 Codex 和 Claude，可运行 `MACOSX_DEPLOYMENT_TARGET=13.0 cargo test --locked subscription::tests::live_ -- --ignored`，通过现有会话联网查询额度。测试不执行登录或退出，不将默认账号添加到面板。Claude Code 在 macOS 上识别登录态需要保留 `USER` 环境变量。
- 首次浏览器授权与回调仍需单独验证。P3 的 Playwright 登录暂缓。

### 模型分布与费用估算（P2）

「用量 → 模型明细」按所选平台、时段的 Token 数降序展示模型、占比和美元估算。模型来自 Codex 的回合上下文或线程设置、Claude 的消息模型、Grok 的模型明细、Pi 与 mcode 的 assistant 模型和 ZCode 的请求模型。无法确认时归入未知模型。v4 窗口新增可选 `models`、`estimated_usd` 和 `partial` 字段。费用按请求用整数累计，快照以十进制字符串传递。缺价时保留 Token，标记未计价，总额只含明细完整的模型。

「模型价格」列出内置模型和日志中可识别的模型。价格按美元/百万 Token 输入，最多四位小数。空白表示该项没有价格，0 表示免费。已支持长上下文的模型可分别配置标准档和单次输入超过 272,000 Token 的档位。自定义价格按模型名保存在本机 `modelPrices` 偏好中。保存和恢复默认时只重算估价，保留日志费用及原始计数。没有内置价格的模型可清除手动设置。

完整快照的 `dashboard.builtin_prices` 提供内置价格表。`tm_priced_snapshot_json(engine, prices)` 接受按模型名索引的同结构 JSON，校验失败返回空指针。每个模型用 `standard` 和可选的 `long` 数组表示未缓存输入、缓存读取、输出、普通缓存写入和一小时缓存写入的单价。单位为每 Token 的 10⁻¹⁰ 美元，缺价用 `null`。

每个模型的 `basis` 区分日志费用（`log`）、内置或自定义单价（`rates`）、两者混合（`mixed`）和未计价（`unpriced`）。同一条记录只计一次。点「估价依据」可查看算法和 `pricing_as_of` 所示的内置价格核对日期，点「返回模型」回到明细。

- `src/usage/pricing.rs` 内置部分 [OpenAI](https://developers.openai.com/api/docs/pricing) 和 [Claude](https://platform.claude.com/docs/en/about-claude/pricing) 标准 API 单价，核对日期为 2026-12-25。按未缓存输入、缓存读写、输出分别计价。支持长上下文定价的模型按单次输入量选档。Codex 写入按 30 分钟档，Claude 区分 5 分钟与 1 小时写入。未计服务等级、工具、折扣或订阅费，估算只供比较。
- Pi 和 mcode 优先使用 `usage.cost.total`，只有标记为提供商实报时才接受零费用。缺失或未知价格的 Pi、mcode、ZCode 模型显示未计价。
- Grok 使用 [CLI 报告的完整费用](https://github.com/xai-org/grok-build/blob/main/crates/codegen/xai-grok-shell/src/extensions/notification.rs) `costUsdTicks`。模型明细和整轮总额只取一层，缺失或不完整时不计价。

### 后续顺序

1. 先在真实设备检查首次登录、失效恢复、密文损坏、设备密钥缺失、拒绝导入、睡眠唤醒、断网与后台开销。
2. 核对真实账号的关注窗口、备注和来源详情，用完整日志复核跨月统计及估价依据。
3. 在真机验证通知授权、锁屏隐私、跨周期去重和点击定位。正式分发前完成签名、公证、升级及回退检查。
4. 自定义脚本、自由布局和 Windows 待权限边界与快照契约稳定后另行评估。

### 原始里程碑与验收（历史规划）

| 里程碑 | 内容 | 验收信号 |
|---|---|---|
| **T0 复用评估**（1 天） | 评估 quotas、Codex App Server 与 rollout | 见下方取舍，真实账号验证单列 |
| **M0 骨架** | Rust core + tokio + C ABI + 两个固定读取器（Codex rollout、OpenRouter）+ macOS 菜单栏 | 窗口换序、陈旧、无数据、唤醒过期、独立来源、负余额、版本错配、golden 测试；真实订阅窗口与真实余额分别验收 |
| **M1 脚本与授权** | 先验证一个内置脚本和一个用户脚本，再扩展官方源、Claude statusline 转发、凭据加密、定时退避、设置和脚本 CLI | 沙箱、超时、字段筛选、同域越权、重定向、429、恢复原配置、凭证隔离均有回归测试 |
| **M2 会话认证** | WKWebView 登录 + cookie jar + `session_expired` 重新登录；多步请求 `next()`；至少 1 个 cookie 型源（Cursor 或火山控制台）跑通 | 登录后 cookie 只发往声明域名；401 后 UI 出现「重新登录」且恢复；cookie 不出现在日志/快照/配置，脚本也读不到 `Set-Cookie` |
| **M3 可定制 dashboard** | 三种部件 + 编辑模式 + 配置校验 + 离线观测恢复 | 跨单位聚合被拒绝并指出是哪条；引用缺失 balance 显示 misconfigured 而非 0；>5 类的环形图自动降级为条形 |
| **M4 本地源** | Codex rollout 补全（最小版已在 M0）、Claude Code JSONL（只有 token 用量，没有额度窗口） | 没有有效窗口时显示「无数据」而非 0；大文件走 core 预筛，对话内容不进 JS |
| **M5（可选）** | 其余内部接口脚本（Claude oauth usage、ChatGPT wham、Copilot internal） | 单独立项 |

**T0 初步取舍**：[quotas 0.8.0](https://docs.rs/crate/quotas/0.8.0) 有 Rust 库和 CLI，覆盖 Claude、Codex、MiniMax、Kimi、GLM 等。其自动发现凭证和终端依赖不适合直接接管本应用的授权与读取，先参考字段映射，不引入整个库。本机 codex-cli 0.180.0 生成的 Schema 确认额度读取方法存在，重置时刻和窗口时长可空。App Server 的登录、进程开销和多账号隔离仍需实测。M0 先读本机日志，仅标「本机日志」，不推断当前登录身份。后续优先验证客户端协议，不静默切换来源。

**不在计划内**：趋势线、耗尽预测、CSV 导出，要做就单独立项。预测尤其不做：百分比是黑盒、样本又少，算出的时间看着精确却不可靠。

**排序理由**：M2（会话）排在 M3（dashboard）之前，因为「能不能拿到数据」比「怎么好看」更靠前；M0 的端到端验收必须包含**一条真实订阅窗口**路径（v1 评审项），不能只用余额验证窗口语义。

---

## 11. 测试与分发

**测试**
- 脚本：fixture 驱动的 `script test`；沙箱逃逸测试；资源上限测试（死循环、内存炸弹、超大输入）；白名单测试（请求未声明 host 被拒）；凭证不泄漏测试（错误信息、输出与日志中不含密钥/cookie，URL 里的占位符被拒绝，`Set-Cookie` 不进脚本）；重定向测试（跳到未授权主机或降级到 http 都停止）；文件筛选测试（对话内容不进脚本，没写 `pick` 被拒绝）；多步请求测试（超过 5 步停止）。
- core：范围断言测试；widget 配置校验测试；并发测试（手动刷新合并、信号量上限、配置变更取消在飞请求）；调度用假时钟；属性测试——**快照里任何数值都必须带 `source`、`fetched_at` 与 `observed_at`**；只推进假时钟、不给新数据，倒计时、陈旧、窗口过期也要跟着变。
- 格式化：相对时间粒度、金额位数、百分比取整的规则只写在 core，配一份「输入 → 期望文字」测试向量，两个 shell 共用；覆盖 59 秒、60 分钟、24 小时、超额、负余额。
- shell：UI 测试吃 `fixtures/*.json`，不编译 Rust。
- 手工：真实账号在 macOS 上跑一遍（睡眠唤醒、断网、key 失效、cookie 过期、脚本改坏）。

**分发**
- `make release` 构建并测试当前架构的优化版，生成 `target/release/TokenTray.app`，启用 Hardened Runtime，最低 macOS 13。开发版仍在 `target/TokenTray.app`。
- `make dmg` 用临时签名生成 `target/release/TokenTray-<版本>-<架构>-local.dmg` 和校验文件。打包时只读挂载镜像、验证应用签名并运行包内自检，随后卸载。此包仅供本机验收。
- 对外发布前先更新 `macos/Info.plist` 的版本和构建号。将 `DEVELOPER_ID_APPLICATION` 设为 Developer ID Application 证书全名，`NOTARY_PROFILE` 设为本机已配置的 notarytool 钥匙串配置名。`make notarize` 会对应用副本和镜像签名，上传镜像至 Apple 公证，等待结果、装订并核验凭证，执行 Gatekeeper 和挂载检查。通过后才输出不带 `-local` 的镜像。不会自动发布给用户。
- 在镜像目录执行 `shasum -a 256 -c <镜像文件名>.sha256`。升级时退出程序、保留上一版应用，再替换应用。回退时退出新版并恢复上一版。保留账号目录、偏好、设备密钥、密文与旧钥匙串条目。旧版无法读取新版保存的密钥。旧版的缓存保留期较短，再次升级只能从仍存在的原始日志回填。
- **不开 App Sandbox**：沙箱会挡住本地文件源（`~/.codex`、`~/.claude`）与 WKWebView 登录的数据存储。代价是不进 Mac App Store。
- 向外部分发 macOS 应用前应完成签名与公证。

---

## 12. 后续平台

Windows 和 Linux 计划复用 `web/`、Tauri 命令和 Rust 核心。加密凭据模块共用。后续需分别接入原生托盘、通知、CLI 账号与登录服务，再测试 WebView2、WebKitGTK 和分发包。本次交付仅包含 macOS。

## 13. 风险与待决

| 风险 | 影响 | 处置 |
|---|---|---|
| **脚本层 = 插件系统** | 安全面与兼容债 | 能力声明 + 首次授权 + core 强制白名单 + 输出校验 + 不远程下载 |
| **持活会话 cookie** | 凭证价值最高 | 不做浏览器导入；登录由用户亲眼完成；每账号独立 jar；只用于授权操作 |
| 脚本/接口语义漂移 | 出现「可信的错数字」 | core 范围 + 语义检查，不通过即停止显示（v1 评审阻断项）；首次取数和低用量时仍可能漏过（§6.1） |
| 组织级统计被误读成个人 | 看到陌生大额数字 | 强制 `scope` 标注 + 首次接入提示 |
| Admin key 权限过大 | 泄露影响面大 | 最小权限文案 + 本地加密保存 + 不记录凭据日志；只读变体见下方缺口 |
| 平台百分比黑盒 | 跨平台比较误导 | 禁止跨账号合计与排序；托盘只显示钉住项；「剩多少」不给编造绝对值 |
| 小窗口容纳不下过多部件 | 可读性崩 | 部件 ≤8；环形 ≤5 类；密度档 8 |
| QuickJS 单线程 | 脚本并发受限 | 先隔离运行，实测后再决定是否并行 |
| 大文件进 JS | 超时/内存爆 | core 按声明的字段流式筛选，输入上限 2MB |
| 本地日志混有完整对话 | 隐私泄漏 | core 固定字段上限，授权框列出实际字段（§6.1、§6.2） |
| 改动用户的 Claude Code 配置 | 弄坏原有状态栏 | 主动开启、先展示改动、备份、关闭时还原（§6.6） |

**实现前必须核实的缺口**
- GLM、Kimi 的接口没有文档，字段随时可能变，接入时用真实账号录 fixture；GLM 团队版的返回是否不同。火山的额度接口有没有官方文档。
- statusline 转发与用户现有脚本是否兼容（多行、颜色、耗时）。
- 各家 rate-limit 政策（决定 §8 的周期是否可行）。
- OpenAI admin key 的只读变体：第三方文档提到 `api.usage.read` 权限，官方文档待确认。Anthropic 已核实：Enterprise 有 `read:analytics`，Console 组织文档只列出 Admin key 与 `org:admin`。
- 火山控制台的 CSRF 值来自响应体（用 `next()`）还是 cookie（用 `{{cookies.<名>}}`）。

**已核实（2026-12-24）**：Anthropic Analytics API 的权限、分页、延迟、粒度（§2.2、§8，[官方文档](https://platform.claude.com/docs/en/manage-claude/usage-cost-analytics-api)）；Claude Code statusline 的 `rate_limits`（§2.1，[官方文档](https://code.claude.com/docs/en/statusline)）；Codex rollout 的额度字段（§2.1，仅本机一个账号，2026-11-09 至 12-24）；MiniMax 额度接口（§2.1，[官方文档](https://platform.minimax.cn/docs/m-plan/usage-rules)）；[SiliconFlow](https://docs.siliconflow.com/cn/api-reference/userinfo/get-user-info) 与 [Moonshot](https://platform.kimi.ai/docs/api/balance) 余额接口有官方文档；`rquickjs` 0.15 的限制 API（§6.2，[docs.rs](https://docs.rs/rquickjs/latest/rquickjs/struct.Runtime.html)）；reqwest 重定向行为（§6.2，[源码](https://github.com/seanmonstar/reqwest/blob/HEAD/src/redirect.rs)）。
