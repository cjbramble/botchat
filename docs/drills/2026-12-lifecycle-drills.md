# Lifecycle drills, December 2026

A dated record of four failure drills run against the analytics side-car on the instance on
2 and 3 December 2026. The procedures that came out of them are in
[../runbooks/analytics.md](../runbooks/analytics.md); this file is not kept current.

## Summary

| Drill | Outcome | Change it led to |
|---|---|---|
| 1. Schema change | Passed | Procedure: add a column to a mirrored table |
| 2. Backfill | Passed after an out-of-memory crash loop | Backfills always pass `--max-active-runs 1` |
| 3. Reconciliation failure | Passed; repaired in 35 seconds | None |
| 4. Outage | Chat passed; the game slot was lost twice | Transactional heartbeat query on both connectors |

Open after the drills: `reconcile` does not compare `players`.

## Drill 1: a schema change

Added `users.persona` in chat and carried it through to the mirror.

| Step | Result |
|---|---|
| Migration and `seed_bots` deployed to chat | New records on `cdc.chat.public.users` carry `"persona"` |
| DAG before the lake knew the column | Stayed green: raw stores the JSON as it arrived, and `from_json` ignores unknown fields |
| `ALTER TABLE botchat_mirror.chat_users ADD COLUMN persona STRING` | Metadata-only change, no data files rewritten |
| Airflow redeployed with `persona` in `USERS.fields`, then `transform --full` | All 42 bots have a persona; the one service shows `NULL`, which is the truth |

- **Order matters.** Add the column to the mirror before deploying the code that writes it.
- **With a schema registry and Avro** the connector would have registered a new schema
  version for the added column. An incompatible change, such as a renamed column, would have
  been refused at the source instead of surfacing later as `NULL`s in the lake.

## Drill 2: a backfill

Recomputed a week of `botchat_daily`.

```sh
kubectl -n analytics exec deploy/airflow -- \
  airflow backfill create --dag-id botchat_daily \
  --from-date 2026-11-24 --to-date 2026-12-01 --max-active-runs 1 --reprocess-behavior failed
```

| Observation | Detail |
|---|---|
| Runs created | Seven, one per 00:30 slot from 24 to 30 November; the end date's own slot is excluded |
| Days recomputed | 23 to 29 November, since each run finalizes the day before its `ds` |
| Duration | About 25 seconds a run, three minutes in all |
| Before and after in Athena | Unchanged: those days had no messages, so the totals were empty both times |
| Other days | Untouched: `overwritePartitions` replaces only the days a run covers |

- **A backfill ignores the DAG's `max_active_runs`.** It has its own limit, which defaults
  to 10. Without `--max-active-runs 1`, seven 2 GB Spark drivers started in a 6 GiB pod and
  it was `OOMKilled` six times.
- **Recovering from that:** pause the DAG, cancel the backfill on the DAG's Backfills tab,
  create it again with the flags above, unpause.

## Drill 3: a reconciliation failure

Deleted the three oldest rows from the mirror with
`python -m botchat_lake.sql "DELETE FROM botchat_mirror.chat_messages WHERE id <= 3"`.

| Step | Result |
|---|---|
| Next `botchat_lake` run | `ingest`, `mirror` and `daily` green; `reconcile` red on both attempts |
| `reconcile` log | `MISMATCH messages: postgres 1388, lake 1385` |
| Freshness | 7 minutes since the last ingest, so the Grafana panel stays green |
| `transform --full` | 35 seconds; the mirror's oldest id is 1 again |
| Run after the repair | Green: `reconciled users, messages` |

- **Recovery time for a corrupted mirror: 35 seconds** at about 1,450 messages. It grows
  with the raw tables, because `--full` rereads all of them.
- **Freshness and reconcile catch different failures.** Data kept arriving, so freshness
  saw nothing wrong; only the count against Postgres noticed missing rows.
- **Damage to recent rows heals itself.** The hourly `mirror` step rereads raw records
  ingested in the last 24 hours, so rows deleted inside that window come back before
  `reconcile` looks. Only older damage needs `--full`.

## Drill 4: an outage

### Connect at zero for two hours

`kubectl -n analytics scale deploy/connect --replicas=0` at about 22:30 UTC on 2 December,
back to 1 at about 00:25 UTC.

| Signal | What it showed |
|---|---|
| Grafana, CDC events per minute | Zero for the whole window |
| `botchat_lake` 00:00 UTC run | `reconcile` failed: `MISMATCH messages: postgres 654, lake 624` |
| `botchat_chat` slot | Stayed `reserved`; Debezium resumed from it and the lake caught up |
| `botchat_game` slot | `lost`, `invalidation_reason = wal_removed` |

- **Chat lost nothing and duplicated nothing.** The slot kept the changes, and the next
  green run reconciled.
- **Two hours is close to the limit.** At about 800 MB of WAL an hour, an outage much past
  two and a half hours loses the slot. Scale Connect back before `retained` nears 2 GB.
- **The game slot was lost, but not because of the outage.** It had never advanced: `game`
  was idle and `heartbeat.interval.ms` alone did not move the slot. A fresh slot was lost
  again three hours later with Connect running. A transactional heartbeat query fixed it; the
  repair each time was [Replace a lost slot](../runbooks/analytics.md#replace-a-lost-slot).
- **Nothing alerted.** `reconcile` checks `users` and `messages` only, so runs stayed green
  while `players` fell behind (17 in Postgres, 14 in the lake). Check connector task states
  and slot status after any outage.

### Instance and database stopped overnight

`./scripts/down.sh` at about 00:35 UTC, `./scripts/up.sh` at 13:50 UTC on 3 December.

| Signal | What it showed |
|---|---|
| Pods | All six analytics pods Running within five minutes, no manual step |
| Airflow | Ran the missed 01:00 and the 13:00 runs by itself, both green |
| `botchat-chat` | Resumed from its slot; a burst of 27 events a minute, then normal |
| `botchat-game` | Task `FAILED` with `terminating connection due to administrator command` |

- **Stored positions did their job** for chat: slot, Kafka offsets, raw offsets and mirror
  LSNs all survived the stop.
- **Start order is not guaranteed.** Connect came up while the database was still starting,
  and a task that fails then stays failed. Check the connectors after every `up.sh`.
