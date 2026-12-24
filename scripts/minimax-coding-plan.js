// MiniMax M Plan usage (official API):
// GET https://api.minimax.cn/backend/account/token_plan/remains_percent
export const meta = {
  id: "minimax-coding-plan",
  name: "MiniMax M Plan",
  version: 1,
  kind: "official",
  scope: "personal",
  operations: [{
    origin: "https://api.minimax.cn",
    method: "GET",
    path: "/backend/account/token_plan/remains_percent",
    secret: "api_key"
  }],
  secrets: [{ id: "api_key", label: "订阅 Key", kind: "api_key" }],
  cookies: [],
  response_headers: [],
  cadence_ms: 90000,
  stale_after_ms: 180000,
  console_url: "https://platform.minimax.cn/console/usage"
};

export function request(ctx) {
  return {
    method: "GET",
    url: "https://api.minimax.cn/backend/account/token_plan/remains_percent",
    headers: {
      "Authorization": "Bearer {{secrets.api_key}}",
      "Accept": "application/json"
    }
  };
}

export function parse([res], ctx) {
  const payload = JSON.parse(res.body);
  if (!payload || typeof payload !== "object") {
    throw new Error("usage payload invalid");
  }
  if (payload.base_resp && typeof payload.base_resp.status_code === "number" && payload.base_resp.status_code !== 0) {
    throw new Error("minimax error status");
  }
  if (!Array.isArray(payload.model_remains)) {
    throw new Error("model_remains missing");
  }
  const row = payload.model_remains.find((item) => item && item.model_name === "general");
  if (!row) {
    throw new Error("general quota missing");
  }
  function pctOf(raw) {
    if (typeof raw !== "string" || !/^[0-9]+(\.[0-9]+)?%$/.test(raw)) {
      throw new Error("percent string invalid");
    }
    return Number(raw.slice(0, -1));
  }
  function resetOf(raw) {
    return typeof raw === "number" && Number.isFinite(raw) && raw > 0 ? raw : null;
  }
  const balances = [];
  if (row.current_interval_status !== 3 && row.current_interval_used_percent != null) {
    balances.push({
      id: "5h",
      kind: "quota",
      label: "5 小时窗口",
      window: "rolling_5h",
      measure: { type: "percent", pct: pctOf(row.current_interval_used_percent) },
      observed_at: ctx.now,
      resets_at: resetOf(row.end_time)
    });
  }
  if (row.current_weekly_status !== 3 && row.current_weekly_used_percent != null) {
    balances.push({
      id: "week",
      kind: "quota",
      label: "周窗口",
      window: "weekly",
      measure: { type: "percent", pct: pctOf(row.current_weekly_used_percent) },
      observed_at: ctx.now,
      resets_at: resetOf(row.weekly_end_time)
    });
  }
  if (balances.length === 0) {
    throw new Error("no quota windows");
  }
  return { balances };
}
