//! The encrypted message index on disk: one SQLCipher database per account and
//! device, holding the decrypted events of end-to-end encrypted rooms, an FTS5
//! full-text index over their bodies, and the crawler's checkpoints.
//!
//! Everything is in the one database, so everything is encrypted the same way:
//! SQLCipher encrypts every page of the file and of its WAL with the raw 256-bit
//! key from the OS keyring (`key.rs`). There is no plaintext side file.
//!
//! Edits are stored as their own rows, as the search results show them (an edit
//! renders as its new content and opens the event it replaced). Every row has a
//! `target`, the event it is a version of (its own id for an original), and
//! exactly one row per target is `current`: the newest edit made by the
//! original's sender, else the original. Only current rows are searched, so a
//! message is found by what it says now, once. Redacting the newest edit makes
//! the one before it current again; redacting the original removes every
//! version, and a tombstone keeps a later crawl from adding any of them back.
//!
//! ```text
//!   $orig  "helo"   target=$orig  current=0
//!   $e1    "hello"  target=$orig  current=1   <- newest edit by the sender
//!   $e2    "spam"   target=$orig  current=0   <- edit by someone else: ignored
//! ```

use std::collections::{BTreeSet, HashMap};
use std::fs;
use std::path::{Path, PathBuf};

use rusqlite::{
    params, params_from_iter, types::Value, Connection, ErrorCode as SqliteCode, OptionalExtension,
};
use serde::{Deserialize, Serialize};
use serde_json::Value as Json;

use super::query;

/// Bumped when the schema changes in a way an old database cannot be read with.
/// An index with another version is deleted and crawled again.
const SCHEMA_VERSION: i64 = 1;

pub const DB_FILE: &str = "index.db";

const META_SCHEMA: &str = "schema";
const META_TOKENIZER: &str = "tokenizer";

/// matrix-js-sdk's `Direction.Backward`, as checkpoints carry it.
const DIRECTION_BACKWARD: &str = "b";
const DIRECTION_FORWARD: &str = "f";

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Tokenizer {
    /// Words in any script, case and accents folded, matched by prefix.
    Words,
    /// As `Words`, plus English stemming (Porter): "running" finds "run".
    Stemmed,
    /// Any run of three or more characters, for languages without spaces
    /// between words (Chinese, Japanese, Korean, Thai).
    Ngram,
}

impl Tokenizer {
    fn fts_spec(self) -> &'static str {
        match self {
            Tokenizer::Words => "unicode61 remove_diacritics 2",
            Tokenizer::Stemmed => "porter unicode61 remove_diacritics 2",
            Tokenizer::Ngram => "trigram remove_diacritics 1",
        }
    }

    fn as_str(self) -> &'static str {
        match self {
            Tokenizer::Words => "words",
            Tokenizer::Stemmed => "stemmed",
            Tokenizer::Ngram => "ngram",
        }
    }

    fn parse(value: &str) -> Option<Tokenizer> {
        match value {
            "words" => Some(Tokenizer::Words),
            "stemmed" => Some(Tokenizer::Stemmed),
            "ngram" => Some(Tokenizer::Ngram),
            _ => None,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum IndexErrorCode {
    /// No OS keyring could be reached (Linux without a Secret Service).
    KeyringUnavailable,
    /// The database could not be decrypted with the stored key.
    WrongKey,
    Database,
    Io,
    NotOpen,
    Invalid,
}

#[derive(Debug, Serialize)]
pub struct IndexError {
    pub code: IndexErrorCode,
    pub message: String,
}

impl IndexError {
    pub fn new(code: IndexErrorCode, message: impl Into<String>) -> IndexError {
        IndexError {
            code,
            message: message.into(),
        }
    }
}

impl std::fmt::Display for IndexError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{:?}: {}", self.code, self.message)
    }
}

impl From<rusqlite::Error> for IndexError {
    fn from(e: rusqlite::Error) -> IndexError {
        if e.sqlite_error_code() == Some(SqliteCode::NotADatabase) {
            return IndexError::new(IndexErrorCode::WrongKey, e.to_string());
        }
        IndexError::new(IndexErrorCode::Database, e.to_string())
    }
}

impl From<std::io::Error> for IndexError {
    fn from(e: std::io::Error) -> IndexError {
        IndexError::new(IndexErrorCode::Io, e.to_string())
    }
}

impl From<serde_json::Error> for IndexError {
    fn from(e: serde_json::Error) -> IndexError {
        IndexError::new(IndexErrorCode::Invalid, e.to_string())
    }
}

pub type Result<T> = std::result::Result<T, IndexError>;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum EventKind {
    Message,
    Name,
    Topic,
}

impl EventKind {
    fn as_str(self) -> &'static str {
        match self {
            EventKind::Message => "message",
            EventKind::Name => "name",
            EventKind::Topic => "topic",
        }
    }
}

