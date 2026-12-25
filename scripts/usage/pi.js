// Pi session JSONL usage rows.
export const meta = {
  id: "pi",
  label: "Pi",
  version: 1,
  reader: {
    type: "jsonl",
    roots: [".pi/agent/sessions"],
    files: { suffix: ".jsonl" },
    tags: { all: ["\"assistant\"", "\"usage\""] },
    pick: [
      "/type", "/id", "/timestamp",
      "/message/role", "/message/provider", "/message/model",
      "/message/responseId", "/message/stopReason", "/message/usage"
    ],
    time: "/timestamp",
    replace_partial: true
  }
};

export function decode(rawState, row) {
  const state = Object.assign({}, rawState);
  return decodeAssistantUsage(state, row, {
    eligible: row.type === "message",
    time: row.timestamp,
    fallbackId: row.id
  });
}
