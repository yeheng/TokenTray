use super::*;
use chrono::DateTime;
use rusqlite::{Connection, OpenFlags, OptionalExtension, params};
use std::{
    fs::{self, File},
    io::{BufRead, BufReader, Read, Seek, SeekFrom},
    os::unix::fs::{DirBuilderExt, PermissionsExt},
    time::UNIX_EPOCH,
};
use walkdir::WalkDir;

impl From<rusqlite::Error> for Health {
    fn from(_: rusqlite::Error) -> Self {
        Self::ReadError
    }
}

pub(super) fn open(home: &Path) -> Result<Connection, Health> {
    let dir = home.join("Library/Caches/TokenTray");
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(&dir)
        .map_err(|_| Health::ReadError)?;
    let meta = dir.symlink_metadata().map_err(|_| Health::ReadError)?;
    if !meta.is_dir() || meta.permissions().mode() & 0o077 != 0 {
        return Err(Health::ReadError);
    }
    let db = Connection::open_with_flags(
        dir.join("usage-v1.sqlite3"),
        OpenFlags::SQLITE_OPEN_READ_WRITE
            | OpenFlags::SQLITE_OPEN_CREATE
            | OpenFlags::SQLITE_OPEN_NOFOLLOW,
    )?;
    // Earlier schemas stored Rust-only adapters and cursors. Rebuild from the original logs.
    match db.query_row("PRAGMA user_version", [], |r| r.get::<_, u32>(0))? {
        0 | 2 | 3 | 4 => db.execute_batch(
            "BEGIN IMMEDIATE;
             DROP TABLE IF EXISTS events;
             DROP TABLE IF EXISTS files;
             PRAGMA user_version=5;
             COMMIT;",
        )?,
        5 => (),
        _ => return Err(Health::ReadError),
    }
    db.execute_batch(
        "
        PRAGMA foreign_keys=ON;
        PRAGMA temp_store=MEMORY;
        CREATE TABLE IF NOT EXISTS files(
            file BLOB PRIMARY KEY, app TEXT NOT NULL, pos INTEGER NOT NULL,
            modified INTEGER NOT NULL, tail BLOB NOT NULL, state TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS events(
            file BLOB REFERENCES files(file) ON DELETE CASCADE,
            id BLOB NOT NULL, at INTEGER NOT NULL, models TEXT NOT NULL,
            output INTEGER NOT NULL, complete INTEGER NOT NULL,
            PRIMARY KEY(file,id));
        CREATE INDEX IF NOT EXISTS events_file_time ON events(file,at);
        CREATE TEMP TABLE seen(file BLOB PRIMARY KEY);
    ",
    )?;
    Ok(db)
}

pub(super) fn sync(
    db: &mut Connection,
    home: &Path,
    agent: &Agent,
    now: i64,
    previous: Option<&History>,
) -> Result<History, Health> {
    let log = agent.jsonl().ok_or(Health::ReadError)?;
    let cutoff = now - RETENTION;
    let tx = db.transaction()?;
    tx.execute("DELETE FROM seen", [])?;
    for root in &log.roots {
        let root = home.join(root);
        if !root.try_exists().map_err(|_| Health::ReadError)? {
            continue;
        }
        for entry in WalkDir::new(root).follow_root_links(false).max_depth(6) {
            let entry = entry.map_err(|_| Health::ReadError)?;
            if !entry.file_type().is_file() {
                continue;
            }
            let name = entry.file_name().to_string_lossy();
            if !log.files.matches(&name) {
                continue;
            }
            let meta = entry.metadata().map_err(|_| Health::ReadError)?;
            let modified = meta
                .modified()
                .map_err(|_| Health::ReadError)?
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default();
            if modified.as_millis() as i64 <= cutoff {
                continue;
            }
            scan(
                &tx,
                agent,
                log,
                entry.path(),
                modified.as_nanos() as i64,
                now,
            )?;
        }
    }
    tx.execute(
        "DELETE FROM files WHERE app=?1 AND file NOT IN (SELECT file FROM seen)",
        [agent.id],
    )?;
    tx.execute(
        "DELETE FROM events WHERE file IN (SELECT file FROM files) AND at<=?1",
        [cutoff],
    )?;
    // A future event can become visible just as an older one expires, leaving the count unchanged.
    let mut cursors = Vec::new();
    {
        let mut stmt = tx.prepare(
            "SELECT file,pos,modified,tail,
                (SELECT count(*) FROM events WHERE file=f.file AND at<=?2),
                (SELECT max(at) FROM events WHERE file=f.file AND at<=?2)
             FROM files f WHERE app=?1 ORDER BY file",
        )?;
        let mut rows = stmt.query(params![agent.id, now])?;
        while let Some(row) = rows.next()? {
            cursors.extend(row.get::<_, Key>(0)?);
            cursors.extend(row.get::<_, i64>(1)?.to_be_bytes());
            cursors.extend(row.get::<_, i64>(2)?.to_be_bytes());
            cursors.extend(row.get::<_, Key>(3)?);
            cursors.extend(row.get::<_, i64>(4)?.to_be_bytes());
            cursors.extend(
                row.get::<_, Option<i64>>(5)?
                    .unwrap_or_default()
                    .to_be_bytes(),
            );
        }
    }
    let revision = Some(key(&cursors));
    if let Some(previous) = previous.filter(|h| h.revision == revision) {
        tx.commit()?;
        return Ok(History {
            fetched_at: now,
            ..previous.clone()
        });
    }
    // Select the most complete version even when the CLI copied a log to an archive.
    let samples = tx.prepare("
        SELECT at,models FROM (
            SELECT e.*,row_number() OVER (PARTITION BY id ORDER BY complete DESC,output DESC,at DESC) AS rank
            FROM events e JOIN files f USING(file) WHERE f.app=?1 AND at<=?2
        ) WHERE rank=1")?.query_map(params![agent.id,now], |r| {
            Ok((r.get(0)?, r.get::<_,String>(1)?))
        })?.map(|row| {
            let (at, models) = row?;
            Ok((at, serde_json::from_str(&models).map_err(|_|Health::ReadError)?))
        }).collect::<Result<Vec<_>,Health>>()?;
    tx.commit()?;
    Ok(History {
        samples: samples.into(),
        revision,
        fetched_at: now,
    })
}

