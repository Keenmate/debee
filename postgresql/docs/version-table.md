# Version Table

The `prepareVersionTable` operation generates documentation of all database objects found across your migration and ad-hoc scripts. The same index lets you list, show and compare the versions of one object — a function as it was in migration 040 against today, a table's CREATE plus its ALTERs — in your own diff tool.

## Overview

Debee splits your SQL files into statements, records every CREATE / ALTER / DROP of a schema, table, view, materialized view, index, function, procedure or trigger with its file and line range, and produces a report with every object's complete change history.

```bash
# Generate version table
./debee.sh -o prepareVersionTable
python debee.py -o prepareVersionTable
.\debee.ps1 -Operations prepareVersionTable
```

## Output Formats

Configure which formats to generate via the `DBVERSIONTABLEFORMATS` environment variable (semicolon-separated). When unset, debee generates `json;md`:

```bash
DBVERSIONTABLEFORMATS=html;json;md;csv
```

| Format | Output File | Description |
|--------|-------------|-------------|
| `json` | `db-objects.json` | Machine-readable, full object details and history (with line ranges and routine signatures) |
| `md` | `db-objects.md` | Markdown table for documentation |
| `csv` | `db-objects.csv` | Spreadsheet-compatible format |
| `html` | `db-objects.html` | Interactive dashboard with filtering |

## Configuration

