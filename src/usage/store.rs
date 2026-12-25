use super::*;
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
    // Earlier cursors skipped events older than 3 hours. Rebuild from the original logs.
    match db.query_row("PRAGMA user_version", [], |r| r.get::<_, u32>(0))? {
        0 | 2 | 3 => db.execute_batch(
            "BEGIN IMMEDIATE;
             DROP TABLE IF EXISTS events;
             DROP TABLE IF EXISTS files;
             PRAGMA user_version=4;
             COMMIT;",
        )?,
        4 => (),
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
        CREATE TEMP TABLE seen(file BLOB PRIMARY KEY);
    ",
    )?;
    Ok(db)
}

pub(super) fn sync(
    db: &mut Connection,
    home: &Path,
    app: &str,
    log: &Jsonl,
    now: i64,
) -> Result<History, Health> {
    let cutoff = now - RETENTION;
    let tx = db.transaction()?;
    tx.execute("DELETE FROM seen", [])?;
    for root in log.roots {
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
            if !(log.matches)(&name) {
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
            scan(&tx, app, log, entry.path(), modified.as_nanos() as i64, now)?;
        }
    }
    tx.execute(
        "DELETE FROM files WHERE app=?1 AND file NOT IN (SELECT file FROM seen)",
        [app],
    )?;
    tx.execute("DELETE FROM events WHERE at<=?1", [cutoff])?;
    // Select the most complete version even when the CLI copied a log to an archive.
    let samples = tx.prepare("
        SELECT at,models FROM (
            SELECT e.*,row_number() OVER (PARTITION BY id ORDER BY complete DESC,output DESC,at DESC) AS rank
            FROM events e JOIN files f USING(file) WHERE f.app=?1 AND at<=?2
        ) WHERE rank=1")?.query_map(params![app,now], |r| {
            Ok((r.get(0)?, r.get::<_,String>(1)?))
        })?.map(|row| {
            let (at, models) = row?;
            Ok((at, serde_json::from_str(&models).map_err(|_|Health::ReadError)?))
        }).collect::<Result<_,Health>>()?;
    tx.commit()?;
    Ok(History {
        samples,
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

fn scan(
    db: &Connection,
    app: &str,
    log: &Jsonl,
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
    let id = key(&[app.as_bytes(), b"\0", path.as_os_str().as_encoded_bytes()].concat());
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
            (
                pos,
                serde_json::from_str::<Cursor>(&state).map_err(|_| Health::ReadError)?,
            )
        }
        _ => {
            db.execute("DELETE FROM files WHERE file=?1", [&id])?;
            db.execute(
                "INSERT INTO files VALUES(?1,?2,0,0,X'','{}')",
                params![id, app],
            )?;
            (0, Cursor::default())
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
        let event = log.parse(
            &mut cursor,
            &line,
            &Location {
                path,
                file: &id,
                offset: pos,
            },
            now - RETENTION,
        )?;
        pos += n;
        let Some(mut e) = event else { continue };
        e.models.retain(|m| m.parts != [0; 4]);
        if e.at <= now - RETENTION || e.at > now + 5 * MINUTE || e.models.is_empty() {
            continue;
        }
        // Adapters that replace partial events use single-model rows.
        let output = e.models[0].parts[2];
        if output > i64::MAX as u64 {
            return Err(Health::SchemaChanged);
        }
        insert.execute(params![
            id,
            e.id,
            e.at,
            serde_json::to_string(&e.models).map_err(|_| Health::ReadError)?,
            output,
            e.complete,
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
