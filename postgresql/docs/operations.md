# Operations

Debee provides composable operations that can be run individually or combined. Each operation delegates to external tools and your SQL scripts — debee itself contains no database logic.

## Operations Overview

| Operation | What It Does |
|-----------|-------------|
| `recreateDatabase` | Runs `psql -f $DBRECREATESCRIPT` — executes your recreation SQL |
| `restoreDatabase` | Runs `pg_restore $DBBACKUPFILE` — restores your backup |
| `preUpdateScripts` | Runs `psql -f $DBPREUPDATESCRIPTS` — executes your pre-migration scripts |
| `updateDatabase` | Runs `psql -f 001_*.sql`, `002_*.sql`, etc. — applies your migrations in order |
| `postUpdateScripts` | Runs `psql -f $DBPOSTUPDATESCRIPTS` — executes your post-migration scripts |
| `prepareVersionTable` | Generates database object documentation (see [Version Table](version-table.md)) |
| `execSql` | Executes a SQL file, inline SQL, or opens interactive psql |
| `runTests` | Runs test files and suites (see [Testing](testing.md)) |
| `fullService` | Runs all operations in sequence: recreate → restore → pre-update → update → post-update |
| `updateDebee` | Updates debee itself in the project folder from its releases (see [Updating](updating.md)) |
| `checkProject` | Read-only checks of env files, migrations, object history and tests; `--online` also the database ([below](#checkproject)) |
| `investigate` | Runs investigation files: every step read-only with timeouts, results, plans and the server's state in one folder + zip ([Investigations](investigations.md)) |

## Running Operations

```powershell
# Single operation
.\debee.ps1 -Operations updateDatabase

# Multiple operations
.\debee.ps1 -Operations @("restoreDatabase", "updateDatabase")

# Full pipeline
.\debee.ps1 -Operations fullService
```

```bash
# Bash / Python equivalent
./debee.sh -o updateDatabase
./debee.sh -o restoreDatabase,updateDatabase
python debee.py -o fullService
```

### Default Operations per Environment

Without `-o` / `-Operations`, debee runs `DBOPERATIONS` from the env file, or `fullService` when it is
not set (`debee.ps1` shows its help instead). An environment that should never run migrations — a
copy of production restored for testing, say — names its steps instead of disabling migrations with
an impossible `DBUPDATESTARTNUMBER`:

```bash
# debee.uat.env
DBOPERATIONS=recreateDatabase,restoreDatabase,postUpdateScripts
```

```bash
./debee.sh -e uat                        # recreate, restore, post-update
./debee.sh -e uat -o updateDatabase      # -o still wins
```

## The fullService Flow

When you run `fullService`, debee executes this sequence:

1. **Loads environment** → reads configuration files
2. **Recreates database** → executes `psql -f $DBRECREATESCRIPT` (your DROP/CREATE commands)
3. **Restores backup** → executes `pg_restore $DBBACKUPFILE` (your data and schema)
4. **Runs pre-updates** → executes `psql -f $DBPREUPDATESCRIPTS` (your preparation logic)
5. **Applies migrations** → finds and executes `XXX_*.sql` files in order (your ALTER/CREATE statements)
6. **Runs post-updates** → executes `psql -f $DBPOSTUPDATESCRIPTS` (your cleanup logic)

## Migration File Naming Convention

Migration files must follow the pattern: `XXX_description.sql`

- `XXX` = exactly 3 digits (e.g., `001`, `060`, `999`)
- `_` = underscore separator
- `description` = any descriptive name
- `.sql` = required extension

**Valid examples:**
- `001_create_users_table.sql`
- `060_add_indexes.sql`
- `999_examples.sql`

**Invalid examples:**
- `ABC_test.sql` — prefix is not digits
- `01_test.sql` — prefix is not exactly 3 digits
- `ALL_TASKS_COMPLETE.md` — wrong extension

Only `.sql` files are considered (the extension check is case-insensitive): notes such as `063_README.md` next to the migrations are ignored without a message, and so is a `.sql` file that doesn't match the pattern (all three implementations).

Every migration, pre/post-update script, recreate script and `execSql` file runs with psql `ON_ERROR_STOP=1`: the first failing statement stops the file, debee stops at that file and exits with code 1. Later migrations are not run.

## Migration Range Selection

Control which migrations run using start and end numbers:

```powershell
# Run only migrations 010 through 020
.\debee.ps1 -Operations updateDatabase -UpdateStartNumber 10 -UpdateEndNumber 20
```

```bash
# Bash equivalent
./debee.sh -o updateDatabase -s 10 -n 20

# Python equivalent
python debee.py -o updateDatabase -s 10 -n 20
```

When no range is specified, all migration files in the directory are processed.

Range can also be set via environment variables `DBUPDATESTARTNUMBER` and `DBUPDATEENDNUMBER` in your `.env` file. CLI arguments override environment variables.

## Ad-Hoc Scripts

The `DBADHOCDIRECTORY` environment variable points to a directory of emergency/hotfix scripts. These scripts:

- Are scanned recursively for SQL files
- Have no naming convention requirement — any `.sql` file is processed
- Are tracked separately in [version table](version-table.md) output with an "Ad-hoc" source label
- Enable emergency fixes while maintaining change history

```bash
# Set in debee.env
DBADHOCDIRECTORY=ad-hoc-scripts/
```

**Use cases:** emergency fixes, hotfix deployment, production repairs, data corrections.

## execSql Operation

Execute arbitrary SQL without going through the migration pipeline:

```powershell
# Execute a SQL file
.\debee.ps1 -Operations execSql -SqlFile path/to/script.sql

# Execute inline SQL
.\debee.ps1 -Operations execSql -Sql "SELECT version();"

# Open interactive psql session
.\debee.ps1 -Operations execSql
```

```bash
# Bash equivalents
./debee.sh -o execSql --sql-file path/to/script.sql
./debee.sh -o execSql --sql "SELECT version();"
./debee.sh -o execSql
```

Priority: file → inline command → interactive session.

## Pre/Post Update Scripts

Configure scripts that run before or after migrations. Multiple scripts can be specified with semicolon separators:

```bash
# debee.env
DBPREUPDATESCRIPTS=hooks/pre1.sql;hooks/pre2.sql
DBPOSTUPDATESCRIPTS=hooks/post.sql
```

## Backup Formats

The `restoreDatabase` operation supports multiple backup formats via `DBBACKUPTYPE`:

| Format | Description | Tool used |
|--------|-------------|-----------|
| `custom` | pg_dump custom archive format (`.dump`) — the default | `pg_restore -Fc` |
| `dir` | pg_dump directory format | `pg_restore -Fd` |
| `file` | Plain SQL file | `psql -f` |

Two environment variables tune the restore:

- `DBRESTOREJOBCOUNT` — number of parallel `pg_restore` jobs (`-j`), defaults to 1. Ignored for the `file` format.
- `DBCREATEONRESTORE` — when `true`, `pg_restore` creates the database first (`-C`, connected via `DBCONNECTDB`) instead of restoring into the existing `DBDESTDB`.

## Production Confirmation

Set `DBPRODENVIRONMENT=true` in an environment file (e.g. `debee.prod.env`) to mark it as production. When set, debee prints a summary — host, port, user, target database, operations, and the SQL or migration range where applicable — and requires you to type `yes` (full word, case-insensitive) before **any** operation runs.

```bash
# Triggers the confirmation prompt
./debee.sh -e prod -o fullService

# Bypass the prompt for CI/automation
./debee.sh -e prod -o fullService --yes
.\debee.ps1 -Environment prod -Operations fullService -Yes
```

The confirmation banner prints regardless of `--silent`/`-q` — it is a safety gate, not orchestration chatter.
`updateDebee` doesn't ask it: it changes debee's own files, not the database, and asks before it changes them.

## Silent Mode

Pass `-q`/`--silent` (or `-Silent`/`-q` in PowerShell) to suppress orchestration scaffolding — env-file load messages, operation banners, and progress lines. Warnings, errors, and `psql`/`pg_restore` output remain visible, so piping `execSql --sql "..."` results no longer needs `2>/dev/null` tricks. Silent mode also skips the daily "debee X is available" line
(see [Updating](updating.md)).

```bash
./debee.sh -o execSql --sql "SELECT version();" --silent
```

## checkProject

Read-only checks of the project, for a developer before a commit or as a CI step. Nothing is written,
and without `--online` nothing connects anywhere.

```bash
./debee.sh -o checkProject                        # every environment + the project
./debee.sh -o checkProject -e gcp-test            # only gcp-test + the project
./debee.sh -o checkProject -e gcp-test --online   # ... and connect to gcp-test (read-only)
.\debee.ps1 -Operations checkProject -Online
```

| Command | Env files checked | `--online` connects to |
|---|---|---|
| `checkProject` | every environment in the folder | — |
| `checkProject --online` | every environment | the default environment |
| `checkProject -e x` | only `x` (its `DEBEEBASEENV` chain and local file) | — |
| `checkProject -e x --online` | only `x` | `x` |

What it checks:

- **Env files** (each environment with its chain and local file): a `*PASSWORD*` in a file git tracks; a
  committed local `.debee*.env`; an env file neither committed nor ignored; a `DB*` / `DEBEE*` setting
  debee doesn't know (not in `DBPSQLVARS`, not read by a script), probably a typo; scripts and folders
  the settings name that don't exist; a broken `DEBEEBASEENV`; an unknown operation in `DBOPERATIONS`;
  a production environment with a recreate script; `DBUPDATESTARTNUMBER` above the newest migration; an
  empty `DBDESTDB`; a `DBBACKUPFILE` not on this machine (note).
- **Migrations**: `.sql` files that look like migrations but don't match `NNN_*.sql` (`63_x.sql`,
  `063-x.sql`) and that no env file names, so they never run; gaps in the numbering (note).
- **Object history**: the warnings of `extract-db-objects.py`; a committed `db-objects.*` older than the
  newest migration.
- **Tests**: groups or `order` entries that match nothing, suites in no group (note), missing setup
  files, suite files that aren't `NNN_*.sql`, and under transaction isolation `set search_path` /
  `begin;` / `commit;` in a test file and `9xx` cleanup files.
- **`--online`** (the selected environment, read-only): the connection, PostgreSQL 13+ for the test
  helpers, and with a `__version` table the versions that were started but never finished and the
  versions in the files that aren't applied there (note). A production environment is not asked about
  (it only reads); debee prints that it connects to one.

Every finding is `ERROR`, `WARNING` or `NOTE`, grouped by the file it is about; the exit code is 1 when
there is an error. The checks run with Python in all three scripts (`debee.ps1` too).