fn tail(f: &mut File, pos: u64) -> Result<Key, Health> {
    let mut bytes = [0; 512];
    let n = pos.min(512) as usize;
    f.seek(SeekFrom::Start(pos - n as u64))
        .and_then(|_| f.read_exact(&mut bytes[..n]))
        .map_err(|_| Health::ReadError)?;
    Ok(key(&bytes[..n]))
}

fn pointer<'a>(value: &'a Value, path: &str) -> Option<&'a Value> {
    let mut current = value;
    for part in path.strip_prefix('/')?.split('/') {
        current = current.as_object()?.get(part)?;
    }
    Some(current)
}

fn pointer_time(value: &Value, path: &str) -> Option<i64> {
    let stamp = pointer(value, path)?;
    if let Some(n) = stamp.as_i64() {
        return Some(if n > 0 && n < 10_000_000_000 {
            n * 1000
        } else {
            n
        });
    }
    stamp
        .as_str()
        .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
        .map(|t| t.timestamp_millis())
}

fn pick(value: &Value, paths: &[String]) -> Value {
    fn insert(target: &mut serde_json::Map<String, Value>, parts: &[&str], value: Value) {
        if parts.len() == 1 {
            target.insert(parts[0].to_owned(), value);
            return;
        }
        let child = target
            .entry(parts[0].to_owned())
            .or_insert_with(|| Value::Object(serde_json::Map::new()));
        if let Some(object) = child.as_object_mut() {
            insert(object, &parts[1..], value);
        }
    }
    let mut out = serde_json::Map::new();
    for path in paths {
        if let Some(found) = pointer(value, path) {
            let parts: Vec<&str> = path[1..].split('/').collect();
            insert(&mut out, &parts, found.clone());
        }
    }
    Value::Object(out)
}

