// Shared helpers injected before every built-in quota/balance script.
function quotaNumber(value) {
  if (typeof value === "number") return value;
  return typeof value === "string" && /^[0-9]+(\.[0-9]+)?$/.test(value) ? Number(value) : NaN;
}

function bearerGet(url) {
  return {
    method: "GET",
    url,
    headers: {
      "Authorization": "Bearer {{secrets.api_key}}",
      "Accept": "application/json"
    }
  };
}

function apiKeyGet(url) {
  return {
    method: "GET",
    url,
    headers: {
      "Authorization": "{{secrets.api_key}}",
      "Accept": "application/json"
    }
  };
}

function creditBalance(observedAt, amount, currency) {
  return {
    balances: [{
      id: "balance",
      kind: "credit",
      label: "可用余额",
      measure: { type: "money", amount, currency },
      observed_at: observedAt
    }]
  };
}

function quotaBalance(observedAt, id, label, window, pct, resetsAt, derived = false) {
  return {
    id,
    kind: "quota",
    derived,
    label,
    window,
    measure: { type: "percent", pct },
    observed_at: observedAt,
    resets_at: resetsAt
  };
}
