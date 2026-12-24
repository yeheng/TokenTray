// Kimi For Coding plan usage:
// GET https://api.kimi.com/coding/v1/usages
export const meta = {
  id: "kimi-coding",
  name: "Kimi Coding",
  version: 1,
  kind: "internal",
  scope: "personal",
  operations: [{
    origin: "https://api.kimi.com",
    method: "GET",
    path: "/coding/v1/usages",
    secret: "api_key"
  }],
  secrets: [{ id: "api_key", label: "API Key", kind: "api_key" }],
  cookies: [],
  response_headers: [],
  cadence_ms: 90000,
  stale_after_ms: 180000,
  console_url: "https://www.kimi.com/coding/profile"
};

export function request(ctx) {
  return {
    method: "GET",
    url: "https://api.kimi.com/coding/v1/usages",
    headers: {
      "Authorization": "Bearer {{secrets.api_key}}",
      "Accept": "application/json"
    }
  };
}

export function parse([res], ctx) {
  const payload = JSON.parse(res.body);
  if (!payload || typeof payload !== "object") {
    throw new Error("usages payload invalid");
  }
  const usages = payload.usages && typeof payload.usages === "object" ? payload.usages : {};
  const limits = Array.isArray(payload.limits) ? payload.limits : [];
  function isoMs(text) {
    if (typeof text !== "string" || text.length === 0) return null;
    const value = Date.parse(text);
    return Number.isFinite(value) && value > 0 ? value : null;
  }
  function ratioWindow(entry) {
    if (!entry || typeof entry !== "object") return null;
    const ratio = Number(entry.used_ratio);
    if (!Number.isFinite(ratio) || ratio < 0) return null;
    return { pct: ratio * 100, resetsAt: isoMs(entry.reset_time) };
  }
  let fiveHour = null;
  for (const entry of limits) {
    if (!entry || typeof entry !== "object" || !entry.window || typeof entry.window !== "object") continue;
    if (entry.window.duration !== 300 || entry.window.timeUnit !== "TIME_UNIT_MINUTE") continue;
    const detail = entry.detail;
    if (!detail || typeof detail !== "object") continue;
    const limit = Number(detail.limit);
    let used;
    if (detail.used !== undefined && detail.used !== null) used = Number(detail.used);
    else if (detail.remaining !== undefined && detail.remaining !== null) used = limit - Number(detail.remaining);
    if (!Number.isFinite(limit) || limit <= 0 || used === undefined || !Number.isFinite(used) || used < 0) continue;
    if (fiveHour) throw new Error("duplicate 5h window");
    fiveHour = { pct: used / limit * 100, resetsAt: isoMs(detail.resetTime || detail.reset_time) };
  }
  if (!fiveHour) fiveHour = ratioWindow(usages.limit_5h);
  const monthly = ratioWindow(usages.limit_month_total) || ratioWindow(usages.limit_month_code);
  const balances = [];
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
  if (monthly) {
    balances.push({
      id: "month",
      kind: "quota",
      label: "月窗口",
      window: "monthly",
      measure: { type: "percent", pct: monthly.pct },
      observed_at: ctx.now,
      resets_at: monthly.resetsAt
    });
  }
  if (balances.length === 0) {
    throw new Error("no coding plan windows");
  }
  return { balances };
}
