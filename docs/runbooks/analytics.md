# Analytics runbook

How to operate the analytics side-car on the instance (namespace `analytics`): checks,
repairs and routine changes. No secrets or real IDs live here.

The failures behind these procedures are recorded in
[../drills/2026-12-lifecycle-drills.md](../drills/2026-12-lifecycle-drills.md).

## Before you start

- Signed in and tunnelled as in `deploy.md` (`aws login --profile botchat`, `./scripts/tunnel.sh`).
- Airflow: `kubectl -n analytics port-forward deploy/airflow 8080:8080`.
- Grafana: `kubectl -n analytics port-forward deploy/grafana 3000:3000`.
- A port-forward ends when its pod is replaced or the tunnel drops. Start it again.

## After every start or outage

Run these after `./scripts/up.sh`, after scaling Connect back up, and after any database restart.

1. [Check the connectors](#check-the-connectors): a task that started before the database
   stays `FAILED` until restarted.
2. [Check the replication slots](#check-the-replication-slots): both `reserved`.
3. Confirm the next `botchat_lake` run is green. `reconcile` compares `users` and `messages`
   only, so a green run does not prove `players` is flowing; steps 1 and 2 do.

Keep Connect outages under two hours. Past about two and a half, the slots are lost.

## Quick reference

| Symptom | Likely cause | Fix |
|---|---|---|
| `reconcile` red, `MISMATCH <table>` | Mirror disagrees with Postgres | [Repair the mirror](#repair-the-mirror) |
| Connector task `FAILED` after `up.sh` | Connect started before the database | [Restart a connector task](#restart-a-connector-task) |
| Task `FAILED` with `Unable to obtain valid replication slot` | Slot is `lost` | [Replace a lost slot](#replace-a-lost-slot) |
| Airflow pod `OOMKilled` during a backfill | Several Spark drivers at once | [Backfill daily tables](#backfill-daily-tables) |
| `daily` fails rendering `{{ ds }}` | CLI trigger without a logical date | [Trigger a run from the command line](#trigger-a-run-from-the-command-line) |
| `reconcile` green but a deleted mirror row is back | Hourly `mirror` rereads the last 24 hours of raw records | Nothing: recent damage heals itself |

## Procedures

### Check the connectors

```sh
for c in botchat-chat botchat-game; do
  kubectl -n analytics exec deploy/connect -- curl -s localhost:8083/connectors/$c/status
done
```

Both the connector and its task must say `RUNNING`. A `RUNNING` connector with a `FAILED`
task captures nothing.

### Check the replication slots

From a throwaway `postgres:17` pod, as the admin user (password read from Secrets Manager
into the pod's environment, never printed):

```sql
SELECT slot_name, active, wal_status, invalidation_reason,
       pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), confirmed_flush_lsn)) AS retained
FROM pg_replication_slots;
```

- `reserved`: healthy.
- `unreserved`: about to be lost. Bring Connect back now.
- `lost`: the database deleted WAL the slot still needed. The slot can't be revived.

`retained` should stay in kilobytes on both slots. The server writes about 800 MB of WAL an
hour even when idle, and keeps at most 2048 MB for a slot (`max_slot_wal_keep_size` in
`infra/database.tf`), so a slot that stops advancing is lost in under three hours.

### Why the connectors run a heartbeat query

A slot only advances when its own database commits something. `game` is often idle, so both
connectors set `heartbeat.action.query` to
`SELECT pg_logical_emit_message(true, 'heartbeat', now()::varchar)`, which commits a tiny
record every minute.

- **`true` matters.** With `false` (non-transactional) the message has no commit, and after
  a restart Debezium never advances past it on an idle database.
- **Side effect:** one record a minute on `cdc.chat.message` and `cdc.game.message`. The
  lake doesn't read those topics, and the dashboard counts table topics only.

### Restart a connector task

Kafka Connect does not retry a failed task by itself.

```sh
kubectl -n analytics exec deploy/connect -- \
  curl -s -X POST localhost:8083/connectors/botchat-game/tasks/0/restart
```

### Replace a lost slot

The connector takes a fresh snapshot and the mirror converges, because rows merge by key.
Rows deleted in Postgres during the gap stay in the mirror: compare counts afterwards.

1. Stop the connector: `curl -X PUT localhost:8083/connectors/<name>/stop` (inside the Connect pod).
2. Drop the slot, connected to that slot's database as the admin user:
   `SELECT pg_drop_replication_slot('<slot>')`.
3. Clear the saved position: `curl -X DELETE localhost:8083/connectors/<name>/offsets`.
   Skipping this makes the connector carry on from "now" and silently lose the gap.
4. Resume: `curl -X PUT localhost:8083/connectors/<name>/resume`. The log shows
   `Creating replication slot` and `Snapshot ended with SnapshotResult [status=COMPLETED`.
5. Trigger `botchat_lake` and compare the table's count in Postgres and in the mirror.

### Trigger a run from the command line

```sh
kubectl -n analytics exec deploy/airflow -- \
  airflow dags trigger botchat_lake --logical-date "$(date -u +%Y-%m-%dT%H:%M:%S+00:00)"
```

Without `--logical-date` the run has no `ds`, and the `daily` task fails to render its command.

### Repair the mirror

```sh
time kubectl -n analytics exec deploy/airflow -- python -m botchat_lake.transform --full
```

`--full` rebuilds from every raw record instead of the last 24 hours. Rerun `botchat_lake`
afterwards.

- It took 35 seconds at about 1,450 messages, and grows with the raw tables.
- Rows damaged within 24 hours of their ingest need no repair: the hourly `mirror` step
  rereads them.

### Backfill daily tables

```sh
kubectl -n analytics exec deploy/airflow -- \
  airflow backfill create --dag-id botchat_daily \
  --from-date <first> --to-date <last> --max-active-runs 1 --reprocess-behavior failed
```

- **Always pass `--max-active-runs 1`.** A backfill ignores the DAG's own limit and defaults
  to 10 runs at once; each is a 2 GB Spark driver in a 6 GiB pod.
- **Dates:** one run per 00:30 slot from `<first>` up to, not including, `<last>`. Each run
  recomputes the day before its own date and replaces only that day's partition.
- **If the pod is `OOMKilled`:** pause the DAG, cancel the backfill on the DAG's Backfills
  tab, create it again with the flags above, unpause.

### Add a column to a mirrored table

1. Ship the source migration. The DAG keeps passing: raw stores the JSON as it arrived, and
   unknown fields are ignored.
2. Add the column to the mirror, which changes metadata only:
   `python -m botchat_lake.sql "ALTER TABLE botchat_mirror.<table> ADD COLUMN <name> <TYPE>"`.
3. Add the field to the table's definition in `analytics/lake/botchat_lake/tables.py` and
   deploy Airflow.
4. [Repair the mirror](#repair-the-mirror) once, so rows written before step 3 get the value.

Do step 2 before step 3. Run the same `ALTER TABLE` in the Compose lake before its next run.
