// Shared helpers injected before every built-in usage script.
const PREFIXES = ["gpt-", "claude-", "grok-", "o3", "o4-", "glm-", "minimax-", "deepseek-", "mimo-", "gemini-", "qwen-", "kimi-"];

function modelName(raw) {
  if (typeof raw !== "string" || raw.length > 80) return "unknown";
  const lower = raw.toLowerCase();
  if (!PREFIXES.some((prefix) => lower.startsWith(prefix))) return "unknown";
  if (!/^[A-Za-z0-9._-]+$/.test(raw)) return "unknown";
  return raw;
}

function timestamp(value) {
  if (typeof value === "number" && Number.isSafeInteger(value)) {
    return value > 0 && value < 1e10 ? value * 1000 : value;
  }
  if (typeof value === "string") {
    const parsed = Date.parse(value);
    if (Number.isFinite(parsed)) return parsed;
  }
  throw new Error("timestamp invalid");
}

function count(value) {
  if (typeof value !== "number" || !Number.isSafeInteger(value) || value < 0) {
    throw new Error("count invalid");
  }
  return value;
}

function optional(value) {
  return value === undefined || value === null ? 0 : count(value);
}

function decodeAssistantUsage(state, row, options) {
  const message = row.message || {};
  const usage = message.usage;
  if (!options.eligible || message.role !== "assistant" || usage === null || usage === undefined) {
    return { state, event: null };
  }
  const at = timestamp(options.time);
  let id;
  if (typeof message.responseId === "string" && message.responseId.length > 0) {
    id = [typeof message.provider === "string" ? message.provider : null, message.responseId];
  } else {
    if (typeof options.fallbackId !== "string" || options.fallbackId.length === 0) {
      throw new Error("record id missing");
    }
    id = [at, options.fallbackId];
  }
  const parts = [
    count(usage.input),
    optional(usage.cacheRead),
    count(usage.output),
    optional(usage.cacheWrite)
  ];
  const sum = parts.reduce((total, value) => total + value, 0);
  const hourWrites = optional(usage.cacheWrite1h);
  if ((usage.totalTokens !== undefined && usage.totalTokens !== null && usage.totalTokens !== sum) ||
      hourWrites > parts[3]) {
    throw new Error("usage total invalid");
  }
  let ticks = null;
  const cost = usage.cost;
  if (cost && typeof cost === "object" && !Array.isArray(cost) &&
      typeof cost.total === "number" && Number.isFinite(cost.total)) {
    if (cost.total > 0 || (cost.total === 0 && cost.totalFromProvider === true)) {
      const scaled = Math.round(cost.total * 1e10);
      if (Number.isSafeInteger(scaled) && scaled >= 0) ticks = scaled;
    }
  }
  return {
    state,
    event: {
      id,
      at,
      complete: message.stopReason !== "pending",
      models: [{
        name: modelName(message.model),
        parts,
        hour_writes: hourWrites,
        ticks
      }]
    }
  };
}
