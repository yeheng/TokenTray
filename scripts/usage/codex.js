// Codex rollout usage rows.
export const meta = {
  id: "codex-rollout",
  label: "Codex",
  version: 1,
  reader: {
    type: "jsonl",
    roots: [".codex/sessions", ".codex/archived_sessions"],
    files: { prefix: "rollout-", suffix: ".jsonl" },
    tags: {
      any: ["\"token_count\"", "\"session_meta\"", "\"turn_context\"", "\"thread_settings_applied\""]
    },
    pick: [
      "/type", "/timestamp", "/ordinal",
      "/payload/type", "/payload/model", "/payload/thread_settings/model",
      "/payload/id", "/payload/forked_from_id", "/payload/parent_thread_id",
      "/payload/forked_from_ordinal_exclusive",
      "/payload/info/total_token_usage", "/payload/info/last_token_usage"
    ],
    time: "/timestamp",
    retain_old: { path: "/type", equals: "session_meta" },
    replace_partial: false
  }
};

function counts(raw) {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return null;
  if (raw.input_tokens === null || raw.cached_input_tokens === null ||
      raw.output_tokens === null || raw.total_tokens === null) return null;
  const input = count(raw.input_tokens);
  const cached = count(raw.cached_input_tokens);
  const write = raw.cache_write_input_tokens === undefined ? 0 : count(raw.cache_write_input_tokens);
  const output = count(raw.output_tokens);
  const total = count(raw.total_tokens);
  if (input + output !== total) return null;
  const fresh = input - cached - write;
  if (fresh < 0) return null;
  return [fresh, cached, output, write];
}

function same(left, right) {
  return !!left && !!right && left.every((value, index) => value === right[index]);
}

function zero(parts) {
  return parts.every((value) => value === 0);
}

export function decode(rawState, row, ctx) {
  const state = Object.assign({}, rawState);
  const payload = row.payload && typeof row.payload === "object" ? row.payload : {};
  if (row.type === "turn_context" ||
      (row.type === "event_msg" && payload.type === "thread_settings_applied")) {
    const nested = payload.thread_settings && typeof payload.thread_settings === "object"
      ? payload.thread_settings.model : undefined;
    state.model = modelName(payload.model !== undefined ? payload.model : nested);
    return { state, event: null };
  }
  if (row.type === "session_meta") {
    state.thread = typeof payload.id === "string" ? payload.id : null;
    state.fork_end = typeof payload.forked_from_ordinal_exclusive === "number" &&
      Number.isSafeInteger(payload.forked_from_ordinal_exclusive) &&
      payload.forked_from_ordinal_exclusive >= 0
      ? payload.forked_from_ordinal_exclusive : null;
    if (typeof payload.forked_from_id === "string" || typeof payload.parent_thread_id === "string") {
      state.fork_time = timestamp(row.timestamp);
    }
    return { state, event: null };
  }
  if (row.type !== "event_msg" || payload.type !== "token_count" || payload.info == null) {
    return { state, event: null };
  }
  const at = timestamp(row.timestamp);
  const info = payload.info;
  const totalRaw = info.total_token_usage;
  const lastRaw = info.last_token_usage;
  const total = totalRaw === undefined || totalRaw === null ? null : counts(totalRaw);
  if (totalRaw !== undefined && totalRaw !== null && total === null) {
    throw new Error("total usage invalid");
  }
  if (total !== null && same(state.previous, total)) {
    return { state, event: null };
  }
  state.previous = total;
  const prior = Array.isArray(state.high) ? state.high : null;
  if (total !== null) {
    state.high = prior ? prior.map((value, index) => Math.max(value, total[index])) : total.slice();
  }
  let inherited;
  if (state.fork_end !== null && state.fork_end !== undefined &&
      typeof row.ordinal === "number" && Number.isSafeInteger(row.ordinal) && row.ordinal >= 0) {
    inherited = row.ordinal < state.fork_end;
  } else {
    inherited = state.fork_time !== null && state.fork_time !== undefined && at <= state.fork_time;
  }
  if (inherited) return { state, event: null };
  const last = lastRaw === undefined || lastRaw === null ? null : counts(lastRaw);
  if (lastRaw !== undefined && lastRaw !== null && last === null) {
    throw new Error("last usage invalid");
  }
  let parts;
  if (last !== null && !zero(last)) {
    parts = last;
  } else if (prior !== null && total !== null) {
    parts = total.map((value, index) => Math.max(0, value - prior[index]));
  } else {
    return { state, event: null };
  }
  const thread = typeof state.thread === "string" && state.thread.length > 0 ? state.thread : ctx.file;
  const ordinal = typeof row.ordinal === "number" && Number.isSafeInteger(row.ordinal) && row.ordinal >= 0
    ? row.ordinal : null;
  const fallback = total === null ? [at, ordinal] : null;
  const id = [thread, total, parts, fallback];
  return {
    state,
    event: {
      id,
      at,
      complete: true,
      models: [{
        name: modelName(state.model),
        parts,
        hour_writes: 0,
        ticks: null
      }]
    }
  };
}
