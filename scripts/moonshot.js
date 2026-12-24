// Moonshot / Kimi Open Platform balance (official API, CN region CNY):
// GET https://api.moonshot.cn/v1/users/me/balance
export const meta = {
  id: "moonshot",
  name: "Moonshot",
  version: 1,
  kind: "official",
  scope: "unknown",
  operations: [{
    origin: "https://api.moonshot.cn",
    method: "GET",
    path: "/v1/users/me/balance",
    secret: "api_key"
  }],
  secrets: [{ id: "api_key", label: "API Key", kind: "api_key" }],
  cookies: [],
  response_headers: [],
  cadence_ms: 300000,
  stale_after_ms: 600000,
  console_url: "https://platform.moonshot.cn/console/account"
};

export function request(ctx) {
  return {
    method: "GET",
    url: "https://api.moonshot.cn/v1/users/me/balance",
    headers: {
      "Authorization": "Bearer {{secrets.api_key}}",
      "Accept": "application/json"
    }
  };
}

export function parse([res], ctx) {
  const payload = JSON.parse(res.body);
  if (!payload || payload.status !== true || !payload.data || typeof payload.data !== "object") {
    throw new Error("balance payload invalid");
  }
  const raw = payload.data.available_balance;
  if (typeof raw !== "number" || !Number.isFinite(raw)) {
    throw new Error("available_balance missing");
  }
  return {
    balances: [{
      id: "balance",
      kind: "credit",
      label: "可用余额",
      measure: { type: "money", amount: String(raw), currency: "CNY" },
      observed_at: ctx.now
    }]
  };
}
