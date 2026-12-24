// GLM Coding Plan quota (undocumented internal endpoint used by the official plugin):
// GET https://open.bigmodel.cn/api/monitor/usage/quota/limit
// Authorization carries the raw API key (no Bearer prefix).
export const meta = {
  id: "glm-coding-plan",
  name: "GLM Coding Plan",
  version: 1,
  kind: "internal",
  scope: "personal",
  operations: [{
    origin: "https://open.bigmodel.cn",
    method: "GET",
    path: "/api/monitor/usage/quota/limit",
    secret: "api_key"
  }],
  secrets: [{ id: "api_key", label: "API Key", kind: "api_key" }],
  cookies: [],
  response_headers: [],
  cadence_ms: 90000,
  stale_after_ms: 180000,
  console_url: "https://open.bigmodel.cn/console/usage"
};

export function request(ctx) {
  return {
    method: "GET",
    url: "https://open.bigmodel.cn/api/monitor/usage/quota/limit",
    headers: {
      "Authorization": "{{secrets.api_key}}",
      "Accept": "application/json"
    }
  };
}

export function parse([res], ctx) {
  const payload = JSON.parse(res.body);
  if (!payload || payload.success === false || payload.code !== 200) {
    throw new Error("quota request failed");
  }
  const data = payload.data;
  if (!data || !Array.isArray(data.limits)) {
    throw new Error("limits missing");
  }
  function tokenWindow(unit, number) {
    const matches = data.limits.filter(
      (limit) => limit && limit.type === "TOKENS_LIMIT" && limit.unit === unit && limit.number === number
    );
    if (matches.length > 1) throw new Error("duplicate quota window");
    if (matches.length === 0) return null;
    const window = matches[0];
    if (typeof window.percentage !== "number" || !Number.isFinite(window.percentage) || window.percentage < 0) {
      throw new Error("percentage invalid");
    }
    const reset = window.nextResetTime;
    return {
      pct: window.percentage,
      resetsAt: typeof reset === "number" && Number.isFinite(reset) && reset > 0 ? reset : null
    };
  }
  const balances = [];
  const fiveHour = tokenWindow(3, 5);
  if (fiveHour) {
    balances.push({
      id: "5h",
      kind: "quota",
      label: "5 小时窗口",
      window: "rolling_5h",
      measure: { type: "percent", pct: fiveHour.pct },
      observed_at: ctx.now,
      resets_at: fiveHour.resetsAt
    });
  }
  const weekly = tokenWindow(6, 1);
  if (weekly) {
    balances.push({
      id: "week",
      kind: "quota",
      label: "周窗口",
      window: "weekly",
      measure: { type: "percent", pct: weekly.pct },
      observed_at: ctx.now,
      resets_at: weekly.resetsAt
    });
  }
  if (balances.length === 0) {
    throw new Error("no coding plan windows");
  }
  return { balances };
}
