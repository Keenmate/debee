# Debee - Database Migration Orchestrator

## Project Overview
Debee is a cross-platform database migration orchestrator for PostgreSQL. It provides PowerShell, Bash, and Python implementations for running database operations including recreation, restoration, and migration scripts.

## Directory Structure
```
debee/
├── postgresql/           # PostgreSQL-specific tools
│   ├── debee.ps1        # PowerShell orchestrator (Windows primary)
│   ├── debee.sh         # Bash orchestrator (Linux/macOS)
│   ├── debee.py         # Python orchestrator (cross-platform)
│   ├── extract-db-objects.py  # Database object extractor
│   ├── docs/            # User docs (configuration, operations, testing, version-table, cross-platform, updating)
│   ├── tests/           # Example runTests tests
│   ├── CHANGELOG.md     # Version history
│   └── README.md        # Documentation
├── debee/version_table_template.html  # HTML dashboard template (same path in a project)
├── ai/                   # Context files for AI assistants (ship in the zip as debee/ai/)
├── release-notes/        # Upgrade guide per release
└── .github/              # release workflow, check-release.sh, package-release.py (builds the zip)
```

## Key Concepts

### Migration File Naming Convention
Files must follow the pattern: `XXX_description.sql`
- `XXX` = exactly 3 digits (e.g., `001`, `060`, `999`)
- `_` = underscore separator
- `description` = any descriptive name
- `.sql` = required extension

Examples:
- `001_create_users_table.sql` ✓
- `060_add_indexes.sql` ✓
- `ALL_TASKS_COMPLETE.md` ✗ (not 3 digits, wrong extension)

### Operations
- `recreateDatabase` - Drop and recreate database
- `restoreDatabase` - Restore from backup
- `updateDatabase` - Apply migration scripts
- `preUpdateScripts` - Run pre-migration scripts
- `postUpdateScripts` - Run post-migration scripts
- `prepareVersionTable` - Generate database object documentation
- `execSql` - Execute a SQL file, inline SQL, or open interactive psql
- `runTests` - Run SQL test files and suites
- `fullService` - Run all operations in sequence
- `updateDebee` - Update debee itself in the project folder from its releases (runs on its own)
- `checkProject` - Read-only checks of the project (env files, migrations, history, tests; `--online`)
- `investigate` - Run investigation files (diagnostic steps, read-only unless `--allow-writes`); results in `investigations/runs/`

### Environment Configuration
Uses `.env` files for configuration:
- `debee.env` - Main configuration
- `.debee.env` - Local overrides (gitignored)
- `debee.<environment>.env` - Environment-specific

Key variables:
- `PGHOST`, `PGPORT`, `PGUSER`, `PGPASSWORD` - PostgreSQL connection
- `DBDESTDB` - Target database name
- `DBUPDATESTARTNUMBER`, `DBUPDATEENDNUMBER` - Migration range
- `DEBEESCRIPTS`, `DEBEEFEATURES`, `DEBEEUPDATECHECK`, `DEBEEUPDATEURL` - updateDebee and the daily update check

## Common Tasks

### Running Migrations
```powershell
# Run specific migration range
.\debee.ps1 -Operations updateDatabase -UpdateStartNumber 60 -UpdateEndNumber 62

# Full service (recreate, restore, migrate)
.\debee.ps1 -Operations fullService
```

### File Filtering Logic
The `Get-FilesByNumericPrefix` function in `debee.ps1` (same rules in `debee.py` `get_files_by_numeric_prefix` and `debee.sh`, since 1.2.0):
1. Uses `Get-ChildItem -Filter "???_*"` for initial file discovery
2. Validates files match `^\d{3}_.*\.sql$` pattern
3. Extracts numeric prefix and checks against range
4. Ignores everything else without a message (since 1.7.0: only `.sql` files are considered, so notes like `063_README.md` next to the migrations stay quiet)

## Testing Changes
The sibling project `../debee-database` is the test bed: scenario folders run against all three
orchestrators and are checked for identical behavior (see its README).
```bash
cd ../debee-database
python check.py                 # all scenarios x py/sh/ps1 (needs .debee.env with a connection)
python check.py -i ps1 -v migration-naming
python check.py parity          # helper SQL + --llm text identical in all three scripts (no DB)
```
Add or extend a scenario for every behavior change; use `"since"` for features of a new version and
`known_issue` (per implementation) for bugs that are recorded but not fixed yet.

Keep in sync across `debee.ps1`, `debee.sh`, `debee.py`: the `--llm` text and the embedded
`DEBEE_TEST_HELPERS_SQL` must stay byte-identical, and so must `DEBEE_CHECK_PY` (checkProject) and
`DEBEE_INVESTIGATE_PY` (investigate; all three run both with Python). `DEBEE_UPDATER_PY` (updateDebee and the update
check) is byte-identical in `debee.py` and `debee.sh`; `debee.ps1` has a native port (the `*-Debee*`
functions) that must make the same decisions and print the same messages.

## Releasing
`/publish [patch|minor|major|X.Y.Z]` (`.claude/commands/publish.md`) runs the whole flow below,
including the push; with no argument it ships the version already in the scripts.
1. Bump the version in all three scripts (`__version__`, `DEBEE_VERSION`, `$DebeeVersion`) and add
   the `## [X.Y.Z] - YYYY-MM-DD` section to `postgresql/CHANGELOG.md`.
2. Write `release-notes/X.Y.Z.md` from `.github/release-notes-template.md` (the upgrade guide:
   baseline = last tagged version, checklist per audience, before → now). Required for minor,
   major and pre-releases; a patch with only Fixed / Internal entries may skip it.
3. `bash .github/scripts/check-release.sh X.Y.Z` and `python ../debee-database/check.py` must pass.
4. Commit, tag `vX.Y.Z`, push the tag. `.github/workflows/release.yml` reruns the check, builds
   `debee-X.Y.Z.zip` + `.sha256` and publishes the GitHub release with the notes as its text
   (a `-` in the tag marks a pre-release).
