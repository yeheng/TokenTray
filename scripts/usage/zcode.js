// ZCode SQLite request usage rows.
export const meta = {
  id: "zcode",
  label: "ZCode",
  version: 1,
  reader: {
    type: "sqlite",
    path: ".zcode/cli/db/db.sqlite",
    query: "SELECT completed_at, model_id, input_tokens, cache_read_input_tokens, output_tokens, cache_creation_input_tokens, computed_total_tokens FROM model_usage WHERE completed_at > ?1 AND completed_at <= ?2"
  }
};

export function decode(rawState, row) {
  const state = Object.assign({}, rawState);
  const at = count(row.completed_at);
  const input = count(row.input_tokens);
  const read = count(row.cache_read_input_tokens);
  const output = count(row.output_tokens);
  const write = count(row.cache_creation_input_tokens);
  const total = count(row.computed_total_tokens);
  if (total < output + read + write) throw new Error("total too small");
  const fresh = total - output - read - write;
  if (input !== fresh && input !== total - output) {
    throw new Error("cache categories do not reconcile");
  }
  if (total === 0) return { state, event: null };
  const model = {
    name: modelName(typeof row.model_id === "string" ? row.model_id : null),
    parts: [fresh, read, output, write],
    hour_writes: 0,
    ticks: null
  };
  return {
    state,
    event: {
      id: [at, model.name, fresh, read, output, write],
      at,
      complete: true,
      models: [model]
    }
  };
}
