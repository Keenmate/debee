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

-- debee:step search-plan
-- debee:explain
select * from search_documents(:user_id, :'term');

-- debee:step search-timing
-- debee:description The search as the user runs it; the first run is the cold one
-- debee:repeat 5
-- debee:expect duration_ms  warn>500ms  bad>2s
select count(*) from search_documents(:user_id, :'term');

-- debee:step documents
-- debee:metric
-- debee:expect dead  warn>10000  bad>100000
select count(*) as documents, count(*) filter (where deleted_at is not null) as dead from document;

-- debee:step vacuum
-- debee:writes
-- debee:timeout 0
vacuum analyze document;

-- debee:step search-plan-after-vacuum
-- debee:explain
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
| `-- debee:on-error stop` | The first failing step ends the run; the rest is skipped ([When something fails](#when-something-fails)) | `continue` |
| `-- debee:on-bad fail` | A bad [check](#checks) fails the run (exit 1), for scheduled health checks and CI | `report` |

SQL before the first step (`set search_path = app;`, `set work_mem = '64MB';`) runs at the start of
every step. A trailing `-- comment` on a `debee:` line is ignored.

### Steps

`-- debee:step name` starts a step; the SQL up to the next step belongs to it. Names are letters,
digits, `_ . -` and unique in the file; a step's metrics and files are named after it, so keep the name
when you move the step. The step's settings follow on lines of their own, in any order:

| Line under the step | Meaning |
|---|---|
| `-- debee:description Text` | Shown with the step in the report (repeatable) |
| `-- debee:explain` | Runs the statement as `EXPLAIN (ANALYZE, BUFFERS, SETTINGS)` (`SETTINGS` from PostgreSQL 12). The plan goes to the report and to `name.plan.txt` (paste it into explain.dalibo.com or explain.depesz.com); planning / execution time and the top node's buffers become numbers in `run.json`. One statement per `explain` step (a `set` belongs before the first step). |
| `-- debee:explain plan` | `EXPLAIN` without `ANALYZE`: the plan of a query that would take too long to run. |
| `-- debee:repeat 5` | Runs the step N times in one session: every time, the median, min and max. The first run is often the cold one. |
| `-- debee:metric` | The numeric columns of the first row become metrics (`documents.active` in `run.json`), for comparing runs. |
| `-- debee:expect name warn>… bad>…` | What the value should be: [Checks](#checks). Repeatable, one metric per line. |
| `-- debee:writes` | The step changes something (`vacuum analyze`, deleting temporary data, `analyze`) — see below. |
| `-- debee:required` | The steps after it only make sense if it ran: when it fails, or is skipped (a `writes` step without `--allow-writes`), the rest is skipped. |
| `-- debee:timeout 30s`, `-- debee:rows 50`, `-- debee:mask a, b` | This step's own timeout, row limit, masked columns (added to the file's). |

The same settings fit on the step line too (`-- debee:step search repeat=5 metric explain=plan
timeout=30s`), except `description` and `expect`; a setting given twice is an error.

### Checks

A number alone doesn't say whether it is good. `-- debee:expect` under a step says when a value is a
warning or bad; anything else is ok:

```sql
-- debee:step overview
-- debee:expect cache_hit_pct         warn<99  bad<95
-- debee:expect oldest_transaction_s  warn>60  bad>600
-- debee:expect waiting_on_locks      bad>0
select …

-- debee:step needs-vacuum
-- debee:expect rows  warn>0                         -- a list that should be empty
select …
```

- A threshold is one word: `warn` or `bad`, an operator (`<` `<=` `>` `>=` `=` `!=`) and a number, with
  an optional unit: `ms`, `s`, `min`, `h` for times (`warn>50ms`, `bad>2s`), `B`, `kB`, `MB`, `GB`,
  `TB` for sizes (`bad>500MB`). No spaces inside it (`warn > 50` is rejected), any spaces between.
- Several thresholds of a level: any of them makes it that level (`bad<0 bad>100` = outside 0–100).
  `bad` wins over `warn`.
- What can be checked: a column of the step's first row (it becomes a metric of the step), the step's
  `duration_ms`, `min_ms`, `max_ms`, `rows`, and for `explain` steps `execution_ms`, `planning_ms`,
  `shared_hit`, `shared_read`. A name the step doesn't have is **missing** (a typo, or a column that
  isn't a number).
- In a loop, every loop row is checked on its own.
- The console marks each step (`· checks ok`, `· bad n_sum 903 (bad>900)`) and sums them up
  (`Checks: 12 ok, 1 warn, 1 bad`); `report.md` lists them in a *Checks* section, the ones that are
  not ok first; `run.json` has `checks` per step run and the counts in `run.checks`.
- A bad check is a finding, not an error: the run stays `ok`. With `-- debee:on-bad fail` a bad
  check fails it (exit 1). A failing or skipped step is not checked.

### Loops

The same steps for every tenant (customer, schema, partition): a loop runs them once per row of a loop
query, with the row's columns as psql variables.

```sql
-- debee:param term = smlouva

-- debee:step tenant-overview                     -- before the loop: once
select tenant_id, count(*) from document group by 1;

-- debee:foreach tenant
select tenant_id, code from tenant where active order by tenant_id;

-- debee:step documents
-- debee:metric
select count(*) as documents from document where tenant_id = :tenant_id;

-- debee:step search-plan
-- debee:explain
-- debee:expect execution_ms  warn>200ms  bad>1s      -- checked for every tenant
select * from search_documents(:tenant_id, :'term');
-- debee:end

-- debee:step after-all                           -- after the loop: once
select 1;
```

- `-- debee:foreach [name] [max=N]` starts a loop. The SQL up to its first step is the **loop query**; it
  runs once, read-only like a step. The name only labels the loop in the output.
- Every row runs the steps up to `-- debee:end`, all steps for one row before the next row, each step in
  its own session as always. The row's columns are psql variables: `:tenant_id` (a number), `:'code'`
  (text); NULL becomes an empty string. They override a `-- debee:param` of the same name.
- Instead of a query, a list: `-- debee:foreach tenant_id in 5, 12, 20`, or the values of a parameter,
  `-- debee:foreach tenant_id in :tenants` with `-- debee:param tenants = 5, 12` (`--param tenants=7,9`
  picks others).
- `max=N` (default 100): a loop query that returns more rows is an error, so a mistake doesn't run
  50 000 × N steps.
- One level: no loop inside a loop. A file can have several loops one after another.

What changes in the results:

| | |
|---|---|
| Console | `documents [tenant_id=5]` — the step and the first loop column |
| Files | `documents.5.csv`, `search-plan.12.plan.txt`; the loop query's rows in `foreach_tenant.csv`. Characters other than letters, digits, `_ . -` become `_`; labels that end up as the same name (`Acme Corp`, `Acme_Corp`, or `ACME` / `Acme` on Windows) get `-2`, `-3` |
| Report | a section per loop: its rows, then per step a table with one row per loop row (status, time, rows, metrics) to compare them; then the details of every run |
| `run.json` | `loops` (`values`, `labels`, status); each step run has `label`, `label_column` and `loop_row` (the row's values) |
| Metrics | labelled: `documents.documents{tenant_id=5}`, `search-plan.execution_ms{tenant_id=12}` |

Masked columns (`-- debee:mask`) are masked in the loop's rows, labels and file names; the step's SQL gets
the real value (it needs it), and a step result column of that name is masked again. A parameter that
feeds such a loop (`foreach email in :emails`) is masked in the report and `run.json` as well.

Between `-- debee:end` and the next step only blank lines and comments may stand; SQL there belongs to no
step and rejects the file.

When something fails inside a loop: a failing step affects only its row; a `required` step that fails
skips the rest of **its row** and the next row runs. A failing loop query (or one over `max`) skips the
loop's steps and the run goes on after `-- debee:end`. A lost connection, `on-error stop` and Ctrl+C end
the whole run as everywhere else.

For plain extraction a loop is often not needed: one query with the tenant as a column (`group by
tenant_id`, `cross join lateral`) gives one result for all tenants. A loop is for what one query can't
give per tenant: a plan, timings, an error that hits only one tenant, metrics per tenant.

## Safety

- Every step runs in its own psql session inside a **read-only transaction** that is rolled back, with
  `default_transaction_read_only = on`. An `insert` or a function that writes fails with *cannot execute
  … in a read-only transaction*; the other steps still run.
- `statement_timeout` and `lock_timeout` apply to every step.
- The sessions show up as `application_name = debee investigate` in `pg_stat_activity`.
- **`writes` steps run only with `--allow-writes` (`-AllowWrites`)**, committed and outside a
  transaction (so `VACUUM` works). Without it they are skipped and the report says so. Use them to see
  the effect of `vacuum analyze` or of removing temporary data: a step before, the writes step, a step after.
- A step without `writes` (and the SQL before the first step) must not leave its read-only transaction.
  The file is rejected before anything runs when such a step contains `commit`, `rollback` (other than
  `rollback to savepoint`), `end`, `abort`, `prepare transaction`, `set [session|local]
  default_transaction_read_only` / `transaction_read_only`, `set session characteristics`, `set transaction
  … read write`, or the psql commands `\c` / `\connect` (a new session), `\gexec` (runs statements debee can't
  see) and `\i` / `\ir` (a file debee doesn't check):

  ```
  Error: investigations/fix.sql:12: step fix-data: commit ends the read-only transaction; only a step marked writes may do that
  ```

  Strings and comments don't count (`select 'commit'` is fine). This catches mistakes and the obvious ways
  around the guard; it is not a sandbox — `dblink` to a writable server, for example, is not seen. **The
  hard guarantee is a database role that can only read**, e.g. for the production investigations:

  ```sql
  create role investigator login password '…';
  grant pg_read_all_data to investigator;   -- PostgreSQL 14+; older: grant select on the tables
  grant pg_monitor to investigator;         -- pg_stat_* of every session, pg_stat_statements
  ```

  and `PGUSER=investigator` in that environment's env file.
- No step, not even a `writes` one, may start a program on the machine that runs the investigation: `\!`,
  `\e` / `\edit` / `\ef` / `\ev`, output to a pipe (`\o |cmd`, `\g |cmd`, `\w |cmd`), `\copy … program`
  and `` `command` `` in a psql command's argument reject the file. Whoever runs an investigation file
  (often one someone else wrote) runs SQL on the database, nothing on their computer.
- Values from a loop query or `--param` reach psql as variables, also when they contain line breaks or
  quotes; a value never becomes a line of the step's script.
- A production environment (`DBPRODENVIRONMENT=true`) is not asked about for a read-only investigation.
  With `--allow-writes` it asks for the usual confirmation (`-y` skips it).

## When something fails

A failing step doesn't end the investigation: its error is recorded — the message with the line of the
investigation file, the **SQLSTATE** (`22012` division by zero, `57014` statement timeout, `55P03` lock
timeout, `25006` a write in the read-only transaction, your own `raise … using errcode`), psql's exit code,
and for `repeat=N` the run that failed — and the next step runs. A step whose SQL has several statements
stops at the first error; the results of the statements before it are kept.

The run **stops** (the remaining steps are recorded as skipped, with the reason) when:

| Situation | Reason in the report |
|---|---|
| The connection is lost (a step ends with psql's exit code 2 and a new connection fails) | `connection lost after step x` |
| The SQL before the first step fails — it would fail in every step | `the SQL before the first step failed (line N) in step x` |
| A step marked `required` fails or is skipped | `required step x failed` / `was skipped` |
| Any step fails and the file says `-- debee:on-error stop` | `step x failed (on-error stop)` |
| You press **Ctrl+C** | `interrupted (Ctrl+C)`; the step being run is an error |

In every case the results so far are stored: `report.md`, `run.json` (`run.status` `ok` / `failed` /
`interrupted`, `run.stopped` with the reason) and the zip. A stopped run is `failed` (exit 1) even when
no step failed — a `required` writes step skipped without `--allow-writes` stops it, and CI should see that.

Other things a step can do, and what you get:

| The step | Result |
|---|---|
| hits `statement_timeout` / `lock_timeout` | error `57014` / `55P03`; the next step runs |
| kills its own session, or an admin does (`pg_terminate_backend`) | error with the FATAL (`57P01`); the next step gets a new session |
| `\q` before its end | error: *the step stopped before its end* (also for `\o`, which sends the output elsewhere) |
| prints something that isn't a result: `\echo`, `copy … to stdout`, a table after `\pset format aligned` | ok; the text is in the report under *Other output* and in `name.out.txt` |
| `\prompt`, `copy … from stdin` | error: a step gets no input, so it can't wait for any |
| raises thousands of notices | the first 200 are stored, the report says how many there were |
| returns millions of rows | psql fetches them in batches (`FETCH_COUNT`), debee keeps `rows` of them and counts the rest; neither holds the whole result in memory |
| data containing anything (tabs, newlines, control characters, `(1 row)`) | stored as it is; columns and masking stay right |

psql runs every step in UTF-8 (`PGCLIENTENCODING=UTF8`), whatever the database's encoding (WIN1250,
LATIN2) or the client's setting, so parameters and results keep their accents. A server that doesn't
answer is given up after `PGCONNECT_TIMEOUT` seconds (10 unless the env file sets it).

## The results

```
investigations/runs/slow-search/
├── 2026-12-06_143012_prod/
│   ├── report.md               everything, readable: start here
│   ├── run.json                the same as data
│   ├── table-sizes.csv         one CSV per result (_1, _2 … when a step returns several)
│   ├── search-plan.plan.txt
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

**`run.json`**: the same as data — `run` (with `status`, `stopped` and the `checks` counts), `database`, `steps` (status,
error, `sqlstate`, `exit_code`, `error_line`, `failed_run`, messages and `messages_dropped`, `output`,
`duration_ms`, `runs_ms`, `min_ms` / `max_ms`, `rows`, `plan` with `planning_ms`, `execution_ms`,
`shared_hit`, `shared_read` …, `tags` such as `DELETE 3`, `error_in_preamble`, `checks` (metric, value,
`status` ok / warn / bad / missing, `rule`, `thresholds`); in a loop `label`,
`label_column` and `loop_row`), `loops` (status, error, `source` `query` / `list` / `param` and `param`,
`columns`, `values`, `labels`, `files`) and `metrics`, one flat object of every number of the run
(`search-plan.execution_ms`, `documents.active`, …) for comparing runs over time. Parameters whose name
is a masked column (and the list of a loop over a masked column) are masked in `run.params` too.

**`name.out.txt`**: text a step printed outside a result (`\echo`, `copy … to stdout`).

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

The exit code is 1 when a step or a loop failed, the run stopped (also when only a `required` step was
skipped) or the database couldn't be reached (the results are stored anyway), and when a file has a
mistake (an unknown option, a mistyped `-- debee: step` / `-- debee:Step`, a step without SQL, an
unterminated quote, a file that isn't UTF-8, a step that leaves the read-only transaction or starts a
program — then nothing runs); 130 after Ctrl+C (the results so far are stored). When the connection works
but the database's details for the report can't be read (a role without the rights), the steps still
run and the report says *context not read*.

## Settings

| Variable | Meaning |
|---|---|
| `DBINVESTIGATIONS` | Semicolon-separated investigation files `investigate` runs without `--investigation` |
| `DBINVESTIGATIONRUNSDIRECTORY` | Where the runs go (default `investigations/runs`) |

Every step also gets the psql variables of every debee SQL file: `DBDESTDB`, `DBENVIRONMENT` and the
names in `DBPSQLVARS` ([Configuration](configuration.md#psql-variables)).

`investigate` runs with Python 3 in all three scripts (`debee.ps1` and `debee.sh` too), like
`checkProject`, and needs only `psql`.
