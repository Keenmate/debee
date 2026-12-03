# Plan: Test framework helpers for `runTests` (debee 1.2.0)

Status: Phases 1-4 implemented in 1.2.0 (T8 stretch not done); Phase 5 (documenthub adoption) open · Date: 2026-12-03 · Target version: **1.2.0** (new features, one changed behavior)

## 1. Background

The analysis of `gcp-documenthub-database/tests` (38 suites, 194 SQL files, ~25k lines)
showed that a handful of patterns account for most of the code:

| Pattern | Occurrences |
|---|---|
| `if … then RAISE EXCEPTION '  FAIL: …'` | 1,347 |
| `current_setting('test_xx.key')::type` / `set_config('test_xx.key', …, false)` | 735 / 217 (≈30 ad-hoc prefixes) |
| `set search_path = public, const, ext, stage, helpers, internal, unsecure, auth, triggers;` | 135 (2 files forget it) |
| Start-up banner `DO $$ … RAISE NOTICE '=====' …` | 88 |
| Expected-error idiom `BEGIN … EXCEPTION WHEN sqlstate 'X' THEN NULL; END` | 83 in 33 files (P0001 trap, see `test_popup_children/003_hosts.sql:52`) |
| `public.create_document(...)` with ~15 named args | 15 files, `pg_temp.create_test_document` defined twice |
| `"isolation": "transaction", "always_cleanup": true` | 38 / 38 suites |
| `900_cleanup.sql` in transaction suites (no-op after ROLLBACK) | 26 suites |

Runner limitations found at the same time:

1. Transaction-mode suites run with `ON_ERROR_STOP on` in one `BEGIN … ROLLBACK`: the first failing
   assertion aborts the rest of the suite, so a suite with 5 broken tests reports `FAILED: 1`.
2. `PASS` / `FAIL` are counted as raw substrings (`output.count("PASS")`), so `bypass`, `PASSWORD`,
   or a line with two tokens miscount.
3. `SKIP:` lines (16 in documenthub) are not counted or reported.
4. `_invoke_suite_test` duplicates the shared-setup / main / cleanup loops across the
   `none` / `database` branches, and this is mirrored in `debee.sh` and `debee.ps1`.

## 2. Goals / non-goals

**Goals**
- Fewer lines per test, one way to assert, one way to pass state between `DO` blocks.
- Full result counts even when tests fail.
- Project-wide defaults so suites don't repeat config, search_path, and fixtures.
- Keep behavioral parity across `debee.py`, `debee.sh`, `debee.ps1`.
- Existing tests keep working unchanged (opt-in helpers, backward-compatible manifests).

**Non-goals**
- No pgTAP dependency, no extension install (debee must work on locked-down servers).
- No forced rewrite of existing tests: migration of documenthub is incremental.

## 3. Design decisions

| # | Decision | Rationale |
|---|---|---|
| D1 | Helpers live in `pg_temp` (`pg_temp.assert_eq(...)`) | Zero footprint in the DB, gone at session end, no grants needed. Functions in `pg_temp` are never on the implicit search path, so calls must be schema-qualified; this is fine and makes them easy to spot. |
| D2 | Helper SQL is **embedded** in each orchestrator, not a separate file | debee is distributed by copying `debee.ps1/.sh/.py` into the target repo (see documenthub root). Same approach as the `--llm` text: byte-identical across the three scripts, checked by a sync test (T10). |
| D3 | Helpers require PostgreSQL 13+ (`anycompatible`) | `anyelement` fails on `int` vs `bigint` / `numeric`; `anycompatible` coerces. Loading is guarded: on < 13 the runner prints a warning and skips loading. |
| D4 | One fixed context namespace `debee_ctx.*` | Each suite / flat file runs in its own psql session, so a per-suite prefix brings nothing. Old `test_xx.*` prefixes keep working. |
| D5 | Continue-after-failure via psql `ON_ERROR_ROLLBACK on` | psql wraps every statement in an implicit savepoint, so a failing `DO` block is rolled back alone and the next one runs. Setup phase still stops on error (D6). |
| D6 | Setup phase (shared setup + `000_*`) keeps `ON_ERROR_STOP on`; test phase (`001`–`899`) continues | A broken fixture would produce a cascade of meaningless failures; a broken test should not hide its neighbours. |
| D7 | Result classification per **line**, with word boundaries, priority FAIL > ERROR > SKIP > PASS | Fixes substring miscounts; one line = one result. |
| D8 | New manifest settings are optional with current defaults | Existing `test.json` / `tests.json` files behave exactly as today, except D5 (see §6 Compatibility). |

