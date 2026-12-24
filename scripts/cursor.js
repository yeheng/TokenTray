// Cursor usage summary (undocumented cookie endpoint used by the web dashboard):
// GET https://cursor.com/api/usage-summary
// Requires the WorkosCursorSessionToken cookie collected from WKWebView login.
export const meta = {
  id: "cursor",
  name: "Cursor",
  version: 1,
  kind: "internal",
  scope: "personal",
  operations: [{
    origin: "https://cursor.com",
    method: "GET",
    path: "/api/usage-summary",
    cookies: ["WorkosCursorSessionToken"]
  }],
  secrets: [],
  cookies: [{ name: "WorkosCursorSessionToken", domain: "cursor.com" }],
  login: { url: "https://cursor.com/login", domains: ["cursor.com"] },
  response_headers: [],
  cadence_ms: 300000,
  stale_after_ms: 600000,
  console_url: "https://cursor.com/dashboard"
};

export function request(ctx) {
  return {
    method: "GET",
    url: "https://cursor.com/api/usage-summary",
    headers: {
      "Cookie": "WorkosCursorSessionToken={{cookies.WorkosCursorSessionToken}}",
      "Accept": "application/json"
    }
  };
}

export function parse([res], ctx) {
  const payload = JSON.parse(res.body);
  if (!payload || typeof payload !== "object") {
    throw new Error("usage summary invalid");
  }
  const plan = payload.individualUsage && payload.individualUsage.plan;
  if (!plan || typeof plan !== "object") {
    throw new Error("plan usage missing");
  }
  let pct = Number(plan.totalPercentUsed);
  if (!Number.isFinite(pct) || pct < 0) {
    if (typeof plan.used === "number" && typeof plan.limit === "number" && plan.limit > 0) {
      pct = plan.used / plan.limit * 100;
    } else {
      throw new Error("totalPercentUsed missing");
    }
  }
  const resetText = payload.billingCycleEnd;
  let reset = typeof resetText === "string" ? Date.parse(resetText) : NaN;
  return {
    balances: [{
      id: "cycle",
      kind: "quota",
      label: "本月用量",
      window: "monthly",
      measure: { type: "percent", pct },
      observed_at: ctx.now,
      resets_at: Number.isFinite(reset) && reset > 0 ? reset : null
    }]
  };
}
