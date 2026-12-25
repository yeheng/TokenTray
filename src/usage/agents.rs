use super::*;

pub(super) static AGENTS: &[Agent] = &[
    Agent {
        id: CODEX_ID,
        label: "Codex",
        reader: Reader::Jsonl(Jsonl {
            roots: &[".codex/sessions", ".codex/archived_sessions"],
            matches: |name| name.starts_with("rollout-") && name.ends_with(".jsonl"),
            relevant: |line| {
                [
                    "\"token_count\"",
                    "\"session_meta\"",
                    "\"turn_context\"",
                    "\"thread_settings_applied\"",
                ]
                .iter()
                .any(|tag| line.contains(tag))
            },
            decode: |cursor, row, loc| cursor.codex(row, loc.file),
            replace_partial: false,
        }),
    },
    Agent {
        id: "claude-code",
        label: "Claude Code",
        reader: Reader::Jsonl(Jsonl {
            roots: &[".claude/projects"],
            matches: |name| name.ends_with(".jsonl"),
            relevant: |line| line.contains("\"assistant\"") && line.contains("\"usage\""),
            decode: |_, row, _| claude(row),
            replace_partial: true,
        }),
    },
    Agent {
        id: "grok-build",
        label: "Grok Build",
        reader: Reader::Jsonl(Jsonl {
            roots: &[".grok/sessions", ".grok/archived_sessions"],
            matches: |name| name == "updates.jsonl",
            relevant: |line| line.contains("\"turn_completed\""),
            decode: |_, row, loc| {
                let session = loc
                    .path
                    .parent()
                    .and_then(Path::file_name)
                    .ok_or(Health::ReadError)?;
                grok(row, &key(session.as_encoded_bytes()), loc.offset)
            },
            replace_partial: false,
        }),
    },
    Agent {
        id: "pi",
        label: "Pi",
        reader: Reader::Jsonl(Jsonl {
            roots: &[".pi/agent/sessions"],
            matches: |name| name.ends_with(".jsonl"),
            relevant: |line| line.contains("\"assistant\"") && line.contains("\"usage\""),
            decode: |_, row, _| pi(row),
            replace_partial: true,
        }),
    },
    Agent {
        id: "mcode",
        label: "mcode",
        reader: Reader::Jsonl(Jsonl {
            roots: &[".minimax/v2/sessions"],
            matches: |name| name == "messages.jsonl",
            relevant: |line| line.contains("\"assistant\"") && line.contains("\"usage\""),
            decode: |_, row, _| mcode(row),
            replace_partial: true,
        }),
    },
    Agent {
        id: "zcode",
        label: "ZCode",
        reader: Reader::Direct(zcode),
    },
];

#[derive(Deserialize)]
struct Counts {
    input_tokens: u64,
    cached_input_tokens: u64,
    #[serde(default)]
    cache_write_input_tokens: u64,
    output_tokens: u64,
    total_tokens: u64,
}

impl Counts {
    fn parts(self) -> Option<Parts> {
        if self.input_tokens.checked_add(self.output_tokens)? != self.total_tokens {
            return None;
        }
        Some([
            self.input_tokens
                .checked_sub(self.cached_input_tokens)?
                .checked_sub(self.cache_write_input_tokens)?,
            self.cached_input_tokens,
            self.output_tokens,
            self.cache_write_input_tokens,
        ])
    }
}

