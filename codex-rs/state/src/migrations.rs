use std::collections::HashMap;

use crate::telemetry::DbKind;
use sqlx::AssertSqlSafe;
use sqlx::SqlSafeStr;
use sqlx::SqlitePool;
use sqlx::migrate::Migrate;
use sqlx::migrate::MigrateError;
use sqlx::migrate::Migration;
use sqlx::migrate::Migrator;
use sqlx_sqlite::SqliteConnection;

pub(crate) static STATE_MIGRATOR: Migrator = sqlx_macros::migrate!("./migrations");
pub(crate) static LOGS_MIGRATOR: Migrator = sqlx_macros::migrate!("./logs_migrations");
pub(crate) static GOALS_MIGRATOR: Migrator = sqlx_macros::migrate!("./goals_migrations");
pub(crate) static MEMORIES_MIGRATOR: Migrator = sqlx_macros::migrate!("./memory_migrations");
pub(crate) static QUEUE_MIGRATOR: Migrator = sqlx_macros::migrate!("./queue_migrations");
pub(crate) static THREAD_HISTORY_MIGRATOR: Migrator =
    sqlx_macros::migrate!("./thread_history_migrations");

/// Allow an older Codex binary to open a database that has already been
/// migrated by a newer binary running in parallel.
///
/// We intentionally ignore applied migration versions that are newer than the
/// embedded migration set. Known migration versions are still validated by
/// checksum, so this only relaxes the "database is ahead of me" case.
fn runtime_migrator(base: &Migrator) -> Migrator {
    Migrator {
        migrations: base.migrations.clone(),
        ignore_missing: true,
        locking: base.locking,
        no_tx: base.no_tx,
        table_name: base.table_name.clone(),
        create_schemas: base.create_schemas.clone(),
    }
}

pub(crate) fn runtime_state_migrator() -> Migrator {
    runtime_migrator(&STATE_MIGRATOR)
}

pub(crate) fn runtime_logs_migrator() -> Migrator {
    runtime_migrator(&LOGS_MIGRATOR)
}

pub(crate) fn runtime_goals_migrator() -> Migrator {
    runtime_migrator(&GOALS_MIGRATOR)
}

pub(crate) fn runtime_memories_migrator() -> Migrator {
    runtime_migrator(&MEMORIES_MIGRATOR)
}

pub(crate) fn runtime_queue_migrator() -> Migrator {
    runtime_migrator(&QUEUE_MIGRATOR)
}

// The paginated history projector will call this when it takes ownership of opening the database.
#[allow(dead_code)]
pub(crate) fn runtime_thread_history_migrator() -> Migrator {
    runtime_migrator(&THREAD_HISTORY_MIGRATOR)
}

/// Run inside the caller's migration transaction. Only mismatched histories
/// need a second pass, with checksums selected for this database snapshot.
pub(crate) async fn run_migrations(
    conn: &mut SqliteConnection,
    migrator: &Migrator,
    kind: DbKind,
) -> Result<(), MigrateError> {
    match migrator
        .run_direct(/*target*/ None, conn, /*skip*/ false)
        .await
    {
        Err(MigrateError::VersionMismatch(_)) => {}
        result => return result,
    }

    let mut applied: HashMap<_, _> = conn
        .list_applied_migrations(&migrator.table_name)
        .await?
        .into_iter()
        .map(|row| (row.version, row.checksum))
        .collect();

    // Some state databases recorded the recency migration as 38 before it
    // moved to 39. Keep its original checksum and let SQLx apply the real 38.
    if matches!(kind, DbKind::State)
        && !applied.contains_key(&39)
        && let Some(recency) = migrator.iter().find(|m| m.version == 39)
        && let Some(checksum) = applied.get(&38)
        && matches_checksum(recency, checksum)
    {
        sqlx::query("UPDATE _sqlx_migrations SET version = 39, description = ? WHERE version = 38")
            .bind(recency.description.as_ref())
            .execute(&mut *conn)
            .await?;
        applied.insert(39, checksum.clone());
        applied.remove(&38);
    }

    let mut compatible = Migrator {
        ignore_missing: migrator.ignore_missing,
        ..runtime_migrator(migrator)
    };
    for migration in compatible.migrations.to_mut() {
        if let Some(checksum) = applied.remove(&migration.version) {
            if !matches_checksum(migration, &checksum) {
                return Err(MigrateError::VersionMismatch(migration.version));
            }
            migration.checksum = checksum;
        }
    }
    compatible
        .run_direct(/*target*/ None, conn, /*skip*/ false)
        .await
}