/// One event as the page sends it, already decrypted and checked
/// (`utils/eventIndex/indexEvents.ts`).
#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IndexEvent {
    pub event_id: String,
    pub room_id: String,
    pub sender: String,
    pub ts: i64,
    pub kind: EventKind,
    #[serde(default)]
    pub msgtype: Option<String>,
    /// The searchable text: the body, room name or topic. For an edit, the new body.
    pub body: String,
    #[serde(default)]
    pub has_url: bool,
    /// For an edit (`m.replace`), the id of the event it replaces.
    #[serde(default)]
    pub replaces: Option<String>,
    /// The decrypted event, returned as is in search results.
    pub source: Json,
    #[serde(default)]
    pub displayname: Option<String>,
    #[serde(default)]
    pub avatar_url: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Checkpoint {
    pub room_id: String,
    pub token: String,
    /// `b` or `f`, matrix-js-sdk's `Direction`.
    pub direction: String,
    #[serde(default)]
    pub full_crawl: bool,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Order {
    #[default]
    Recent,
    Rank,
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct SearchArgs {
    pub term: String,
    /// `None` searches every room; an empty list searches none.
    pub room_ids: Option<Vec<String>>,
    pub senders: Option<Vec<String>>,
    /// Inclusive lower bound, ms since epoch.
    pub after: Option<i64>,
    /// Exclusive upper bound, ms since epoch.
    pub before: Option<i64>,
    /// Only messages of these msgtypes.
    pub msgtypes: Option<Vec<String>>,
    /// Only events with an attachment (`content.url`), as `/search`'s `contains_url`.
    pub has_url: bool,
    pub order: Order,
    pub limit: u32,
    pub offset: u32,
    pub context_before: u32,
    pub context_after: u32,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize)]
pub struct Profile {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub displayname: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub avatar_url: Option<String>,
}

/// Field names as in the spec's `/search` response, so the page can hand a
/// result to the same code that renders the homeserver's.
#[derive(Clone, Debug, Default, Serialize)]
pub struct Context {
    pub events_before: Vec<Json>,
    pub events_after: Vec<Json>,
    pub profile_info: HashMap<String, Profile>,
}

#[derive(Clone, Debug, Serialize)]
pub struct Hit {
    /// Higher is more relevant. Zero when ordered by recency or matched by `LIKE` only.
    pub rank: f64,
    pub result: Json,
    pub context: Context,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SearchPage {
    pub count: i64,
    pub results: Vec<Hit>,
    pub highlights: Vec<String>,
    pub next_offset: Option<u32>,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AddResult {
    pub added: usize,
    /// Every event given was already in the index (none given counts as not).
    /// The crawler stops an incremental crawl there.
    pub already_indexed: bool,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Stats {
    /// Messages, room names and topics; edits are not counted separately.
    pub event_count: i64,
    pub room_count: i64,
    /// Bytes on disk, the WAL included.
    pub size: u64,
    pub checkpoint_count: i64,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct OpenInfo {
    /// The database did not exist (or could not be used) and was made empty.
    pub created: bool,
    /// The full-text index was rebuilt for another tokenizer. Nothing is re-crawled.
    pub retokenized: bool,
    pub event_count: i64,
}

pub struct Store {
    conn: Connection,
    dir: PathBuf,
    tokenizer: Tokenizer,
}

fn hex_key(key: &[u8; 32]) -> String {
    key.iter().map(|b| format!("{b:02x}")).collect()
}

fn create_fts(conn: &Connection, tokenizer: Tokenizer) -> rusqlite::Result<()> {
    conn.execute_batch(&format!(
        "CREATE VIRTUAL TABLE IF NOT EXISTS events_fts USING fts5(
            body, content='events', content_rowid='id', tokenize='{}'
        );",
        tokenizer.fts_spec()
    ))
}

fn create_schema(conn: &Connection, tokenizer: Tokenizer) -> rusqlite::Result<()> {
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS meta (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS events (
            id INTEGER PRIMARY KEY,
            event_id TEXT NOT NULL UNIQUE,
            room_id TEXT NOT NULL,
            sender TEXT NOT NULL,
            ts INTEGER NOT NULL,
            kind TEXT NOT NULL,
            msgtype TEXT,
            has_url INTEGER NOT NULL DEFAULT 0,
            body TEXT NOT NULL,
            target TEXT NOT NULL,
            current INTEGER NOT NULL DEFAULT 1,
            source TEXT NOT NULL,
            displayname TEXT,
            avatar_url TEXT
        );
        CREATE INDEX IF NOT EXISTS events_room_ts ON events (room_id, ts DESC, event_id);
        CREATE INDEX IF NOT EXISTS events_ts ON events (ts DESC, event_id);
        CREATE INDEX IF NOT EXISTS events_target ON events (target);
        CREATE TABLE IF NOT EXISTS tombstones (
            event_id TEXT PRIMARY KEY
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS checkpoints (
            room_id TEXT NOT NULL,
            token TEXT NOT NULL,
            direction TEXT NOT NULL,
            full_crawl INTEGER NOT NULL,
            PRIMARY KEY (room_id, token, direction)
        );",
    )?;

    create_fts(conn, tokenizer)?;

    // `body` never changes after insert (an edit is a row of its own), so
    // insert and delete are the only two triggers an external-content FTS5
    // table needs.
    conn.execute_batch(
        "CREATE TRIGGER IF NOT EXISTS events_ai AFTER INSERT ON events BEGIN
            INSERT INTO events_fts (rowid, body) VALUES (new.id, new.body);
        END;
        CREATE TRIGGER IF NOT EXISTS events_ad AFTER DELETE ON events BEGIN
            INSERT INTO events_fts (events_fts, rowid, body) VALUES ('delete', old.id, old.body);
        END;",
    )
}

fn get_meta(conn: &Connection, key: &str) -> rusqlite::Result<Option<String>> {
    conn.query_row("SELECT value FROM meta WHERE key = ?1", [key], |r| r.get(0))
        .optional()
}

fn set_meta(conn: &Connection, key: &str, value: &str) -> rusqlite::Result<()> {
    conn.execute(
        "INSERT INTO meta (key, value) VALUES (?1, ?2)
         ON CONFLICT (key) DO UPDATE SET value = excluded.value",
        params![key, value],
    )?;
    Ok(())
}

fn dir_size(dir: &Path) -> u64 {
    let Ok(entries) = fs::read_dir(dir) else {
        return 0;
    };
    entries
        .filter_map(|e| e.ok())
        .filter_map(|e| e.metadata().ok())
        .filter(|m| m.is_file())
        .map(|m| m.len())
        .sum()
}

/// Makes `target`'s newest valid version the one search shows. Called after
/// any row of `target` is added or removed.
fn refresh_target(conn: &Connection, target: &str) -> rusqlite::Result<()> {
    let original_sender: Option<String> = conn
        .query_row(
            "SELECT sender FROM events WHERE event_id = ?1 AND target = ?1",
            [target],
            |r| r.get(0),
        )
        .optional()?;

    let mut stmt = conn.prepare(
        "SELECT id, event_id, sender FROM events WHERE target = ?1
         ORDER BY ts DESC, event_id DESC",
    )?;
    let rows = stmt
        .query_map([target], |r| {
            Ok((
                r.get::<_, i64>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
            ))
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;

    // Newest first, so the first acceptable row wins. An edit counts only if
    // its sender is the original's (spec: m.replace from anyone else is
    // ignored). With the original not indexed yet, the sender cannot be
    // checked; the newest edit stands in until the original arrives and this
    // runs again.
    let winner = rows
        .iter()
        .find(|(_, event_id, sender)| {
            event_id == target
                || original_sender
                    .as_deref()
                    .is_none_or(|original| original == sender)
        })
        .map(|(id, _, _)| *id);

    conn.execute(
        "UPDATE events SET current = (id = ?2) WHERE target = ?1",
        params![target, winner.unwrap_or(-1)],
    )?;
    Ok(())
}

impl Store {
    /// Opens (creating if needed) the index in `dir` with `key`. A database
    /// that exists but cannot be decrypted is reported as `WrongKey`, never
    /// overwritten here: the caller decides.
    pub fn open(dir: &Path, key: &[u8; 32], tokenizer: Tokenizer) -> Result<(Store, OpenInfo)> {
        fs::create_dir_all(dir)?;
        // Owner-only, as SQLite creates its files with the umask (0644 seen on
        // a live Linux run). The contents are encrypted either way; this keeps
        // other local accounts from even copying them.
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(dir, fs::Permissions::from_mode(0o700))?;
        }
        let path = dir.join(DB_FILE);
        let existed = path.exists();

        let conn = Connection::open(&path)?;

        // SQLCipher's raw-key form: the 64 hex digits are the key itself, so no
        // PBKDF2 runs on every open. Our own hex, never user input.
        conn.execute_batch(&format!("PRAGMA key = \"x'{}'\";", hex_key(key)))?;

        // The first read is where a wrong key shows (SQLITE_NOTADB).
        conn.query_row("SELECT count(*) FROM sqlite_master", [], |r| {
            r.get::<_, i64>(0)
        })?;

        conn.pragma_update_and_check(None, "journal_mode", "WAL", |r| r.get::<_, String>(0))?;
        conn.pragma_update(None, "synchronous", "NORMAL")?;

        let schema: Option<String> = if existed {
            conn.query_row(
                "SELECT value FROM meta WHERE key = ?1",
                [META_SCHEMA],
                |r| r.get(0),
            )
            .optional()
            .unwrap_or(None)
        } else {
            None
        };

        if existed && schema.as_deref() != Some(SCHEMA_VERSION.to_string().as_str()) {
            return Err(IndexError::new(
                IndexErrorCode::Invalid,
                format!("index schema {schema:?} is not {SCHEMA_VERSION}"),
            ));
        }

        create_schema(&conn, tokenizer)?;
        set_meta(&conn, META_SCHEMA, &SCHEMA_VERSION.to_string())?;

        let stored = get_meta(&conn, META_TOKENIZER)?.and_then(|v| Tokenizer::parse(&v));
        let mut store = Store {
            conn,
            dir: dir.to_path_buf(),
            tokenizer: stored.unwrap_or(tokenizer),
        };

        let retokenized = match stored {
            Some(current) if current != tokenizer => {
                store.retokenize(tokenizer)?;
                true
            }
            Some(_) => false,
            None => {
                set_meta(&store.conn, META_TOKENIZER, tokenizer.as_str())?;
                false
            }
        };

        let event_count = store.event_count()?;
        Ok((
            store,
            OpenInfo {
                created: !existed,
                retokenized,
                event_count,
            },
        ))
    }

    pub fn tokenizer(&self) -> Tokenizer {
        self.tokenizer
    }

    /// Rebuilds the full-text index from the stored bodies with another
    /// tokenizer. The events stay, so nothing needs fetching again.
    pub fn retokenize(&mut self, tokenizer: Tokenizer) -> Result<()> {
        let tx = self.conn.transaction()?;
        tx.execute_batch("DROP TABLE IF EXISTS events_fts;")?;
        create_fts(&tx, tokenizer)?;
        tx.execute_batch("INSERT INTO events_fts (events_fts) VALUES ('rebuild');")?;
        set_meta(&tx, META_TOKENIZER, tokenizer.as_str())?;
        tx.commit()?;
        self.tokenizer = tokenizer;
        Ok(())
    }

    fn event_count(&self) -> Result<i64> {
        Ok(self.conn.query_row(
            "SELECT count(*) FROM events WHERE target = event_id",
            [],
            |r| r.get(0),
        )?)
    }

    /// Adds events and, in the same transaction, moves the crawler from
    /// `old_checkpoint` to `new_checkpoint`, so a crash can never record
    /// progress for events that were not stored, or store events twice over.
    pub fn add_events(
        &mut self,
        events: &[IndexEvent],
        new_checkpoint: Option<&Checkpoint>,
        old_checkpoint: Option<&Checkpoint>,
    ) -> Result<AddResult> {
        let tx = self.conn.transaction()?;
        let mut added = 0usize;
        let mut targets = BTreeSet::new();

        {
            let mut tombstoned = tx.prepare("SELECT 1 FROM tombstones WHERE event_id = ?1")?;
            let mut insert = tx.prepare(
                "INSERT OR IGNORE INTO events
                    (event_id, room_id, sender, ts, kind, msgtype, has_url, body, target,
                     current, source, displayname, avatar_url)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, 0, ?10, ?11, ?12)",
            )?;

            for event in events {
                if tombstoned.exists([&event.event_id])? {
                    continue;
                }
                if let Some(replaces) = &event.replaces {
                    if tombstoned.exists([replaces])? {
                        continue;
                    }
                }

                let target = event.replaces.as_deref().unwrap_or(&event.event_id);
                let source = serde_json::to_string(&event.source)?;
                let inserted = insert.execute(params![
                    event.event_id,
                    event.room_id,
                    event.sender,
                    event.ts,
                    event.kind.as_str(),
                    event.msgtype,
                    event.has_url,
                    event.body,
                    target,
                    source,
                    event.displayname,
                    event.avatar_url,
                ])?;

                if inserted > 0 {
                    added += 1;
                    targets.insert(target.to_string());
                }
            }
        }

        for target in &targets {
            refresh_target(&tx, target)?;
        }

        if let Some(old) = old_checkpoint {
            remove_checkpoint(&tx, old)?;
        }
        if let Some(new) = new_checkpoint {
            add_checkpoint(&tx, new)?;
        }

        tx.commit()?;

        Ok(AddResult {
            added,
            already_indexed: !events.is_empty() && added == 0,
        })
    }

    /// Removes redacted events. Redacting an original removes all its edits;
    /// redacting an edit brings back the version before it. Each id is
    /// tombstoned, whether or not it was indexed, so a crawl that meets the
    /// event later (or met the redaction first) never adds it.
    pub fn delete_events(&mut self, event_ids: &[String]) -> Result<usize> {
        let tx = self.conn.transaction()?;
        let mut removed = 0usize;

        for event_id in event_ids {
            tx.execute(
                "INSERT OR IGNORE INTO tombstones (event_id) VALUES (?1)",
                [event_id],
            )?;

            let target: Option<String> = tx
                .query_row(
                    "SELECT target FROM events WHERE event_id = ?1",
                    [event_id],
                    |r| r.get(0),
                )
                .optional()?;

            let Some(target) = target else {
                // Not indexed (yet). Its edits may be: an original redacted
                // before we saw it takes them along.
                removed += tx.execute("DELETE FROM events WHERE target = ?1", [event_id])?;
                continue;
            };

            if &target == event_id {
                removed += tx.execute("DELETE FROM events WHERE target = ?1", [event_id])?;
                continue;
            }

            removed += tx.execute("DELETE FROM events WHERE event_id = ?1", [event_id])?;
            refresh_target(&tx, &target)?;
        }

        tx.commit()?;
        Ok(removed)
    }

    /// Removes every event of a room and its checkpoints (the room was left
    /// and the user asked for it, or it is being re-crawled from scratch).
    pub fn delete_room(&mut self, room_id: &str) -> Result<usize> {
        let tx = self.conn.transaction()?;
        let removed = tx.execute("DELETE FROM events WHERE room_id = ?1", [room_id])?;
        tx.execute("DELETE FROM checkpoints WHERE room_id = ?1", [room_id])?;
        tx.commit()?;
        Ok(removed)
    }

    pub fn checkpoints(&self) -> Result<Vec<Checkpoint>> {
        let mut stmt = self
            .conn
            .prepare("SELECT room_id, token, direction, full_crawl FROM checkpoints")?;
        let rows = stmt
            .query_map([], |r| {
                Ok(Checkpoint {
                    room_id: r.get(0)?,
                    token: r.get(1)?,
                    direction: r.get(2)?,
                    full_crawl: r.get(3)?,
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(rows)
    }

    pub fn add_checkpoint(&self, checkpoint: &Checkpoint) -> Result<()> {
        add_checkpoint(&self.conn, checkpoint)
    }

    pub fn remove_checkpoint(&self, checkpoint: &Checkpoint) -> Result<()> {
        remove_checkpoint(&self.conn, checkpoint)
    }

    /// The rooms that have at least one indexed event.
    pub fn indexed_rooms(&self) -> Result<Vec<String>> {
        let mut stmt = self.conn.prepare("SELECT DISTINCT room_id FROM events")?;
        let rows = stmt
            .query_map([], |r| r.get(0))?
            .collect::<rusqlite::Result<Vec<String>>>()?;
        Ok(rows)
    }

    pub fn stats(&self) -> Result<Stats> {
        let event_count = self.event_count()?;
        let room_count =
            self.conn
                .query_row("SELECT count(DISTINCT room_id) FROM events", [], |r| {
                    r.get(0)
                })?;
        let checkpoint_count =
            self.conn
                .query_row("SELECT count(*) FROM checkpoints", [], |r| r.get(0))?;
        Ok(Stats {
            event_count,
            room_count,
            size: dir_size(&self.dir),
            checkpoint_count,
        })
    }

    pub fn search(&self, args: &SearchArgs) -> Result<SearchPage> {
        let query = query::build(&args.term, self.tokenizer);
        let empty = SearchPage {
            count: 0,
            results: Vec::new(),
            highlights: query.highlights.clone(),
            next_offset: None,
        };

        if query.is_empty() {
            return Ok(empty);
        }
        if args.room_ids.as_ref().is_some_and(Vec::is_empty)
            || args.senders.as_ref().is_some_and(Vec::is_empty)
            || args.msgtypes.as_ref().is_some_and(Vec::is_empty)
        {
            return Ok(empty);
        }

        let mut values: Vec<Value> = Vec::new();
        let mut from = String::new();

        match &query.fts {
            Some(fts) => {
                from.push_str(
                    "FROM events_fts JOIN events e ON e.id = events_fts.rowid
                     WHERE events_fts MATCH ?",
                );
                values.push(Value::Text(fts.clone()));
            }
            None => from.push_str("FROM events e WHERE 1"),
        }

        from.push_str(" AND e.current = 1");

        let mut in_list = |column: &str, list: &Option<Vec<String>>, from: &mut String| {
            let Some(list) = list else {
                return;
            };
            let marks = vec!["?"; list.len()].join(", ");
            from.push_str(&format!(" AND {column} IN ({marks})"));
            values.extend(list.iter().cloned().map(Value::Text));
        };
        in_list("e.room_id", &args.room_ids, &mut from);
        in_list("e.sender", &args.senders, &mut from);
        if args.msgtypes.is_some() {
            from.push_str(" AND e.kind = 'message'");
        }
        in_list("e.msgtype", &args.msgtypes, &mut from);

        if let Some(after) = args.after {
            from.push_str(" AND e.ts >= ?");
            values.push(Value::Integer(after));
        }
        if let Some(before) = args.before {
            from.push_str(" AND e.ts < ?");
            values.push(Value::Integer(before));
        }
        if args.has_url {
            from.push_str(" AND e.has_url = 1");
        }
        for like in &query.likes {
            from.push_str(" AND e.body LIKE ? ESCAPE '\\'");
            values.push(Value::Text(like.clone()));
        }

        let count: i64 = self.conn.query_row(
            &format!("SELECT count(*) {from}"),
            params_from_iter(values.iter()),
            |r| r.get(0),
        )?;

        let ranked = args.order == Order::Rank && query.fts.is_some();
        let score = if query.fts.is_some() {
            "bm25(events_fts)"
        } else {
            "0.0"
        };
        let order = if ranked {
            "ORDER BY score ASC, e.ts DESC, e.event_id DESC"
        } else {
            "ORDER BY e.ts DESC, e.event_id DESC"
        };

        let limit = args.limit.clamp(1, 100);
        let mut page_values = values.clone();
        page_values.push(Value::Integer(i64::from(limit)));
        page_values.push(Value::Integer(i64::from(args.offset)));

        let sql = format!(
            "SELECT e.event_id, e.room_id, e.ts, e.sender, e.source, e.displayname, e.avatar_url,
                    {score} AS score
             {from} {order} LIMIT ? OFFSET ?"
        );
        let mut stmt = self.conn.prepare(&sql)?;
        let rows = stmt
            .query_map(params_from_iter(page_values.iter()), |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, i64>(2)?,
                    r.get::<_, String>(3)?,
                    r.get::<_, String>(4)?,
                    r.get::<_, Option<String>>(5)?,
                    r.get::<_, Option<String>>(6)?,
                    r.get::<_, f64>(7)?,
                ))
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;

        let mut results = Vec::with_capacity(rows.len());
        for (event_id, room_id, ts, sender, source, displayname, avatar_url, score) in rows {
            let mut context = self.context(&room_id, ts, &event_id, args)?;
            context.profile_info.insert(
                sender,
                Profile {
                    displayname,
                    avatar_url,
                },
            );
            results.push(Hit {
                // bm25() is lower-is-better and negative for matches.
                rank: if ranked { -score } else { 0.0 },
                result: serde_json::from_str(&source)?,
                context,
            });
        }

        let next = args.offset + results.len() as u32;
        Ok(SearchPage {
            count,
            next_offset: (i64::from(next) < count && !results.is_empty()).then_some(next),
            results,
            highlights: query.highlights,
        })
    }

    /// The original events just before and after a hit in its room, oldest
    /// first, with their senders' profiles.
    fn context(
        &self,
        room_id: &str,
        ts: i64,
        event_id: &str,
        args: &SearchArgs,
    ) -> Result<Context> {
        let mut context = Context::default();

        let load = |sql: &str,
                    limit: u32|
         -> Result<Vec<(String, String, Option<String>, Option<String>)>> {
            if limit == 0 {
                return Ok(Vec::new());
            }
            let mut stmt = self.conn.prepare_cached(sql)?;
            let rows = stmt
                .query_map(params![room_id, ts, event_id, limit.min(10)], |r| {
                    Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?))
                })?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            Ok(rows)
        };

        let mut before = load(
            "SELECT source, sender, displayname, avatar_url FROM events
             WHERE room_id = ?1 AND target = event_id
               AND (ts < ?2 OR (ts = ?2 AND event_id < ?3))
             ORDER BY ts DESC, event_id DESC LIMIT ?4",
            args.context_before,
        )?;
        before.reverse();
        let after = load(
            "SELECT source, sender, displayname, avatar_url FROM events
             WHERE room_id = ?1 AND target = event_id
               AND (ts > ?2 OR (ts = ?2 AND event_id > ?3))
             ORDER BY ts ASC, event_id ASC LIMIT ?4",
            args.context_after,
        )?;

        for (rows, out) in [
            (before, &mut context.events_before),
            (after, &mut context.events_after),
        ] {
            for (source, sender, displayname, avatar_url) in rows {
                out.push(serde_json::from_str(&source)?);
                context.profile_info.entry(sender).or_insert(Profile {
                    displayname,
                    avatar_url,
                });
            }
        }

        Ok(context)
    }
}

fn add_checkpoint(conn: &Connection, checkpoint: &Checkpoint) -> Result<()> {
    if checkpoint.direction != DIRECTION_BACKWARD && checkpoint.direction != DIRECTION_FORWARD {
        return Err(IndexError::new(
            IndexErrorCode::Invalid,
            format!("checkpoint direction {:?}", checkpoint.direction),
        ));
    }
    conn.execute(
        "INSERT OR REPLACE INTO checkpoints (room_id, token, direction, full_crawl)
         VALUES (?1, ?2, ?3, ?4)",
        params![
            checkpoint.room_id,
            checkpoint.token,
            checkpoint.direction,
            checkpoint.full_crawl
        ],
    )?;
    Ok(())
}

fn remove_checkpoint(conn: &Connection, checkpoint: &Checkpoint) -> Result<()> {
    conn.execute(
        "DELETE FROM checkpoints WHERE room_id = ?1 AND token = ?2 AND direction = ?3",
        params![checkpoint.room_id, checkpoint.token, checkpoint.direction],
    )?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const KEY: [u8; 32] = [7u8; 32];
    const ROOM: &str = "!room:test";

    struct TempDir(PathBuf);

    impl TempDir {
        fn new(name: &str) -> TempDir {
            let mut bytes = [0u8; 8];
            getrandom::fill(&mut bytes).unwrap();
            let suffix: String = bytes.iter().map(|b| format!("{b:02x}")).collect();
            let path = std::env::temp_dir().join(format!("prinny-event-index-{name}-{suffix}"));
            TempDir(path)
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn open(dir: &TempDir, tokenizer: Tokenizer) -> Store {
        Store::open(&dir.0, &KEY, tokenizer).unwrap().0
    }

    fn msg(id: &str, sender: &str, ts: i64, body: &str) -> IndexEvent {
        IndexEvent {
            event_id: id.into(),
            room_id: ROOM.into(),
            sender: sender.into(),
            ts,
            kind: EventKind::Message,
            msgtype: Some("m.text".into()),
            body: body.into(),
            has_url: false,
            replaces: None,
            source: json!({ "event_id": id, "type": "m.room.message", "content": { "body": body } }),
            displayname: Some(format!("{sender} name")),
            avatar_url: None,
        }
    }

    fn edit(id: &str, sender: &str, ts: i64, of: &str, body: &str) -> IndexEvent {
        IndexEvent {
            replaces: Some(of.into()),
            ..msg(id, sender, ts, body)
        }
    }

    fn search(store: &Store, term: &str) -> Vec<String> {
        let page = store
            .search(&SearchArgs {
                term: term.into(),
                limit: 50,
                ..Default::default()
            })
            .unwrap();
        page.results
            .iter()
            .map(|h| h.result["event_id"].as_str().unwrap().to_string())
            .collect()
    }

    #[test]
    fn finds_by_word_prefix_newest_first() {
        let dir = TempDir::new("prefix");
        let mut store = open(&dir, Tokenizer::Words);
        store
            .add_events(
                &[
                    msg("$a", "@a:t", 1, "Hello there"),
                    msg("$b", "@b:t", 2, "helicopter ride"),
                ],
                None,
                None,
            )
            .unwrap();

        assert_eq!(search(&store, "hel"), vec!["$b", "$a"]);
        assert_eq!(search(&store, "HELLO"), vec!["$a"]);
        assert!(search(&store, "ride hello").is_empty());
    }

    #[test]
    fn accents_fold() {
        let dir = TempDir::new("accents");
        let mut store = open(&dir, Tokenizer::Words);
        store
            .add_events(&[msg("$a", "@a:t", 1, "Crème brûlée")], None, None)
            .unwrap();
        assert_eq!(search(&store, "creme brulee"), vec!["$a"]);
    }

    #[test]
    fn stemming_finds_other_forms() {
        let dir = TempDir::new("stem");
        let mut store = open(&dir, Tokenizer::Stemmed);
        store
            .add_events(&[msg("$a", "@a:t", 1, "we were running late")], None, None)
            .unwrap();
        assert_eq!(search(&store, "runs"), vec!["$a"]);
    }

    #[test]
    fn ngram_finds_cjk_substrings_of_any_length() {
        let dir = TempDir::new("ngram");
        let mut store = open(&dir, Tokenizer::Ngram);
        store
            .add_events(
                &[
                    msg("$a", "@a:t", 1, "日本語の本文"),
                    msg("$b", "@a:t", 2, "東京タワーに行った"),
                ],
                None,
                None,
            )
            .unwrap();
        assert_eq!(search(&store, "東京タワー"), vec!["$b"]);
        assert_eq!(search(&store, "本文"), vec!["$a"]);
        assert_eq!(search(&store, "語"), vec!["$a"]);
    }

    #[test]
    fn symbols_match_by_substring() {
        let dir = TempDir::new("symbols");
        let mut store = open(&dir, Tokenizer::Words);
        store
            .add_events(
                &[
                    msg("$a", "@a:t", 1, "party 🎉 time"),
                    msg("$b", "@a:t", 2, "party"),
                ],
                None,
                None,
            )
            .unwrap();
        assert_eq!(search(&store, "party 🎉"), vec!["$a"]);
    }

    #[test]
    fn newest_edit_by_sender_replaces_original() {
        let dir = TempDir::new("edit");
        let mut store = open(&dir, Tokenizer::Words);
        store
            .add_events(
                &[
                    msg("$o", "@a:t", 1, "helo wrld"),
                    edit("$e1", "@a:t", 2, "$o", "hello world"),
                    edit("$e2", "@mallory:t", 3, "$o", "spam world"),
                ],
                None,
                None,
            )
            .unwrap();

        assert!(search(&store, "helo").is_empty());
        assert!(search(&store, "spam").is_empty());
        assert_eq!(search(&store, "world"), vec!["$e1"]);
    }

    #[test]
    fn edit_seen_before_original_is_checked_when_original_arrives() {
        let dir = TempDir::new("edit-order");
        let mut store = open(&dir, Tokenizer::Words);
        // A backwards crawl meets the edit first.
        store
            .add_events(&[edit("$e", "@mallory:t", 2, "$o", "spam")], None, None)
            .unwrap();
        assert_eq!(search(&store, "spam"), vec!["$e"]);

        store
            .add_events(&[msg("$o", "@a:t", 1, "original")], None, None)
            .unwrap();
        assert!(search(&store, "spam").is_empty());
        assert_eq!(search(&store, "original"), vec!["$o"]);
    }

    #[test]
    fn redacting_an_edit_restores_the_previous_version() {
        let dir = TempDir::new("redact-edit");
        let mut store = open(&dir, Tokenizer::Words);
        store
            .add_events(
                &[
                    msg("$o", "@a:t", 1, "first"),
                    edit("$e1", "@a:t", 2, "$o", "second"),
                    edit("$e2", "@a:t", 3, "$o", "third"),
                ],
                None,
                None,
            )
            .unwrap();
        assert_eq!(search(&store, "third"), vec!["$e2"]);

        store.delete_events(&["$e2".into()]).unwrap();
        assert_eq!(search(&store, "second"), vec!["$e1"]);
        assert!(search(&store, "third").is_empty());
    }

    #[test]
    fn redacting_an_original_removes_it_and_its_edits_for_good() {
        let dir = TempDir::new("redact-orig");
        let mut store = open(&dir, Tokenizer::Words);
        let events = [
            msg("$o", "@a:t", 1, "secret"),
            edit("$e", "@a:t", 2, "$o", "secret two"),
        ];
        store.add_events(&events, None, None).unwrap();

        store.delete_events(&["$o".into()]).unwrap();
        assert!(search(&store, "secret").is_empty());

        // A later crawl over the same history adds nothing back.
        store.add_events(&events, None, None).unwrap();
        assert!(search(&store, "secret").is_empty());
    }

    #[test]
    fn redaction_seen_before_the_event_keeps_it_out() {
        let dir = TempDir::new("redact-first");
        let mut store = open(&dir, Tokenizer::Words);
        store.delete_events(&["$o".into()]).unwrap();
        store
            .add_events(&[msg("$o", "@a:t", 1, "gone")], None, None)
            .unwrap();
        assert!(search(&store, "gone").is_empty());
    }

    #[test]
    fn filters_narrow_the_search() {
        let dir = TempDir::new("filters");
        let mut store = open(&dir, Tokenizer::Words);
        let mut other_room = msg("$c", "@a:t", 3, "cat");
        other_room.room_id = "!other:test".into();
        let mut image = msg("$d", "@a:t", 4, "cat.png");
        image.msgtype = Some("m.image".into());
        image.has_url = true;
        store
            .add_events(
                &[
                    msg("$a", "@a:t", 1, "cat"),
                    msg("$b", "@b:t", 2, "cat"),
                    other_room,
                    image,
                ],
                None,
                None,
            )
            .unwrap();

        let run = |args: SearchArgs| -> Vec<String> {
            store
                .search(&SearchArgs {
                    term: "cat".into(),
                    limit: 50,
                    ..args
                })
                .unwrap()
                .results
                .iter()
                .map(|h| h.result["event_id"].as_str().unwrap().to_string())
                .collect()
        };

        assert_eq!(
            run(SearchArgs {
                room_ids: Some(vec![ROOM.into()]),
                ..Default::default()
            }),
            vec!["$d", "$b", "$a"]
        );
        assert!(run(SearchArgs {
            room_ids: Some(vec![]),
            ..Default::default()
        })
        .is_empty());
        assert_eq!(
            run(SearchArgs {
                senders: Some(vec!["@b:t".into()]),
                ..Default::default()
            }),
            vec!["$b"]
        );
        assert_eq!(
            run(SearchArgs {
                after: Some(2),
                before: Some(4),
                ..Default::default()
            }),
            vec!["$c", "$b"]
        );
        assert_eq!(
            run(SearchArgs {
                has_url: true,
                ..Default::default()
            }),
            vec!["$d"]
        );
        assert_eq!(
            run(SearchArgs {
                msgtypes: Some(vec!["m.image".into()]),
                ..Default::default()
            }),
            vec!["$d"]
        );
    }

    #[test]
    fn pages_and_counts() {
        let dir = TempDir::new("pages");
        let mut store = open(&dir, Tokenizer::Words);
        let events: Vec<_> = (0..25)
            .map(|i| msg(&format!("$e{i:02}"), "@a:t", i, "word"))
            .collect();
        store.add_events(&events, None, None).unwrap();

        let page = |offset| {
            store
                .search(&SearchArgs {
                    term: "word".into(),
                    limit: 10,
                    offset,
                    ..Default::default()
                })
                .unwrap()
        };
        let first = page(0);
        assert_eq!(first.count, 25);
        assert_eq!(first.results.len(), 10);
        assert_eq!(first.next_offset, Some(10));
        assert_eq!(first.results[0].result["event_id"], "$e24");
        let last = page(20);
        assert_eq!(last.results.len(), 5);
        assert_eq!(last.next_offset, None);
    }

    #[test]
    fn rank_order_puts_better_matches_first() {
        let dir = TempDir::new("rank");
        let mut store = open(&dir, Tokenizer::Words);
        store
            .add_events(
                &[
                    msg(
                        "$a",
                        "@a:t",
                        2,
                        "a long message that mentions apple once among many other words",
                    ),
                    msg("$b", "@a:t", 1, "apple apple"),
                    // Without a document lacking the term, BM25's IDF is clamped
                    // to almost nothing and the scores barely differ.
                    msg("$c", "@a:t", 3, "pear"),
                ],
                None,
                None,
            )
            .unwrap();
        let page = store
            .search(&SearchArgs {
                term: "apple".into(),
                order: Order::Rank,
                limit: 10,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(page.results[0].result["event_id"], "$b");
        assert!(page.results[0].rank > page.results[1].rank);
    }

    #[test]
    fn context_and_profiles() {
        let dir = TempDir::new("context");
        let mut store = open(&dir, Tokenizer::Words);
        store
            .add_events(
                &[
                    msg("$1", "@a:t", 1, "before"),
                    msg("$2", "@b:t", 2, "needle"),
                    msg("$3", "@c:t", 3, "after"),
                ],
                None,
                None,
            )
            .unwrap();
        let page = store
            .search(&SearchArgs {
                term: "needle".into(),
                limit: 10,
                context_before: 1,
                context_after: 1,
                ..Default::default()
            })
            .unwrap();
        let ctx = &page.results[0].context;
        assert_eq!(ctx.events_before[0]["event_id"], "$1");
        assert_eq!(ctx.events_after[0]["event_id"], "$3");
        assert_eq!(
            ctx.profile_info["@b:t"].displayname.as_deref(),
            Some("@b:t name")
        );
        assert!(ctx.profile_info.contains_key("@a:t"));
    }

    #[test]
    fn checkpoints_move_with_the_events() {
        let dir = TempDir::new("checkpoints");
        let mut store = open(&dir, Tokenizer::Words);
        let cp = |token: &str| Checkpoint {
            room_id: ROOM.into(),
            token: token.into(),
            direction: "b".into(),
            full_crawl: true,
        };
        store.add_checkpoint(&cp("t1")).unwrap();

        let first = store
            .add_events(
                &[msg("$a", "@a:t", 1, "x")],
                Some(&cp("t2")),
                Some(&cp("t1")),
            )
            .unwrap();
        assert_eq!(first.added, 1);
        assert!(!first.already_indexed);
        assert_eq!(store.checkpoints().unwrap(), vec![cp("t2")]);

        let again = store
            .add_events(&[msg("$a", "@a:t", 1, "x")], None, Some(&cp("t2")))
            .unwrap();
        assert!(again.already_indexed);
        assert!(store.checkpoints().unwrap().is_empty());

        let nothing = store.add_events(&[], None, None).unwrap();
        assert!(!nothing.already_indexed);
        assert!(store
            .add_checkpoint(&Checkpoint {
                direction: "x".into(),
                ..cp("t")
            })
            .is_err());
    }

    #[test]
    fn survives_reopen_and_retokenizes_without_losing_events() {
        let dir = TempDir::new("reopen");
        {
            let mut store = open(&dir, Tokenizer::Words);
            store
                .add_events(&[msg("$a", "@a:t", 1, "東京タワー")], None, None)
                .unwrap();
        }

        let (store, info) = Store::open(&dir.0, &KEY, Tokenizer::Ngram).unwrap();
        assert!(!info.created);
        assert!(info.retokenized);
        assert_eq!(info.event_count, 1);
        assert_eq!(store.tokenizer(), Tokenizer::Ngram);
        assert_eq!(search(&store, "タワー"), vec!["$a"]);
    }

    #[test]
    fn wrong_key_is_reported_not_overwritten() {
        let dir = TempDir::new("wrong-key");
        {
            let mut store = open(&dir, Tokenizer::Words);
            store
                .add_events(&[msg("$a", "@a:t", 1, "x")], None, None)
                .unwrap();
        }
        let err = Store::open(&dir.0, &[9u8; 32], Tokenizer::Words)
            .err()
            .unwrap();
        assert_eq!(err.code, IndexErrorCode::WrongKey);

        // Still readable with the right key.
        let store = open(&dir, Tokenizer::Words);
        assert_eq!(search(&store, "x"), vec!["$a"]);
    }

    #[test]
    fn nothing_on_disk_is_plaintext() {
        let dir = TempDir::new("plaintext");
        let marker = "zebracornflakes";
        {
            let mut store = open(&dir, Tokenizer::Words);
            let events: Vec<_> = (0..200)
                .map(|i| {
                    msg(
                        &format!("$e{i}"),
                        "@plaintext-sender:t",
                        i,
                        &format!("{marker} {i}"),
                    )
                })
                .collect();
            store.add_events(&events, None, None).unwrap();
            // Checked while open too, so the WAL is on disk.
            for entry in fs::read_dir(&dir.0).unwrap() {
                let bytes = fs::read(entry.unwrap().path()).unwrap();
                let text = String::from_utf8_lossy(&bytes);
                assert!(!text.contains(marker));
                assert!(!text.contains("plaintext-sender"));
            }
        }
        let mut found_any = false;
        for entry in fs::read_dir(&dir.0).unwrap() {
            let bytes = fs::read(entry.unwrap().path()).unwrap();
            found_any |= !bytes.is_empty();
            assert!(!String::from_utf8_lossy(&bytes).contains(marker));
        }
        assert!(found_any);
    }

    #[cfg(unix)]
    #[test]
    fn index_directory_is_owner_only() {
        use std::os::unix::fs::PermissionsExt;
        let dir = TempDir::new("mode");
        let _store = open(&dir, Tokenizer::Words);
        let mode = fs::metadata(&dir.0).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o700);
    }

    #[test]
    fn stats_count_originals_rooms_and_bytes() {
        let dir = TempDir::new("stats");
        let mut store = open(&dir, Tokenizer::Words);
        let mut other = msg("$c", "@a:t", 3, "c");
        other.room_id = "!other:test".into();
        store
            .add_events(
                &[
                    msg("$a", "@a:t", 1, "a"),
                    edit("$e", "@a:t", 2, "$a", "b"),
                    other,
                ],
                None,
                None,
            )
            .unwrap();
        let stats = store.stats().unwrap();
        assert_eq!(stats.event_count, 2);
        assert_eq!(stats.room_count, 2);
        assert!(stats.size > 0);
        assert_eq!(store.indexed_rooms().unwrap().len(), 2);

        store.delete_room("!other:test").unwrap();
        assert_eq!(store.stats().unwrap().room_count, 1);
    }
}
