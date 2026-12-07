# Investigations (1.8.0 part 1, 1.9.0 part 2)

Goal: one round trip instead of "run this script, send me the output, run the next one". An
investigation file holds all the steps; one run stores every result, the timings and the context of the
database in one folder (and a zip) to hand over. Later the same files run on a schedule and the numbers
become charts.

## Decisions (user, 2026-12-06)

1. Read-only by default. Steps marked `writes` (VACUUM ANALYZE, deleting temporary data to see the
   effect) run only with `--allow-writes`, committed, outside a transaction; on production
   `--allow-writes` asks for the usual confirmation. Without it they are skipped, the rest runs.
2. Masking of columns: yes (`mask=email,name` hashes the values; the same value gives the same hash).
3. Runs stay local (`investigations/runs/`, `DBINVESTIGATIONRUNSDIRECTORY`); a zip per run for handing over.
4. Part 1 = 1.8.0, part 2 (metrics history, charts) = 1.9.0. run.json already carries the metrics.

## File format

```sql
-- debee:investigation Slow document search
-- debee:description Why search_documents takes 10 s for some users
-- debee:param user_id = 1234            psql variable, --param user_id=5 overrides
-- debee:timeout 5min                    statement_timeout per step (default 5min)
-- debee:lock-timeout 5s                 lock_timeout per step (default 5s)
-- debee:rows 200                        rows stored per result set (default 200)
-- debee:mask email, full_name           columns hashed in every step

set search_path = public;                SQL before the first step runs at the start of every step

-- debee:step table-sizes
select ...;

-- debee:step search-plan  explain       EXPLAIN (ANALYZE, BUFFERS[, SETTINGS]); explain=plan: no ANALYZE
-- debee:step search-timing  repeat=5    min / median / max
-- debee:step document-count  metric     numeric columns of the first row -> metrics
-- debee:step cleanup  writes timeout=0  only with --allow-writes
```

Step options: `explain`, `explain=plan`, `repeat=N`, `metric`, `writes`, `timeout=`, `rows=`, `mask=`.

## Run

`-o investigate [--investigation f.sql[;g.sql]] [--param n=v]... [--allow-writes]`; without
`--investigation` the files in `DBINVESTIGATIONS`. Each step: own psql session, read-only transaction,
timeouts; a failing step doesn't stop the others. Exit 1 when a step failed. No production prompt
without `--allow-writes`.

`<runs>/<file stem>/<YYYY-MM-DD_HHMMSS>_<env>/`: `report.md` (everything readable), `run.json`
(metadata: env, server, PostgreSQL version and settings, db size, last `__version`, debee version, git
commit, file sha256, params; per step status, times, rows, plan times and buffers; flat `metrics`),
`NN_step.csv`, `NN_step.plan.txt`; plus `<run>.zip` next to the folder.

One Python program `DEBEE_INVESTIGATE_PY`, byte-identical in the three scripts (like `DEBEE_CHECK_PY`).

## Part 2 (1.9.0)

- `metrics.csv` per investigation (run, env, db version, step, metric, value), appended by every run.
- `-- debee:chart Title x=step.metric y=step.metric` (scatter) and metrics over time with update markers.
- `investigationReport` operation: self-contained HTML like the version table.
- After every update: `investigate` after `updateDatabase` in `DBOPERATIONS`; schedules via cron / Task Scheduler.
