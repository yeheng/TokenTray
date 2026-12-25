export const meta = {
  id: "credits",
  name: "OpenRouter",
  version: 1,
  kind: "official",
  operations: [{
    origin: "https://openrouter.ai",
    method: "GET",
    path: "/api/v1/credits",
    secret: "billing"
  }],
  secrets: [{ id: "billing", label: "Billing 只读密钥", kind: "api_key" }],
  console_url: "https://openrouter.ai/activity"
};

export function request() {
  const op = meta.operations[0];
  return {
    method: op.method,
    url: op.origin + op.path,
    headers: { Authorization: "Bearer {{secrets.billing}}", Accept: "application/json" }
  };
}

export function parse([res], ctx) {
  // Preserve the original decimal digits for subtraction in Rust.
  let payload;
  try {
    payload = JSON.parse(res.body, (_, value, context) =>
      typeof value === "number" ? context.source : value);
  } catch {
    return null;
  }
  const data = payload?.data;
  return { balances: [{
    id: "credit",
    kind: "credit",
    label: "可用余额",
    measure: {
      type: "money",
      currency: "USD",
      amount: { total: data?.total_credits, spent: data?.total_usage }
    },
    observed_at: ctx.now
  }] };
}