impl Cursor {
    fn codex(&mut self, row: &Value, file: &Key) -> Result<Option<Event>, Health> {
        let p = &row["payload"];
        if row["type"] == "turn_context"
            || (row["type"] == "event_msg" && p["type"] == "thread_settings_applied")
        {
            self.model = model_name(
                p["model"]
                    .as_str()
                    .or_else(|| p["thread_settings"]["model"].as_str()),
            );
            return Ok(None);
        }
        if row["type"] == "session_meta" {
            self.thread = p["id"].as_str().map(|id| key(id.as_bytes()));
            self.fork_end = p["forked_from_ordinal_exclusive"].as_u64();
            if p["forked_from_id"].is_string() || p["parent_thread_id"].is_string() {
                self.fork_time = Some(timestamp(row)?);
            }
            return Ok(None);
        }
        if row["type"] != "event_msg" || p["type"] != "token_count" || p["info"].is_null() {
            return Ok(None);
        }
        let at = timestamp(row)?;
        let info = &p["info"];
        let parse = |name: &str| {
            serde_json::from_value::<Counts>(info[name].clone())
                .ok()
                .and_then(Counts::parts)
        };
        let total = parse("total_token_usage");
        if !info["total_token_usage"].is_null() && total.is_none() {
            return Err(Health::SchemaChanged);
        }
        if total.is_some() && self.previous == total {
            return Ok(None);
        }
        self.previous = total;
        let prior = self.high;
        if let Some(t) = total {
            self.high = Some(prior.map_or(t, |h| std::array::from_fn(|i| h[i].max(t[i]))));
        }
        // Copied parent history establishes a baseline, never a child charge.
        let inherited = match (self.fork_end, row["ordinal"].as_u64()) {
            (Some(end), Some(ordinal)) => ordinal < end,
            _ => self.fork_time.is_some_and(|start| at <= start),
        };
        if inherited {
            return Ok(None);
        }
        let last = parse("last_token_usage");
        let parts = match last {
            Some(last) if last != [0; 4] => last,
            None if !info["last_token_usage"].is_null() => {
                return Err(Health::SchemaChanged);
            }
            _ => match (prior, total) {
                (Some(prev), Some(t)) => std::array::from_fn(|i| t[i].saturating_sub(prev[i])),
                // No per-call usage or baseline: the first total can include hours of history.
                _ => return Ok(None),
            },
        };
        // A lane can replay a prior cumulative snapshot with a new timestamp.
        let thread = self.thread.as_ref().unwrap_or(file);
        let fallback = total.is_none().then_some((at, row["ordinal"].as_u64()));
        let id = key(&serde_json::to_vec(&(thread, total, parts, fallback)).unwrap());
        Ok(Some(Event {
            id,
            at,
            models: vec![Model {
                name: model_name(Some(&self.model)),
                parts,
                hour_writes: 0,
                ticks: None,
            }],
            complete: true,
        }))
    }
}

fn claude(row: &Value) -> Result<Option<Event>, Health> {
    let m = &row["message"];
    let u = &m["usage"];
    if row["type"] != "assistant" || u.is_null() || m["model"] == "<synthetic>" {
        return Ok(None);
    }
    let id = m["id"]
        .as_str()
        .filter(|v| !v.is_empty())
        .ok_or(Health::SchemaChanged)?;
    Ok(Some(Event {
        id: key(id.as_bytes()),
        at: timestamp(row)?,
        complete: m["stop_reason"].is_string(),
        models: vec![Model {
            name: model_name(m["model"].as_str()),
            ticks: None,
            hour_writes: optional_count(&u["cache_creation"]["ephemeral_1h_input_tokens"])?,
            parts: [
                u["input_tokens"].as_u64().ok_or(Health::SchemaChanged)?,
                optional_count(&u["cache_read_input_tokens"])?,
                u["output_tokens"].as_u64().ok_or(Health::SchemaChanged)?,
                optional_count(&u["cache_creation_input_tokens"])?,
            ],
        }],
    }))
}

fn grok(row: &Value, session: &Key, offset: u64) -> Result<Option<Event>, Health> {
    let update = &row["params"]["update"];
    let usage = &update["usage"];
    if row["method"] != "_x.ai/session/update"
        || update["sessionUpdate"] != "turn_completed"
        || usage.is_null()
    {
        return Ok(None);
    }
    let at = timestamp(row)?;
    let prompt = update["prompt_id"].as_str().filter(|s| !s.is_empty());
    let id =
        key(&serde_json::to_vec(&(session, prompt, prompt.is_none().then_some(offset))).unwrap());
    let parse = |name: Option<&str>, u: &Value| -> Result<Model, Health> {
        let input = u["inputTokens"].as_u64().ok_or(Health::SchemaChanged)?;
        let cached = optional_count(&u["cachedReadTokens"])?;
        let output = u["outputTokens"].as_u64().ok_or(Health::SchemaChanged)?;
        let cost = &u["costUsdTicks"];
        let ticks = if usage["usageIsIncomplete"] == true
            || usage["costIsPartial"] == true
            || u["costIsPartial"] == true
        {
            None
        } else {
            cost.as_u64().or_else(|| cost.as_str()?.parse().ok())
        };
        Ok(Model {
            name: model_name(name),
            parts: [
                input.checked_sub(cached).ok_or(Health::SchemaChanged)?,
                cached,
                output,
                0,
            ],
            ticks,
            hour_writes: 0,
        })
    };
    let models = if let Some(map) = usage["modelUsage"].as_object().filter(|m| !m.is_empty()) {
        map.iter()
            .map(|(name, u)| parse(Some(name), u))
            .collect::<Result<_, _>>()?
    } else {
        vec![parse(
            usage["model"].as_str().or(update["model"].as_str()),
            usage,
        )?]
    };
    Ok(Some(Event {
        id,
        at,
        models,
        complete: true,
    }))
}

