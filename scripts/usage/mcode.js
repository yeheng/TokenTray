// mcode session JSONL usage rows.
export const meta = {
  id: "mcode",
  label: "mcode",
  version: 1,
  reader: {
    type: "jsonl",
    roots: [".minimax/v2/sessions"],
    files: { exact: "messages.jsonl" },
    tags: { all: ["\"assistant\"", "\"usage\""] },
    pick: [
      "/message_id", "/message/role", "/message/provider", "/message/model",
      "/message/responseId", "/message/stopReason", "/message/timestamp", "/message/usage"
    ],
    time: "/message/timestamp",
    replace_partial: true
  }
};

export function decode(rawState, row) {
  const state = Object.assign({}, rawState);
  const message = row.message || {};
  return decodeAssistantUsage(state, row, {
    eligible: true,
    time: message.timestamp,
    fallbackId: row.message_id
  });
}
