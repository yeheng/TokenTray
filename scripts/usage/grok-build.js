// Grok Build session updates JSONL usage rows.
export const meta = {
  id: "grok-build",
  label: "Grok Build",
  version: 1,
  reader: {
    type: "jsonl",
    roots: [".grok/sessions", ".grok/archived_sessions"],
    files: { exact: "updates.jsonl" },
    tags: { all: ["\"turn_completed\""] },
    pick: [
      "/method", "/timestamp",
      "/params/update/sessionUpdate", "/params/update/prompt_id",
      "/params/update/model", "/params/update/usage"
    ],
    time: "/timestamp",
    replace_partial: false
  }
};

function ticksOf(usage, item) {
  if (usage.usageIsIncomplete === true || usage.costIsPartial === true || item.costIsPartial === true) {
    return null;
  }
  const raw = item.costUsdTicks;
  if (typeof raw === "number" && Number.isSafeInteger(raw) && raw >= 0) return raw;
  if (typeof raw === "string" && /^[0-9]+$/.test(raw)) return raw;
  return null;
}

export function decode(rawState, row, ctx) {
  const state = Object.assign({}, rawState);
  const update = row.params && row.params.update ? row.params.update : {};
  const usage = update.usage;
  if (row.method !== "_x.ai/session/update" || update.sessionUpdate !== "turn_completed" ||
      usage === null || usage === undefined) {
    return { state, event: null };
  }
  const at = timestamp(row.timestamp);
  const prompt = typeof update.prompt_id === "string" && update.prompt_id.length > 0
    ? update.prompt_id : null;
  const id = [ctx.parent, prompt, prompt === null ? ctx.offset : null];
  function model(rawName, item) {
    const input = count(item.inputTokens);
    const cached = optional(item.cachedReadTokens);
    const output = count(item.outputTokens);
    if (input < cached) throw new Error("cached input invalid");
    return {
      name: modelName(rawName),
      parts: [input - cached, cached, output, 0],
      hour_writes: 0,
      ticks: ticksOf(usage, item)
    };
  }
  const usageMap = usage.modelUsage && typeof usage.modelUsage === "object" &&
    !Array.isArray(usage.modelUsage) ? usage.modelUsage : null;
  let models;
  if (usageMap && Object.keys(usageMap).length > 0) {
    models = Object.keys(usageMap).map((name) => model(name, usageMap[name]));
  } else {
    const name = typeof usage.model === "string" && usage.model.length > 0 ? usage.model : update.model;
    models = [model(name, usage)];
  }
  return { state, event: { id, at, complete: true, models } };
}