| Variable | Purpose | Example |
|----------|---------|---------|
| `DBVERSIONTABLEFORMATS` | Output formats to generate (default `json;md`) | `html;json;md` |
| `DBVERSIONTABLEOUTPUTFOLDER` | Directory for output files (default `.`) | `docs/` |
| `DBVERSIONTABLEFILENAME` | Base output filename without extension (default `db-objects`) | `db-objects` |
| `DBADHOCDIRECTORY` | Ad-hoc scripts to include in tracking | `ad-hoc-scripts/` |
| `DBDIFFTOOL` | Diff tool for `--diff` (see [Comparing versions](#comparing-versions)) | `code --diff {left} {right}` |

## What Gets Tracked

### Files, in run order
1. Migrations `NNN_*.sql` (by number)
2. Post-update scripts `9N_*.sql` (e.g. `99_fix_permissions.sql`) — they run after every migration
3. `999-examples.sql`
4. Every `.sql` file under `DBADHOCDIRECTORY`, recursively, by path

### Object types
Schemas, tables, views, materialized views, indexes, functions, procedures, triggers.

### Operations
CREATE, CREATE OR REPLACE, ALTER (tables, views, materialized views, indexes), DROP (including `IF EXISTS` and lists: `drop table a, b`).

### How statements are read
- Comments (`--`, nested `/* */`), string literals, quoted identifiers and psql backslash commands are understood, so commented-out SQL and text inside strings never count.
- **Function and procedure bodies are not read**: a `create temp table` or `drop table` inside a function runs when the function is called, not during the migration.
- **`DO` blocks are read**, because they run during the migration: DDL that starts a PL/pgSQL statement (`if ... then create table ...`) is recorded. DDL built as a string for `execute` can't be known without running it.
- Temporary tables and views are skipped (they don't outlive the session).
- Unqualified names go to the first schema of the file's `set search_path` (default `public`); every file starts fresh, because debee runs each file in its own psql session. Unquoted names are lower-cased, quoted names (`"Quoted Name"`) keep their case.
- An index lives in its table's schema; a trigger is identified by its table and name.
- Files saved with a UTF-8 BOM are read correctly; other files fall back to Latin-1.

### Per-object information
- Schema, object name, type (and the table, for triggers)
- The definition in effect: file, start and end line, operation, source (migration / ad-hoc)
- Every version: file, start and end line, operation, source, and for routines the argument types

**Functions and procedures are tracked per overload.** Their argument types are normalized (names, defaults, typmods and function `OUT` arguments ignored; `int` / `int4` / `integer` and similar aliases unified), so dropping one overload doesn't hide the others: the definition in effect is the newest overload that still exists.

### Not tracked
Types, domains, sequences, extensions, grants, `alter function`, and renames (`alter table ... rename to` is recorded as an ALTER of the old name).

## Comparing Versions

The index points into your files instead of copying the SQL: a version is shown or compared by cutting its line range out of the file at that moment. Use `extract-db-objects.py` directly from the project folder:

```bash
python extract-db-objects.py --list auth.get_user          # every version, with file:lines and signature
python extract-db-objects.py --show auth.get_user          # SQL of the definition in effect
python extract-db-objects.py --show auth.user_info --version @040   # the table as of migration 040
python extract-db-objects.py --diff auth.get_user          # the definition in effect vs the version before it
python extract-db-objects.py --diff auth.user_info --from 1 --to -1
```

```
auth.get_user (function), 5 versions:
    1  CREATE_OR_REPLACE 002_functions.sql:10-11  (integer)
    2  CREATE_OR_REPLACE 002_functions.sql:13-21  (integer)
    3  CREATE_OR_REPLACE 002_functions.sql:23-24  (integer, character varying)
    4  DROP              003_alter.sql:3-3  (integer)
 *  5  CREATE_OR_REPLACE adhoc/hotfix/fix_user.sql:1-2  (ad-hoc)  (integer, text)
  * = definition in effect
```

**Objects** are named `schema.name`, or just `name` when it is unique; triggers `schema.table.trigger`. When a name is ambiguous (an index and a function called the same), add `--type index`.

**Versions** (`--version`, `--from`, `--to`):

| Form | Means |
|------|-------|
| `3` | version 3 |
| `-1` | the latest version (`-2` the one before it, ...) |
| `@040` | the last version as of migration `040` |

Without `--from` / `--to`, `--diff` compares the definition in effect with the version before it — for a function, the version before it **of the same overload**.

**Tables:** a version that is an ALTER is shown together with the statements it builds on, back to the last CREATE, so `--show auth.user_info --version @040` reads as the table's definition at that point and a diff shows the ALTERs added in between.

### Diff tool

`--diff` writes the two versions to temp files named after the object, version and lines (`auth.get_user v3 - 002_functions.sql_23-24.sql`) and starts `DBDIFFTOOL` without waiting for it. Without `DBDIFFTOOL` it prints a unified diff. The variable is read from the environment, `.debee.env` or `debee.env` (put it in `.debee.env`: it's per machine), and can use `{left}`, `{right}`, `{left_title}` and `{right_title}`; without `{left}` the two files are appended.

| Tool | `DBDIFFTOOL` |
|------|--------------|
| WinMerge | `"C:\Program Files\WinMerge\WinMergeU.exe" /e /u /dl {left_title} /dr {right_title} {left} {right}` |
| VS Code | `code --diff {left} {right}` |
| Meld | `meld {left} {right}` |
| Beyond Compare | `bcompare {left} {right} /lefttitle={left_title} /righttitle={right_title}` |
| KDiff3 | `kdiff3 {left} {right} --L1 {left_title} --L2 {right_title}` |

`--tool "..."` overrides the variable for one run. Temp files live in `<temp>/debee-diff/` and are removed after a day.

### Cache

Parsed files are cached in `.debee/objects-cache.json` by content hash: a run parses only new or changed files, and `prepareVersionTable` fills the cache the compare commands use. The folder contains a `.gitignore` that ignores it, so there is nothing to add to yours. `--no-cache` parses everything; a new debee version with parser changes invalidates the cache by itself.

## extract-db-objects.py

The orchestrators call this script during `prepareVersionTable` (`--format <f> --output <file>`); it can also be run directly. Python 3.7+, standard library only.

```bash
python extract-db-objects.py --format markdown                       # report to stdout
python extract-db-objects.py --format json --output db-objects.json
DBADHOCDIRECTORY=hotfix-scripts/ python extract-db-objects.py --format html --output db-objects.html
```

| Option | Purpose |
|--------|---------|
| `--format json\|csv\|markdown\|html` | Report format (default `json`) |
| `--output FILE` | Report file (default stdout; messages always go to stderr) |
| `--list OBJECT` / `--show OBJECT` / `--diff OBJECT` | Version commands (see above) |
| `--version`, `--from`, `--to` | Versions for `--show` / `--diff` |
| `--type TYPE` | Object type when a name is ambiguous |
| `--tool CMD` | Diff tool for this run |
| `--no-cache` | Parse every file |

Exit code 1 with an `Error: ...` message on stderr when an object or version doesn't exist or a file can't be read.

## HTML Interactive Dashboard

The HTML output provides a full interactive dashboard for exploring database objects:

- **Real-time filtering** — 8 independent filter controls (schema, name, type, operation, file, migrations, ad-hoc, update count)
- **Click-to-filter** — click any schema, object name, or file to instantly filter
- **Responsive design** — desktop table view, mobile card layout
- **Local storage** — layout preferences persist across sessions
- **Conditional ad-hoc columns** — automatically hidden when no ad-hoc data exists

The dashboard is a single self-contained HTML file with embedded CSS and JavaScript — no external dependencies.

### Template

The HTML output is generated from `debee/version_table_template.html` (relative to the project folder); without it, a plain HTML table is written.

## Ad-Hoc Script Tracking

When `DBADHOCDIRECTORY` is configured, objects modified by ad-hoc scripts are tracked alongside migration changes:

- A dedicated "Source" column distinguishes "Migration" vs "Ad-hoc" entries
- Ad-hoc files are reported by their path relative to the project folder (`ad-hoc-scripts/2026/fix.sql`)
- All formats support source classification
- No naming convention required for ad-hoc files — any `.sql` file is processed

```
# Example output row
| auth | fix\_permissions | function | ad-hoc-scripts/hotfix.sql | 15 | 1 | - | ad-hoc-scripts/hotfix.sql:15 |
```
