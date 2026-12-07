# Investigations

Why is the search slow on production? Why does an update fail on test? Instead of running one query,
sending the result back and getting the next query, write all of them into one **investigation file**.
`investigate` runs every step, keeps going when one fails, and stores the results, the timings, the
query plans and the state of the server in one folder (and a zip of it) that you read yourself or hand
over in one go.

```bash
./debee.sh -e prod -o investigate --investigation investigations/slow-search.sql --param user_id=5
.\debee.ps1 -Environment prod -Operations investigate -Investigation investigations\slow-search.sql -Param user_id=5
python debee.py -e prod -o investigate                    # the files in DBINVESTIGATIONS
```

## The file

An investigation is a `.sql` file. `-- debee:` lines describe it and split it into steps; everything
else is SQL (or psql: `:'param'` variables work).

```sql
-- debee:investigation Slow document search
-- debee:description Why search_documents takes 10 s for some users
-- debee:param user_id = 1234
-- debee:param term = smlouva
-- debee:mask email, full_name
-- debee:timeout 2min

set search_path = public;

-- debee:step table-sizes
select relname, n_live_tup, n_dead_tup, last_autoanalyze
from pg_stat_user_tables order by n_live_tup desc limit 20;

-- debee:step search-plan  explain
select * from search_documents(:user_id, :'term');

-- debee:step search-timing  repeat=5
select count(*) from search_documents(:user_id, :'term');

-- debee:step documents  metric
select count(*) as documents, count(*) filter (where deleted_at is null) as active from document;

-- debee:step vacuum  writes timeout=0
vacuum analyze document;

-- debee:step search-plan-after-vacuum  explain
select * from search_documents(:user_id, :'term');
```

### File settings (before the first step)

| Line | Meaning | Default |
|---|---|---|
| `-- debee:investigation Title` | Title of the report | the file name |
| `-- debee:description Text` | Shown under the title (repeatable) | |
| `-- debee:param name = value` | psql variable `:name` / `:'name'`; `--param name=v` (`-Param name=v`) overrides it | |
| `-- debee:timeout 2min` | `statement_timeout` of every step (`500ms`, `30s`, `5min`, `1h`, `0` = none) | `5min` |
| `-- debee:lock-timeout 5s` | `lock_timeout` of every step: a step waits at most this long for a lock instead of queueing behind the application | `5s` |
| `-- debee:rows 200` | Rows stored per result (the total count is always recorded) | `200` |
| `-- debee:mask a, b` | Columns stored as `#` + a hash; the same value gives the same hash, so you can still see which rows match | |

SQL before the first step (`set search_path = app;`, `set work_mem = '64MB';`) runs at the start of
every step. A trailing `-- comment` on a `debee:` line is ignored.

### Steps

`-- debee:step name [options]` starts a step; the SQL up to the next step belongs to it. Names are
letters, digits, `_ . -` and unique in the file.

| Option | Meaning |
|---|---|
| `explain` | Runs the statement as `EXPLAIN (ANALYZE, BUFFERS, SETTINGS)` (`SETTINGS` from PostgreSQL 12). The plan goes to the report and to `NN_name.plan.txt` (paste it into explain.dalibo.com or explain.depesz.com); planning / execution time and the top node's buffers become numbers in `run.json`. One statement per `explain` step. |
| `explain=plan` | `EXPLAIN` without `ANALYZE`: the plan of a query that would take too long to run. |
| `repeat=N` | Runs the step N times in one session: every time, the median, min and max. The first run is often the cold one. |
| `metric` | The numeric columns of the first row become metrics (`documents.active` in `run.json`), for comparing runs. |
| `writes` | The step changes something (`vacuum analyze`, deleting temporary data, `analyze`) — see below. |
| `timeout=30s`, `rows=N`, `mask=a,b` | This step's own timeout, row limit, masked columns (added to the file's). |

## Safety

- Every step runs in its own psql session inside a **read-only transaction** that is rolled back, with
  `default_transaction_read_only = on`. An `insert` or a function that writes fails with *cannot execute
  … in a read-only transaction*; the other steps still run.