/// SQLx hashes the raw SQL. Windows and Linux builds have embedded the
/// same migrations with CRLF and LF respectively.
fn matches_checksum(migration: &Migration, checksum: &[u8]) -> bool {
    migration.checksum.as_ref() == checksum
        || with_opposite_line_endings(migration).checksum.as_ref() == checksum
}

fn with_opposite_line_endings(migration: &Migration) -> Migration {
    let sql = migration.sql.as_str();
    let alternate = if sql.contains("\r\n") {
        sql.replace("\r\n", "\n")
    } else {
        sql.replace('\n', "\r\n")
    };
    Migration::new(
        migration.version,
        migration.description.clone(),
        migration.migration_type,
        AssertSqlSafe(alternate).into_sql_str(),
        migration.no_tx,
    )
}

/// Fork-only migration version, kept far above upstream's sequential numbering
/// so upstream migrations never claim it.
pub(crate) const TURN_FAILURE_HANDLER_MIGRATION_VERSION: i64 = 9001;

/// Versions the fork previously used for the turn failure handler migration,
/// each later claimed by an upstream migration.
pub(crate) const LEGACY_TURN_FAILURE_HANDLER_MIGRATION_VERSIONS: [i64; 4] = [54, 58, 59, 62];

pub(crate) async fn repair_legacy_turn_failure_handler_migration_version(
    pool: &SqlitePool,
    migrator: &Migrator,
) -> anyhow::Result<()> {
    // Move only rows with the exact turn failure handler checksum, before the
    // normal migrator validates history and applies the upstream migrations
    // that now own those versions.
    let Some(turn_failure_handler_migration) = migrator
        .migrations
        .iter()
        .find(|migration| migration.version == TURN_FAILURE_HANDLER_MIGRATION_VERSION)
    else {
        return Ok(());
    };
    let migrations_table_exists = sqlx::query_scalar::<_, i64>(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = '_sqlx_migrations'",
    )
    .fetch_optional(pool)
    .await?
    .is_some();
    if !migrations_table_exists {
        return Ok(());
    }

    // Read first: an up-to-date database must open without taking the write lock, even while
    // another connection is writing.
    let mut legacy_versions = Vec::new();
    for legacy_version in LEGACY_TURN_FAILURE_HANDLER_MIGRATION_VERSIONS {
        let legacy_row = sqlx::query_scalar::<_, i64>(
            "SELECT 1 FROM _sqlx_migrations WHERE version = ? AND checksum = ?",
        )
        .bind(legacy_version)
        .bind(turn_failure_handler_migration.checksum.as_ref())
        .fetch_optional(pool)
        .await?;
        if legacy_row.is_some() {
            legacy_versions.push(legacy_version);
        }
    }

    for legacy_version in legacy_versions {
        sqlx::query(
            r#"
UPDATE _sqlx_migrations
SET version = ?, description = ?
WHERE version = ?
  AND checksum = ?
  AND NOT EXISTS (
      SELECT 1 FROM _sqlx_migrations WHERE version = ?
  )
            "#,
        )
        .bind(turn_failure_handler_migration.version)
        .bind(turn_failure_handler_migration.description.as_ref())
        .bind(legacy_version)
        .bind(turn_failure_handler_migration.checksum.as_ref())
        .bind(turn_failure_handler_migration.version)
        .execute(pool)
        .await?;
    }
    Ok(())
}

#[cfg(test)]
#[path = "migrations_tests.rs"]
mod tests;