fn pi(row: &Value) -> Result<Option<Event>, Health> {
    let message = &row["message"];
    if row["type"] != "message" || message["role"] != "assistant" || message["usage"].is_null() {
        return Ok(None);
    }
    let at = timestamp(row)?;
    Ok(Some(assistant_usage(message, at, row["id"].as_str())?))
}

fn mcode(row: &Value) -> Result<Option<Event>, Health> {
    let message = &row["message"];
    if message["role"] != "assistant" || message["usage"].is_null() {
        return Ok(None);
    }
    let at = timestamp(message)?;
    Ok(Some(assistant_usage(
        message,
        at,
        row["message_id"].as_str(),
    )?))
}

fn assistant_usage(message: &Value, at: i64, entry: Option<&str>) -> Result<Event, Health> {
    use rust_decimal::Decimal;
    let u = &message["usage"];
    let id = match message["responseId"].as_str().filter(|id| !id.is_empty()) {
        Some(id) => key(&serde_json::to_vec(&(message["provider"].as_str(), id)).unwrap()),
        None => {
            let entry = entry.filter(|id| !id.is_empty()).ok_or(Health::SchemaChanged)?;
            key(&serde_json::to_vec(&(at, entry)).unwrap())
        }
    };
    // Pi and mcode report disjoint input categories. Reasoning is included in output.
    let parts = [
        u["input"].as_u64().ok_or(Health::SchemaChanged)?,
        optional_count(&u["cacheRead"])?,
        u["output"].as_u64().ok_or(Health::SchemaChanged)?,
        optional_count(&u["cacheWrite"])?,
    ];
    let sum = parts
        .into_iter()
        .try_fold(0u64, u64::checked_add)
        .ok_or(Health::SchemaChanged)?;
    let hour_writes = optional_count(&u["cacheWrite1h"])?;
    if (!u["totalTokens"].is_null() && u["totalTokens"] != sum) || hour_writes > parts[3] {
        return Err(Health::SchemaChanged);
    }
    let cost = &u["cost"];
    let ticks = cost["total"]
        .as_number()
        .and_then(|n| n.as_str().parse::<Decimal>().ok())
        .filter(|price| {
            *price > Decimal::ZERO || (price.is_zero() && cost["totalFromProvider"] == true)
        })
        .and_then(|price| price.checked_mul(Decimal::from(10_000_000_000u64)))
        .and_then(|v| u64::try_from(v.round()).ok());
    Ok(Event {
        id,
        at,
        complete: message["stopReason"] != "pending",
        models: vec![Model {
            name: model_name(message["model"].as_str()),
            parts,
            hour_writes,
            ticks,
        }],
    })
}

fn zcode(home: &Path, now: i64) -> Result<History, Health> {
    use rusqlite::{Connection, OpenFlags, params};
    let path = home.join(".zcode/cli/db/db.sqlite");
    let mut history = History {
        samples: vec![],
        fetched_at: now,
    };
    if !path.try_exists().map_err(|_| Health::ReadError)? {
        return Ok(history);
    }
    if !path.is_file() || path.canonicalize().map_err(|_| Health::ReadError)? != path {
        return Err(Health::ReadError);
    }
    let db = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NOFOLLOW,
    )?;
    db.busy_timeout(std::time::Duration::from_millis(500))?;
    db.execute_batch("PRAGMA trusted_schema=OFF; PRAGMA query_only=ON;")?;
    // One row per request (id PRIMARY KEY). turn_usage also contains these requests.
    let mut stmt = db
        .prepare(
            "SELECT completed_at, model_id, input_tokens, cache_read_input_tokens,
        output_tokens, cache_creation_input_tokens, computed_total_tokens
        FROM model_usage WHERE completed_at > ?1 AND completed_at <= ?2",
        )
        .map_err(|_| Health::SchemaChanged)?;
    let mut rows = stmt.query(params![now - RETENTION, now])?;
    while let Some(row) = rows.next()? {
        let count = |i: usize| row.get::<_, u64>(i).map_err(|_| Health::SchemaChanged);
        let (input, read, output, write, total) =
            (count(2)?, count(3)?, count(4)?, count(5)?, count(6)?);
        // Some providers include cache reads and writes in input. Check against the source total.
        let fresh = total
            .checked_sub(output)
            .and_then(|n| n.checked_sub(read))
            .and_then(|n| n.checked_sub(write))
            .ok_or(Health::SchemaChanged)?;
        if input != fresh && input != total - output {
            return Err(Health::SchemaChanged);
        }
        if total == 0 {
            continue;
        }
        let model = Model {
            name: model_name(row.get::<_, Option<String>>(1)?.as_deref()),
            parts: [fresh, read, output, write],
            hour_writes: 0,
            ticks: None,
        };
        history.samples.push((row.get(0)?, vec![model]));
    }
    Ok(history)
}
