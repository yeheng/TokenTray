// DeepSeek Open Platform balance (official API):
// GET https://api.deepseek.com/user/balance
export const meta = {
  id: "deepseek",
  name: "DeepSeek",
  version: 1,
  kind: "official",
  scope: "unknown",
  operations: [{
    origin: "https://api.deepseek.com",
    method: "GET",
    path: "/user/balance",
    secret: "api_key"
  }],
  secrets: [{ id: "api_key", label: "API Key", kind: "api_key" }],
  cookies: [],
  response_headers: [],
  cadence_ms: 300000,
  stale_after_ms: 600000,
  console_url: "https://platform.deepseek.com/top_up"
};

export function request(ctx) {
  return {
    method: "GET",
    url: "https://api.deepseek.com/user/balance",
    headers: {
      "Authorization": "Bearer {{secrets.api_key}}",
      "Accept": "application/json"
    }
  };
}

export function parse([res], ctx) {
  const data = JSON.parse(res.body);
  if (!data || !Array.isArray(data.balance_infos) || data.balance_infos.length === 0) {
    throw new Error("balance_infos missing");
  }
  const info = data.balance_infos.find((b) => b && b.currency === "CNY") || data.balance_infos[0];
  if (!info || typeof info.total_balance !== "string" || typeof info.currency !== "string") {
    throw new Error("balance entry invalid");
  }
  return {
    balances: [{
      id: "balance",
      kind: "credit",
      label: "可用余额",
      measure: { type: "money", amount: info.total_balance, currency: info.currency },
      observed_at: ctx.now
    }]
  };
}