- `statement_timeout` and `lock_timeout` apply to every step.
- The sessions show up as `application_name = debee investigate` in `pg_stat_activity`.
- **`writes` steps run only with `--allow-writes` (`-AllowWrites`)**, committed and outside a
  transaction (so `VACUUM` works). Without it they are skipped and the report says so. Use them to see
  the effect of `vacuum analyze` or of removing temporary data: a step before, the writes step, a step after.
- A production environment (`DBPRODENVIRONMENT=true`) is not asked about for a read-only investigation.
  With `--allow-writes` it asks for the usual confirmation (`-y` skips it).

## The results

```
investigations/runs/slow-search/
├── 2026-12-06_143012_prod/
│   ├── report.md               everything, readable: start here
│   ├── run.json                the same as data
│   ├── 01_table-sizes.csv      one CSV per result (_1, _2 … when a step returns several)
│   ├── 02_search-plan.plan.txt
│   └── ...
└── 2026-12-06_143012_prod.zip  the folder, to hand over
```

The folder is `DBINVESTIGATIONRUNSDIRECTORY` (default `investigations/runs`) / the file name / the
start time and the environment. Keep it out of git — the results may hold production data:

```gitignore
investigations/runs/
```

`checkProject` warns when the runs folder is not ignored.

**`report.md`**: the run (time, environment, file and its hash, parameters, debee version, git commit),
the database (PostgreSQL version, size, server start, statistics reset, the last `__version` entry), a
table of the steps, then per step its SQL, status, times, error, notices, plan and result table, and at
the end the server settings that matter for performance (`shared_buffers`, `work_mem`,
`random_page_cost`, `effective_cache_size`, `jit`, …) and the extensions.

**`run.json`**: the same as data — `run`, `database`, `steps` (status, error, messages, `duration_ms`,
`runs_ms`, `min_ms` / `max_ms`, `rows`, `plan` with `planning_ms`, `execution_ms`, `shared_hit`,
`shared_read` …, `tags` such as `DELETE 3`) and `metrics`, one flat object of every number of the run
(`search-plan.execution_ms`, `documents.active`, …) for comparing runs over time.

Times are measured by psql (`\timing`), so they include the network round trip but not the connection.

## Exit code and output

```
investigate: Slow document search (investigations/slow-search.sql), 6 steps -> investigations/runs/slow-search/2026-12-06_143012_prod
  1/6 table-sizes .............. ok      3.1 ms, 20 rows
  2/6 search-plan .............. ok      execution 9.83 s, planning 1.2 ms, buffers hit 120334 read 88112
  3/6 search-timing ............ ok      9.71 s median, min 9.52 s, max 12.10 s, 1 row
  4/6 documents ................ ok      450.2 ms, 1 row
  5/6 vacuum ................... skipped writes: runs only with --allow-writes
  6/6 search-plan-after-vacuum . ok      execution 9.80 s, planning 1.1 ms, buffers hit 120301 read 88145
Summary: 5 ok, 0 failed, 1 skipped
Report: investigations/runs/slow-search/2026-12-06_143012_prod/report.md
Zip:    investigations/runs/slow-search/2026-12-06_143012_prod.zip
```

The exit code is 1 when a step failed (the results are stored anyway) and when a file has a mistake
(an unknown option, a step without SQL — then nothing runs).

## Settings

| Variable | Meaning |
|---|---|
| `DBINVESTIGATIONS` | Semicolon-separated investigation files `investigate` runs without `--investigation` |
| `DBINVESTIGATIONRUNSDIRECTORY` | Where the runs go (default `investigations/runs`) |

Every step also gets the psql variables of every debee SQL file: `DBDESTDB`, `DBENVIRONMENT` and the
names in `DBPSQLVARS` ([Configuration](configuration.md#psql-variables)).

`investigate` runs with Python 3 in all three scripts (`debee.ps1` and `debee.sh` too), like
`checkProject`, and needs only `psql`.