## 4. Tasks

### Phase 1 — Runner correctness (highest value, smallest change)

#### T1. Continue after failure in transaction mode
Files: `debee.py` `_invoke_suite_transaction` (≈L633), `debee.sh` `invoke_suite_transaction` (≈L584),
`debee.ps1` `Invoke-SuiteTransaction` (≈L792).

Generated wrapper becomes:
```sql
\set ON_ERROR_STOP on
BEGIN;
\echo '>>>DEBEE_PHASE: setup<<<'
-- [T6] helper library, [T5] search_path
\echo '>>>DEBEE_FILE: shared/documents.sql<<<'
\i '…/tests/shared/documents.sql'
\echo '>>>DEBEE_FILE: 000_setup.sql<<<'
\i '…/000_setup.sql'
\echo '>>>DEBEE_PHASE: tests<<<'
\set ON_ERROR_STOP off
\set ON_ERROR_ROLLBACK on
\echo '>>>DEBEE_FILE: 001_create.sql<<<'
\i '…/001_create.sql'
…
ROLLBACK;
```
- New manifest key `"continue_on_failure"` (bool, default `true`). `false` keeps today's wrapper
  (useful for suites whose tests are a strict chain).
- With `ON_ERROR_STOP off` psql exits 0 even with errors, so `error` can no longer come only from the
  exit code. Count `ERROR:` lines (see T2). A non-zero exit code is still an error (connection
  loss, setup failure).
- A setup-phase failure: report `SETUP FAILED` for the suite, skip the tests (psql already stopped),
  run cleanup as today.

Acceptance: a fixture suite with 3 tests where #1 and #3 fail reports `PASSED: 1, FAILED: 2`.

#### T2. Line-based result classification (+ SKIP)
- New shared function per implementation: `classify_line(line) -> PASS | FAIL | ERROR | SKIP | None`.
  Regexes (case-sensitive):
  - FAIL: `(^|[^A-Za-z])FAIL([^A-Za-z]|$)`
  - ERROR: `ERROR:` and not FAIL (a psql error that is not an assertion, e.g. a typo or an unexpected exception)
  - SKIP: `(^|[^A-Za-z])SKIP:`
  - PASS: `(^|[^A-Za-z])PASS([^A-Za-z]|$)`
- `TestResult` gets `skip_count` and `error_count`; `passed = fail_count == 0 and error_count == 0 and not error`.
- Replace `output.count("PASS")` / `"FAIL"` in `_invoke_test_sql_file` and the per-section count in
  `_invoke_suite_transaction`; use the same classifier for colouring (SKIP in yellow).
- Summary adds `SKIPPED: n` and `ERRORS: n` (only when > 0).
- `bash`: implement with `grep -cE` per section or a single `awk` pass; `ps1`: `-match` with the same patterns.

Acceptance: `bypass`, `PASSWORD`, `SKIPPED_ROWS` are not counted; `'  SKIP: …'` is.

#### T3. Refactor suite execution (internal, no behavior change)
Extract per implementation:
- `_run_setup_files(manifest, verbose)` (shared setup run individually, `none` / `database`)
- `_run_main_files(files, stop_on_fail, verbose) -> TestResult`
- `_run_cleanup_files(files, manifest, failed, verbose)`
- `_print_suite_header_once()` state handled in one place

