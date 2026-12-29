//! Synchronous history mutations. The private channel carries SQLite errors
//! intact until the caller reaches the existing string-returning API.

use super::HistoryCommand;
use rusqlite::{Connection, params};
use std::sync::mpsc;
use std::{error::Error, fmt, num::TryFromIntError};

#[derive(Clone, Copy)]
pub(super) enum Mutation {
    Prune(u64),
    KeepSnapshots(u64),
    KeepQuarantine(u64),
    Clear,
}

#[derive(Debug)]
pub(super) enum MutationError {
    Queue(mpsc::SendError<HistoryCommand>),
    Reply(&'static str, mpsc::RecvError),
    OutOfRange(TryFromIntError),
    Sql(&'static str, rusqlite::Error),
}

impl fmt::Display for MutationError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Queue(source) => write!(formatter, "history writer queue: {source}"),
            Self::Reply(step, source) => write!(formatter, "history writer {step}: {source}"),
            Self::OutOfRange(_) => {
                formatter.write_str("history value exceeds SQLite integer range")
            }
            Self::Sql(step, source) => write!(formatter, "{step}: {source}"),
        }
    }
}

impl Error for MutationError {
    fn source(&self) -> Option<&(dyn Error + 'static)> {
        match self {
            Self::Queue(source) => Some(source),
            Self::Reply(_, source) => Some(source),
            Self::OutOfRange(source) => Some(source),
            Self::Sql(_, source) => Some(source),
        }
    }
}

// HistoryStore returns String to its existing external callers.
impl From<MutationError> for String {
    fn from(error: MutationError) -> Self {
        error.to_string()
    }
}

impl Mutation {
    pub(super) fn reply_context(self) -> &'static str {
        match self {
            Self::Prune(_) => "prune",
            Self::KeepSnapshots(_) => "prune_keep_latest",
            Self::KeepQuarantine(_) => "trim_quarantine_keep_latest",
            Self::Clear => "clear",
        }
    }

    pub(super) fn execute(self, conn: &mut Connection) -> Result<u64, MutationError> {
        use MutationError::{OutOfRange, Sql};
        match self {
            Self::Prune(cutoff) => {
                let cutoff = i64::try_from(cutoff).map_err(OutOfRange)?;
                // Rollups have a separate, longer retention window.
                let tx = conn.transaction().map_err(|e| Sql("begin prune", e))?;
                let snapshots = tx
                    .execute(
                        "DELETE FROM snapshots WHERE captured_at_millis < ?1",
                        params![cutoff],
                    )
                    .map_err(|e| Sql("prune", e))?;
                let quarantine = tx
                    .execute(
                        "DELETE FROM snapshot_quarantine WHERE captured_at_millis < ?1",
                        params![cutoff],
                    )
                    .map_err(|e| Sql("prune", e))?;
                tx.commit().map_err(|e| Sql("commit prune", e))?;
                Ok(snapshots as u64 + quarantine as u64)
            }
            Self::Clear => {
                let tx = conn.transaction().map_err(|e| Sql("begin clear", e))?;
                tx.execute("DELETE FROM snapshots", [])
                    .map_err(|e| Sql("clear snapshots", e))?;
                tx.execute("DELETE FROM snapshot_quarantine", [])
                    .map_err(|e| Sql("clear quarantine", e))?;
                tx.execute("DELETE FROM history_rollups", [])
                    .map_err(|e| Sql("clear rollups", e))?;
                tx.commit().map_err(|e| Sql("commit clear", e))?;
                Ok(0)
            }
            Self::KeepSnapshots(keep) | Self::KeepQuarantine(keep) => {
                let keep = i64::try_from(keep.max(1)).map_err(OutOfRange)?;
                let (table, step) = if matches!(self, Self::KeepSnapshots(_)) {
                    ("snapshots", "prune keep latest")
                } else {
                    ("snapshot_quarantine", "trim quarantine keep latest")
                };
                // The table name comes only from the closed enum above.
                conn.execute(
                    &format!(
                        "DELETE FROM {table} WHERE id IN (
                        SELECT id FROM {table}
                        ORDER BY captured_at_millis DESC, id DESC
                        LIMIT -1 OFFSET ?1
                    )"
                    ),
                    params![keep],
                )
                .map(|deleted| deleted as u64)
                .map_err(|e| Sql(step, e))
            }
        }
    }
}
