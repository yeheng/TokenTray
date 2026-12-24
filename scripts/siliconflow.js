// SiliconFlow account balance (official API):
// GET https://api.siliconflow.cn/v1/user/info
export const meta = {
  id: "siliconflow",
  name: "SiliconFlow",
  version: 1,
  kind: "official",
  scope: "unknown",
  operations: [{
    origin: "https://api.siliconflow.cn",
    method: "GET",
    path: "/v1/user/info",
    secret: "api_key"
  }],
  secrets: [{ id: "api_key", label: "API Key", kind: "api_key" }],
  cookies: [],
  response_headers: [],
  cadence_ms: 300000,
  stale_after_ms: 600000,
  console_url: "https://cloud.siliconflow.cn/account/bill"
};

export function request(ctx) {
  return {
    method: "GET",
    url: "https://api.siliconflow.cn/v1/user/info",
    headers: {
      "Authorization": "Bearer {{secrets.api_key}}",
      "Accept": "application/json"
    }
  };
}

export function parse([res], ctx) {
  const payload = JSON.parse(res.body);
  if (!payload || payload.status !== true || !payload.data || typeof payload.data !== "object") {
    throw new Error("user info invalid");
  }
  const raw = payload.data.totalBalance;
  if (typeof raw !== "string" && typeof raw !== "number") {
    throw new Error("totalBalance missing");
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
