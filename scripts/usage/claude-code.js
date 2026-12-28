// Claude Code session JSONL usage rows.
export const meta = {
  id: "claude-code",
  label: "Claude Code",
  version: 2,
  reader: {
    type: "jsonl",
    roots: [".claude/projects"],
    files: { suffix: ".jsonl" },
    tags: { all: ["\"assistant\"", "\"usage\""] },
    pick: [
      "/type", "/timestamp", "/sessionId", "/isSidechain", "/agentId",
      "/message/id", "/message/model", "/message/stop_reason", "/message/usage"
    ],
    time: "/timestamp",
    replace_partial: true
  }
};

export function decode(rawState, row) {
  const state = Object.assign({}, rawState);
  const message = row.message || {};
  const usage = message.usage;
  if (row.type !== "assistant" || usage === null || usage === undefined || message.model === "<synthetic>") {
    return { state, event: null };
  }
  if (typeof message.id !== "string" || message.id.length === 0) {
    throw new Error("message id missing");
  }
  const oneHour = usage.cache_creation && typeof usage.cache_creation === "object"
    ? usage.cache_creation.ephemeral_1h_input_tokens : undefined;
  return {
    state,
    event: {
      id: message.id,
      at: timestamp(row.timestamp),
      complete: typeof message.stop_reason === "string",
      models: [{
        name: modelName(message.model),
        session: row.sessionId,
        subagent: row.isSidechain === true || (typeof row.agentId === "string" && row.agentId.length > 0),
        parts: [
          count(usage.input_tokens),
          optional(usage.cache_read_input_tokens),
          count(usage.output_tokens),
          optional(usage.cache_creation_input_tokens)
        ],
        hour_writes: optional(oneHour),
        ticks: null
      }]
    }
  };
}
