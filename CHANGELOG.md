# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.2.1] - 2026-12-18

### Changed
- Require Elixir 1.15 or later (was `~> 1.14`). Ecto 3.15, which `ecto_sql ~> 3.11` resolves to, requires Elixir 1.15 and does not compile on 1.14, so audit_trail_ex could no longer be installed on Elixir 1.14. Projects on Elixir 1.14 can stay on audit_trail_ex 0.2.0 and pin `{:ecto, "< 3.15.0"}`.

## [0.2.0] - 2026-10-25

### Added
- Events record the PostgreSQL transaction they were written in (`transaction_id`), for events from both AuditTrailEx and `AuditTrailEx.Trigger`.
- `AuditTrailEx.by_transaction/3` and `AuditTrailEx.Query.by_transaction/2` to find every event committed together, given a transaction id or an event.
- `AuditTrailEx.Migration.add_transaction_id/1` and `remove_transaction_id/1` for upgrading existing audit tables.

### Changed
- Insert events record the row as stored, not just the changeset's changes. They now include values set by Ecto or the database, such as the primary key, timestamps and schema defaults, which matches events recorded by `AuditTrailEx.Trigger`. Excluded and redacted fields are still filtered.

### Upgrading
- Run `AuditTrailEx.Migration.add_transaction_id/1` in a migration **before** deploying 0.2.0. Audited writes fail until the `transaction_id` column exists. Existing events keep `transaction_id: nil`, and the table is not rewritten.

## [0.1.0] - 2026-10-05

### Added
- Core audit event schema (`AuditTrailEx.Event`) supporting UUID and integer primary keys, JSON/map storage, and microsecond UTC timestamps.
- Automated field-level diff calculation (`AuditTrailEx.Diff`) for `:insert`, `:update`, and `:delete` operations, omitting unchanged fields. Only persisted columns are recorded: virtual fields and associations never are, and embedded schemas are recorded as their applied values.
- Robust data serializer (`AuditTrailEx.Serializer`) handling Decimal, Date, Time, DateTime, NaiveDateTime, UUIDs, structs, and complex nested data structures.
- Sensitive-field filtering and redaction (`AuditTrailEx.Filter`) with global, per-schema, and per-call configuration precedence.
- Protocol-based actor resolution (`AuditTrailEx.Actor`) supporting Ecto structs, maps, IDs, custom types, and system background jobs.
- Direct repository functions (`AuditTrailEx.insert/3`, `update/3`, `delete/3`, `audit/3`) providing atomic transaction safety.
- First-class `Ecto.Multi` pipeline integration (`AuditTrailEx.Multi`).
- Composable query builders (`AuditTrailEx.Query`) for filtering audit logs by record, actor, action, and time range.
- Human-readable structured change formatting (`AuditTrailEx.Formatter` and `AuditTrailEx.ChangeDescription`).
- Telemetry event emissions (`[:audit_trail_ex, :event, :created]` and `[:audit_trail_ex, :diff, :calculated]`) with data-leak prevention.
- Reusable Ecto migration helper (`AuditTrailEx.Migration`) with composite indexes, plus GIN indexes on PostgreSQL.
- Configurable audit table name and primary key type (`config :audit_trail_ex, table_name: ..., primary_key_type: ...`), shared by `AuditTrailEx.Event` and `AuditTrailEx.Migration`.
- Optional PostgreSQL trigger-based capture (`AuditTrailEx.Trigger`) that audits changes made outside AuditTrailEx, including `Repo.update_all/3`, raw SQL and manual database changes.
- `AuditTrailEx.with_context/3` and `AuditTrailEx.put_context/2` to set the actor and metadata recorded by triggers, and `config :audit_trail_ex, trigger_capture: true` to avoid recording writes twice.
- Decoupled web request metadata extraction helper (`AuditTrailEx.Web`).
- Comprehensive ExUnit test suite, documentation, and demo script.

