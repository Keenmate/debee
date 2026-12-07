# Debee — Database Migration and Management Tools

A collection of database migration orchestration tools. Debee coordinates PostgreSQL operations — migrations, backups, testing, and documentation — without embedding any SQL itself. Your database logic stays in SQL files where it belongs.

## Database Support

### PostgreSQL

Complete toolset with three cross-platform orchestrator implementations (PowerShell, Bash, Python).

See the [PostgreSQL README](postgresql/README.md) for features, quick start, and architecture overview.

#### Documentation

| Topic | Description |
|-------|-------------|
| [Configuration](postgresql/docs/configuration.md) | Environment files, variables reference, local overrides |
| [Operations](postgresql/docs/operations.md) | All operations explained, migration naming, ad-hoc scripts |
| [Testing](postgresql/docs/testing.md) | Test runner, suites, isolation modes, shared setup |
| [Version Table](postgresql/docs/version-table.md) | Database object tracking, output formats, HTML dashboard |
| [Cross-Platform](postgresql/docs/cross-platform.md) | CLI reference for ps1/sh/py, platform guidance |
| [Updating](postgresql/docs/updating.md) | `updateDebee`, release layout, `DEBEESCRIPTS` / `DEBEEFEATURES`, update check |
| [Investigations](postgresql/docs/investigations.md) | `investigate`: diagnostic queries in one run, results + report to hand over |
| [Changelog](postgresql/CHANGELOG.md) | Version history and migration notes |

#### Quick Usage

```bash
# PowerShell
.\debee.ps1 -Operations fullService

# Bash
./debee.sh -o fullService

# Python
python debee.py -o fullService
```

#### HTML Dashboard

![vivaldi_KLUI6zddbB](https://github.com/user-attachments/assets/028c96c8-7e3d-4f00-a3fc-bf4ebc78dbe7)

Interactive dashboard for exploring database objects across migrations. See [Version Table docs](postgresql/docs/version-table.md).

## Project Structure

```
debee/
├── README.md                              # This file
├── ai/                                    # Context files for AI assistants
├── debee/
│   └── version_table_template.html        # HTML dashboard template
├── release-notes/                         # Upgrade guide per release
├── .github/                               # Release workflow and packaging script
└── postgresql/                            # PostgreSQL tools
    ├── README.md                          # PostgreSQL overview & quick start
    ├── CHANGELOG.md                       # Version history
    ├── debee.ps1                          # PowerShell orchestrator
    ├── debee.sh                           # Bash orchestrator
    ├── debee.py                           # Python orchestrator
    ├── extract-db-objects.py              # Database object extractor
    ├── tests/                             # Example runTests tests
    └── docs/
        ├── configuration.md              # Environment & variables
        ├── operations.md                 # Operations reference
        ├── testing.md                    # Test framework
        ├── version-table.md              # Object tracking & formats
        ├── cross-platform.md             # CLI reference & platform guide
        ├── updating.md                   # updateDebee and releases
        └── investigations.md             # investigate: diagnostic runs
```

## Future Database Support

The project structure is designed for expansion:

```
debee/
├── postgresql/     # Current
├── mysql/          # Planned
├── sqlserver/      # Planned
└── oracle/         # Planned
```

## Requirements

- PostgreSQL client tools (`psql`, `pg_restore`)
- One of: PowerShell 5.1+, Bash 4.3+, or Python 3.7+
- Python 3.7+ (for `extract-db-objects.py`, standard library only; `debee.sh` also needs it for `runTests`,
  `prepareVersionTable` and `updateDebee`)

## Releases

Download `debee-<version>.zip` from [GitHub Releases](https://github.com/KeenMate/debee/releases).
It has the layout of a project folder: the scripts in its root, everything else (docs, AI context files,
the HTML dashboard template) in `debee/`, so it can be unpacked into a project without touching the
project's own files. From 1.5.0 on, `debee.ps1 -Operations updateDebee` (`-o updateDebee`) updates an
installed debee ([Updating](postgresql/docs/updating.md)).
Each release has an upgrade guide in [`release-notes/`](release-notes/); the full history is in the
[CHANGELOG](postgresql/CHANGELOG.md).

## Security Notes

- Store credentials in `.debee.env` files (gitignored)
- Use environment-specific configuration files
- Restrict file permissions on configuration files