The three branches of `_invoke_suite_test` (`transaction` / `database` / `none`) then differ only in
how the main files are run. Do this before T4–T6 so new features land in one place.

### Phase 2 — Project defaults and shared fixtures

#### T4. `defaults` in `tests/tests.json`
```json
{
  "defaults": {
    "isolation": "transaction",
    "always_cleanup": true,
    "continue_on_failure": true,
    "search_path": "public, const, ext, stage, helpers, internal, unsecure, auth, triggers",
    "setup": ["shared/documents.sql"],
    "helpers": true
  },
  "order": ["…"]
}
```
- Resolution order: built-in default → `tests.json.defaults` → suite `test.json`.
- `setup`: defaults list runs **before** the suite list; suite may set `"inherit_setup": false`.
- Flat `test_*.sql` files use the defaults too (isolation is always per-file for them).
- `run_tests` reads `tests.json` once and passes the defaults into `_read_test_manifest(suite_dir, defaults)`.
- Unknown keys: warning, ignored (as today).

#### T5. `search_path` injection
- If `search_path` is set (defaults or suite), the wrapper emits `set search_path = <value>;` right
  after `BEGIN;` (transaction mode) or as the first line of a per-file wrapper (other modes, see T7).
- Value is written as-is; validate it against `^[A-Za-z0-9_$", ]+$` to avoid injecting other SQL.
- Files that still set their own search_path continue to work (theirs wins).

#### T6. Shared fixture convention: `tests/shared/`
- Already the documented place for shared setup (`postgresql/tests/shared/.gitkeep`); document it as
  the home for project fixtures such as `pg_temp.create_test_document`.
- The runner already ignores anything not starting with `test_`; no code change apart from T4.

### Phase 3 — SQL helper library

#### T7. Helper library (`pg_temp`), embedded and loaded by the runner
Loaded when `helpers` is `true` (default `true` in 1.2.0; can be turned off per project or suite).

- **transaction mode**: emitted once at the top of the wrapper, inside the setup phase.
- **none / database mode and flat files**: each file is run through a small temp wrapper
  (`\i helpers` + `set search_path` + `\i file`), written to the system temp dir — not next to the test
  as today, so a crash does not leave temp files in the repo.
- Version guard first: `select current_setting('server_version_num')::int >= 130000` via `\gset`
  + `\if`; on older servers print `DEBEE: helpers need PostgreSQL 13+, skipped` and continue.

API (all `pg_temp.`, all `returns void` unless noted; messages are printed in the format the runner
counts):

```sql
-- assertions: raise '  FAIL: <msg> (expected <e>, got <a>)' on failure; do NOT print PASS
assert_eq(_actual anycompatible, _expected anycompatible, _msg text)      -- IS DISTINCT FROM, null-safe
assert_ne(_actual anycompatible, _unexpected anycompatible, _msg text)
assert_true(_cond boolean, _msg text)                                      -- null counts as failure
assert_false(_cond boolean, _msg text)
assert_null(_value anycompatible, _msg text) / assert_not_null(...)
assert_count(_sql text, _expected bigint, _msg text)                       -- execute 'select count(*) from (' || _sql || ') q'
assert_raises(_sql text, _sqlstate text, _msg text)                        -- see below
assert_not_raises(_sql text, _msg text)

-- reporting
pass(_msg text)        -- RAISE NOTICE '  PASS: %'
skip(_msg text)        -- RAISE NOTICE '  SKIP: %'

-- context between DO blocks (namespace debee_ctx, session-level, rolled back with the tx)
ctx_set(_key text, _value anyelement)
ctx_get(_key text) returns text                -- raises '  FAIL: context key <k> not set' if missing
ctx_int(_key text) returns int / ctx_bigint / ctx_date / ctx_bool / ctx_jsonb
```

