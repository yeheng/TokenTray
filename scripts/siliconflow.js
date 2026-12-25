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
  return bearerGet("https://api.siliconflow.cn/v1/user/info");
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
  return creditBalance(ctx.now, String(raw), "CNY");
}