fn scan(
    db: &Connection,
    agent: &Agent,
    log: &agents::JsonlMeta,
    path: &Path,
    modified: i64,
    now: i64,
) -> Result<(), Health> {
    let mut file = crate::codex::open(path)?;
    let meta = file.metadata().map_err(|_| Health::ReadError)?;
    if !meta.is_file() {
        return Err(Health::ReadError);
    }
    let size = meta.len();
    // One physical log may be recognized by more than one registered adapter.
    let id = key(&[
        agent.id.as_bytes(),
        b"\0",
        &agent.meta.version.to_be_bytes(),
        &RETENTION.to_be_bytes(), // Longer retention needs a fresh scan, even at EOF.
        path.as_os_str().as_encoded_bytes(),
    ]
    .concat());
    db.execute("INSERT INTO seen VALUES(?1)", [&id])?;
    let saved = db
        .query_row(
            "SELECT pos,modified,tail,state FROM files WHERE file=?1",
            [&id],
            |r| {
                Ok((
                    r.get::<_, u64>(0)?,
                    r.get::<_, i64>(1)?,
                    r.get::<_, Vec<u8>>(2)?,
                    r.get::<_, String>(3)?,
                ))
            },
        )
        .optional()?;
    let (mut pos, mut cursor) = match saved {
        Some((pos, mtime, hash, state))
            if pos <= size
                && (pos < size || mtime == modified)
                && tail(&mut file, pos)? == hash.as_slice() =>
        {
            if size == pos {
                return Ok(());
            }
            let state: Value = serde_json::from_str(&state).map_err(|_| Health::ReadError)?;
            if !state.is_object() {
                return Err(Health::ReadError);
            }
            (pos, state)
        }
        _ => {
            db.execute("DELETE FROM files WHERE file=?1", [&id])?;
            db.execute(
                "INSERT INTO files VALUES(?1,?2,0,0,X'','{}')",
                params![id, agent.id],
            )?;
            (0, json!({}))
        }
    };
    file.seek(SeekFrom::Start(pos))
        .map_err(|_| Health::ReadError)?;
    let mut reader = BufReader::new((&mut file).take(size - pos));
    let mut insert = db.prepare(
        "INSERT INTO events VALUES(?1,?2,?3,?4,?5,?6)
        ON CONFLICT(file,id) DO UPDATE SET at=excluded.at, models=excluded.models,
            output=excluded.output, complete=excluded.complete
        WHERE ?7 AND (excluded.complete,excluded.output,excluded.at)>=(complete,output,at)",
    )?;
    const LIMIT: u64 = 2 * 1024 * 1024;
    let cutoff = now - RETENTION;
    let file_hex = hex(&id);
    let parent = path
        .parent()
        .and_then(Path::file_name)
        .map(|name| name.to_string_lossy().into_owned());
    let mut decoder: Option<js::Decoder> = None;
    let mut line = vec![];
    while pos < size {
        line.clear();
        let n = reader
            .by_ref()
            .take(LIMIT)
            .read_until(b'\n', &mut line)
            .map_err(|_| Health::ReadError)? as u64;
        if !line.ends_with(b"\n") {
            // Leave an unfinished final line for the writer to complete.
            if n < LIMIT {
                break;
            }
            let skipped = reader.skip_until(b'\n').map_err(|_| Health::ReadError)? as u64;
            if pos + n + skipped >= size {
                break;
            }
            pos += n + skipped;
            continue;
        }
        let Ok(text) = std::str::from_utf8(&line) else {
            pos += n;
            continue;
        };
        if !log.tags.matches(text) {
            pos += n;
            continue;
        }
        let Ok(row) = serde_json::from_slice::<Value>(&line) else {
            pos += n;
            continue;
        };
        let offset = pos;
        pos += n;
        let pruned = pick(&row, &log.pick);
        let old = pointer_time(&row, &log.time).is_some_and(|at| at <= cutoff);
        let retained = log.retain_old.as_ref().is_some_and(|retain| {
            pointer(&row, &retain.path).and_then(Value::as_str) == Some(retain.equals.as_str())
        });
        let context = json!({
            "file": file_hex,
            "parent": parent,
            "offset": offset,
            "now": now,
        });
        let decoded = match &mut decoder {
            Some(decoder) => decoder.decode(&cursor, &pruned, &context),
            None => {
                let created =
                    js::Decoder::new(agent.source, now).map_err(|_| Health::SchemaChanged)?;
                let result = created.decode(&cursor, &pruned, &context);
                decoder = Some(created);
                result
            }
        };
        let (state, event) = match decoded {
            Ok(result) => result,
            Err(_) if old && !retained => continue,
            Err(_) => return Err(Health::SchemaChanged),
        };
        cursor = state;
        if old && !retained {
            continue;
        }
        let Some(event) = event else { continue };
        let mut event = event_from_value(event)?;
        event.models.retain(|m| m.parts != [0; 4]);
        if event.at <= cutoff || event.at > now + 5 * MINUTE || event.models.is_empty() {
            continue;
        }
        // Adapters that replace partial events use single-model rows.
        let output = event.models[0].parts[2];
        if output > i64::MAX as u64 {
            return Err(Health::SchemaChanged);
        }
        insert.execute(params![
            id,
            event.id,
            event.at,
            serde_json::to_string(&event.models).map_err(|_| Health::ReadError)?,
            output,
            event.complete,
            log.replace_partial
        ])?;
    }
    let state = serde_json::to_string(&cursor).map_err(|_| Health::ReadError)?;
    db.execute(
        "UPDATE files SET pos=?1,modified=?2,tail=?3,state=?4 WHERE file=?5",
        params![pos, modified, tail(&mut file, pos)?, state, id],
    )?;
    Ok(())
}