`assert_raises` implementation (fixes the P0001 trap):
```sql
create function pg_temp.assert_raises(_sql text, _sqlstate text, _msg text) returns void
language plpgsql as $$
declare __state text; __message text;
begin
    begin
        execute _sql;
    exception when others then
        get stacked diagnostics __state = returned_sqlstate, __message = message_text;
    end;
    if __state is null then
        raise exception '  FAIL: % (expected sqlstate %, nothing raised)', _msg, _sqlstate;
    elsif _sqlstate is not null and __state <> _sqlstate then
        raise exception '  FAIL: % (expected sqlstate %, got %: %)', _msg, _sqlstate, __state, __message;
    end if;
end $$;
```
The FAIL is raised **outside** the inner block, so it can never be swallowed by the expected-error
handler. `_sqlstate => null` means "any error".

Notes:
- `assert_raises` / `assert_count` take SQL text; values go in with `format('%L', …)`. Document that
  the inline `BEGIN … EXCEPTION` idiom is still fine where readability is better.
- Helpers live in the embedded string `DEBEE_TEST_HELPERS_SQL`, identical in all three scripts.
- Usage inside a `DO` block: `perform pg_temp.assert_eq(__r.__title, 'Nový název', 'title updated');`;
  outside: `select pg_temp.assert_eq(...)`.

#### T8. Optional: name the test in the output
`pass()` is easy to forget. Optional helper `pg_temp.test(_name text)` stores the current test name
in `debee_ctx._test`, and assertion messages are prefixed with it. Implement only if T7 usage shows
the need. **(stretch)**

### Phase 4 — Self-tests, docs, release

#### T9. `DBTESTSDIR` (test folder override)
Today `tests/` is hard-coded (`Path("tests")` in three places in `debee.py`, same in sh / ps1). Add the
env var `DBTESTSDIR` (default `tests`). Optional: no longer needed for T10 (scenarios are separate projects), but useful for projects that keep tests elsewhere.

#### T10. Scenarios in the `debee-database` test project
The sibling project `../debee-database` (like `db-gen-database` for db-gen) runs scenario folders
against all three implementations via `check.py` (see its README). Each scenario is a small debee
project, so T9 is not needed for this. Add scenarios with `"since": "1.2.0"`:
- `runtests-reporting` — already has the 1.2.0 expectations for T1 / T2 (continue after failure,
  word-boundary counting, `SKIPPED`).
- `runtests-helpers` — each helper, positive and negative (negative cases checked by expected counts).
- `runtests-setup-failure` — broken `000_setup.sql` → expect `SETUP FAILED`, 0 tests run.
- `runtests-defaults` — search_path + shared setup from `tests.json.defaults`, suite override,
  `inherit_setup: false`.
- `runtests-isolation-none` — helpers and search_path in per-file wrappers (T7).
- A check that `DEBEE_TEST_HELPERS_SQL` is byte-identical across the three scripts (same idea as the
  `--llm` check): a small non-DB check in `check.py` or a scenario step with `expect_output`.

Release gate for 1.2.0: `make check` green (no `FAIL`) for py, sh and ps1.

#### T11. Documentation
- `postgresql/docs/testing.md`: new sections *Continue on failure*, *Result detection* (rewrite of
  *PASS/FAIL Detection*), *Project defaults*, *Helper library* (API table + examples, PG13+ note),
  *Shared fixtures*.
- `ai/testing.txt`, `postgresql/README.md`, `--llm` text (operations + `DBTESTSDIR`), `--help` output.
- `CHANGELOG.md` `[1.2.0]`: Added / Changed (counting, continue-on-failure) / Internal (refactor).
- Version bump to 1.2.0 in all three scripts.

### Phase 5 — Adopt in gcp-documenthub-database (separate repo, separate PR)

#### T12. Upgrade and baseline
1. Before copying the new scripts, run the suite with debee 1.1.2 and save the summary
   (`PASSED` per suite). This is the baseline.
2. Copy debee 1.2.0 `debee.ps1/.sh/.py` into the repo root, run again: the counts must be the same
   (an extra FAIL now is a real failure that 1.1.2 used to hide — look into it, don't ignore it).

#### T13. Mechanical cleanup (one commit each, re-run the baseline after each)
1. `tests/tests.json`: add the `defaults` block (isolation, always_cleanup, search_path).
2. Remove `isolation` / `always_cleanup` from all 38 `test.json` files.
3. Remove the 135 `set search_path = …` lines (sed on the exact line).
4. Remove the 88 banner `DO` blocks (small script that removes `DO $$ BEGIN RAISE NOTICE…'=====…'…END $$;`
   blocks containing only `RAISE NOTICE` lines — review the diff by hand).
5. Delete the 26 `900_cleanup.sql` files of transaction suites. Check first: nothing in the test
   folder commits or uses dblink (verified: the only `COMMIT` hit is `ON COMMIT DROP`).
6. Delete `tests/run-tests.sh` (superseded by `runTests`; it only runs flat files).

#### T14. Shared document fixtures
- Merge the two `pg_temp.create_test_document` definitions (`test_delete_category/000_setup.sql`,
  `test_document_version_lifecycle/000_setup.sql`) into `tests/shared/documents.sql`; parameters that
  differ (`created_by`, title prefix, keywords) become arguments with defaults.
- Move `edit_test_document`, `plan_test_version`, `describe_versions` there as well.
- Switch the 15 files that call `public.create_document(...)` directly over one at a time.

#### T15. Helpers on touch (no big-bang rewrite)
- New tests use `pg_temp.assert_*` / `ctx_*`.
- When an existing file is edited, convert it. Mechanical rewrites that are safe to script:
  `current_setting('test_xx.k')::int` → `pg_temp.ctx_int('k')`,
  `set_config('test_xx.k', v, false)` → `pg_temp.ctx_set('k', v)` — per suite, only when that suite uses
  one prefix with no key collisions.
- Convert the `WHEN others` workaround in `test_popup_children/003_hosts.sql` to `assert_raises`
  (the P0001 case).

## 5. Order and size

| Phase | Tasks | Size | Can ship alone |
|---|---|---|---|
| 1 | T1, T2, T3 | M (×3 implementations) | yes (as 1.2.0-pre / 1.1.3) |
| 2 | T4, T5, T6 | S | yes |
| 3 | T7 (T8 stretch) | M | needs T4 for the `helpers` flag |
| 4 | T9, T10, T11 | M | release gate for 1.2.0 |
| 5 | T12–T15 | M, incremental | after 1.2.0 |

Implementation order inside debee: T3 → T2 → T1 → T4 → T5 → T7 → T10 → T11 (T9 any time). Write the Python
version first, then port to bash and PowerShell, and use T10 to check all three give the same results.

## 6. Compatibility and risks

| Risk | Mitigation |
|---|---|
| Continue-on-failure (default on) changes counts for suites that already fail | Intended — they were hidden failures. `"continue_on_failure": false` restores the old behavior. Called out in the CHANGELOG under *Changed*. |
| A test depends on state set by a failed previous block → follow-up failures | Expected; the first failure is listed first. Setup phase still stops on error (D6). |
| Stricter PASS/FAIL detection counts differently | Only lines with a token inside another word (`bypass`) change. The T12 baseline shows any difference. |
| `pg_temp` names collide with a suite's own `pg_temp` helpers | All helper names start with `assert_`, `ctx_`, `pass`, `skip`; documenthub has no such names (checked). `create function` (not `or replace`) makes a collision fail loudly in setup. |
| PostgreSQL < 13 | Version guard, helpers skipped with a warning. |
| bash / PowerShell drift | T10 parity run + byte-identical helper-SQL check. |
| `ON_ERROR_ROLLBACK` cost (one savepoint per statement) | Negligible at ~600 `DO` blocks; only in the test phase. |
