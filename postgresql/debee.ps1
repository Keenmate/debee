#!/usr/bin/env pwsh

[CmdletBinding(DefaultParameterSetName = "Run")]
param (
	# Parameter help description
	[string]$Environment,
	[Parameter(ParameterSetName = "Run")]
	[ValidateSet("restoreDatabase", "recreateDatabase", "updateDatabase", "preUpdateScripts", "postUpdateScripts", "prepareVersionTable", "execSql", "runTests", "fullService", "updateDebee", "checkProject", "investigate")]
	[string[]]$Operations,
	[int]$UpdateStartNumber = -1,
	[int]$UpdateEndNumber = -1,
	[string]$SqlFile,
	[string]$Sql,
	[string]$TestFilter = "all",
	[switch]$TestVerbose,
	[Alias("q")]
	[switch]$Silent,
	[Alias("y")]
	[switch]$Yes,
	[Parameter(ParameterSetName = "Run")]
	[string]$ToVersion,
	[Parameter(ParameterSetName = "Run")]
	[switch]$Force,
	[Parameter(ParameterSetName = "Run")]
	[switch]$Online,
	[Parameter(ParameterSetName = "Run")]
	[string[]]$Investigation,
	[Parameter(ParameterSetName = "Run")]
	[string[]]$Param,
	[Parameter(ParameterSetName = "Run")]
	[switch]$AllowWrites,
	[Parameter(ParameterSetName = "Run")]
	[switch]$PrintEnv,
	[Parameter(ParameterSetName = "Run")]
	[switch]$ExportEnv,
	[Parameter(Mandatory = $true, ParameterSetName = "Version")]
	[Alias("V")]
	[switch]$Version,
	[Parameter(Mandatory = $true, ParameterSetName = "Llm")]
	[switch]$Llm,
	[Parameter(Mandatory = $true, ParameterSetName = "Help")]
	[Alias("h", "?")]
	[switch]$Help
)

$DebeeVersion = "1.8.0-rc5"

function Show-DebeeHelp {
	Write-Host ""
	Write-Host "  debee v$DebeeVersion" -ForegroundColor Cyan -NoNewline
	Write-Host " — PostgreSQL Migration Orchestrator"
	Write-Host "  Use -Help for full reference"
	Write-Host ""
	Write-Host "  Usage:"
	Write-Host "    .\debee.ps1 -Operations <op>[,<op>...] [options]"
	Write-Host ""
	Write-Host "  Operations:"
	Write-Host "    recreateDatabase             " -NoNewline -ForegroundColor Green
	Write-Host "Drop and recreate database from script"
	Write-Host "    restoreDatabase              " -NoNewline -ForegroundColor Green
	Write-Host "Restore from backup (file/dir/custom)"
	Write-Host "    updateDatabase               " -NoNewline -ForegroundColor Green
	Write-Host "Apply numbered migration files in NNN_*.sql range"
	Write-Host "    preUpdateScripts             " -NoNewline -ForegroundColor Green
	Write-Host "Run scripts listed in DBPREUPDATESCRIPTS"
	Write-Host "    postUpdateScripts            " -NoNewline -ForegroundColor Green
	Write-Host "Run scripts listed in DBPOSTUPDATESCRIPTS"
	Write-Host "    prepareVersionTable          " -NoNewline -ForegroundColor Green
	Write-Host "Extract DB objects to JSON/MD/CSV/HTML"
	Write-Host "    execSql                      " -NoNewline -ForegroundColor Green
	Write-Host "Run ad-hoc SQL via -Sql or -SqlFile (interactive if neither)"
	Write-Host "    runTests                     " -NoNewline -ForegroundColor Green
	Write-Host "Run SQL test files / suites from tests/ (DBTESTSDIR)"
	Write-Host "    checkProject                 " -NoNewline -ForegroundColor Green
	Write-Host "Read-only checks of the project (-Online: also the database)"
	Write-Host "    investigate                  " -NoNewline -ForegroundColor Green
	Write-Host "Run investigation files, results + report in investigations/runs"
	Write-Host "    fullService                  " -NoNewline -ForegroundColor Green
	Write-Host "recreate + restore + pre/post + update (destructive)"
	Write-Host "    updateDebee                  " -NoNewline -ForegroundColor Green
	Write-Host "Update debee in this folder from its releases (runs on its own)"
	Write-Host ""
	Write-Host "  Options:"
	Write-Host "    -Environment <name>          Load debee.<name>.env instead of debee.env"
	Write-Host "    -UpdateStartNumber <n>       First migration file number (default: env DBUPDATESTARTNUMBER)"
	Write-Host "    -UpdateEndNumber <n>         Last migration file number (default: env DBUPDATEENDNUMBER)"
	Write-Host "    -SqlFile <path>              SQL file to execute (execSql)"
	Write-Host "    -Sql ""<query>""               SQL command to execute inline (execSql)"
	Write-Host "    -TestFilter <filter>         Test filter: terms, globs, @group, suite/file, !term (runTests, default: all)"
	Write-Host "    -TestVerbose                 Show all test output including PASS lines"
	Write-Host "    -Silent, -q                  Suppress orchestration messages (env load, banners, progress)"
	Write-Host "    -Yes, -y                     Skip production confirmation (DBPRODENVIRONMENT=true bypass)"
	Write-Host "    -ToVersion <version>         Release for updateDebee (default: the latest)"
	Write-Host "    -Force                       updateDebee: overwrite files changed locally"
	Write-Host "    -Online                      checkProject: also connect read-only to the selected environment"
	Write-Host "    -Investigation <file>        investigate: investigation file(s), ; separated (default DBINVESTIGATIONS)"
	Write-Host "    -Param <name=value>          investigate: override a -- debee:param (several: -Param a=1,b=2)"
	Write-Host "    -AllowWrites                 investigate: also run the steps marked writes (committed)"
	Write-Host "    -Version, -V                 Print version and exit"
	Write-Host "    -Help, -h                    Show this help"
	Write-Host "    -Llm                         Print full CLI reference for LLM/AI assistants and exit"
	Write-Host "    -PrintEnv                    Print the loaded settings with their file (passwords masked) and exit"
	Write-Host "    -ExportEnv                   Print the loaded settings as KEY=value lines (for other scripts) and exit"
	Write-Host ""
	Write-Host "  Examples:"
	Write-Host "    .\debee.ps1 -Operations execSql -Sql ""SELECT 1;"""
	Write-Host "    .\debee.ps1 -Operations execSql -Sql ""SELECT version();"" -Silent"
	Write-Host "    .\debee.ps1 -Operations updateDatabase -UpdateStartNumber 10 -UpdateEndNumber 20"
	Write-Host "    .\debee.ps1 -Operations runTests -TestFilter connection"
	Write-Host "    .\debee.ps1 -Environment prod -Operations fullService"
	Write-Host "    .\debee.ps1 -Operations updateDebee"
	Write-Host "    .\debee.ps1 -Environment prod -Operations investigate -Investigation investigations\slow.sql -Param user_id=5"
	Write-Host ""
}

function Show-DebeeLlm {
	Write-Host "debee v$DebeeVersion - PostgreSQL Migration Orchestrator"
	Write-Host @'

Cross-platform database migration runner for PostgreSQL. Three interchangeable implementations:
  debee.ps1 (PowerShell, Windows-primary) | debee.sh (Bash, Linux/macOS) | debee.py (Python, cross-platform)

CONCEPT

debee is a pure orchestration layer: all database logic lives in external .sql files. It reads
connection + behavior settings from .env files, then runs a sequence of operations (recreate /
restore / migrate / test / document) against a target PostgreSQL database using the system `psql`
and `pg_restore` binaries. It performs no DB logic of its own beyond invoking those SQL files.

INVOCATION

  PowerShell:  .\debee.ps1 -Operations <op>[,<op>...] [options]
  Bash:        ./debee.sh   -o <op>[,<op>...] [options]
  Python:      python debee.py -o <op>[,<op>...] [options]

Run from the directory that holds your .env file, migration files (NNN_*.sql), and (as needed) the
recreate script, backup file, tests/ folder, and extract-db-objects.py. Migration files and tests
are discovered relative to the current working directory.

OPERATIONS  (comma-separated; default: DBOPERATIONS from the env file, else fullService)

  recreateDatabase     Drop and recreate the target DB by running the SQL script in DBRECREATESCRIPT,
                       connected to DBCONNECTDB. Destructive.
  restoreDatabase      Restore the target DB from DBBACKUPFILE using pg_restore (or psql for plain
                       SQL). Format set by DBBACKUPTYPE (custom/dir/file). Parallel jobs via
                       DBRESTOREJOBCOUNT. Optionally creates the DB first when DBCREATEONRESTORE=true.
  updateDatabase       Apply numbered migration files matching ^NNN_*.sql in the current directory,
                       ascending, within the [start..end] range. Empty files are skipped.
  preUpdateScripts     Run the semicolon-separated SQL files in DBPREUPDATESCRIPTS (before update).
  postUpdateScripts    Run the semicolon-separated SQL files in DBPOSTUPDATESCRIPTS (after update).
  prepareVersionTable  Extract DB objects via extract-db-objects.py and emit documentation in the
                       formats from DBVERSIONTABLEFORMATS (json;md;csv;html) to DBVERSIONTABLEOUTPUTFOLDER.
                       Object history: python extract-db-objects.py --list / --show / --diff <schema.name>
                       (points N, @NNN, vX = end of start_version_update X), --versions, --changes vX;
                       --diff opens DBDIFFTOOL or prints a unified diff.
  execSql              Run ad-hoc SQL: inline via --sql / -Sql, or a file via --sql-file / -SqlFile.
                       With neither, opens an interactive psql session against the target DB.
  runTests             Run SQL test files / suites from the tests/ folder (DBTESTSDIR). Ordering and
                       suite defaults from tests/tests.json; pg_temp assertion helpers are preloaded.
                       Filter with --test-filter; show PASS lines with --test-verbose.
                       Filter syntax: comma-separated terms, each a name substring, a glob
                       (test_popup_*), an exact name, @group (tests.json "groups"), suite/file
                       (one suite file plus the suite's setup + cleanup) or !term to exclude.
                       A filter that matches nothing, or an unknown @group, exits 1.
                       A check that fails on a known, unfixed bug: pg_temp.known_issue(issue, sql, msg)
                       reports KNOWN ISSUE (counted, not a failure); a FAIL once it passes.
  fullService          recreateDatabase + restoreDatabase + preUpdateScripts + updateDatabase +
                       postUpdateScripts, in sequence. Destructive - recreates and restores the DB.
  updateDebee          Update debee itself in the current folder from its releases (the latest, or
                       --to-version X): downloads the zip, checks its SHA-256, lists the files it adds /
                       updates / removes and asks first (-y skips). Stops when a file was changed
                       locally since the last update, unless --force (copies go to .debee/backup/).
                       Installs the scripts in DEBEESCRIPTS and the features in DEBEEFEATURES.
                       Runs on its own, without other operations.
  checkProject         Read-only checks: every environment (or only -e): passwords in committed env
                       files, unknown settings, missing scripts, DEBEEBASEENV / DBOPERATIONS mistakes;
                       migrations that never run and numbering gaps; extractor warnings and a stale
                       db-objects.*; tests.json groups, setup files, statements that fight transaction
                       isolation. --online also connects to the selected environment (version, applied
                       versions). ERROR / WARNING / NOTE lines; exit 1 on an error.
  investigate          Run investigation files (--investigation f.sql[;g.sql], else DBINVESTIGATIONS):
                       every step in its own read-only transaction with statement / lock timeouts; a
                       failing step doesn't stop the others. Results in DBINVESTIGATIONRUNSDIRECTORY
                       (default investigations/runs)/<file>/<date_time>_<env>/: report.md (all of it,
                       readable), run.json (server, settings, versions, timings, plan metrics), CSV
                       per result, plans; and a .zip of the folder. Steps marked writes run only
                       with --allow-writes (then production asks). Exit 1 when a step failed or
                       the run stopped.

INVESTIGATION FILES

  -- debee:investigation Slow document search      title (default: the file name)
  -- debee:description Why the search is slow      (repeatable)
  -- debee:param user_id = 1234                    psql variable :user_id; --param user_id=5 overrides
  -- debee:timeout 5min                            statement_timeout per step (default 5min; 0 = none)
  -- debee:lock-timeout 5s                         lock_timeout per step (default 5s)
  -- debee:rows 200                                rows kept per result (default 200)
  -- debee:mask email, full_name                   columns stored as #hash (same value, same hash)
  -- debee:on-error stop                           the first failing step ends the run (default continue)
  -- debee:on-bad fail                             a bad check fails the run (default report)
  SQL before the first step runs at the start of every step (set search_path = app;).
  -- debee:step NAME                               starts a step; its SQL follows. Its settings, each on
                                                   a line of its own under it, any order:
  -- debee:explain                                 EXPLAIN (ANALYZE, BUFFERS, SETTINGS): plan, times, buffers
  -- debee:explain plan                            EXPLAIN without ANALYZE (the query does not run)
  -- debee:repeat 3                                run N times: median, min, max
  -- debee:metric                                  numeric columns of the first row become metrics (run.json)
  -- debee:expect duration_ms warn>50ms bad>2s     check: when a value is a warning / bad (else ok); a
                                                   threshold is one word: warn|bad, < <= > >= = !=, a number,
                                                   a unit (ms s min h B kB MB GB TB); expect rows warn>0
  -- debee:writes                                  runs committed outside a transaction (VACUUM, deletes);
                                                   only with --allow-writes
  -- debee:required                                if it fails (or is skipped), the steps after it are skipped
  -- debee:description / timeout / rows / mask     the step's own (the short form -- debee:step NAME
                                                   repeat=3 metric explain=plan still works)
  -- debee:foreach [name] [max=N]                  a loop: the SQL up to its first step is the loop query; the
                                                   steps up to -- debee:end run once per row, its columns as
                                                   psql variables (:tenant_id). Or: foreach col in 1, 5 / in :param
  -- debee:end                                     (one level; max 100 rows unless max=N; required skips the row)
  A failing step is recorded (error, SQLSTATE, line) and the next one runs; the run stops when the
  connection is lost, the SQL before the first step fails, a required step fails, or on-error stop.
  Rejected before anything runs: unknown options, a mistyped directive, a file that isn't UTF-8, an
  unterminated quote / comment; in every step \!, \e, output to a pipe, \copy ... program; in steps
  without writes commit / rollback / end, set (default_)transaction_read_only, set transaction read
  write, \c, \gexec, \i. Ctrl+C keeps the results so far (exit 130).

MIGRATION FILE NAMING

  Pattern: NNN_description.sql
    NNN          exactly 3 digits (001, 060, 999) - the ordering/selection key
    _            underscore separator
    description  any text
    .sql         required extension
  Files not matching ^\d{3}_.*\.sql$ are ignored. The range is inclusive; -1 means unbounded on that
  end (start=-1, end=-1 -> all files). Start must not exceed a non-(-1) end.

OPTIONS  (PowerShell / Bash + Python)

  -Operations        / -o, --operations      Comma-separated operations (default DBOPERATIONS, else fullService)
  -Environment       / -e, --environment      Load debee.<name>.env instead of debee.env
  -UpdateStartNumber / -s, --start-number     First migration number (default: env DBUPDATESTARTNUMBER, else all)
  -UpdateEndNumber   / -n, --end-number       Last migration number  (default: env DBUPDATEENDNUMBER, else all)
  -SqlFile           / --sql-file             SQL file to run (execSql)
  -Sql               / --sql                  Inline SQL to run (execSql)
  -TestFilter        / --test-filter          Test filter: terms, globs, @group, suite/file, !term (default all)
  -TestVerbose       / --test-verbose         Show all test output including PASS lines
  -Silent, -q        / -q, --silent           Suppress orchestration messages; errors + psql output remain
  -Yes, -y           / -y, --yes              Skip production confirmation (needed for automation when DBPRODENVIRONMENT=true)
  -ToVersion         / --to-version           Release for updateDebee (default: the latest)
  -Force             / --force                updateDebee: overwrite files changed locally
  -Online            / --online               checkProject: also connect read-only to the selected environment
  -Investigation     / --investigation        investigate: investigation file(s), ; separated (default DBINVESTIGATIONS)
  -Param             / --param NAME=VALUE     investigate: override a -- debee:param (repeatable)
  -AllowWrites       / --allow-writes         investigate: also run the steps marked writes
  -Version, -V       / -V, --version          Print version and exit
  -Help, -h          / -h, --help             Show short help
  -Llm               / --llm                  Print this reference document
  -PrintEnv          / --print-env            Print the loaded settings with their file (passwords masked), exit
  -ExportEnv         / --export-env           Print the loaded settings as KEY=value lines (for other scripts), exit

ENVIRONMENT FILES  (loaded from the current directory)

  With -Environment/-e NAME:  debee.<NAME>.env   then  .debee.<NAME>.env   (local overrides, gitignored)
  Without an environment:     debee.env          then  .debee.env
  The base file must exist; the .local file is optional and layered on top (later wins).
  DEBEEBASEENV=<file> in an env file loads that file first (its own DEBEEBASEENV before it, any depth):
    debee.env -> debee.test.env -> debee.gcp-test.env -> .debee.gcp-test.env   (later wins)
  Only the chosen environment's local file is read, never the local files of its bases. A loop or a
  missing base stops the run. Any setting can be overridden; an empty value clears it.

ENVIRONMENT VARIABLES

  Connection (standard libpq):
    PGHOST, PGPORT, PGUSER, PGPASSWORD, PGDATABASE
  Core:
    DBDESTDB              Target database name (required by most operations)
    DBCONNECTDB           Maintenance/connect DB used while dropping/creating (e.g. postgres)
    DBRECREATESCRIPT      SQL file run by recreateDatabase
  Restore:
    DBBACKUPFILE          Path to the backup to restore
    DBBACKUPTYPE          Backup format: custom (default) / dir / file
    DBRESTOREJOBCOUNT     Parallel pg_restore jobs (-j)
    DBCREATEONRESTORE     true -> create the DB before restoring
  Operations:
    DBOPERATIONS          Operations to run when -o/-Operations is not given (default fullService)
  Migrations:
    DBUPDATESTARTNUMBER   Default start number when -s/-UpdateStartNumber not given
    DBUPDATEENDNUMBER     Default end number when -n/-UpdateEndNumber not given
    DBPREUPDATESCRIPTS    Semicolon-separated SQL files for preUpdateScripts
    DBPOSTUPDATESCRIPTS   Semicolon-separated SQL files for postUpdateScripts
  Version table:
    DBVERSIONTABLEFORMATS       Semicolon list: json;md;csv;html (default json;md)
    DBVERSIONTABLEOUTPUTFOLDER  Output directory (default .)
    DBVERSIONTABLEFILENAME      Base output filename (default db-objects)
    DBDIFFTOOL                  Diff tool for --diff, placeholders {left} {right} {left_title} {right_title}
    DBADHOCDIRECTORY            Folder of ad-hoc .sql scripts (any name, recursively) the report tracks too
  Tooling / safety:
    DBPSQLFILE            psql binary/path (default psql)
    DBPGRESTOREFILE       pg_restore binary/path (default pg_restore)
    DBPSQLVARS            Semicolon list of settings passed to every SQL file as psql variables
                          (next to DBDESTDB and DBENVIRONMENT, always passed; never a *PASSWORD*)
    DBPRODENVIRONMENT     true -> require typed 'yes' confirmation before running (bypass with -Yes/-y)
  Tests:
    DBTESTSDIR            Folder with the runTests tests (default tests)
  Investigations:
    DBINVESTIGATIONS      Semicolon-separated investigation files for investigate without --investigation
    DBINVESTIGATIONRUNSDIRECTORY  Where the runs go (default investigations/runs)
  Env files:
    DEBEEBASEENV          Env file this one builds on (loaded first; see ENVIRONMENT FILES)
  Self-update (updateDebee):
    DEBEESCRIPTS          Scripts to install: ps1;sh;py (default: the ones in the folder)
    DEBEEFEATURES         NAME:on|off;... (default all on): AI (debee/ai), VERSIONTABLE
                          (extract-db-objects.py + template; off also stops prepareVersionTable),
                          DOCS (debee/docs, README, CHANGELOG, release notes, example tests)
    DEBEEUPDATECHECK      daily "debee X is available" line, on a terminal only; true -> also without one, false -> never (skipped with -q or CI set)
    DEBEEUPDATEURL        Release source, URL or local folder (default https://github.com/KeenMate/debee/releases)

PSQL VARIABLES

  Every SQL file debee runs (recreate, migrations, pre/post-update, execSql, tests, investigations) gets the psql
  variables DBDESTDB, DBENVIRONMENT (the -e name, empty without one) and the settings named in
  DBPSQLVARS, so one script serves every environment:
    create database :"DBDESTDB";   grant usage on schema app to :"DBAPPROLE";
  Variables are not expanded inside quoted literals or dollar-quoted bodies (DO blocks, functions).

PRODUCTION CONFIRMATION

  When DBPRODENVIRONMENT=true, debee prints the host/user/target-DB and operation list and requires
  the user to type 'yes' before proceeding. Pass -Yes/-y to skip it in automated/CI runs.

EXAMPLES

  .\debee.ps1 -Operations fullService -Environment prod
  ./debee.sh      -e dev -o restoreDatabase,updateDatabase
  python debee.py -o updateDatabase -s 10 -n 20
  .\debee.ps1 -Operations execSql -Sql "SELECT version();" -Silent
  ./debee.sh      -o execSql --sql-file script.sql
  python debee.py -o runTests --test-filter connection
  ./debee.sh      -e prod -o investigate --investigation investigations/slow-search.sql --param user_id=5
  .\debee.ps1 -Operations updateDebee
'@
}

if ($Version) {
	Write-Host "debee.ps1 $DebeeVersion"
	exit 0
}

if ($Llm) {
	Show-DebeeLlm
	exit 0
}

# Environment files: debee.<name>.env + .debee.<name>.env, or debee.env + .debee.env
if (-not [string]::IsNullOrWhiteSpace($Environment)) {
	$envFilePath = "debee." + $Environment + ".env"
	$localEnvFilePath = ".debee." + $Environment + ".env"
}
else {
	$envFilePath = "debee.env"
	$localEnvFilePath = ".debee.env"
}

# Keys loaded from the env files -> the file that set them last (DBPSQLVARS only passes these)
$script:EnvFileKeys = @{}
$script:EnvFiles = @()
$script:CurrentEnvFile = ""
if ($PrintEnv -or $ExportEnv) { $Silent = [switch]$true }

# DEBEEBASEENV of an env file (the last one wins), quotes removed; empty when not set
function Read-BaseEnv {
	param([string]$Path)
	$base = ""
	foreach ($line in Get-Content -LiteralPath $Path) {
		if ($line -match '^\s*DEBEEBASEENV\s*=(.*)$') {
			$base = $Matches[1].Trim()
			if ($base.Length -ge 2 -and $base[0] -eq $base[-1] -and ($base[0] -eq '"' -or $base[0] -eq "'")) {
				$base = $base.Substring(1, $base.Length - 2)
			}
		}
	}
	return $base
}

# The env file and its DEBEEBASEENV parents, root first. $null (error printed) on a loop or a missing parent.
function Get-EnvFileChain {
	param([string]$Path)
	$chain = [System.Collections.Generic.List[string]]::new()
	$chain.Add($Path)
	while ($true) {
		$base = Read-BaseEnv -Path $chain[$chain.Count - 1]
		if (-not $base) { break }
		if ($chain.Contains($base)) {
			Write-Host "Error: DEBEEBASEENV loop: $((@($chain) + $base) -join ' -> ')" -ForegroundColor Red
			return $null
		}
		if (-not (Test-Path -LiteralPath $base -PathType Leaf)) {
			Write-Host "Error: DEBEEBASEENV in $($chain[$chain.Count - 1]): $base not found" -ForegroundColor Red
			return $null
		}
		$chain.Add($base)
	}
	$chain.Reverse()
	return , [string[]]$chain.ToArray()
}

# -PrintEnv: the merged settings with the file each came from, passwords masked.
# -ExportEnv: KEY=value lines in env file format, nothing else (for other scripts).
function Write-DebeeEnv {
	param([switch]$Export)
	# redirected output is UTF-8: another program reads it (Windows would write the ANSI code page);
	# the run ends right after, and a pipeline inside PowerShell passes strings, not bytes
	if ([Console]::IsOutputRedirected) { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) }
	if (-not $Export) { Write-Output ("Environment files: " + ($script:EnvFiles -join " -> ")) }
	$keys = [string[]]@($script:EnvFileKeys.Keys)
	[Array]::Sort($keys, [StringComparer]::Ordinal)
	foreach ($key in $keys) {
		$value = [string][System.Environment]::GetEnvironmentVariable($key)
		if ($Export) {
			Write-Output "$key=$value"
		}
		else {
			if ($key.ToUpper().Contains("PASSWORD") -and $value) { $value = "********" }
			Write-Output "$key=$value  ($($script:EnvFileKeys[$key]))"
		}
	}
}

# Operations: -Operations wins, then DBOPERATIONS from the env files; with neither, the help
$operationsFromEnv = $null
if (-not $Help -and -not $Operations -and -not $PrintEnv -and -not $ExportEnv -and (Test-Path -LiteralPath $envFilePath -PathType Leaf)) {
	$chain = Get-EnvFileChain -Path $envFilePath
	if ($null -eq $chain) { exit 1 }
	foreach ($path in @($chain) + $localEnvFilePath) {
		if (Test-Path -LiteralPath $path -PathType Leaf) {
			foreach ($line in Get-Content -LiteralPath $path) {
				if ($line -match '^\s*DBOPERATIONS\s*=(.*)$') { $operationsFromEnv = $Matches[1].Trim() }
			}
		}
	}
	if ($operationsFromEnv) {
		try {
			$Operations = @($operationsFromEnv -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
		}
		catch {
			Write-Host "Error: DBOPERATIONS: invalid operation in '$operationsFromEnv'" -ForegroundColor Red
			exit 1
		}
	}
}

if ($Help -or (-not $Operations -and -not $PrintEnv -and -not $ExportEnv)) {
	Show-DebeeHelp
	exit 0
}

# Set by an operation that fails; the operation loop then exits with 1
$script:DebeeFailed = $false

function Set-Failed {
	param([string]$Message)
	if ($Message) {
		Write-Host "Error: $Message" -ForegroundColor Red
	}
	$script:DebeeFailed = $true
}

function Write-Info {
	param([Parameter(ValueFromRemainingArguments = $true)]$Message)
	if (-not $Silent) {
		Write-Host @Message
	}
}

function Prompt-User {
	param(
		[string]$Prompt,
		[object]$Default
	)

	if (-not [string]::IsNullOrEmpty($Default)) {
		if ($Default -is [bool]) {
			$Prompt += " [$( if ($Default)
      {
        'True'
      }
      else
      {
        'False'
      } )]"
		}
		else {
			$Prompt += " [$Default]"
		}
	}

	$input = Read-Host -Prompt $Prompt

	if ( [string]::IsNullOrEmpty($input)) {
		$input = $Default
	}
	else {
		if ($Default -is [bool]) {
			$input = [bool]::Parse($input)
		}
		elseif ($Default -is [int]) {
			$input = [int]::Parse($input)
		}
		elseif ($Default -is [string]) {
			# No conversion needed for string
		}
		else {
			throw "Unsupported default value type: $( $Default.GetType().FullName )"
		}

		if ($input.GetType() -ne $Default.GetType()) {
			throw "Entered value type doesn't match default value type"
		}
	}

	return $input
}

function Set-EnvVar {
	param(
		[string]$key,
		[object]$value
	)

	[System.Environment]::SetEnvironmentVariable($key, $value, [System.EnvironmentVariableTarget]::Process)
	$script:EnvFileKeys[$key] = $script:CurrentEnvFile
	# Write-Host "Env var: $key, set to: $value"
}

function Prepare-Environment {
	param (
  # Parameter help description
		[Parameter(Mandatory)]
		[string]$envFilePath
	)

	# Check if the file exists
	if (Test-Path $envFilePath) {
		Write-Info "Loading environment from $envFilePath"
		$script:CurrentEnvFile = $envFilePath
		# Read the file line by line
		$lines = Get-Content -LiteralPath $envFilePath -Encoding UTF8

		foreach ($line in $lines) {
			# Skip empty lines and lines that are comments
			if (-not [string]::IsNullOrWhiteSpace($line) -and -not $line.Trim().StartsWith("#")) {
				# Split at the first = only: a value may contain = (a URL with a query string)
				$pair = $line -split '=', 2
				if ($pair.Length -eq 2 -and $pair[0].Trim()) {
					$key = $pair[0].Trim()
					$value = $pair[1].Trim()

					# Remove one pair of matching quotes around the whole value
					if ($value.Length -ge 2 -and $value[0] -eq $value[-1] -and ($value[0] -eq '"' -or $value[0] -eq "'")) {
						$value = $value.Substring(1, $value.Length - 2)
					}

					# Set the environment variable
					Set-EnvVar -key $key -value $value
				}
				else {
					Write-Warning "Skipping invalid line: $line"
				}
			}
		}

		Write-Info "Environment variables set successfully from $envFilePath"
		$script:EnvFiles += $envFilePath
	}
	else {
		Write-Host "File not found: $envFilePath"
	}
}

function Set-CurrentDatabase {
	param (
		[Parameter(Mandatory)]
		[string]$databaseName
	)

	Set-EnvVar -key "PGDATABASE" -value $databaseName
}

function Get-FilesByNumericPrefix {
	param (
		[Parameter(Mandatory = $true)]
		[int]$StartNumber,
		[Parameter(Mandatory = $true)]
		[int]$EndNumber
	)

	$rangeText = if ($StartNumber -eq -1 -and $EndNumber -eq -1) { "all" }
		elseif ($EndNumber -eq -1) { "$StartNumber onwards" }
		elseif ($StartNumber -eq -1) { "up to $EndNumber" }
		else { "$StartNumber -> $EndNumber" }
	Write-Warning "Scripts to run: $rangeText"
	# Ensure StartNumber is less than or equal to EndNumber
	if ($StartNumber -gt $EndNumber -and $EndNumber -ne -1) {
		Set-Failed "StartNumber ($StartNumber) cannot be greater than EndNumber ($EndNumber)."
		return
	}
	# All files with xxx_ pattern
	$files = Get-ChildItem -Path "." -File -Filter "???_*"

	# Initialize an empty array to store matching files
	$matchingFiles = @()

	# Iterate through each file
	foreach ($file in $files) {
		# only NNN_*.sql counts (3 digits + underscore + name + .sql); anything else (063_README.md,
		# notes) is not debee's business
		if ($file.Name -notmatch '^\d{3}_.*\.sql$') {
			continue
		}

		# Extract the numeric prefix and convert it to an integer
		$prefix = [int]($file.Name -replace '^(\d{3})_.*$', '$1')

		if (($prefix -ge $StartNumber -or $StartNumber -eq -1) -and ($prefix -le $EndNumber -or $EndNumber -eq -1)) {
			Write-Info "File: $( $file.Name ) is within the update range."
			# Add the matching file to the $matchingFiles array
			$matchingFiles += $file
		}
	}

	Write-Info "Number of matching files: $( $matchingFiles.Count )"

	return $matchingFiles
}

function Recreate-Database {
	Set-CurrentDatabase -databaseName $Env:DBCONNECTDB

	if ([string]::IsNullOrEmpty($Env:DBRECREATESCRIPT) -or -not (Test-Path $Env:DBRECREATESCRIPT -PathType Leaf)) {
		Set-Failed "Recreation script not found: $Env:DBRECREATESCRIPT"
		return
	}

	Write-Info "Recreating database on host: "$Env:PGHOST", connected to: "$Env:PGDATABASE
	& $Env:DBPSQLFILE -v ON_ERROR_STOP=1 @PsqlVariables -f $Env:DBRECREATESCRIPT
	if ($LASTEXITCODE -ne 0) {
		Set-Failed "psql failed with exit code $LASTEXITCODE"
	}
}

function Restore-Database {
	param (
  # Parameter help description
		[string]$backupFilepath,
		[string]$backupType
	)

	Write-Info "Calculating backup type and path"

	if ( [string]::IsNullOrEmpty($backupFilepath)) {
		$backupFilepath = $Env:DBBACKUPFILE
	}

	if ( [string]::IsNullOrEmpty($backupFilepath)) {
		Write-Warning "No restore file defined, skipping"
		return
	}

	if ( [string]::IsNullOrEmpty($backupType)) {
		$backupType = $Env:DBBACKUPTYPE
	}

	$jobCount = 1

	if ([int]$Env:DBRESTOREJOBCOUNT -gt 0) {
		$jobCount = [int]$Env:DBRESTOREJOBCOUNT
	}

	Write-Warning "Restoring database with $jobCount jobs"

	switch ($backupType) {
		"file" {
			Write-Info "Restoring from file: "$backupFilepath

			Set-CurrentDatabase -databaseName $Env:DBDESTDB

			& $Env:DBPSQLFILE -v ON_ERROR_STOP=1 @PsqlVariables -f "$backupFilepath"
			if ($LASTEXITCODE -ne 0) {
				Set-Failed "psql failed with exit code $LASTEXITCODE"
			}
		}
		"dir" {
			Write-Info "Restoring from directory: "$backupFilepath

			Set-CurrentDatabase -databaseName $Env:DBDESTDB

			if ($Env:DBCREATEONRESTORE -eq $true) {
				& $Env:DBPGRESTOREFILE -v -F d -C -d $Env:DBCONNECTDB "$backupFilepath"
			}
			else {
				& $Env:DBPGRESTOREFILE -v -F d -d $Env:DBDESTDB "$backupFilepath"
			}
			if ($LASTEXITCODE -ne 0) {
				Set-Failed "pg_restore failed with exit code $LASTEXITCODE"
			}
		}
		"custom" {
			Write-Info "Restoring from custom archive: "$backupFilepath

			Set-CurrentDatabase -databaseName $Env:DBDESTDB

			if ($Env:DBCREATEONRESTORE -eq $true) {
				& $Env:DBPGRESTOREFILE -v -F c -C -d $Env:DBCONNECTDB "$backupFilepath"
			}
			else {
				& $Env:DBPGRESTOREFILE -v -F c -d $Env:DBDESTDB "$backupFilepath"
			}
			if ($LASTEXITCODE -ne 0) {
				Set-Failed "pg_restore failed with exit code $LASTEXITCODE"
			}
		}
		Default {
			Set-Failed "Unknown backup type: $backupType"
		}
	}
}

function Update-Database {
	$files = Get-FilesByNumericPrefix -StartNumber $UpdateStartNumber -EndNumber $UpdateEndNumber

	Write-Info "Number of returned files: $( $files.Count )"

	Update-DatabaseWithFiles -Files $files
}

function Run-PreUpdateScripts {
	$scriptsToRun = @()

	if (($Env:DBPREUPDATESCRIPTS).Length -eq 0) {
		Write-Info "No preupdate scripts, skipping the step"
		return
	}

	# Split the paths using semicolon as delimiter
	$scripts = $Env:DBPREUPDATESCRIPTS -split ';'

	# Iterate through each script path
	foreach ($script in $scripts) {
		# Trim any leading or trailing whitespace characters
		$scriptPath = $script.Trim()

		# Check if the file exists
		if (Test-Path -Path $scriptPath -PathType Leaf) {
			$scriptsToRun += $scriptPath
			Write-Info "Pre update script file: $( $scriptPath ) to be run."
		}
		else {
			Write-Warning "File does not exist: $scriptPath"
		}
	}

	Update-DatabaseWithFiles -Filepaths $scriptsToRun
}

function Run-PostUpdateScripts {
	$scriptsToRun = @()

	if (($Env:DBPOSTUPDATESCRIPTS).Length -eq 0) {
		Write-Info "No postupdate scripts, skipping the step"
		return
	}

	# Split the paths using semicolon as delimiter
	$scripts = $Env:DBPOSTUPDATESCRIPTS -split ';'

	# Iterate through each script path
	foreach ($script in $scripts) {
		# Trim any leading or trailing whitespace characters
		$scriptPath = $script.Trim()

		if ([string]::IsNullOrEmpty($scriptPath)) {
			Write-Warning "Post update script path empty, skipping"
			continue
		}

		# Check if the file exists
		if (Test-Path -Path $scriptPath -PathType Leaf) {
			$scriptsToRun += $scriptPath
			Write-Info "Post update script file: $( $scriptPath ) to be run."
		}
		else {
			Write-Warning "File does not exist: $scriptPath"
		}
	}

	Update-DatabaseWithFiles -Filepaths $scriptsToRun
}

function Update-DatabaseWithFiles {
	param (
		[System.IO.FileInfo[]]$Files,
		[string[]]$Filepaths
	)

	Write-Info "Updating database .."
	Set-CurrentDatabase -databaseName $Env:DBDESTDB

	Write-Info "Number of update files: $( $Files.Count )"

	foreach ($file in @($Files | Sort-Object -Property FullName | Where-Object { $_.Length -gt 0 -and $_.Name.Length -gt 0 })) {
		Write-Info ".. with file: $( $file.Name )"

		& $Env:DBPSQLFILE -q -b -n --csv -v ON_ERROR_STOP=1 @PsqlVariables -f "$($file.FullName)"
		if ($LASTEXITCODE -ne 0) {
			Set-Failed "psql failed with exit code $LASTEXITCODE in $($file.Name)"
			return
		}
	}

	foreach ($path in @($Filepaths | Where-Object { $_.Length -gt 0 })) {
		Write-Info ".. with file: $( $path )"

		& $Env:DBPSQLFILE -q -b -n --csv -v ON_ERROR_STOP=1 @PsqlVariables -f "$path"
		if ($LASTEXITCODE -ne 0) {
			Set-Failed "psql failed with exit code $LASTEXITCODE in $path"
			return
		}
	}
}

function Prepare-VersionTable {
	if (-not (Test-DebeeFeature "VERSIONTABLE")) {
		Set-Failed "prepareVersionTable is turned off (DEBEEFEATURES=VERSIONTABLE:off)"
		return
	}

	Write-Info "Preparing version table - extracting database objects"

	# Get configuration values
	$formatsStr = if ($env:DBVERSIONTABLEFORMATS) { $env:DBVERSIONTABLEFORMATS } else { "json;md" }
	$outputFolder = if ($env:DBVERSIONTABLEOUTPUTFOLDER) { $env:DBVERSIONTABLEOUTPUTFOLDER } else { "." }
	$baseFilename = if ($env:DBVERSIONTABLEFILENAME) { $env:DBVERSIONTABLEFILENAME } else { "db-objects" }

	# Remove comments from formats string (anything after #)
	if ($formatsStr -match '^([^#]*)') {
		$formatsStr = $matches[1].Trim()
	}

	# Parse formats
	$formats = $formatsStr -split ';' | Where-Object { $_.Trim() } | ForEach-Object { $_.Trim().ToLower() }

	if ($formats.Count -eq 0) {
		Write-Info "No version table formats specified, using default: json, md"
		$formats = @("json", "md")
	}

	# Validate formats
	$validFormats = @("json", "md", "markdown", "csv", "html")
	$invalidFormats = $formats | Where-Object { $_ -notin $validFormats }
	if ($invalidFormats) {
		Set-Failed "Invalid formats: $($invalidFormats -join ', '). Valid formats: json, md, csv, html"
		return
	}

	# Normalize markdown format
	$formats = $formats | ForEach-Object { if ($_ -eq "md") { "markdown" } else { $_ } }

	Write-Info "Version table configuration:"
	Write-Info "  Formats: $($formats -join ', ')"
	Write-Info "  Output folder: $outputFolder"
	Write-Info "  Base filename: $baseFilename"

	# Check if extract-db-objects.py exists
	if (-not (Test-Path "extract-db-objects.py")) {
		Set-Failed "extract-db-objects.py not found in current directory"
		return
	}

	# Create output folder if it doesn't exist
	if (-not (Test-Path $outputFolder)) {
		try {
			New-Item -ItemType Directory -Path $outputFolder -Force | Out-Null
			Write-Info "Created output folder: $outputFolder"
		}
		catch {
			Set-Failed "Failed to create output folder: $_"
			return
		}
	}

	# Determine Python command
	$pythonCmd = if (Get-Command python3 -ErrorAction SilentlyContinue) { "python3" } else { "python" }

	$generatedFiles = @()
	$warningsShown = New-Object 'System.Collections.Generic.HashSet[string]'

	try {
		# Generate each requested format
		foreach ($fmt in $formats) {
			# Determine extension
			$extension = if ($fmt -eq "markdown") { "md" } else { $fmt }
			$outputFile = Join-Path $outputFolder "$baseFilename.$extension"

			Write-Info "Generating $($fmt.ToUpper()) format: $outputFile"

			# stderr only: the warnings, or the error when it fails
			$errorLines = @(& $pythonCmd "extract-db-objects.py" --format $fmt --output $outputFile 2>&1 |
				Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" })
			if ($LASTEXITCODE -ne 0) {
				Set-Failed "Failed to generate $fmt`: $($errorLines -join "`n")"
				return
			}

			# Renames and directives the extractor could not follow (mostly the same for every format)
			foreach ($outputLine in $errorLines) {
				if ($outputLine.StartsWith("Warning: ") -and $warningsShown.Add($outputLine)) {
					Write-Host $outputLine -ForegroundColor Yellow
				}
			}

			if (Test-Path $outputFile) {
				Write-Host "Successfully generated $outputFile" -ForegroundColor Green
				$generatedFiles += $outputFile
			}
			else {
				Set-Failed "$outputFile was not created"
				return
			}
		}

		if ($generatedFiles.Count -gt 0) {
			Write-Host "Version table preparation completed successfully" -ForegroundColor Green
			Write-Info "Generated files: $($generatedFiles -join ', ')"
		}
		else {
			Write-Host "No files were generated" -ForegroundColor Yellow
		}
	}
	catch {
		Set-Failed "Failed to prepare version table: $_"
		return
	}
}

function Exec-Sql {
	param (
		[string]$File,
		[string]$Command
	)

	Set-CurrentDatabase -databaseName $Env:DBDESTDB

	if (-not [string]::IsNullOrEmpty($File)) {
		Write-Info "Executing SQL file: $File"
		& $Env:DBPSQLFILE -v ON_ERROR_STOP=1 @PsqlVariables -f "$File"
		if ($LASTEXITCODE -ne 0) {
			Set-Failed "psql failed with exit code $LASTEXITCODE"
		}
	}
	elseif (-not [string]::IsNullOrEmpty($Command)) {
		Write-Info "Executing SQL command"
		& $Env:DBPSQLFILE @PsqlVariables -c "$Command"
		if ($LASTEXITCODE -ne 0) {
			Set-Failed "psql failed with exit code $LASTEXITCODE"
		}
	}
	else {
		Write-Info "Opening interactive psql session against $Env:DBDESTDB ..."
		& $Env:DBPSQLFILE @PsqlVariables
	}
}

# Keys accepted in tests.json "defaults" and in a suite test.json
$script:TestDefaultKeys = @("isolation", "always_cleanup", "continue_on_failure", "search_path", "setup", "helpers")
$script:TestManifestKeys = $script:TestDefaultKeys + @("name", "description", "inherit_setup")

# Test helper library, created in pg_temp before every test file / suite (PostgreSQL 13+).
# checkProject: read-only checks of the project, run with Python by Invoke-CheckProject.
# Keep byte-identical with DEBEE_CHECK_PY in debee.py and debee.sh.
$DebeeCheckPy = @'
# debee checkProject: read-only checks of a debee project (Python 3.7+, standard library only)
# Keep byte-identical with DEBEE_CHECK_PY in debee.py, debee.sh and debee.ps1.
#   [--environment NAME] [--online] [--no-color]
# Offline: every environment of the folder (or only NAME), the migrations, the object history and the
# tests. --online: connects read-only to the one selected environment. Exit 1 when there is an error.
import argparse
import fnmatch
import json
import os
import re
import subprocess
import sys
from pathlib import Path

MIGRATION_PATTERN = re.compile(r"^(\d{3})_.*\.sql$", re.IGNORECASE)
SUITE_FILE_PATTERN = re.compile(r"^(\d{3})_.*\.sql$", re.IGNORECASE)
KNOWN_KEYS = {
    "DBDESTDB", "DBCONNECTDB", "DBRECREATESCRIPT", "DBBACKUPFILE", "DBBACKUPTYPE", "DBRESTOREJOBCOUNT",
    "DBCREATEONRESTORE", "DBUPDATESTARTNUMBER", "DBUPDATEENDNUMBER", "DBPREUPDATESCRIPTS", "DBPOSTUPDATESCRIPTS",
    "DBVERSIONTABLEFORMATS", "DBVERSIONTABLEOUTPUTFOLDER", "DBVERSIONTABLEFILENAME", "DBDIFFTOOL",
    "DBADHOCDIRECTORY", "DBPSQLFILE", "DBPGRESTOREFILE", "DBPRODENVIRONMENT", "DBTESTSDIR", "DBOPERATIONS",
    "DBPSQLVARS", "DEBEESCRIPTS", "DEBEEFEATURES", "DEBEEUPDATECHECK", "DEBEEUPDATEURL", "DEBEEBASEENV",
    "DBINVESTIGATIONS", "DBINVESTIGATIONRUNSDIRECTORY",
}
OPERATIONS = {"recreateDatabase", "restoreDatabase", "updateDatabase", "preUpdateScripts", "postUpdateScripts",
              "prepareVersionTable", "execSql", "runTests", "fullService", "updateDebee", "checkProject",
              "investigate"}
ON_VALUES = ("true", "1", "on", "yes")
SEVERITIES = ("ERROR", "WARNING", "NOTE")
TRANSACTION_STATEMENT = re.compile(r"^\s*(set\s+(local\s+)?search_path\b|begin\s*;|commit\s*;|rollback\s*;|"
                                   r"start\s+transaction\b)", re.IGNORECASE)
VERSION_LINE = re.compile(r"^\s+v(\S+?)(?::(\S+))?\s+\d+ changes?\b")


class Report:
    def __init__(self, color):
        self.color = color
        self.findings = {}  # location -> [(severity, message)]
        self.order = []

    def add(self, location, severity, message):
        if location not in self.findings:
            self.findings[location] = []
            self.order.append(location)
        if (severity, message) not in self.findings[location]:
            self.findings[location].append((severity, message))

    def count(self, severity):
        return sum(1 for items in self.findings.values() for s, _ in items if s == severity)

    def paint(self, severity, text):
        codes = {"ERROR": "0;31", "WARNING": "1;33"}
        return "\033[" + codes[severity] + "m" + text + "\033[0m" if self.color and severity in codes else text

    def print(self, header):
        print(header)
        for location in self.order:
            items = sorted(self.findings[location], key=lambda item: SEVERITIES.index(item[0]))
            print("")
            print(location)
            for severity, message in items:
                print("  " + self.paint(severity, severity.ljust(8)) + " " + message)
        errors, warnings, notes = (self.count(s) for s in SEVERITIES)
        print("")
        summary = "Summary: %d error%s, %d warning%s, %d note%s" % (
            errors, "" if errors == 1 else "s", warnings, "" if warnings == 1 else "s", notes, "" if notes == 1 else "s")
        print(self.paint("ERROR" if errors else "WARNING" if warnings else "NOTE", summary))


# --- env files ----------------------------------------------------------------------------------

def read_env_file(path):
    """{key: value} with debee's rules: split at the first =, trim, remove one pair of matching quotes"""
    values = {}
    for line in Path(path).read_text(encoding="utf-8-sig", errors="replace").splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        key, value = key.strip(), value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
            value = value[1:-1]
        if key:
            values[key] = value
    return values


def env_file_names(name):
    return ("debee.%s.env" % name, ".debee.%s.env" % name) if name else ("debee.env", ".debee.env")


def env_chain(env_file):
    """[files root first] or an error message (loop, missing base)"""
    chain = [env_file]
    while True:
        base = read_env_file(chain[-1]).get("DEBEEBASEENV", "")
        if not base:
            return list(reversed(chain)), None
        if base in chain:
            return None, "DEBEEBASEENV loop: " + " -> ".join(chain + [base])
        if not Path(base).is_file():
            return None, "DEBEEBASEENV names %s, which does not exist" % base
        chain.append(base)


def discover_environments():
    names = set()
    for path in Path(".").iterdir():
        match = re.match(r"^\.?debee(?:\.(.+))?\.env$", path.name)
        if path.is_file() and match:
            names.add(match.group(1) or "")
    return sorted(names)


def script_list(value):
    return [item.strip() for item in (value or "").split(";") if item.strip()]


def referenced_scripts():
    """Every script any env file of the folder names (recreate, pre- and post-update), as project paths"""
    referenced = set()
    for path in Path(".").iterdir():
        if path.is_file() and re.match(r"^\.?debee(?:\..+)?\.env$", path.name):
            values = read_env_file(path)
            for script in [values.get("DBRECREATESCRIPT", "")] + script_list(values.get("DBPREUPDATESCRIPTS")) +                     script_list(values.get("DBPOSTUPDATESCRIPTS")):
                if script:
                    referenced.add(Path(script).as_posix().lstrip("./"))
    return referenced


# --- git ------------------------------------------------------------------------------------------

def git(*args):
    try:
        result = subprocess.run(["git"] + list(args), stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                universal_newlines=True, encoding="utf-8", errors="replace")
    except OSError:
        return None
    return result


def in_git_repository():
    result = git("rev-parse", "--is-inside-work-tree")
    return result is not None and result.returncode == 0 and result.stdout.strip() == "true"


def is_tracked(path):
    result = git("ls-files", "--error-unmatch", "--", path)
    return result is not None and result.returncode == 0


def is_ignored(path):
    result = git("check-ignore", "-q", "--", path)
    return result is not None and result.returncode == 0


def last_commit_time(*paths):
    result = git("log", "-1", "--format=%ct", "--", *paths)
    if result is None or result.returncode != 0 or not result.stdout.strip():
        return None
    return int(result.stdout.strip())


# --- checks ---------------------------------------------------------------------------------------

def check_environment(report, name, use_git, migration_numbers):
    """One environment: its committed file with the DEBEEBASEENV chain, then its local file."""
    env_file, local_file = env_file_names(name)
    label = "-e " + name if name else "default"
    values, sources = {}, {}
    if not Path(env_file).is_file():
        report.add(local_file, "ERROR", "%s has no %s, so a run with %s stops ('Could not find %s')"
                   % (local_file, env_file, label, env_file))
        files = [local_file]
    else:
        chain, problem = env_chain(env_file)
        if problem:
            report.add(env_file, "ERROR", problem)
            return None
        files = chain + ([local_file] if Path(local_file).is_file() else [])
    for path in files:
        for key, value in read_env_file(path).items():
            values[key] = value
            sources[key] = path

    for path in files:
        local = Path(path).name.startswith(".")
        if use_git:
            tracked = is_tracked(path)
            if local and tracked:
                report.add(path, "ERROR", "a local file is committed: it is meant for passwords and machine paths")
            elif not tracked and not is_ignored(path):
                report.add(path, "ERROR" if local else "WARNING",
                           "neither committed nor ignored by git: add %s to .gitignore" % path if local else
                           "neither committed nor ignored by git: commit it (or rename it to .%s if it is local)" % path)
            if tracked:
                for key, value in read_env_file(path).items():
                    if "PASSWORD" in key.upper() and value:
                        report.add(path, "ERROR", "%s is set in a file git tracks: move it to the local .debee*.env "
                                                  "and change the password (git history keeps it)" % key)

    psql_vars = {item.strip() for item in values.get("DBPSQLVARS", "").split(";") if item.strip()}
    scripts = [values.get("DBRECREATESCRIPT", "")] + script_list(values.get("DBPREUPDATESCRIPTS")) + \
        script_list(values.get("DBPOSTUPDATESCRIPTS"))
    script_text = ""
    for script in scripts:
        if script and Path(script).is_file():
            script_text += Path(script).read_text(encoding="utf-8", errors="replace")
    for key, source in sources.items():
        upper = key.upper()
        if upper.startswith("PG") or key in KNOWN_KEYS or key in psql_vars or key in script_text:
            continue
        if upper.startswith("DB") or upper.startswith("DEBEE"):
            report.add(source, "WARNING", "unknown setting %s: a typo? (debee does not use it, no DBPSQLVARS entry "
                                          "and no script reads it)" % key)

    if not values.get("DBDESTDB"):
        report.add(sources.get("DBDESTDB", files[0]), "ERROR", "DBDESTDB is empty (%s): most operations need it" % label)
    for key in ("DBRECREATESCRIPT",):
        if values.get(key) and not Path(values[key]).is_file():
            report.add(sources[key], "ERROR", "%s names %s, which does not exist" % (key, values[key]))
    for key in ("DBPREUPDATESCRIPTS", "DBPOSTUPDATESCRIPTS", "DBINVESTIGATIONS"):
        for script in script_list(values.get(key)):
            if not Path(script).is_file():
                report.add(sources[key], "ERROR", "%s names %s, which does not exist" % (key, script))
    for key in ("DBTESTSDIR", "DBADHOCDIRECTORY"):
        if values.get(key) and not Path(values[key]).is_dir():
            report.add(sources[key], "WARNING", "%s names the folder %s, which does not exist" % (key, values[key]))
    if values.get("DBBACKUPFILE") and not Path(values["DBBACKUPFILE"]).exists():
        report.add(sources["DBBACKUPFILE"], "NOTE", "DBBACKUPFILE %s is not on this machine (%s)"
                   % (values["DBBACKUPFILE"], label))
    for operation in [item.strip() for item in values.get("DBOPERATIONS", "").split(",") if item.strip()]:
        if operation not in OPERATIONS:
            report.add(sources["DBOPERATIONS"], "ERROR", "DBOPERATIONS: unknown operation %s" % operation)
    if values.get("DBPRODENVIRONMENT", "").strip().lower() in ON_VALUES and values.get("DBRECREATESCRIPT"):
        report.add(sources["DBRECREATESCRIPT"], "WARNING", "a production environment with a recreate script: "
                                                           "fullService would drop the production database")
    for key in ("DBUPDATESTARTNUMBER", "DBUPDATEENDNUMBER"):
        value = values.get(key, "").strip()
        if not value:
            continue
        if not value.isdigit():
            report.add(sources[key], "ERROR", "%s=%s is not a number" % (key, value))
        elif key == "DBUPDATESTARTNUMBER" and migration_numbers and int(value) > max(migration_numbers):
            report.add(sources[key], "WARNING", "DBUPDATESTARTNUMBER=%s is above the newest migration (%03d): "
                                                "updateDatabase runs nothing (DBOPERATIONS names the steps instead)"
                       % (value, max(migration_numbers)))
    return values


def check_migrations(report, migration_numbers):
    location = "migrations"
    referenced = referenced_scripts()
    for path in sorted(Path(".").iterdir()):
        name = path.name
        if not path.is_file() or not name.lower().endswith(".sql") or not name[:1].isdigit():
            continue
        if MIGRATION_PATTERN.match(name) or name in referenced:
            continue
        report.add(location, "WARNING", "%s looks like a migration but is not NNN_*.sql, so it never runs "
                                        "(and no env file names it)" % name)
    numbers = sorted(set(migration_numbers))
    missing = [n for n in range(numbers[0], numbers[-1] + 1) if n not in numbers] if numbers else []
    if missing:
        ranges, start = [], missing[0]
        for previous, current in zip(missing, missing[1:] + [None]):
            if current != previous + 1:
                ranges.append("%03d" % start if start == previous else "%03d-%03d" % (start, previous))
                start = current
        report.add(location, "NOTE", "numbers without a migration: " + ", ".join(ranges))


def run_extractor(report, environment_values):
    """extract-db-objects.py --versions with the environment's settings: its warnings and the versions"""
    if not Path("extract-db-objects.py").is_file():
        return None
    env = dict(os.environ)
    env.update(environment_values or {})
    env["DBDIFFTOOL"] = ""
    try:
        result = subprocess.run([sys.executable, "extract-db-objects.py", "--versions"], stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, env=env, universal_newlines=True, encoding="utf-8",
                                errors="replace")
    except OSError as error:
        report.add("object history", "WARNING", "extract-db-objects.py did not run: %s" % error)
        return None
    for line in result.stderr.splitlines():
        if line.startswith("Warning:"):
            report.add("object history", "WARNING", line[len("Warning:"):].strip())
        elif line.startswith("Error:"):
            report.add("object history", "ERROR", line[len("Error:"):].strip())
    versions = []
    for line in result.stdout.splitlines():
        match = VERSION_LINE.match(line)
        if match:
            versions.append((match.group(2) or "main", match.group(1)))
    return versions


def check_version_table(report, values, use_git):
    folder = values.get("DBVERSIONTABLEOUTPUTFOLDER") or "."
    base = values.get("DBVERSIONTABLEFILENAME") or "db-objects"
    newest = last_commit_time("[0-9][0-9][0-9]_*.sql") if use_git else None
    for extension in ("json", "md", "csv", "html"):
        path = (Path(folder) / ("%s.%s" % (base, extension))).as_posix()
        if not Path(path).is_file() or not use_git or not is_tracked(path):
            continue
        committed = last_commit_time(path)
        if newest and committed and committed < newest:
            report.add("object history", "WARNING", "%s was committed before the newest migration: regenerate it "
                                                     "with prepareVersionTable (or stop committing it)" % path)


def suite_isolation(defaults, manifest):
    return manifest.get("isolation", defaults.get("isolation", "none"))


def name_matches(name, pattern):
    if any(c in pattern for c in "*?["):
        return fnmatch.fnmatchcase(name, pattern)
    return pattern in name


def check_tests(report, tests_dir):
    location = "tests (%s)" % tests_dir
    if not Path(tests_dir).is_dir():
        return
    config = {}
    if (Path(tests_dir) / "tests.json").is_file():
        try:
            config = json.loads((Path(tests_dir) / "tests.json").read_text(encoding="utf-8"))
        except ValueError as error:
            report.add(location, "ERROR", "tests.json is not valid JSON: %s" % error)
    defaults = config.get("defaults", {}) if isinstance(config.get("defaults"), dict) else {}
    groups = config.get("groups", {}) if isinstance(config.get("groups"), dict) else {}
    items = sorted(p.name for p in Path(tests_dir).iterdir()
                   if p.name.startswith("test_") and (p.is_dir() or p.name.endswith(".sql")))

    for setup in defaults.get("setup", []) or []:
        if not (Path(tests_dir) / setup).is_file():
            report.add(location, "ERROR", "tests.json defaults: setup file %s does not exist" % setup)
    for name in config.get("order", []) or []:
        if name not in items:
            report.add(location, "WARNING", "tests.json order names %s, which does not exist" % name)
    grouped = set()
    for group, terms in groups.items():
        for term in terms if isinstance(terms, list) else []:
            term = term.strip()
            negated = term.startswith("!")
            term = term.lstrip("!").strip()
            if term.startswith("@"):
                if term[1:] not in groups:
                    report.add(location, "ERROR", "group %s: @%s is not a group" % (group, term[1:]))
                continue
            suite_term = term.split("/", 1)[0]
            hits = [item for item in items if item == suite_term] or \
                [item for item in items if name_matches(item, suite_term)]
            if not hits:
                report.add(location, "WARNING", "group %s: %s matches no test" % (group, term))
            elif not negated:
                grouped.update(hits)
    ungrouped = [item for item in items if item not in grouped]
    if groups and ungrouped:
        report.add(location, "NOTE", "in no group (only 'all' runs them): " + ", ".join(ungrouped))

    for item in items:
        suite = Path(tests_dir) / item
        if not suite.is_dir():
            continue
        manifest = {}
        if (suite / "test.json").is_file():
            try:
                manifest = json.loads((suite / "test.json").read_text(encoding="utf-8"))
            except ValueError as error:
                report.add(location, "ERROR", "%s/test.json is not valid JSON: %s" % (item, error))
        for setup in manifest.get("setup", []) or []:
            if not (Path(tests_dir) / setup).is_file():
                report.add(location, "ERROR", "%s: setup file %s does not exist" % (item, setup))
        transaction = suite_isolation(defaults, manifest) == "transaction"
        for path in sorted(suite.iterdir()):
            if not path.is_file() or path.name == "test.json":
                continue
            match = SUITE_FILE_PATTERN.match(path.name)
            if not match:
                report.add(location, "WARNING", "%s/%s is not NNN_*.sql: runTests skips it" % (item, path.name))
                continue
            if not transaction:
                continue
            if int(match.group(1)) >= 900:
                report.add(location, "WARNING", "%s/%s: a cleanup file runs after the rollback and commits; with "
                                                "transaction isolation there is nothing to clean up" % (item, path.name))
            for number, line in enumerate(path.read_text(encoding="utf-8", errors="replace").splitlines(), 1):
                if TRANSACTION_STATEMENT.match(line.split("--", 1)[0]):
                    report.add(location, "WARNING", "%s/%s:%d: %s inside transaction isolation (the runner owns the "
                                                    "transaction and the search_path)" % (item, path.name, number,
                                                                                          line.strip()))


def psql_query(values, sql):
    env = dict(os.environ)
    env.update(values)
    env["PGDATABASE"] = values.get("DBDESTDB", "")
    psql = values.get("DBPSQLFILE") or "psql"
    try:
        result = subprocess.run([psql, "-X", "-A", "-t", "-q", "-v", "ON_ERROR_STOP=1", "-c", sql],
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, universal_newlines=True,
                                encoding="utf-8", errors="replace")
    except OSError as error:
        return None, str(error)
    if result.returncode != 0:
        return None, (result.stderr.strip().splitlines() or ["psql exit %d" % result.returncode])[0]
    return result.stdout, None


def check_online(report, name, values, file_versions):
    location = "database (%s)" % ("-e " + name if name else "default")
    if values.get("DBPRODENVIRONMENT", "").strip().lower() in ON_VALUES:
        print("checkProject: connecting read-only to a production environment (%s)" % values.get("DBDESTDB", ""))
    output, error = psql_query(values, "select current_setting('server_version_num')")
    if error:
        report.add(location, "ERROR", "cannot connect to %s: %s" % (values.get("DBDESTDB", ""), error))
        return
    version = int(output.strip() or 0)
    if version < 130000:
        report.add(location, "WARNING", "PostgreSQL %d: the runTests helpers need 13+" % version)
    output, error = psql_query(values, "select coalesce(json_agg(json_build_array(component, version, "
                                       "execution_finished is not null)), '[]') from __version")
    if error or file_versions is None:
        return
    applied = {(row[0], row[1]): row[2] for row in json.loads(output.strip() or "[]")}
    unfinished = ["%s (%s)" % (v, c) for (c, v), finished in applied.items() if not finished]
    if unfinished:
        report.add(location, "WARNING", "started but never finished (stop_version_update): " + ", ".join(unfinished))
    pending = ["v%s%s" % (v, "" if c == "main" else ":" + c) for c, v in file_versions if (c, v) not in applied]
    if pending:
        report.add(location, "NOTE", "%d version%s in the files not applied here: %s" % (
            len(pending), "" if len(pending) == 1 else "s", ", ".join(pending[:10]) + (" ..." if len(pending) > 10 else "")))


def main(argv=None):
    parser = argparse.ArgumentParser(prog="checkProject")
    parser.add_argument("--environment", default="")
    parser.add_argument("--online", action="store_true")
    parser.add_argument("--no-color", action="store_true")
    arguments = parser.parse_args(argv)
    color = sys.stdout.isatty() and not arguments.no_color and not os.environ.get("NO_COLOR")
    report = Report(color)
    use_git = in_git_repository()

    migration_numbers = [int(MIGRATION_PATTERN.match(p.name).group(1)) for p in Path(".").iterdir()
                         if p.is_file() and MIGRATION_PATTERN.match(p.name)]
    names = [arguments.environment] if arguments.environment else discover_environments()
    selected_values = None
    runs_directories = set()
    for name in names:
        values = check_environment(report, name, use_git, migration_numbers)
        runs_directories.add((values or {}).get("DBINVESTIGATIONRUNSDIRECTORY") or "investigations/runs")
        if name == arguments.environment:
            selected_values = values
    for runs in sorted(runs_directories):
        if use_git and Path(runs).is_dir() and not is_ignored(runs):
            report.add(runs, "WARNING", "investigation runs are not ignored by git: they hold query results, "
                                        "possibly from production (add %s/ to .gitignore)" % runs.rstrip("/"))
    if not arguments.environment and "" not in names:
        report.add("environments", "WARNING", "no debee.env: a run without -e stops")
    check_migrations(report, migration_numbers)
    file_versions = run_extractor(report, selected_values)
    if selected_values is not None:
        check_version_table(report, selected_values, use_git)
        check_tests(report, selected_values.get("DBTESTSDIR") or "tests")
        if arguments.online:
            check_online(report, arguments.environment, selected_values, file_versions)
    if not use_git:
        report.add("project", "NOTE", "not a git repository (or no git): the checks of committed files were skipped")

    header = "checkProject: %d environment%s, %d migrations%s" % (
        len(names), "" if len(names) == 1 else "s", len(migration_numbers),
        ", online: " + ("-e " + arguments.environment if arguments.environment else "default") if arguments.online else "")
    report.print(header)
    return 1 if report.count("ERROR") else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
'@

# investigate: runs investigation files, run with Python by Invoke-Investigate.
# Keep byte-identical with DEBEE_INVESTIGATE_PY in debee.py and debee.sh.
$DebeeInvestigatePy = @'
# debee investigate: runs the steps of investigation files and stores the results (Python 3.7+, standard library only)
# Keep byte-identical with DEBEE_INVESTIGATE_PY in debee.py, debee.sh and debee.ps1.
#   [--file PATH ...] [--param NAME=VALUE ...] [-v NAME=VALUE ...] [--allow-writes] [--environment NAME]
#   [--debee-version X] [--no-color]
# Connection: PG* with DBDESTDB and DBPSQLFILE from the process environment (the orchestrator loaded the env
# files). Without --file: the files in DBINVESTIGATIONS. Results: DBINVESTIGATIONRUNSDIRECTORY (default
# investigations/runs)/<file stem>/<YYYY-MM-DD_HHMMSS>_<environment>/ and a zip next to it. Each step runs in its
# own psql session, read-only unless it is marked writes (those run only with --allow-writes). Exit 1 when a step
# failed or the run stopped, 2 when a file cannot be used, 130 when interrupted (the results so far are stored).
import argparse
import csv
import datetime
import hashlib
import io
import json
import os
import mmap
import re
import secrets
import socket
import statistics
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

FORMAT_VERSION = 1
DEFAULTS = {"timeout": "5min", "lock-timeout": "5s", "rows": 200, "foreach-max": 100}
FOREACH_LIST = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)\s+in\s+(.*?)(?:\s+max=(\S+))?$")
DIRECTIVE = re.compile(r"^\s*--\s*debee:([a-z-]+)(?:[ \t]+(.*?))?\s*$")
# what looks like a directive but isn't one (-- debee: step, -- debee:Step) would silently join the step above
LOOSE_DIRECTIVE = re.compile(r"^\s*--\s*debee\s*:", re.IGNORECASE)
TRAILING_COMMENT = re.compile(r"\s+--(\s.*)?$")
STEP_NAME = re.compile(r"^[A-Za-z0-9_.-]+$")
PARAM_NAME = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
DURATION = re.compile(r"^\d+(ms|s|min|h)?$")
FILE_DIRECTIVES = ("investigation", "description", "param", "timeout", "lock-timeout", "rows", "mask", "on-error",
                   "on-bad")
# a step's settings: on the step line (repeat=3 metric) or each on a line of its own under it (-- debee:repeat 3);
# description, timeout, rows and mask before the first step are the file's
STEP_SETTINGS = ("description", "explain", "repeat", "metric", "writes", "required", "timeout", "rows", "mask",
                 "expect")
THRESHOLD = re.compile(r"^(warn|bad)(<=|>=|!=|<|>|=)(-?\d+(?:\.\d+)?)([A-Za-z%]*)$")
UNITS = {"": 1, "%": 1, "ms": 1, "s": 1000, "min": 60000, "h": 3600000,
         "b": 1, "kb": 1024, "mb": 1024 ** 2, "gb": 1024 ** 3, "tb": 1024 ** 4}
COMPARE = {"<": lambda a, b: a < b, "<=": lambda a, b: a <= b, ">": lambda a, b: a > b, ">=": lambda a, b: a >= b,
           "=": lambda a, b: a == b, "!=": lambda a, b: a != b}
RUN_MARK = re.compile(r"^@@debee:run (\d+)@@$")
END_MARK = "@@debee:end@@"
TIME_LINE = re.compile(r"^Time: ([0-9.,]+) ms")
# psql's footer "(N rows)" (any language); it only ends a result set when N is the number of rows read
FOOTER = re.compile(rb"\((\d+) [^()\r\n]{1,40}\)\r?(?:\n|$)")
COMMAND_TAG = re.compile(r"^([A-Z]+)(?: [A-Z]+)*(?: \d+)*$")
TAG_WORDS = {"ABORT", "ALTER", "ANALYZE", "BEGIN", "CALL", "CHECKPOINT", "CLOSE", "CLUSTER", "COMMENT", "COMMIT",
             "COPY", "CREATE", "DEALLOCATE", "DECLARE", "DELETE", "DISCARD", "DO", "DROP", "END", "EXECUTE", "FETCH",
             "GRANT", "IMPORT", "INSERT", "LISTEN", "LOAD", "LOCK", "MERGE", "MOVE", "NOTIFY", "PREPARE", "REASSIGN",
             "REFRESH", "REINDEX", "RELEASE", "RESET", "REVOKE", "ROLLBACK", "SAVEPOINT", "SECURITY", "SELECT", "SET",
             "START", "TRUNCATE", "UNLISTEN", "UPDATE", "VACUUM"}
PSQL_LOCATION = re.compile(r"^psql:[^\n]*?:(\d+): ")
SQLSTATE = re.compile(r"^(\w+):  ([0-9A-Z]{5}): ")
KEPT_MESSAGES, KEPT_OUTPUT = 200, 200
DOLLAR_TAG = re.compile(r"\$(?:[A-Za-z_][A-Za-z0-9_]*)?\$")
WORD = re.compile(r"[A-Za-z_][A-Za-z0-9_$]*")
META = re.compile(r"\\([A-Za-z_!?]+|\\)?")
SENDS_QUERY = ("g", "gx", "gset", "gexec", "gdesc", "crosstabview", "watch")
NOT_READ_ONLY_META = {"c": "opens a session outside the read-only transaction",
                      "connect": "opens a session outside the read-only transaction",
                      "gexec": "runs statements that are not checked", "i": "runs a file that is not checked",
                      "include": "runs a file that is not checked", "ir": "runs a file that is not checked",
                      "include_relative": "runs a file that is not checked"}
# meta-commands that start a program on the machine running the investigation (rejected in every step)
PROGRAM_META = {"!": "runs a shell command", "e": "opens an editor", "edit": "opens an editor",
                "ef": "opens an editor", "ev": "opens an editor"}
PIPE_META = ("o", "out", "g", "gx", "w", "write")
PIPE = re.compile(r"(?:^|[\s)])\|")
SETTINGS = ("shared_buffers", "effective_cache_size", "work_mem", "maintenance_work_mem", "random_page_cost",
            "seq_page_cost", "effective_io_concurrency", "default_statistics_target", "max_parallel_workers_per_gather",
            "max_parallel_workers", "max_worker_processes", "max_connections", "jit", "autovacuum", "track_io_timing",
            "shared_preload_libraries", "server_encoding", "TimeZone")
CONTEXT_SQL = """select json_build_object(
  'server_version', current_setting('server_version'),
  'server_version_num', current_setting('server_version_num')::int,
  'database', current_database(), 'user', current_user,
  'server_address', host(inet_server_addr()), 'server_port', inet_server_port(),
  'database_size_bytes', pg_database_size(current_database()),
  'server_started', pg_postmaster_start_time(), 'server_now', now(),
  'stats_reset', (select stats_reset from pg_stat_database where datname = current_database()),
  'settings', (select json_object_agg(name, current_setting(name) order by name) from pg_settings
               where name in (%s)),
  'extensions', (select json_object_agg(extname, extversion order by extname) from pg_extension),
  'version_table', to_regclass('__version') is not null)""" % ", ".join("'%s'" % name for name in SETTINGS)
VERSION_SQL = """select json_build_object('component', component, 'version', version, 'title', title,
  'started', execution_started, 'finished', execution_finished)
from __version order by execution_started desc, version_id desc limit 1"""


class InvestigationError(Exception):
    """The file cannot be used: nothing runs"""


class LoopError(Exception):
    """A loop has no rows to run: its loop query failed (result: that query's step result) or its rows can't be used"""
    def __init__(self, message, result=None):
        Exception.__init__(self, message)
        self.result = result


class Part:
    """SQL of the file: the preamble (the SQL before the first step), a loop query or a step"""
    def __init__(self, name="", line=0):
        self.name, self.line = name, line
        self.lines = []  # (file line, text)
        self.open_statement = False  # the last statement has no ';' (set by check_sql)
        self.writes = False

    def describe(self):
        return "the SQL before the first step"

    def check(self, has_sql, path):
        """Raises InvestigationError when the part's SQL doesn't fit it (called by check_sql)"""

    def text(self):
        return "\n".join(text for _, text in self.lines).strip("\n")

    def sql(self):
        """The SQL lines with a closing ';' (psql would join an unterminated statement with what follows)"""
        lines = [text for _, text in self.lines]
        while lines and not lines[-1].strip():
            lines.pop()
        return lines + [";"] if self.open_statement else lines


class Step(Part):
    def __init__(self, number, name, line):
        Part.__init__(self, name, line)
        self.number = number
        self.explain = None  # "analyze" / "plan"
        self.repeat, self.metric, self.required = 1, False, False
        self.timeout = self.rows = None
        self.mask = []
        self.loop = None
        self.description = []
        self.expects = []  # {"metric", "rule", "thresholds": [{"level", "op", "value"}]}
        self.settings = set()  # the settings given, each once (description and expect repeat)

    def describe(self):
        return "step %s" % self.name

    def check(self, has_sql, path):
        if not has_sql:
            raise InvestigationError("%s:%d: step %s has no SQL" % (path, self.line, self.name))

    @classmethod
    def for_loop_query(cls, loop):
        """The loop query run like a step (number 0): read-only, every row up to one more than max"""
        step = cls(0, loop.label(), loop.line)
        step.lines, step.open_statement, step.rows = loop.lines, loop.open_statement, loop.max + 1
        return step


class Loop(Part):
    """-- debee:foreach [name] [max=N]: the SQL up to the first step is the loop query; or
    -- debee:foreach column in a, b, c / in :param. The steps up to -- debee:end run once per row, the row's columns
    as psql variables."""
    def __init__(self, name, line):
        Part.__init__(self, name, line)
        self.column = self.values = self.param = None
        self.max = DEFAULTS["foreach-max"]
        self.steps = []

    def label(self):
        return "foreach" + (" " + self.name if self.name else "")

    def describe(self):
        return "the loop query of " + self.label()

    def check(self, has_sql, path):
        if has_sql and self.column:
            raise InvestigationError("%s:%d: %s: a list (in ...) or a loop query, not both"
                                     % (path, self.line, self.label()))
        if not has_sql and not self.column:
            raise InvestigationError("%s:%d: %s needs a loop query (the SQL up to its first step) or "
                                     "'column in a, b, c'" % (path, self.line, self.label()))


class Investigation:
    def __init__(self, path, sha256):
        self.path, self.sha256 = path, sha256
        self.title = path.stem
        self.description = []
        self.params = {}  # name -> value, in file order
        self.timeout, self.lock_timeout, self.rows = DEFAULTS["timeout"], DEFAULTS["lock-timeout"], DEFAULTS["rows"]
        self.mask = []
        self.on_error = "continue"
        self.on_bad = "report"  # fail: a bad check fails the run
        self.preamble = Part()  # run at the start of every step
        self.steps = []  # every step, in file order
        self.items = []  # what runs: Step or Loop (whose steps run per row)

    def loops(self):
        return [item for item in self.items if isinstance(item, Loop)]

    def kept_rows(self, step):
        return self.rows if step.rows is None else step.rows


def split_names(value):
    """Column names: separated by commas and / or spaces"""
    return [item.strip() for item in re.split(r"[,\s]+", value or "") if item.strip()]


def split_values(value):
    """A loop's list (foreach col in a, b / a parameter's value): separated by commas"""
    return [item.strip() for item in (value or "").split(",") if item.strip()]


def plural(count, word):
    return "%d %s%s" % (count, word, "" if count == 1 else "s")


def parse_duration(value, where):
    value = value.strip()
    if not DURATION.match(value):
        raise InvestigationError("%s: %r is not a duration (30s, 500ms, 5min, 1h, 0 = none)" % (where, value))
    return value


def parse_count(value, where, minimum):
    if not re.match(r"^\d+$", value.strip()) or int(value) < minimum:
        raise InvestigationError("%s: %r must be a number >= %d" % (where, value, minimum))
    return int(value)


def parse_expect(value, where):
    """-- debee:expect <metric> warn<99 bad<95 ...: each threshold one token, the level, an operator and a value
    with an optional unit"""
    tokens = value.split()
    if len(tokens) < 2:
        raise InvestigationError("%s: -- debee:expect <metric> <thresholds> (warn>50ms bad>200ms, bad<95, bad=0)" % where)
    thresholds = []
    for token in tokens[1:]:
        match = THRESHOLD.match(token)
        if not match or match.group(4).lower() not in UNITS:
            raise InvestigationError("%s: expect %s: %r is not a threshold: warn or bad, < <= > >= = !=, a number "
                                     "and a unit (ms s min h B kB MB GB TB), no spaces: warn>50ms bad<95 bad=0"
                                     % (where, tokens[0], token))
        thresholds.append({"level": match.group(1), "op": match.group(2),
                           "value": as_number(match.group(3)) * UNITS[match.group(4).lower()]})
    return {"metric": tokens[0], "rule": " ".join(tokens[1:]), "thresholds": thresholds}


def set_step_option(step, key, value, where, shown):
    """One setting of a step: from the step line (repeat=3, metric) or from a line of its own under it
    (-- debee:repeat 3, -- debee:metric); shown is how it was written, for the messages"""
    if key in step.settings and key not in ("description", "expect"):
        raise InvestigationError("%s: step %s has %s twice" % (where, step.name, key))
    step.settings.add(key)
    if key == "explain":
        if value not in ("", "plan"):
            raise InvestigationError("%s: explain or explain=plan, not %s" % (where, shown))
        step.explain = "plan" if value else "analyze"
    elif key == "repeat":
        step.repeat = parse_count(value, where + " repeat", 1)
    elif key in ("metric", "writes", "required"):
        if value:
            raise InvestigationError("%s: %s takes no value, not %s" % (where, key, shown))
        setattr(step, key, True)
    elif key == "timeout" and value:
        step.timeout = parse_duration(value, where + " timeout")
    elif key == "rows" and value:
        step.rows = parse_count(value, where + " rows", 0)
    elif key == "mask" and value:
        step.mask += split_names(value)
    elif key == "description":
        step.description.append(value)
    elif key == "expect":
        expect = parse_expect(value, where)
        if any(item["metric"] == expect["metric"] for item in step.expects):
            raise InvestigationError("%s: step %s expects %s twice" % (where, step.name, expect["metric"]))
        step.expects.append(expect)
    else:
        raise InvestigationError("%s: %s needs a value" % (where, shown))


def parse_step_options(step, tokens, where):
    """The options on the step line itself: -- debee:step NAME repeat=3 metric (the short form)"""
    for token in tokens:
        key, _, value = token.partition("=")
        if key not in STEP_SETTINGS or key in ("description", "expect"):
            raise InvestigationError("%s: unknown step option %r (explain, explain=plan, repeat=N, metric, writes, "
                                     "required, timeout=, rows=, mask=; expect and description go on lines of their "
                                     "own: -- debee:expect ...)" % (where, token))
        set_step_option(step, key, value, where, token)


def parse_foreach(value, where, params):
    """-- debee:foreach [name] [max=N] / column in a, b / column in :param"""
    listed = FOREACH_LIST.match(value)
    if not listed:
        tokens = value.split()
        loop = Loop("", 0)
        if tokens and not tokens[0].startswith("max="):
            if not STEP_NAME.match(tokens[0]):
                raise InvestigationError("%s: foreach name: letters, digits, _ . -" % where)
            loop.name, tokens = tokens[0], tokens[1:]
        options = tokens
    else:
        loop = Loop(listed.group(1), 0)
        loop.column, source = listed.group(1), listed.group(2).strip()
        options = ["max=" + listed.group(3)] if listed.group(3) else []
        if source.startswith(":"):
            loop.param = source[1:]
            if loop.param not in params:
                raise InvestigationError("%s: foreach ... in :%s: no -- debee:param %s" % (where, loop.param, loop.param))
        else:
            loop.values = split_values(source)
            if not loop.values:
                raise InvestigationError("%s: foreach %s in: no values" % (where, loop.column))
    for option in options:
        key, _, option_value = option.partition("=")
        if key != "max" or not option_value:
            raise InvestigationError("%s: unknown foreach option %r (max=N)" % (where, option))
        loop.max = parse_count(option_value, where + " max", 1)
    return loop


def scan_sql(lines):
    """Statements (line, first words), psql meta-commands (line, name, the rest of the line), whether the last
    statement is still open and an unterminated quote / comment (kind, line) -- the way psql's lexer splits the text"""
    statements, metas = [], []
    words, word_line, content = [], None, False
    state, opened, tag, depth = None, None, None, 0
    for number, text in lines:
        i, n = 0, len(text)
        while i < n:
            c = text[i]
            if state in ("quote", "equote", "ident"):
                close = '"' if state == "ident" else "'"
                if state == "equote" and c == "\\":
                    i += 2
                elif c == close and text.startswith(close * 2, i):
                    i += 2
                else:
                    state = None if c == close else state
                    i += 1
                continue
            if state == "dollar":
                end = text.find(tag, i)
                if end < 0:
                    break
                state, i = None, end + len(tag)
                continue
            if state == "comment":
                if text.startswith("/*", i):
                    depth, i = depth + 1, i + 2
                elif text.startswith("*/", i):
                    depth, i = depth - 1, i + 2
                    state = None if depth == 0 else state
                else:
                    i += 1
                continue
            if text.startswith("--", i):
                break
            if text.startswith("/*", i):
                state, opened, depth, i = "comment", number, 1, i + 2
                continue
            after_word = i > 0 and (text[i - 1].isalnum() or text[i - 1] in "_$")
            if c == "'":
                escaped = i > 0 and text[i - 1] in "eE" and not (i > 1 and (text[i - 2].isalnum() or text[i - 2] == "_"))
                state, opened, content, i = "equote" if escaped else "quote", number, True, i + 1
                continue
            if c == '"':
                state, opened, content, i = "ident", number, True, i + 1
                continue
            if c == "$" and not after_word and DOLLAR_TAG.match(text, i):
                tag = DOLLAR_TAG.match(text, i).group(0)
                state, opened, content, i = "dollar", number, True, i + len(tag)
                continue
            if c == "\\":
                meta = META.match(text, i)
                name = meta.group(1) or ""
                metas.append((number, name, text[meta.end():]))
                if name in SENDS_QUERY:
                    if content:
                        statements.append((word_line, words))
                    words, content = [], False
                break  # a meta-command's arguments run to the end of the line
            if c == ";":
                if content:
                    statements.append((word_line, words))
                words, content, i = [], False, i + 1
                continue
            match = WORD.match(text, i) if not after_word else None
            if match:
                if not content:
                    word_line = number
                if len(words) < 8:
                    words.append(match.group(0).lower())
                content, i = True, match.end()
                continue
            if not c.isspace():
                if not content:
                    word_line = number
                content = True
            i += 1
    if content:
        statements.append((word_line, words))
    kinds = {"quote": "quoted string '", "equote": "quoted string E'", "ident": 'quoted identifier "',
             "dollar": "dollar-quoted string %s" % tag, "comment": "/* comment"}
    return {"statements": statements, "metas": metas, "open": content,
            "unterminated": (kinds[state], opened) if state else None}


def read_only_problem(scan):
    """(line, what, why) of the first statement / meta-command that would leave a read-only transaction"""
    for line, words in scan["statements"]:
        w = words + [""] * 8
        if w[0] in ("commit", "end", "abort") or (w[0] == "rollback" and w[1] != "to") or \
                (w[0] == "prepare" and w[1] == "transaction"):
            return line, w[0] if w[0] != "prepare" else "prepare transaction", "ends the read-only transaction"
        if w[0] in ("set", "reset"):
            target = w[2] if w[1] in ("session", "local") else w[1]
            if target in ("default_transaction_read_only", "transaction_read_only", "characteristics"):
                return line, "%s %s" % (w[0], target), "switches the read-only mode"
            if target == "transaction" and "write" in w:
                return line, "set transaction read write", "switches the read-only mode"
    for line, name, _ in scan["metas"]:
        if name in NOT_READ_ONLY_META:
            return line, "\\" + name, NOT_READ_ONLY_META[name]
    return None


def program_problem(scan):
    """(line, what, why) of the first meta-command that would start a program on the machine running the
    investigation: \\!, an editor, output to a pipe, \\copy ... program, a `command` in an argument"""
    for line, name, argument in scan["metas"]:
        if name in PROGRAM_META:
            return line, "\\" + name, PROGRAM_META[name]
        if name in PIPE_META and PIPE.search(argument):
            return line, "\\%s |" % name, "sends output to a shell command"
        if name == "copy" and re.search(r"\bprogram\b", argument, re.IGNORECASE):
            return line, "\\copy ... program", "runs a shell command"
        if "`" in argument:
            return line, "`...` in \\" + name, "runs a shell command"
    return None


def check_sql(investigation):
    """Unterminated quotes / comments anywhere, meta-commands that start programs anywhere, and statements that leave
    the read-only transaction in what is not a step marked writes (the preamble runs in every step) make the file
    unusable"""
    path = investigation.path.as_posix()
    for part in [investigation.preamble] + investigation.loops() + investigation.steps:
        scan = scan_sql(part.lines)
        if scan["unterminated"]:
            kind, line = scan["unterminated"]
            raise InvestigationError("%s:%d: %s: unterminated %s" % (path, line, part.describe(), kind))
        part.open_statement = scan["open"]
        part.check(bool(scan["statements"] or scan["metas"]), path)
        problem = program_problem(scan)
        if problem:
            line, what, why = problem
            raise InvestigationError("%s:%d: %s: %s %s; an investigation doesn't run programs"
                                     % (path, line, part.describe(), what, why))
        problem = None if part.writes else read_only_problem(scan)
        if problem:
            line, what, why = problem
            raise InvestigationError("%s:%d: %s: %s %s; only a step marked writes may do that"
                                     % (path, line, part.describe(), what, why))


def check_after_end(path, end_line, lines):
    """The lines between -- debee:end and the next step or loop: blank lines and comments only"""
    if end_line is None:
        return
    scan = scan_sql(lines)
    found = sorted(item[0] for item in scan["statements"] + scan["metas"])
    if found or scan["unterminated"]:
        line = found[0] if found else scan["unterminated"][1]
        raise InvestigationError("%s:%d: SQL after -- debee:end (line %d) belongs in a step"
                                 % (path.as_posix(), line, end_line))


def parse_investigation(path):
    try:
        data = path.read_bytes()
    except OSError as error:
        raise InvestigationError("%s: %s" % (path.as_posix(), error.strerror or error))
    try:
        text = data.decode("utf-8-sig")
    except UnicodeDecodeError as error:
        raise InvestigationError("%s:%d: not UTF-8; save the file as UTF-8"
                                 % (path.as_posix(), data[:error.start].count(b"\n") + 1))
    investigation = Investigation(path, hashlib.sha256(data).hexdigest())
    names = set()
    loop = None  # the open loop
    current = None  # the step whose setting lines (-- debee:repeat 3) follow
    end_line, after_end = None, []  # the last -- debee:end and the lines after it, up to the next step / loop
    for number, line in enumerate(text.splitlines(), 1):
        where = "%s:%d" % (path.as_posix(), number)
        match = DIRECTIVE.match(line)
        if not match:
            if LOOSE_DIRECTIVE.match(line):
                raise InvestigationError("%s: %r is not a directive (-- debee:name, lower case, no space after the "
                                         "colon)" % (where, line.strip()))
            if end_line is not None:
                after_end.append((number, line))
            elif loop and not loop.steps:
                loop.lines.append((number, line))
            elif investigation.steps:
                investigation.steps[-1].lines.append((number, line))
            else:
                investigation.preamble.lines.append((number, line))
            continue
        name, value = match.group(1), TRAILING_COMMENT.sub("", match.group(2) or "").strip()
        if name in ("step", "foreach"):
            check_after_end(path, end_line, after_end)
            end_line, after_end = None, []
        if name == "step":
            tokens = value.split()
            if not tokens or not STEP_NAME.match(tokens[0]):
                raise InvestigationError("%s: -- debee:step needs a name (letters, digits, _ . -)" % where)
            if tokens[0] in names:
                raise InvestigationError("%s: a second step named %s" % (where, tokens[0]))
            names.add(tokens[0])
            step = Step(len(investigation.steps) + 1, tokens[0], number)
            parse_step_options(step, tokens[1:], where)
            investigation.steps.append(step)
            if loop:
                step.loop = loop
                loop.steps.append(step)
            else:
                investigation.items.append(step)
            current = step
        elif name == "foreach":
            if loop:
                raise InvestigationError("%s: a loop inside the loop of line %d (one level only)" % (where, loop.line))
            loop = parse_foreach(value, where, investigation.params)
            loop.line = number
            investigation.items.append(loop)
            current = None
        elif name == "end":
            if not loop:
                raise InvestigationError("%s: -- debee:end without -- debee:foreach" % where)
            if not loop.steps:
                raise InvestigationError("%s: %s (line %d) has no steps" % (where, loop.label(), loop.line))
            loop, end_line, current = None, number, None
        elif current and name in STEP_SETTINGS:
            set_step_option(current, name, value, where, ("-- debee:%s %s" % (name, value)).strip())
        elif name not in FILE_DIRECTIVES and name not in STEP_SETTINGS:
            raise InvestigationError("%s: unknown directive debee:%s" % (where, name))
        elif name not in FILE_DIRECTIVES or (investigation.items and name in STEP_SETTINGS):
            raise InvestigationError("%s: debee:%s belongs under a -- debee:step (its own lines follow the step line)"
                                     % (where, name))
        elif investigation.items:
            raise InvestigationError("%s: debee:%s belongs before the first step" % (where, name))
        elif name == "investigation":
            investigation.title = value or investigation.title
        elif name == "description":
            investigation.description.append(value)
        elif name == "param":
            param, separator, param_value = value.partition("=")
            param = param.strip()
            if not separator or not PARAM_NAME.match(param):
                raise InvestigationError("%s: -- debee:param name = value" % where)
            investigation.params[param] = param_value.strip()
        elif name == "timeout":
            investigation.timeout = parse_duration(value, where)
        elif name == "lock-timeout":
            investigation.lock_timeout = parse_duration(value, where)
        elif name == "rows":
            investigation.rows = parse_count(value, where, 0)
        elif name == "mask":
            investigation.mask += split_names(value)
        elif name == "on-error":
            if value not in ("continue", "stop"):
                raise InvestigationError("%s: -- debee:on-error continue or stop, not %r" % (where, value))
            investigation.on_error = value
        elif name == "on-bad":
            if value not in ("report", "fail"):
                raise InvestigationError("%s: -- debee:on-bad report or fail, not %r" % (where, value))
            investigation.on_bad = value
    check_after_end(path, end_line, after_end)
    if loop:
        raise InvestigationError("%s:%d: %s without -- debee:end" % (path.as_posix(), loop.line, loop.label()))
    if not investigation.steps:
        raise InvestigationError("%s: no -- debee:step" % path.as_posix())
    check_sql(investigation)
    return investigation


# --------------------------------------------------------------------------- psql

def psql_command():
    return os.environ.get("DBPSQLFILE") or "psql"


def psql_env():
    env = dict(os.environ)
    env["PGDATABASE"] = os.environ.get("DBDESTDB") or os.environ.get("PGDATABASE", "")
    env["PGAPPNAME"] = "debee investigate"
    # the step files are UTF-8 whatever the database's encoding; psql's own texts (Time:, the footer) in English
    env["PGCLIENTENCODING"] = "UTF8"
    env["LC_MESSAGES"], env["LANGUAGE"] = "C", "en"
    env.setdefault("PGCONNECT_TIMEOUT", "10")
    return env


def psql_json(sql):
    try:
        result = subprocess.run([psql_command(), "-X", "-A", "-t", "-q", "-v", "ON_ERROR_STOP=1", "-c", sql],
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                env=psql_env(), universal_newlines=True, encoding="utf-8", errors="replace")
    except OSError as error:
        return None, str(error)
    if result.returncode != 0:
        return None, " ".join(result.stderr.split()) or "psql exit %d" % result.returncode
    return json.loads(result.stdout.strip() or "null"), None


def psql_quote(value):
    """A value for \\set in single quotes: psql's escapes for meta-command arguments, line breaks as \\n / \\r (a
    meta-command ends at the end of its line, the rest would run as SQL)"""
    return "'" + value.replace("\\", "\\\\").replace("'", "\\'").replace("\n", "\\n").replace("\r", "\\r") + "'"


def sql_literal(value):
    return "'" + value.replace("'", "''") + "'"


def build_script(investigation, step, params, server_version_num, marks):
    """The psql file of one step and, per line of it, the line of the investigation file it comes from. Columns are
    separated by NUL (no text value contains it), records and NULL by a random mark of this step."""
    lines, origin = [], []

    def add(text, line=None):
        for part in text.split("\n"):
            lines.append(part)
            origin.append(line)

    add("\\set QUIET on")
    add("\\set VERBOSITY verbose")
    add("\\set FETCH_COUNT 1000")  # psql prints a big result in batches instead of holding all of it
    add("\\pset format unaligned")
    add("\\pset fieldsep_zero")
    add("\\pset recordsep '\\x1e%s\\x1e'" % marks["token"])
    add("\\pset footer on")
    add("\\pset null '\\x02%s'" % marks["token"])
    for name, value in params.items():
        add("\\set %s %s" % (name, psql_quote(value)))
    add("set statement_timeout = %s;" % sql_literal(step.timeout or investigation.timeout))
    add("set lock_timeout = %s;" % sql_literal(investigation.lock_timeout))
    if not step.writes:
        add("set default_transaction_read_only = on;")
        add("begin transaction read only;")
    preamble = investigation.preamble
    for line, text in preamble.lines:
        add(text, line)
    if preamble.open_statement:
        add(";", preamble.lines[-1][0])
    add("\\set QUIET off")
    sql = step.sql()
    if step.explain:
        options = ["analyze", "buffers"] if step.explain == "analyze" else []
        if server_version_num >= 120000:
            options.append("settings")
        prefix = "explain (%s) " % ", ".join(options) if options else "explain "
        sql = [prefix + sql[0]] + sql[1:] if sql else sql
    for run in range(1, step.repeat + 1):
        add("\\echo @@debee:run %d@@" % run)
        add("\\set QUIET on")
        add("\\timing on")
        add("\\set QUIET off")
        first = step.lines[0][0]
        for offset, text in enumerate(sql):
            lines.append(text)
            origin.append(min(first + offset, step.lines[-1][0]))
        add("\\set QUIET on")
        add("\\timing off")
    add("\\echo " + END_MARK)
    if not step.writes:
        add("rollback;")
    return "\n".join(lines) + "\n", origin


def parse_output(data, marks, keep):
    """psql's stdout (bytes or an mmap) -> runs [{"results": [[header, rows, total]], "times", "tags"}], whether the
    end mark was reached, other output lines (at most KEPT_OUTPUT) and their count. Only the first `keep` rows of a
    result set are kept (None: all); the rest are counted."""
    record, null = marks["record"].encode("ascii"), marks["null"]
    runs, current, ended, other, other_count = [], None, False, [], 0
    crlf = False  # psql on Windows writes \r\n for every \n, also inside values: its run mark line ends with \r\n

    def decode(start, end):
        text = data[start:end].decode("utf-8", errors="replace")
        return text.replace("\r\n", "\n") if crlf else text

    position, size = 0, len(data)
    while position < size:
        newline = data.find(b"\n", position)
        newline = size if newline < 0 else newline
        header_end = data.find(record, position, newline)
        if header_end < 0:
            line = data[position:newline].decode("utf-8", errors="replace")
            position = newline + 1
            if RUN_MARK.match(line.rstrip("\r")):
                crlf = line.endswith("\r")
            line = line.rstrip("\r")
            match = RUN_MARK.match(line)
            tag = COMMAND_TAG.match(line)
            if match:
                current = {"results": [], "times": [], "tags": []}
                runs.append(current)
            elif line == END_MARK:
                ended = True
            elif current is not None and TIME_LINE.match(line):
                current["times"].append(float(TIME_LINE.match(line).group(1).replace(",", ".")))
            elif current is not None and tag and tag.group(1) in TAG_WORDS:
                current["tags"].append(line)
            elif line.strip():
                other_count += 1
                if len(other) < KEPT_OUTPUT:
                    other.append(line)
            continue
        # a result set: header, rows, each ended by the record mark, then the footer "(N rows)"
        text = decode(position, header_end)
        header = text.split("\0") if text else []
        position, rows, count = header_end + len(record), [], 0
        while position < size:
            footer = FOOTER.match(data, position)
            if footer and int(footer.group(1)) == count:
                position = footer.end()
                break
            end = data.find(record, position)
            if end < 0:  # psql stopped in the middle of a result
                position = size
                break
            if keep is None or count < keep:
                values = decode(position, end).split("\0")
                rows.append([None if value == null else value for value in values])
            count, position = count + 1, end + len(record)
        if current is not None:
            current["results"].append([header, rows, count])
    return runs, ended, other, other_count


def read_messages(stream, origin, path, preamble_lines):
    """psql's stderr (a binary file) with the lines of the investigation file instead of the temporary file and
    without the SQLSTATE / LOCATION of verbose errors: kept messages (at most KEPT_MESSAGES), their count, and the
    error. ON_ERROR_STOP stops at the first error, so it is the last message psql reports with a line; when that is
    psql's own "connection to server was lost", the FATAL before it (SQLSTATE class 08, 53, 57, 58, XX) is the
    cause."""
    messages, count = [], 0
    last = coded = None
    for raw in stream:
        line = raw.decode("utf-8", errors="replace").rstrip("\r\n")
        if not line.strip() or line.startswith("LOCATION:  "):
            continue
        source = None
        match = PSQL_LOCATION.match(line)
        if match:
            index = int(match.group(1)) - 1
            source = origin[index] if 0 <= index < len(origin) else None
            line = line[match.end():]
        code = SQLSTATE.match(line)
        if code:
            line = line[:code.end(1) + 3] + line[code.end():]
        line = ("%s:%d: " % (path, source) if source else "") + line
        count += 1
        if len(messages) < KEPT_MESSAGES:
            messages.append(line)
        if match:
            last = {"message": line, "sqlstate": code.group(2) if code else None, "line": source}
            if code:
                coded = last
    error = last or {"message": messages[0] if messages else None, "sqlstate": None, "line": None}
    if last and not last["sqlstate"] and coded and coded["sqlstate"][:2] in ("08", "53", "57", "58", "XX"):
        error = coded
    error["preamble"] = error["line"] in preamble_lines
    return messages, count, error


def mask_value(value):
    return None if value is None else "#" + hashlib.sha256(value.encode("utf-8")).hexdigest()[:10]


def mask_row(columns, row, masked):
    """The row with the values of the masked columns (lower-case names) as hashes"""
    return [mask_value(value) if column.lower() in masked else value for column, value in zip(columns, row)]


def as_number(value):
    try:
        return int(value)
    except (TypeError, ValueError):
        pass
    try:
        result = float(value)
    except (TypeError, ValueError):
        return None
    return result if result == result and result not in (float("inf"), float("-inf")) else None


def plan_metrics(plan_lines):
    """Planning / execution time and the top node's buffers (the first Buffers line before Planning:)"""
    metrics, in_tree, buffers_read = {}, True, False
    for line in plan_lines:
        stripped = line.strip()
        if stripped == "Planning:":
            in_tree = False
        for label, key in (("Planning Time:", "planning_ms"), ("Execution Time:", "execution_ms")):
            if stripped.startswith(label):
                metrics[key] = float(stripped[len(label):].split()[0])
        if in_tree and not buffers_read and stripped.startswith("Buffers:"):
            buffers_read, kind = True, "shared"
            for found_kind, name, count in re.findall(r"(shared|local|temp)?\s*(hit|read|dirtied|written)=(\d+)",
                                                      stripped):
                kind = found_kind or kind
                metrics["%s_%s" % (kind, name)] = int(count)
    return metrics


# --------------------------------------------------------------------------- running a step

def new_result(investigation, step, status="ok", error=None):
    return {"number": step.number, "name": step.name, "line": step.line,
            "options": {"explain": step.explain, "repeat": step.repeat, "metric": step.metric, "writes": step.writes,
                        "required": step.required, "timeout": step.timeout or investigation.timeout,
                        "rows": investigation.kept_rows(step)},
            "status": status, "error": error, "messages": [], "files": [], "metrics": {}, "tags": []}


def execute_step(investigation, step, params, variables, server_version_num):
    """Runs the step's psql file: psql's exit code, its messages and error (read_messages), the parsed output
    (parse_output). Output goes to files, so a big result never sits in memory; no stdin, so \\prompt or
    COPY FROM STDIN can't wait."""
    marks = {"token": secrets.token_hex(8)}
    marks["record"], marks["null"] = "\x1e%s\x1e" % marks["token"], "\x02%s" % marks["token"]
    script, origin = build_script(investigation, step, params, server_version_num, marks)
    handle, script_path = tempfile.mkstemp(prefix="debee-investigate-", suffix=".sql")
    try:
        with os.fdopen(handle, "w", encoding="utf-8", newline="\n") as stream:
            stream.write(script)
        command = [psql_command(), "-X", "-v", "ON_ERROR_STOP=1"]
        for name, value in variables:
            command += ["-v", "%s=%s" % (name, value)]
        with tempfile.TemporaryFile() as stdout, tempfile.TemporaryFile() as stderr:
            completed = subprocess.run(command + ["-f", script_path], stdin=subprocess.DEVNULL, stdout=stdout,
                                       stderr=stderr, env=psql_env())
            stderr.seek(0)
            messages, message_count, error = read_messages(
                stderr, origin, investigation.path.as_posix(), {line for line, _ in investigation.preamble.lines})
            output = {"exit_code": completed.returncode, "messages": messages, "message_count": message_count,
                      "error": error, "runs": [], "ended": False, "other": [], "other_count": 0}
            stdout.seek(0, os.SEEK_END)
            if stdout.tell():
                with mmap.mmap(stdout.fileno(), 0, access=mmap.ACCESS_READ) as data:
                    output["runs"], output["ended"], output["other"], output["other_count"] = parse_output(
                        data, marks, None if step.explain else investigation.kept_rows(step))
            return output
    finally:
        try:
            os.remove(script_path)
        except OSError:
            pass


def step_result(investigation, step, output, masking):
    """The result of a step from its psql output, its stored result sets and its plan lines"""
    result = new_result(investigation, step)
    runs = output["runs"]
    result["exit_code"], result["messages"] = output["exit_code"], output["messages"]
    if output["message_count"] > len(output["messages"]):
        result["messages_dropped"] = output["message_count"] - len(output["messages"])
    if output["other"]:
        result["output"], result["output_lines"] = output["other"], output["other_count"]
    failed = output["exit_code"] != 0
    if failed:
        error = output["error"]
        result["status"] = "error"
        result["error"] = error["message"] or "psql exit %d" % output["exit_code"]
        result["sqlstate"], result["error_line"] = error["sqlstate"], error["line"]
        result["error_in_preamble"] = error["preamble"]
        if step.repeat > 1 and runs:
            result["failed_run"] = len(runs)
    elif not output["ended"]:
        result["status"] = "error"
        result["error"] = "the step stopped before its end (\\q, or its output went elsewhere with \\o)"
    times = [sum(run["times"]) for run in runs if run["times"]]
    if failed and runs and len(times) == len(runs):
        times = times[:-1]  # the failed run's time is no measurement
    if times:
        result["runs_ms"] = [round(value, 3) for value in times]
        result["duration_ms"] = round(statistics.median(times), 3)
        if len(times) > 1:
            result["min_ms"], result["max_ms"] = round(min(times), 3), round(max(times), 3)
    last = runs[-1] if runs else {"results": [], "tags": []}
    result["tags"] = last["tags"]
    plan, results = [], last["results"]
    if step.explain:
        results = []
        if last["results"]:
            plan = [row[0] or "" for row in last["results"][-1][1]]
            result["plan"] = plan_metrics(plan)
        if step.explain == "analyze" and plan:
            executions = [plan_metrics([row[0] or "" for row in run["results"][-1][1]]).get("execution_ms")
                          for run in runs if run["results"]]
            result["plan_runs_ms"] = [value for value in executions if value is not None]
    masked = {name.lower() for name in investigation.mask + step.mask} if masking else set()
    stored = [{"columns": header, "rows": [mask_row(header, row, masked) for row in rows], "total": total,
               "masked": [column for column in header if column.lower() in masked]} for header, rows, total in results]
    result["result_sets"] = [{"columns": item["columns"], "rows": item["total"], "stored": len(item["rows"]),
                              "masked": item["masked"]} for item in stored]
    result["rows"] = stored[-1]["total"] if stored else None
    first_row = dict(zip(stored[-1]["columns"], stored[-1]["rows"][0])) if stored and stored[-1]["rows"] else {}
    expected = {expect["metric"] for expect in step.expects}
    for column, value in first_row.items():
        # the numeric columns of the first row: all with metric, the expected ones always (a check needs its value)
        if (step.metric or column in expected) and column.lower() not in masked and as_number(value) is not None:
            result["metrics"][column] = as_number(value)
    if step.expects and result["status"] == "ok":
        result["checks"] = grade(step.expects, step_values(result))
    return result, stored, plan


def step_values(result):
    """What a step's expectations can check: its times, rows, plan numbers and metrics"""
    values = {key: result.get(key) for key in ("duration_ms", "min_ms", "max_ms", "rows")}
    values.update(result.get("plan") or {})
    values.update(result["metrics"])
    return values


def grade(expects, values):
    """The checks of a step run: per expectation the value and ok / warn / bad (missing: the step has no such
    value -- a typo, or a column that isn't a number)"""
    checks = []
    for expect in expects:
        value = values.get(expect["metric"])
        status = "missing" if value is None else "ok"
        for level in ("warn", "bad"):
            if value is not None and any(threshold["level"] == level and COMPARE[threshold["op"]](value, threshold["value"])
                                         for threshold in expect["thresholds"]):
                status = level
        checks.append({"metric": expect["metric"], "value": value, "status": status, "rule": expect["rule"],
                       "thresholds": expect["thresholds"]})
    return checks


def run_step(investigation, step, params, variables, server_version_num, allow_writes, masking=True):
    """A step's result, its stored result sets (masked columns as hashes unless masking=False) and its plan lines"""
    if step.writes and not allow_writes:
        return new_result(investigation, step, "skipped", "writes: runs only with --allow-writes"), [], []
    try:
        output = execute_step(investigation, step, params, variables, server_version_num)
    except OSError as error:
        return new_result(investigation, step, "error", str(error)), [], []
    return step_result(investigation, step, output, masking)


def loop_rows(investigation, loop, params, variables, server_version_num):
    """The rows of a loop: (columns, rows, the loop query's result or None, its stored result sets); LoopError when
    there are none to use"""
    if loop.column:
        values = loop.values if loop.values is not None else split_values(params.get(loop.param, ""))
        if len(values) > loop.max:
            raise LoopError("%d values, more than max=%d" % (len(values), loop.max))
        return [loop.column], [[value] for value in values], None, []
    result, stored, _ = run_step(investigation, Step.for_loop_query(loop), params, variables, server_version_num,
                                 False, masking=False)
    if result["status"] != "ok":
        raise LoopError("the loop query failed: %s" % result["error"], result)
    if not stored:
        raise LoopError("the loop query returned no result")
    columns, rows, total = stored[-1]["columns"], stored[-1]["rows"], stored[-1]["total"]
    if total > loop.max:
        raise LoopError("the loop query returned %d rows, more than max=%d" % (total, loop.max))
    for column in columns:
        if not PARAM_NAME.match(column):
            raise LoopError("loop column %r can't be a psql variable; give it an alias" % column)
    return columns, rows, result, stored


def unique_labels(values):
    """The labels of a loop's rows: the first column's value ("NULL" for NULL), a repeated one as value~2, ~3 ..."""
    labels, seen = [], {}
    for value in values:
        label = "NULL" if value is None else value
        seen[label] = seen.get(label, 0) + 1
        labels.append(label if seen[label] == 1 else "%s~%d" % (label, seen[label]))
    return labels


def file_label(value):
    return re.sub(r"[^A-Za-z0-9_.-]", "_", value)[:40] or "_"


def git_commit(folder):
    try:
        head = subprocess.run(["git", "rev-parse", "--short", "HEAD"], cwd=str(folder), stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL, universal_newlines=True)
        if head.returncode != 0:
            return None
        dirty = subprocess.run(["git", "status", "--porcelain"], cwd=str(folder), stdout=subprocess.PIPE,
                               stderr=subprocess.DEVNULL, universal_newlines=True)
        return head.stdout.strip() + ("-dirty" if dirty.stdout.strip() else "")
    except OSError:
        return None


# --------------------------------------------------------------------------- report

def markdown_cell(value, limit=300):
    if value is None:
        return "*NULL*"
    value = value if len(value) <= limit else value[:limit] + " …"
    return value.replace("\\", "\\\\").replace("|", "\\|").replace("\r", "").replace("\n", "<br>") or " "


def format_ms(value):
    if value is None:
        return "-"
    if value >= 1000:
        return "%.2f s" % (value / 1000)
    return "%.1f ms" % value


def format_bytes(value):
    if value is None:
        return "-"
    for unit in ("B", "kB", "MB", "GB", "TB"):
        if value < 1024 or unit == "TB":
            return ("%d %s" if unit == "B" else "%.1f %s") % (value, unit)
        value /= 1024.0


def format_buffers(plan):
    if "shared_hit" not in plan and "shared_read" not in plan:
        return None
    return "buffers hit %d read %d" % (plan.get("shared_hit", 0), plan.get("shared_read", 0))


def format_value(name, value):
    """A metric's value by its name: times, sizes, numbers"""
    if value is None:
        return "-"
    if name.endswith("_ms"):
        return format_ms(value)
    if "bytes" in name:
        return format_bytes(value)
    return "%d" % value if value == int(value) else "%g" % value


CHECK_ORDER = ("bad", "warn", "missing", "ok")


def check_counts(results):
    counts = {status: 0 for status in CHECK_ORDER}
    for result in results:
        for check in result.get("checks") or []:
            counts[check["status"]] += 1
    return counts


def check_notes(result):
    """The checks of a step run that are not ok: "bad duration_ms 231.9 ms (warn>20ms bad>100ms)\""""
    return ["%s %s %s (%s)" % (check["status"], check["metric"], format_value(check["metric"], check["value"]),
                               check["rule"])
            for check in result.get("checks") or [] if check["status"] != "ok"]


def format_check_counts(counts):
    return ", ".join("%d %s" % (counts[status], status) for status in ("ok", "warn", "bad", "missing")
                     if counts[status] or status == "ok")


def status_counts(results):
    return {status: sum(1 for result in results if result["status"] == status) for status in ("ok", "error", "skipped")}


def display_name(result):
    if result.get("label") is None:
        return result["name"]
    return "%s [%s=%s]" % (result["name"], result["label_column"], result["label"])


def result_anchor(result):
    """The GitHub anchor of the result's heading "N. name [column=label]\""""
    return re.sub(r"[^\w\- ]", "", ("%d. %s" % (result["number"], display_name(result))).lower()).replace(" ", "-")


def step_summary(result):
    if result["status"] == "skipped":
        return "skipped (%s)" % result["error"]
    parts = []
    plan = result.get("plan") or {}
    if "execution_ms" in plan:
        parts.append("execution %s" % format_ms(plan["execution_ms"]))
        if "planning_ms" in plan:
            parts.append("planning %s" % format_ms(plan["planning_ms"]))
    elif result.get("duration_ms") is not None:
        parts.append(format_ms(result["duration_ms"]) + (" median" if result["options"]["repeat"] > 1 else ""))
    if result["options"]["repeat"] > 1 and result.get("min_ms") is not None:
        parts.append("min %s, max %s" % (format_ms(result["min_ms"]), format_ms(result["max_ms"])))
    if format_buffers(plan):
        parts.append(format_buffers(plan))
    if result.get("rows") is not None:
        parts.append(plural(result["rows"], "row"))
    if result.get("tags"):
        parts.append(", ".join(result["tags"]))
    if result.get("output_lines"):
        parts.append(plural(result["output_lines"], "line") + " of other output")
    if result["status"] == "error":
        notes = []
        if result.get("sqlstate"):
            notes.append("SQLSTATE " + result["sqlstate"])
        if result.get("failed_run"):
            notes.append("run %d of %d" % (result["failed_run"], result["options"]["repeat"]))
        return (result["error"] or "error") + (" [%s]" % ", ".join(notes) if notes else "")
    return ", ".join(parts)


def write_loop(w, info, results):
    """A loop: its rows, then per step one row per loop row, to compare them"""
    loop = info["_loop"]
    w("\n## %s (line %d)\n\n" % (loop.label(), loop.line))
    source = {"query": "the loop query", "list": "the list"}.get(info["source"]) or "parameter " + str(info["param"])
    if info["status"] != "ok":
        w("**%s** — %s\n\n" % (info["status"], info["error"]))
    else:
        w("%s from %s%s.\n\n" % (plural(len(info["values"]), "row"), source,
                                 " (%s)" % format_ms(info["duration_ms"]) if info.get("duration_ms") else ""))
    if info["sql"]:
        w("```sql\n%s\n```\n\n" % info["sql"])
    if info.get("messages"):
        w("```\n%s\n```\n\n" % "\n".join(info["messages"]))
    for step in loop.steps:
        rows = [result for result in results if result["name"] == step.name and result.get("loop_row") is not None]
        if not rows:
            continue
        metrics = []
        for result in rows:
            metrics += [key for key in result["metrics"] if key not in metrics]
        header = info["columns"] + ["status", "time", "rows"] + metrics + ["result"]
        w("**%d. %s**\n\n| %s |\n|%s\n" % (step.number, step.name,
                                           " | ".join(markdown_cell(column) for column in header),
                                           "---|" * len(header)))
        for result in rows:
            plan = result.get("plan") or {}
            time = plan.get("execution_ms", result.get("duration_ms"))
            cells = [markdown_cell(result["loop_row"].get(column), 120) for column in info["columns"]]
            cells.append("[%s](#%s)" % (result["status"], result_anchor(result)))
            cells += [format_ms(time) if time is not None else "-",
                      "-" if result.get("rows") is None else str(result["rows"])]
            cells += [str(result["metrics"].get(key, "-")) for key in metrics]
            note = format_buffers(plan) or ", ".join(result.get("tags") or [])
            cells.append(markdown_cell(result["error"] if result["status"] != "ok" else note, 200))
            w("| %s |\n" % " | ".join(cells))
        w("\n")


def write_checks(w, results):
    """The expectations of the run, the ones that are not ok first"""
    checks = [(result, check) for result in results for check in result.get("checks") or []]
    if not checks:
        return
    w("\n## Checks\n\n%s\n\n| Step | Metric | Value | Expected | Result |\n|---|---|---|---|---|\n"
      % format_check_counts(check_counts(results)))
    for result, check in sorted(checks, key=lambda item: CHECK_ORDER.index(item[1]["status"])):
        status = check["status"] if check["status"] == "ok" else "**%s**" % check["status"]
        w("| [%s](#%s) | %s | %s | %s | %s |\n" % (markdown_cell(display_name(result)), result_anchor(result),
                                                   markdown_cell(check["metric"]),
                                                   format_value(check["metric"], check["value"]),
                                                   markdown_cell(check["rule"]), status))


def write_result(w, investigation, result):
    """A step run: status, SQL, error, messages, other output, plan and result tables"""
    w("\n## %d. %s\n\n" % (result["number"], display_name(result)))
    options = [name for name in ("metric", "writes", "required") if result["options"][name]]
    if result["options"]["explain"]:
        options.insert(0, "explain" if result["options"]["explain"] == "analyze" else "explain=plan")
    if result["options"]["repeat"] > 1:
        options.append("repeat=%d" % result["options"]["repeat"])
    w("**%s** — %s%s\n\n" % (result["status"], step_summary(result), " · " + ", ".join(options) if options else ""))
    step = investigation.steps[result["number"] - 1]
    if step.description:
        w("%s\n\n" % " ".join(step.description))
    if result.get("checks"):
        w("Checks: %s\n\n" % "; ".join("%s %s (%s): %s" % (check["metric"], format_value(check["metric"], check["value"]),
                                                            check["rule"], check["status"])
                                        for check in result["checks"]))
    w("```sql\n%s\n```\n\n" % investigation.steps[result["number"] - 1].text())
    if result.get("runs_ms") and len(result["runs_ms"]) > 1:
        w("Runs: %s\n\n" % ", ".join(format_ms(value) for value in result["runs_ms"]))
    if result.get("plan_runs_ms") and len(result["plan_runs_ms"]) > 1:
        w("Execution per run: %s\n\n" % ", ".join(format_ms(value) for value in result["plan_runs_ms"]))
    if result["error"] and result["status"] == "error":
        details = [label % result[key] for key, label in (("sqlstate", "SQLSTATE %s"), ("exit_code", "psql exit %s"))
                   if result.get(key) is not None]
        if result.get("failed_run"):
            details.append("run %d of %d" % (result["failed_run"], result["options"]["repeat"]))
        w("**Error:** `%s`%s\n\n" % (result["error"].replace("`", "'"), " (%s)" % ", ".join(details) if details else ""))
    other = [message for message in result["messages"] if message != result["error"]]
    if other:
        dropped = result.get("messages_dropped")
        w("Messages%s:\n\n```\n%s\n```\n\n" % (" (the first %d of %d)" % (len(result["messages"]),
                                                                       len(result["messages"]) + dropped)
                                               if dropped else "", "\n".join(other)))
    if result.get("output"):
        more = result["output_lines"] - len(result["output"])
        w("Other output (text outside a result: \\echo, COPY ... TO STDOUT, a result after \\pset%s):\n\n```\n%s\n```\n\n"
          % (", the first %d of %d lines" % (len(result["output"]), result["output_lines"]) if more else "",
             "\n".join(result["output"])))
    if result["_plan"]:
        w("```\n%s\n```\n\n" % "\n".join(result["_plan"]))
    for item in result["_stored"]:
        if not item["columns"]:
            continue
        note = []
        if item["total"] > len(item["rows"]):
            note.append("showing %d of %d rows" % (len(item["rows"]), item["total"]))
        if item["masked"]:
            note.append("masked: " + ", ".join(item["masked"]))
        if note:
            w("*%s*\n\n" % "; ".join(note))
        w("| %s |\n|%s\n" % (" | ".join(markdown_cell(column) for column in item["columns"]),
                             "---|" * len(item["columns"])))
        for row in item["rows"]:
            w("| %s |\n" % " | ".join(markdown_cell(value) for value in row))
        if not item["rows"]:
            w("| %s |\n" % " | ".join("" for _ in item["columns"]))
            w("\n*(no rows)*\n")
        w("\n")


def write_report(folder, investigation, run, database, results, loops):
    out = io.StringIO()
    w = out.write
    w("# %s\n\n" % investigation.title)
    for line in investigation.description:
        w(line + "\n")
    if investigation.description:
        w("\n")
    counts = status_counts(results)
    rows = [("Run", "%s → %s (%s)" % (run["started"], run["finished"][11:], format_ms(run["duration_ms"]))),
            ("Steps", "%d ok, %d failed, %d skipped" % (counts["ok"], counts["error"], counts["skipped"]))]
    failed_loops = ["%s (line %d): %s" % (info["_loop"].label(), info["line"], info["error"])
                    for info in loops if info["status"] == "error"]
    if failed_loops:
        rows.append(("Failed loops", "; ".join(failed_loops)))
    if run["stopped"]:
        rows.append(("Stopped", run["stopped"]))
    rows += [
            ("Environment", run["environment"] or "default"),
            ("File", "%s (sha256 %s…)" % (run["file"], run["file_sha256"][:12])),
            ("Parameters", ", ".join("%s = %s" % item for item in run["params"].items()) or "-"),
            ("Writes", "allowed" if run["allow_writes"] else "not allowed (read-only)"),
            ("debee", run["debee_version"] or "-"), ("Git", run["git_commit"] or "-"),
            ("Client", "%s (%s)" % (run["client_host"], run["client_user"]))]
    if database.get("error"):
        rows.append(("Database", ("context not read: " if database.get("connected") else "cannot connect: ")
                     + database["error"]))
    else:
        server = "%s:%s" % (database.get("server_address"), database.get("server_port")) \
            if database.get("server_address") else "a local socket"
        rows += [("Database", "%s via %s (server %s) as %s" % (database.get("database"), run["connection"], server,
                                                               database.get("user"))),
                 ("PostgreSQL", database.get("server_version", "-")),
                 ("Database size", format_bytes(database.get("database_size_bytes"))),
                 ("Server started", database.get("server_started") or "-"),
                 ("Statistics reset", database.get("stats_reset") or "-")]
        last = database.get("last_version")
        if last:
            rows.append(("Last version", "%s%s %s (%s)" % (
                last.get("version"), "" if last.get("component") == "main" else ":" + str(last.get("component")),
                last.get("title") or "", "finished" if last.get("finished") else "NOT FINISHED")))
    w("| | |\n|---|---|\n")
    for label, value in rows:
        w("| %s | %s |\n" % (label, markdown_cell(str(value), 500)))
    write_checks(w, results)
    w("\n## Steps\n\n| # | Step | Status | Result |\n|---|---|---|---|\n")
    for result in results:
        w("| %d | [%s](#%s) | %s | %s |\n" % (result["number"], markdown_cell(display_name(result)),
                                              result_anchor(result), result["status"],
                                              markdown_cell(step_summary(result))))
    for info in loops:
        write_loop(w, info, results)
    for result in results:
        write_result(w, investigation, result)
    settings = database.get("settings") or {}
    if settings:
        w("## Server settings\n\n| Setting | Value |\n|---|---|\n")
        for name, value in settings.items():
            w("| %s | %s |\n" % (name, markdown_cell(str(value))))
        w("\n")
    if database.get("extensions"):
        w("Extensions: %s\n" % ", ".join("%s %s" % item for item in database["extensions"].items()))
    (folder / "report.md").write_text(out.getvalue(), encoding="utf-8", newline="\n")


def write_files(folder, prefix, stored, plan, output):
    """prefix.csv per result set (prefix_1.csv ... when several), prefix.plan.txt, prefix.out.txt; their names"""
    names = []
    with_columns = [item for item in stored if item["columns"]]
    for index, item in enumerate(with_columns, 1):
        name = prefix + (".csv" if len(with_columns) == 1 else "_%d.csv" % index)
        with open(str(folder / name), "w", encoding="utf-8", newline="") as stream:
            writer = csv.writer(stream)
            writer.writerow(item["columns"])
            writer.writerows([["" if value is None else value for value in row] for row in item["rows"]])
        names.append(name)
    for lines, suffix in ((plan, ".plan.txt"), (output, ".out.txt")):
        if lines:
            (folder / (prefix + suffix)).write_text("\n".join(lines) + "\n", encoding="utf-8", newline="\n")
            names.append(prefix + suffix)
    return names


def zip_folder(folder):
    archive = folder.parent / (folder.name + ".zip")
    with zipfile.ZipFile(str(archive), "w", zipfile.ZIP_DEFLATED) as stream:
        for path in sorted(folder.iterdir()):
            stream.write(str(path), folder.name + "/" + path.name)
    return archive


def public(item):
    """A result / loop for run.json: without the keys kept for the report (_stored, _plan, _loop)"""
    return {key: value for key, value in item.items() if not key.startswith("_")}


def new_run_folder(path, environment, started):
    runs_dir = Path(os.environ.get("DBINVESTIGATIONRUNSDIRECTORY") or "investigations/runs")
    run_id = started.strftime("%Y-%m-%d_%H%M%S") + "_" + (environment or "default")
    folder = runs_dir / path.stem / run_id
    suffix = 1
    while folder.exists():
        suffix += 1
        folder = runs_dir / path.stem / ("%s-%d" % (run_id, suffix))
    folder.mkdir(parents=True)
    return folder


# --------------------------------------------------------------------------- running an investigation

class Run:
    """One run of one investigation file: its steps and loops in file order, then run.json, report.md and the zip.
    A failing step is recorded and the run goes on; stopped (a lost connection, a failing preamble, on-error stop, a
    required step) or interrupted (Ctrl+C) skips the rest."""

    def __init__(self, path, investigation, arguments, overrides, variables, console):
        self.path, self.investigation, self.arguments = path, investigation, arguments
        self.variables, self.console = variables, console
        self.params = dict(investigation.params)
        for name, value in overrides.items():
            if name in self.params:
                self.params[name] = value
        self.masked = {name.lower() for name in investigation.mask}
        self.started = datetime.datetime.now()
        self.folder = new_run_folder(path, arguments.environment, self.started)
        self.database, self.connected, self.server_version_num = {}, False, 0
        self.results = []  # one per step run, in run order (a loop's steps once per loop row)
        self.loops = []  # one per loop, in file order
        self.stopped = None  # why the rest of the run is skipped
        self.interrupted = False
        self.quiet = 0  # step runs skipped without a line of their own
        # the name column fits every step and, once a loop's rows are known, its labels ("name [tenant_id=5]")
        self.width = max(len(step.name) for step in investigation.steps) + 3
        self.prefixes = set()  # the run's file name prefixes, lower case (file systems that ignore case)

    def stop_reason(self):
        return "interrupted" if self.interrupted else self.stopped

    # ---- console

    def show(self, result):
        if not self.connected:
            return
        status = {"ok": "ok     ", "error": "ERROR  ", "skipped": "skipped"}[result["status"]]
        detail = result["error"] if result["status"] == "skipped" else step_summary(result)
        checks = result.get("checks") or []
        notes = check_notes(result)
        if notes:
            kind = "error" if any(check["status"] == "bad" for check in checks) else "skipped"
            detail += " · " + self.console.paint(kind, "; ".join(notes))
        elif checks:
            detail += " · " + self.console.paint("ok", "checks ok")
        print("  %d/%d %s %s %s" % (result["number"], len(self.investigation.steps),
                                    (display_name(result) + " ").ljust(self.width, "."),
                                    self.console.paint(result["status"], status), detail))

    def note(self, text, kind=None):
        if self.connected:
            print("      " + (self.console.paint(kind, text) if kind else text))

    # ---- database

    def can_connect(self):
        """select 1 works; Ctrl+C while it waits (up to PGCONNECT_TIMEOUT) interrupts the run instead"""
        try:
            return psql_json("select 1")[1] is None
        except KeyboardInterrupt:
            self.interrupted = True
            return True

    def connect(self):
        """The database's context for the report; without a connection every step is skipped"""
        try:
            database, error = psql_json(CONTEXT_SQL)
            if not error and database.get("version_table"):
                database["last_version"] = psql_json(VERSION_SQL)[0]
        except KeyboardInterrupt:
            self.interrupted = True
            return
        if error:
            self.connected = self.can_connect()
            self.database = {"error": error, "connected": self.connected}
            print(self.console.paint("error", "  %s: %s" % ("cannot read the database's context" if self.connected
                                                            else "cannot connect", error)))
            if not self.connected:
                self.stopped = "no connection"
            return
        self.database, self.connected = database, True
        self.server_version_num = database.get("server_version_num") or 0

    # ---- results

    def unique_prefix(self, prefix):
        """prefix, or prefix-2, -3 ... when the run already has files of that name (whatever the case)"""
        candidate, count = prefix, 1
        while candidate.lower() in self.prefixes:
            count += 1
            candidate = "%s-%d" % (prefix, count)
        self.prefixes.add(candidate.lower())
        return candidate

    def record(self, result, stored=(), plan=(), quiet=False):
        result["_stored"], result["_plan"] = list(stored), list(plan)
        self.results.append(result)
        if quiet:
            self.quiet += 1
        else:
            self.show(result)
        return result

    def skip(self, step, reason, loop_keys=None, quiet=False):
        result = new_result(self.investigation, step, "skipped", reason)
        result.update(loop_keys or {})
        return self.record(result, quiet=quiet)

    def run_one(self, step, params, loop_keys=None):
        """Runs a step (loop_keys: label, label_column and loop_row of a step in a loop) and stores its files"""
        try:
            result, stored, plan = run_step(self.investigation, step, params, self.variables, self.server_version_num,
                                            self.arguments.allow_writes)
        except KeyboardInterrupt:
            self.interrupted = True
            result, stored, plan = new_result(self.investigation, step, "error", "interrupted (Ctrl+C)"), [], []
        result.update(loop_keys or {})
        prefix = step.name  # no number: a file keeps its name when steps move
        if result.get("label") is not None:
            prefix += "." + file_label(result["label"])
        result["files"] = write_files(self.folder, self.unique_prefix(prefix), stored, plan, result.get("output"))
        return self.record(result, stored, plan)

    # ---- stop rules

    def check_stop(self, result, what):
        """After a failure: the reasons that end the whole run"""
        if result.get("exit_code") == 2 and not self.can_connect():
            self.stopped = "connection lost after %s" % what
        elif result.get("error_in_preamble"):
            self.stopped = "the SQL before the first step failed (line %d) in %s" % (result["error_line"], what)
        elif self.investigation.on_error == "stop":
            self.stopped = "%s failed (on-error stop)" % what

    def after(self, step, result):
        """Stops the run when needed; for a step in a loop returns why the rest of its row is skipped"""
        if self.interrupted:
            return None
        if result["status"] == "error":
            self.check_stop(result, "step " + display_name(result))
        if self.stopped or not step.required or result["status"] == "ok":
            return None
        reason = "required step %s %s" % (display_name(result),
                                          "failed" if result["status"] == "error" else "was skipped")
        if step.loop:
            return reason
        self.stopped = reason
        return None

    # ---- items

    def run_item(self, item):
        if isinstance(item, Loop):
            self.run_loop(item)
        elif self.stop_reason():
            self.skip(item, self.stop_reason())
        else:
            self.after(item, self.run_one(item, self.params))

    def loop_failed(self, loop, info, error):
        info["status"] = "error"
        if isinstance(error, KeyboardInterrupt):
            self.interrupted, info["error"] = True, "interrupted (Ctrl+C)"
        else:
            info["error"] = str(error)
            if error.result:
                info["sqlstate"], info["messages"] = error.result.get("sqlstate"), error.result["messages"]
                self.check_stop(error.result, loop.label())
            elif self.investigation.on_error == "stop":
                self.stopped = "%s failed (on-error stop)" % loop.label()
        self.note("%s: ERROR %s" % (loop.label(), info["error"]), "error")
        for step in loop.steps:
            self.skip(step, self.stop_reason() or "%s failed" % loop.label())

    def run_loop(self, loop):
        info = {"name": loop.name, "line": loop.line, "max": loop.max, "status": "ok", "error": None,
                "source": "query" if not loop.column else "list" if loop.values is not None else "param",
                "param": loop.param, "sql": loop.text(), "columns": [], "values": [], "labels": [], "files": [],
                "_loop": loop}
        self.loops.append(info)
        if self.stop_reason():
            info["status"], info["error"] = "skipped", self.stop_reason()
            for step in loop.steps:
                self.skip(step, self.stop_reason())
            return
        try:
            columns, rows, query_result, query_stored = loop_rows(self.investigation, loop, self.params,
                                                                  self.variables, self.server_version_num)
        except (KeyboardInterrupt, LoopError) as error:
            self.loop_failed(loop, info, error)
            return
        shown = [mask_row(columns, row, self.masked) for row in rows]
        if query_result:
            prefix = self.unique_prefix("foreach" + ("_" + loop.name if loop.name else ""))
            info["files"] = write_files(self.folder, prefix, [dict(item, rows=[mask_row(item["columns"], row, self.masked)
                                                                               for row in item["rows"]])
                                                              for item in query_stored], [], None)
            info["duration_ms"] = query_result.get("duration_ms")
        label_column, labels = columns[0], unique_labels(row[0] for row in shown)
        info["columns"], info["values"], info["labels"] = columns, shown, labels
        if labels:
            self.width = max(self.width, max(len(step.name) for step in loop.steps) +
                             max(len(label) for label in labels) + len(label_column) + 7)
        self.note("%s: %s%s" % (loop.label(), plural(len(rows), "row"),
                                " (%s %s%s)" % (label_column, ", ".join(labels[:10]), ", …" if len(labels) > 10 else "")
                                if rows else ""))
        if not rows:
            for step in loop.steps:
                self.skip(step, "%s: no rows" % loop.label())
            return
        quiet_before = self.quiet
        for row, shown_row, label in zip(rows, shown, labels):
            loop_keys = {"label": label, "label_column": label_column, "loop_row": dict(zip(columns, shown_row))}
            row_params = dict(self.params)
            row_params.update({column: "" if value is None else value for column, value in zip(columns, row)})
            skip_row = None
            for step in loop.steps:
                if self.stop_reason():
                    self.skip(step, self.stop_reason(), loop_keys, quiet=True)
                elif skip_row:
                    self.skip(step, skip_row, loop_keys)
                else:
                    skip_row = self.after(step, self.run_one(step, row_params, loop_keys))
        if self.quiet > quiet_before:
            self.note("%s: %d more step runs skipped (%s)" % (loop.label(), self.quiet - quiet_before,
                                                              self.stop_reason()), "skipped")

    # ---- the run

    def shown_params(self):
        """The parameters as run.json and the report show them: a masked column masks the parameter of the same
        name and the list of a loop over it (foreach email in :emails)"""
        lists = {loop.param for loop in self.investigation.loops()
                 if loop.param and loop.column.lower() in self.masked}
        shown = {}
        for name, value in self.params.items():
            if name in lists:
                shown[name] = ", ".join(mask_value(item) for item in split_values(value))
            elif name.lower() in self.masked:
                shown[name] = mask_value(value)
            else:
                shown[name] = value
        return shown

    def execute(self):
        """Runs the investigation; "ok", "failed" or "interrupted\""""
        steps = self.investigation.steps
        print("investigate: %s (%s), %s -> %s" % (self.investigation.title, self.path.as_posix(),
                                                  plural(len(steps), "step"), self.folder.as_posix()))
        self.connect()
        for item in self.investigation.items:
            try:
                self.run_item(item)
            except KeyboardInterrupt:  # outside a step: the rest is skipped
                self.interrupted = True
        return self.finish()

    def finish(self):
        finished = datetime.datetime.now()
        counts = status_counts(self.results)
        failed_loops = sum(1 for info in self.loops if info["status"] == "error")
        checks = check_counts(self.results)
        bad_fails = self.investigation.on_bad == "fail" and checks["bad"]
        failed = counts["error"] or failed_loops or self.stopped or bad_fails  # no connection: stopped
        run = {"id": self.folder.name, "started": self.started.isoformat(sep=" ", timespec="seconds"),
               "finished": finished.isoformat(sep=" ", timespec="seconds"),
               "connection": "%s:%s" % (os.environ.get("PGHOST") or "localhost", os.environ.get("PGPORT") or "5432"),
               "duration_ms": round((finished - self.started).total_seconds() * 1000, 1),
               "status": "interrupted" if self.interrupted else "failed" if failed else "ok",
               "stopped": "interrupted (Ctrl+C)" if self.interrupted else self.stopped,
               "environment": self.arguments.environment, "file": self.path.as_posix(),
               "file_sha256": self.investigation.sha256, "params": self.shown_params(),
               "allow_writes": self.arguments.allow_writes, "debee_version": self.arguments.debee_version,
               "git_commit": git_commit(self.path.parent),
               "client_host": socket.gethostname(),
               "client_user": os.environ.get("USERNAME") or os.environ.get("USER") or ""}
        if any(checks.values()):
            run["checks"] = checks
        metrics = {}
        for result in self.results:
            metrics.update(step_metrics(result))
        document = {"format": FORMAT_VERSION,
                    "investigation": {"name": self.path.stem, "title": self.investigation.title,
                                      "description": "\n".join(self.investigation.description)},
                    "run": run, "database": self.database, "loops": [public(info) for info in self.loops],
                    "steps": [public(result) for result in self.results], "metrics": metrics}
        (self.folder / "run.json").write_text(json.dumps(document, indent=2, ensure_ascii=False, default=str) + "\n",
                                              encoding="utf-8", newline="\n")
        write_report(self.folder, self.investigation, run, self.database, self.results, self.loops)
        archive = zip_folder(self.folder)
        if run["stopped"]:
            print(self.console.paint("error", "Stopped: %s" % run["stopped"]))
        print("Summary: %d ok, %d failed, %d skipped%s" % (counts["ok"], counts["error"], counts["skipped"],
                                                           ", %s failed" % plural(failed_loops, "loop")
                                                           if failed_loops else ""))
        if any(checks.values()):
            kind = "error" if checks["bad"] else "skipped" if checks["warn"] or checks["missing"] else "ok"
            print(self.console.paint(kind, "Checks: %s%s" % (format_check_counts(checks),
                                                            " (on-bad fail)" if bad_fails else "")))
        print("Report: %s" % (self.folder / "report.md").as_posix())
        print("Zip:    %s" % archive.as_posix())
        return run["status"]


def step_metrics(result):
    metrics = {}
    for key in ("duration_ms", "min_ms", "max_ms", "rows"):
        if result.get(key) is not None:
            metrics[key] = result[key]
    for key, value in (result.get("plan") or {}).items():
        metrics[key] = value
    metrics.update(result["metrics"])
    labels = "{%s=%s}" % (result["label_column"], result["label"]) if result.get("label") is not None else ""
    return {"%s.%s%s" % (result["name"], key, labels): value for key, value in metrics.items()}


class Console:
    def __init__(self, color):
        self.colors = {"ok": "\033[0;32m", "error": "\033[0;31m", "skipped": "\033[1;33m", "dim": "\033[0;36m"} \
            if color else {}

    def paint(self, kind, text):
        return self.colors[kind] + text + "\033[0m" if kind in self.colors else text


def main(argv=None):
    parser = argparse.ArgumentParser(prog="investigate")
    parser.add_argument("--file", action="append", default=[])
    parser.add_argument("--param", action="append", default=[])
    parser.add_argument("-v", dest="variables", action="append", default=[])
    parser.add_argument("--allow-writes", action="store_true")
    parser.add_argument("--environment", default="")
    parser.add_argument("--debee-version", default="")
    parser.add_argument("--no-color", action="store_true")
    arguments = parser.parse_args(argv)
    console = Console(sys.stdout.isatty() and not arguments.no_color and not os.environ.get("NO_COLOR"))
    files = [item.strip() for value in (arguments.file or [os.environ.get("DBINVESTIGATIONS", "")])
             for item in value.split(";") if item.strip()]
    if not files:
        print("Error: investigate needs a file: --investigation file.sql (-Investigation) or DBINVESTIGATIONS")
        return 2
    overrides = {}
    for item in arguments.param:
        name, separator, value = item.partition("=")
        if not separator or not PARAM_NAME.match(name.strip()):
            print("Error: --param %r: NAME=VALUE" % item)
            return 2
        overrides[name.strip()] = value
    variables = []
    for item in arguments.variables:
        name, _, value = item.partition("=")
        variables.append((name, value))
    investigations = []
    for file in files:
        path = Path(file)
        try:
            investigations.append((path, parse_investigation(path)))
        except InvestigationError as error:
            print("Error: %s" % error)
            return 2
    declared = {name for _, investigation in investigations for name in investigation.params}
    for name in overrides:
        if name not in declared:
            print("Warning: --param %s: no file declares it (-- debee:param %s = ...), ignored" % (name, name))
    ok = True
    for path, investigation in investigations:
        status = Run(path, investigation, arguments, overrides, variables, console).execute()
        if status == "interrupted":
            return 130
        ok = status == "ok" and ok
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
'@

# Keep byte-identical with DEBEE_TEST_HELPERS_SQL in debee.py and debee.sh.
$script:DebeeTestHelpersSql = @'
-- debee test helpers (pg_temp, PostgreSQL 13+)
create function pg_temp.fail(_msg text) returns void language plpgsql as $debee$
begin
	raise exception '  FAIL: %', _msg;
end $debee$;

create function pg_temp.pass(_msg text) returns void language plpgsql as $debee$
begin
	raise notice '  PASS: %', _msg;
end $debee$;

create function pg_temp.skip(_msg text) returns void language plpgsql as $debee$
begin
	raise notice '  SKIP: %', _msg;
end $debee$;

create function pg_temp.assert_eq(_actual anycompatible, _expected anycompatible, _msg text) returns void language plpgsql as $debee$
begin
	if _actual is distinct from _expected then
		raise exception '  FAIL: % (expected %, got %)', _msg, coalesce(_expected::text, 'NULL'), coalesce(_actual::text, 'NULL');
	end if;
end $debee$;

create function pg_temp.assert_ne(_actual anycompatible, _unexpected anycompatible, _msg text) returns void language plpgsql as $debee$
begin
	if _actual is not distinct from _unexpected then
		raise exception '  FAIL: % (got %)', _msg, coalesce(_actual::text, 'NULL');
	end if;
end $debee$;

create function pg_temp.assert_true(_condition boolean, _msg text) returns void language plpgsql as $debee$
begin
	if _condition is not true then
		raise exception '  FAIL: % (got %)', _msg, coalesce(_condition::text, 'NULL');
	end if;
end $debee$;

create function pg_temp.assert_false(_condition boolean, _msg text) returns void language plpgsql as $debee$
begin
	if _condition is not false then
		raise exception '  FAIL: % (got %)', _msg, coalesce(_condition::text, 'NULL');
	end if;
end $debee$;

create function pg_temp.assert_null(_value anycompatible, _msg text) returns void language plpgsql as $debee$
begin
	if _value is not null then
		raise exception '  FAIL: % (expected NULL, got %)', _msg, _value::text;
	end if;
end $debee$;

create function pg_temp.assert_not_null(_value anycompatible, _msg text) returns void language plpgsql as $debee$
begin
	if _value is null then
		raise exception '  FAIL: % (got NULL)', _msg;
	end if;
end $debee$;

create function pg_temp.assert_count(_sql text, _expected bigint, _msg text) returns void language plpgsql as $debee$
declare
	__count bigint;
begin
	execute format('select count(*) from (%s) __debee_count', _sql) into __count;
	if __count is distinct from _expected then
		raise exception '  FAIL: % (expected % rows, got %)', _msg, _expected, __count;
	end if;
end $debee$;

-- _sqlstate null = any error. The FAIL is raised outside the inner block, so the expected-error
-- handler can never swallow it.
create function pg_temp.assert_raises(_sql text, _sqlstate text, _msg text) returns void language plpgsql as $debee$
declare
	__state   text;
	__message text;
begin
	begin
		execute _sql;
	exception
		when others then
			get stacked diagnostics __state = returned_sqlstate, __message = message_text;
	end;
	if __state is null then
		raise exception '  FAIL: % (expected sqlstate %, nothing raised)', _msg, coalesce(_sqlstate, 'any');
	elsif _sqlstate is not null and __state <> _sqlstate then
		raise exception '  FAIL: % (expected sqlstate %, got %: %)', _msg, _sqlstate, __state, __message;
	end if;
end $debee$;

create function pg_temp.assert_not_raises(_sql text, _msg text) returns void language plpgsql as $debee$
declare
	__state   text;
	__message text;
begin
	begin
		execute _sql;
	exception
		when others then
			get stacked diagnostics __state = returned_sqlstate, __message = message_text;
	end;
	if __state is not null then
		raise exception '  FAIL: % (raised %: %)', _msg, __state, __message;
	end if;
end $debee$;

-- A check that fails because of a known bug that is not fixed yet: _sql (an assertion, a DO block) runs and
-- its failure is reported as KNOWN ISSUE, which does not fail the run. Once it passes, the bug is fixed and
-- it is a FAIL until the known_issue wrapper is removed.
create function pg_temp.known_issue(_issue text, _sql text, _msg text) returns void language plpgsql as $debee$
declare
	__failed  boolean := false;
	__message text;
begin
	begin
		execute _sql;
	exception
		when others then
			get stacked diagnostics __message = message_text;
			__failed := true;
	end;
	if not __failed then
		raise exception '  FAIL: % (known issue % passes now: remove its pg_temp.known_issue wrapper)', _msg, _issue;
	end if;
	raise notice '  KNOWN ISSUE: % (%: %)', _msg, _issue, regexp_replace(__message, '^\s*FAIL:\s*', '');
end $debee$;

-- Context between DO blocks: session settings debee_ctx.<key>, rolled back with the transaction
create function pg_temp.ctx_set(_key text, _value anycompatible) returns void language plpgsql as $debee$
begin
	perform set_config('debee_ctx.' || _key, _value::text, false);
end $debee$;

create function pg_temp.ctx_get(_key text) returns text language plpgsql as $debee$
declare
	__value text := current_setting('debee_ctx.' || _key, true);
begin
	if __value is null then
		raise exception '  FAIL: context key "%" is not set (a suite/file filter skips the files that set it?)', _key;
	end if;
	return __value;
end $debee$;

create function pg_temp.ctx_int(_key text) returns int language sql as $debee$ select nullif(pg_temp.ctx_get(_key), '')::int $debee$;
create function pg_temp.ctx_bigint(_key text) returns bigint language sql as $debee$ select nullif(pg_temp.ctx_get(_key), '')::bigint $debee$;
create function pg_temp.ctx_bool(_key text) returns boolean language sql as $debee$ select nullif(pg_temp.ctx_get(_key), '')::boolean $debee$;
create function pg_temp.ctx_date(_key text) returns date language sql as $debee$ select nullif(pg_temp.ctx_get(_key), '')::date $debee$;
create function pg_temp.ctx_jsonb(_key text) returns jsonb language sql as $debee$ select nullif(pg_temp.ctx_get(_key), '')::jsonb $debee$;
'@

function Get-TestsDir {
	if ($Env:DBTESTSDIR) { return $Env:DBTESTSDIR }
	return "tests"
}

function ConvertTo-PosixPath {
	param([string]$Path)
	return ($Path -replace '\\', '/')
}

# runTests result detection: one result per line, whole words only (PASSWORD is not a PASS).
# The psql:file:line: prefix is ignored, as are lines that echo SQL source on errors
# (CONTEXT / QUERY / LINE n / SQL statement "..." / PL/pgSQL function ...).
function Get-TestLineKind {
	param([string]$Line)
	$text = $Line -creplace '^psql:.*?:\d+: ', ''
	if ($text -cmatch '^\s*(CONTEXT:|QUERY:|STATEMENT:|HINT:|LINE \d+:|SQL statement "|SQL function "|PL/pgSQL function |\^)') {
		return $null
	}
	if ($text -cmatch '(^|[^A-Za-z])KNOWN ISSUE:') { return "KNOWN" }
	if ($text -cmatch '(^|[^A-Za-z])FAIL([^A-Za-z]|$)') { return "FAIL" }
	if ($text.Contains("ERROR:")) { return "ERROR" }
	if ($text -cmatch '(^|[^A-Za-z])SKIP([^A-Za-z]|$)') { return "SKIP" }
	if ($text -cmatch '(^|[^A-Za-z])PASS([^A-Za-z]|$)') { return "PASS" }
	return $null
}

function New-TestResult {
	param([string]$Name = "", [bool]$IsSuite = $false)
	return [pscustomobject]@{
		Name        = $Name
		Passed      = $true
		PassCount   = 0
		FailCount   = 0
		SkipCount   = 0
		KnownCount  = 0
		ErrorCount  = 0
		Error       = $false
		SetupFailed = $false
		IsSuite     = $IsSuite
	}
}

function New-TestManifest {
	return @{
		Name              = ""
		Description       = ""
		AlwaysCleanup     = $true
		Isolation         = "none"
		Setup             = @()
		ContinueOnFailure = $true
		SearchPath        = ""
		Helpers           = $true
	}
}

# Apply runner settings from tests.json "defaults" or a suite test.json onto a manifest
function Set-TestSettings {
	param (
		[hashtable]$Manifest,
		[object]$Data,
		[string]$Source,
		[string[]]$OnlyKeys
	)

	$names = @($Data.PSObject.Properties | ForEach-Object { $_.Name })
	if ($OnlyKeys) {
		$names = @($names | Where-Object { $OnlyKeys -contains $_ })
	}

	if ($names -contains "always_cleanup") { $Manifest.AlwaysCleanup = [bool]$Data.always_cleanup }
	if ($names -contains "continue_on_failure") { $Manifest.ContinueOnFailure = [bool]$Data.continue_on_failure }
	if ($names -contains "helpers") { $Manifest.Helpers = [bool]$Data.helpers }
	if ($names -contains "isolation") {
		if (@("none", "transaction", "database") -ccontains $Data.isolation) {
			$Manifest.Isolation = $Data.isolation
		}
		else {
			Write-Warning "Unknown isolation mode '$($Data.isolation)' in $Source, using '$($Manifest.Isolation)'"
		}
	}
	if ($names -contains "search_path") {
		$value = "$($Data.search_path)".Trim()
		if ($value -and $value -cnotmatch '^[A-Za-z0-9_$", ]+$') {
			Write-Warning "Invalid search_path in $Source, ignoring: $value"
		}
		else {
			$Manifest.SearchPath = $value
		}
	}
	if ($names -contains "setup") {
		if ($Data.setup -is [System.Array]) {
			$Manifest.Setup = @($Manifest.Setup) + @($Data.setup | ForEach-Object { "$_" })
		}
		else {
			Write-Warning "'setup' in $Source must be a list, ignoring"
		}
	}

	$unknown = @($names | Where-Object { $script:TestManifestKeys -notcontains $_ } | Sort-Object)
	if ($unknown.Count -gt 0) {
		Write-Warning "Unknown key(s) in ${Source}: $($unknown -join ', ')"
	}
}

# tests.json: ordering and defaults
function Read-TestsConfig {
	param([string]$TestsDir)

	$config = @{ Order = @(); Defaults = $null; Groups = @{} }
	$testsJsonPath = Join-Path $TestsDir "tests.json"
	if (-not (Test-Path $testsJsonPath -PathType Leaf)) {
		return $config
	}
	try {
		$data = Get-Content $testsJsonPath -Raw -Encoding UTF8 | ConvertFrom-Json
	}
	catch {
		Write-Warning "Failed to read ${testsJsonPath}: $_"
		return $config
	}
	if ($null -ne $data.order) { $config.Order = @($data.order) }
	if ($null -ne $data.defaults) {
		if ($data.defaults -is [System.Management.Automation.PSCustomObject]) {
			$config.Defaults = $data.defaults
		}
		else {
			Write-Warning "'defaults' in $testsJsonPath must be an object, ignoring"
		}
	}
	if ($null -ne $data.groups) {
		$groups = @{}
		$valid = $data.groups -is [System.Management.Automation.PSCustomObject]
		if ($valid) {
			foreach ($property in $data.groups.PSObject.Properties) {
				$value = $property.Value
				if ($value -isnot [array] -or @($value | Where-Object { $_ -isnot [string] }).Count -gt 0) {
					$valid = $false
					break
				}
				$groups[$property.Name] = [string[]]@($value)
			}
		}
		if ($valid) {
			$config.Groups = $groups
		}
		else {
			Write-Warning "'groups' in $testsJsonPath must map names to lists of strings, ignoring"
		}
	}
	return $config
}

# Flatten filter terms into $Out: @group references expand inline (recursively), a leading ! negates.
# Returns $false for an unknown or recursive group.
function Expand-TestFilter {
	param (
		[string[]]$Terms,
		[hashtable]$Groups,
		[string[]]$Stack,
		[System.Collections.Generic.List[object]]$Out
	)
	foreach ($raw in $Terms) {
		$term = $raw.Trim()
		if (-not $term) { continue }
		$negated = $term.StartsWith("!")
		if ($negated) {
			$term = $term.Substring(1).Trim()
		}
		if ($term.StartsWith("@")) {
			$name = $term.Substring(1)
			if (-not $Groups.ContainsKey($name)) {
				Write-Host "Error: Unknown test group: @$name" -ForegroundColor Red
				return $false
			}
			if ($Stack -ccontains $name) {
				$chain = (@($Stack) + $name | ForEach-Object { "@$_" }) -join " -> "
				Write-Host "Error: Test group @$name includes itself: $chain" -ForegroundColor Red
				return $false
			}
			$inner = New-Object System.Collections.Generic.List[object]
			if (-not (Expand-TestFilter -Terms $Groups[$name] -Groups $Groups -Stack (@($Stack) + $name) -Out $inner)) {
				return $false
			}
			# an outer ! flips the group's own entries
			foreach ($entry in $inner) {
				$Out.Add([pscustomobject]@{ Negated = ($entry.Negated -ne $negated); Term = $entry.Term; Origin = "@$name" })
			}
		}
		else {
			$Out.Add([pscustomobject]@{ Negated = $negated; Term = $term; Origin = $raw.Trim() })
		}
	}
	return $true
}

# Glob (*, ?, [...]) against the whole name, case-sensitive; otherwise substring
function Test-TestNameMatch {
	param ([string]$Name, [string]$Pattern)
	if ($Pattern.IndexOfAny([char[]]"*?[") -ge 0) {
		return $Name -clike $Pattern
	}
	return $Name.Contains($Pattern)
}

# Items whose name matches; a pattern equal to a name selects only that item
function Get-MatchingTestItems {
	param ([object[]]$Items, [string]$Pattern, [string]$Kind)
	$candidates = @($Items | Where-Object { -not $Kind -or $_.Type -eq $Kind })
	$exact = @($candidates | Where-Object { $_.Name -ceq $Pattern })
	if ($exact.Count -gt 0) {
		return , $exact
	}
	$matching = @($candidates | Where-Object { Test-TestNameMatch -Name $_.Name -Pattern $Pattern })
	return , $matching
}

# Names of the 001-899 test files of a suite
function Get-SuiteTestFileNames {
	param ([string]$SuiteDir)
	$names = @()
	foreach ($f in (Get-ChildItem -Path $SuiteDir -File | Sort-Object Name)) {
		if ($f.Name -match '^(\d{3})_.*\.sql$') {
			$prefix = [int]$matches[1]
			if ($prefix -gt 0 -and $prefix -lt 900) { $names += $f.Name }
		}
	}
	return , $names
}

# Apply -TestFilter. Comma-separated terms; each is a substring or glob of a test name, @group
# (tests.json "groups"), suite/file to run single files of a suite, or !term to exclude.
# Returns @{ Items; FilePatterns } or $null when nothing / an unknown group matched.
function Select-TestItems {
	param ([object[]]$Items, [string]$Filter, [hashtable]$Groups)

	$terms = New-Object System.Collections.Generic.List[object]
	if (-not (Expand-TestFilter -Terms ($Filter -split ",") -Groups $Groups -Stack @() -Out $terms)) {
		return $null
	}
	$positives = @($terms | Where-Object { -not $_.Negated })
	$negatives = @($terms | Where-Object { $_.Negated })

	$whole = New-Object 'System.Collections.Generic.HashSet[string]'
	$filePatterns = @{}
	$unmatched = New-Object System.Collections.Generic.List[string]
	if ($positives.Count -eq 0 -or @($positives | Where-Object { $_.Term -ceq "all" }).Count -gt 0) {
		foreach ($item in $Items) { [void]$whole.Add($item.Name) }
	}
	foreach ($entry in $positives) {
		$term = $entry.Term
		if ($term -ceq "all") { continue }
		$matched = $false
		if ($term.Contains("/")) {
			$slash = $term.IndexOf("/")
			$suitePattern = $term.Substring(0, $slash)
			$filePattern = $term.Substring($slash + 1)
			$suites = Get-MatchingTestItems -Items $Items -Pattern $suitePattern -Kind "suite"
			foreach ($suite in $suites) {
				$fileNames = Get-SuiteTestFileNames -SuiteDir $suite.Path
				if (@($fileNames | Where-Object { Test-TestNameMatch -Name $_ -Pattern $filePattern }).Count -gt 0) {
					if (-not $filePatterns.ContainsKey($suite.Name)) {
						$filePatterns[$suite.Name] = New-Object System.Collections.Generic.List[string]
					}
					$filePatterns[$suite.Name].Add($filePattern)
					$matched = $true
				}
			}
		}
		else {
			$hits = Get-MatchingTestItems -Items $Items -Pattern $term
			foreach ($item in $hits) {
				[void]$whole.Add($item.Name)
				$matched = $true
			}
		}
		if (-not $matched) {
			if ($entry.Origin -ceq $term) { $unmatched.Add($term) } else { $unmatched.Add("$term (from $($entry.Origin))") }
		}
	}

	$excluded = New-Object 'System.Collections.Generic.HashSet[string]'
	foreach ($entry in $negatives) {
		$term = $entry.Term
		if ($term.Contains("/")) {
			Write-Warning "Excluding single suite files is not supported, ignoring: !$term"
			continue
		}
		$hits = Get-MatchingTestItems -Items $Items -Pattern $term
		if (@($hits).Count -eq 0) {
			if ($entry.Origin -ceq "!$term") { $unmatched.Add("!$term") } else { $unmatched.Add("!$term (from $($entry.Origin))") }
		}
		foreach ($hit in $hits) { [void]$excluded.Add($hit.Name) }
	}

	foreach ($term in $unmatched) {
		Write-Warning "Test filter term matched nothing: $term"
	}

	$selected = @($Items | Where-Object {
			($whole.Contains($_.Name) -or $filePatterns.ContainsKey($_.Name)) -and -not $excluded.Contains($_.Name)
		})
	if ($selected.Count -eq 0) {
		Write-Host "Error: No test items found matching filter: $Filter" -ForegroundColor Red
		return $null
	}
	# a suite selected as a whole runs all of its files
	$suiteFilePatterns = @{}
	foreach ($name in $filePatterns.Keys) {
		if (-not $whole.Contains($name)) {
			$suiteFilePatterns[$name] = [string[]]$filePatterns[$name].ToArray()
		}
	}
	return @{ Items = $selected; FilePatterns = $suiteFilePatterns }
}

# Manifest with the tests.json defaults applied (used as-is for flat test files)
function Get-DefaultTestManifest {
	param([object]$Defaults)
	$manifest = New-TestManifest
	if ($null -ne $Defaults) {
		Set-TestSettings -Manifest $manifest -Data $Defaults -Source "tests.json defaults" -OnlyKeys $script:TestDefaultKeys
	}
	return $manifest
}

# Suite manifest: built-in defaults -> tests.json defaults -> suite test.json
function Read-TestManifest {
	param (
		[Parameter(Mandatory)]
		[string]$SuiteDir,
		[object]$Defaults
	)

	$manifest = Get-DefaultTestManifest -Defaults $Defaults
	$displayName = Split-Path $SuiteDir -Leaf
	if ($displayName.StartsWith("test_")) {
		$displayName = $displayName.Substring(5)
	}
	$manifest.Name = (Get-Culture).TextInfo.ToTitleCase($displayName.Replace("_", " "))

	$manifestFile = Join-Path $SuiteDir "test.json"
	if (Test-Path $manifestFile -PathType Leaf) {
		try {
			$data = Get-Content $manifestFile -Raw -Encoding UTF8 | ConvertFrom-Json
			$names = @($data.PSObject.Properties | ForEach-Object { $_.Name })
			if ($names -contains "name") { $manifest.Name = $data.name }
			if ($names -contains "description") { $manifest.Description = $data.description }
			if ($names -contains "inherit_setup" -and $data.inherit_setup -is [bool] -and -not $data.inherit_setup) {
				$manifest.Setup = @()
			}
			Set-TestSettings -Manifest $manifest -Data $data -Source (ConvertTo-PosixPath $manifestFile)
		}
		catch {
			Write-Warning "Failed to read ${manifestFile}: $_"
		}
	}

	return $manifest
}

# psql lines loading the helper library and setting search_path
function Get-TestPreamble {
	param([hashtable]$Manifest)
	$lines = @("\set QUIET on")
	if ($Manifest.Helpers) {
		$lines += "SELECT current_setting('server_version_num')::int >= 130000 AS debee_helpers_supported \gset"
		$lines += "\if :debee_helpers_supported"
		$lines += $script:DebeeTestHelpersSql.Trim("`n")
		$lines += "\else"
		$lines += "\echo 'debee: test helpers need PostgreSQL 13+, not loaded'"
		$lines += "\endif"
	}
	if ($Manifest.SearchPath) {
		$lines += "SET search_path = $($Manifest.SearchPath);"
	}
	$lines += "\set QUIET off"
	return , $lines
}

function Get-PsqlInclude {
	param([string]$Path)
	return "\i '" + ((ConvertTo-PosixPath $Path) -replace "'", "\'") + "'"
}

# Write lines to a temp file and run it with psql (stdout + stderr merged by the OS, so lines keep
# their order). Returns @{ ExitCode; Output }; ExitCode $null = psql not found.
function Invoke-TestWrapper {
	param([string[]]$Lines)

	# the psql variables as \set lines, as this command line goes through cmd / sh
	$variableLines = @()
	for ($i = 0; $i -lt $PsqlVariables.Count; $i += 2) {
		$name, $value = $PsqlVariables[$i + 1] -split '=', 2
		$variableLines += "\set $name '" + ($value -replace '\\', '\\' -replace "'", "''") + "'"
	}
	$Lines = $variableLines + $Lines

	$psqlCmd = if ($Env:DBPSQLFILE) { $Env:DBPSQLFILE } else { "psql" }
	$psqlPath = Get-Command $psqlCmd -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
	if (-not $psqlPath) {
		Write-Host "Error: psql command not found: $psqlCmd" -ForegroundColor Red
		return @{ ExitCode = $null; Output = "" }
	}

	$tmpFile = Join-Path ([System.IO.Path]::GetTempPath()) ("debee-test-" + [guid]::NewGuid().ToString("N") + ".sql")
	try {
		[System.IO.File]::WriteAllText($tmpFile, ($Lines -join "`n") + "`n", (New-Object System.Text.UTF8Encoding($false)))

		$psi = New-Object System.Diagnostics.ProcessStartInfo
		$isWin = [System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT
		if ($isWin) {
			$psi.FileName = $Env:ComSpec
			$psi.Arguments = '/d /s /c ""' + $psqlPath.Source + '" -X -f "' + $tmpFile + '" 2>&1"'
		}
		else {
			$psi.FileName = "sh"
			$psi.Arguments = "-c '""`$0"" -X -f ""`$1"" 2>&1' '" + $psqlPath.Source + "' '" + $tmpFile + "'"
		}
		$psi.UseShellExecute = $false
		$psi.RedirectStandardOutput = $true
		$psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
		$process = [System.Diagnostics.Process]::Start($psi)
		$output = $process.StandardOutput.ReadToEnd()
		$process.WaitForExit()
		return @{ ExitCode = $process.ExitCode; Output = $output }
	}
	finally {
		if (Test-Path $tmpFile) {
			Remove-Item $tmpFile -Force
		}
	}
}

function Split-TestOutput {
	param([string]$Output)
	$lines = @($Output -split "\r?\n")
	if ($lines.Count -gt 0 -and $lines[-1] -eq "") {
		$lines = @($lines | Select-Object -First ($lines.Count - 1))
	}
	return , $lines
}

function Add-TestLineCounts {
	param([string[]]$Lines, [object]$Result)
	foreach ($line in $Lines) {
		switch (Get-TestLineKind $line) {
			"PASS" { $Result.PassCount++ }
			"FAIL" { $Result.FailCount++ }
			"SKIP" { $Result.SkipCount++ }
			"KNOWN" { $Result.KnownCount++ }
			"ERROR" { $Result.ErrorCount++ }
		}
	}
}

# Verbose: every line, coloured. Otherwise only FAIL / ERROR lines.
function Write-TestLines {
	param([string[]]$Lines, [switch]$ShowDetail)
	foreach ($line in $Lines) {
		$kind = Get-TestLineKind $line
		if ($kind -eq "FAIL" -or $kind -eq "ERROR") {
			Write-Host "  $line" -ForegroundColor Red
		}
		elseif (-not $ShowDetail) {
			continue
		}
		elseif ($kind -eq "PASS") {
			Write-Host "  $line" -ForegroundColor Green
		}
		elseif ($kind -eq "SKIP" -or $kind -eq "KNOWN") {
			Write-Host "  $line" -ForegroundColor Yellow
		}
		else {
			Write-Host "  $line"
		}
	}
}

# Run one SQL test file in its own psql session (helpers + search_path first)
function Invoke-TestSqlFile {
	param (
		[Parameter(Mandatory)]
		[string]$FilePath,
		[hashtable]$Manifest,
		[switch]$ShowDetail
	)

	$result = New-TestResult -Name (Split-Path $FilePath -Leaf)
	$run = Invoke-TestWrapper -Lines ((Get-TestPreamble -Manifest $Manifest) + @(Get-PsqlInclude $FilePath))
	if ($null -eq $run.ExitCode) {
		$result.Passed = $false
		$result.Error = $true
		return $result
	}

	$lines = Split-TestOutput $run.Output
	Add-TestLineCounts -Lines $lines -Result $result
	$result.Error = $run.ExitCode -ne 0
	$result.Passed = $result.FailCount -eq 0 -and $result.ErrorCount -eq 0 -and -not $result.Error
	if ($ShowDetail -or -not $result.Passed) {
		Write-TestLines -Lines $lines -ShowDetail:$ShowDetail
	}
	return $result
}

# Transaction isolation: shared setup + 000_* + test files in one BEGIN ... ROLLBACK.
# The setup phase stops at the first error; with continue_on_failure the test phase runs every
# statement in its own savepoint (ON_ERROR_ROLLBACK), so one failure does not hide the rest.
function Invoke-SuiteTransaction {
	param (
		[Parameter(Mandatory)]
		[hashtable]$Manifest,
		[string[]]$SetupFiles = @(),
		[string[]]$MainFiles = @(),
		[switch]$ShowDetail
	)

	$result = New-TestResult -Name $Manifest.Name -IsSuite $true

	$lines = @("\set ON_ERROR_STOP on", "BEGIN;") + (Get-TestPreamble -Manifest $Manifest)
	foreach ($f in $SetupFiles) {
		$lines += "\echo '>>>DEBEE_FILE: $(Split-Path $f -Leaf)<<<'"
		$lines += Get-PsqlInclude $f
	}
	$lines += "\echo '>>>DEBEE_PHASE: tests<<<'"
	if ($Manifest.ContinueOnFailure) {
		$lines += "\set ON_ERROR_STOP off"
		$lines += "\set ON_ERROR_ROLLBACK on"
	}
	foreach ($f in $MainFiles) {
		$lines += "\echo '>>>DEBEE_FILE: $(Split-Path $f -Leaf)<<<'"
		$lines += Get-PsqlInclude $f
	}
	$lines += "ROLLBACK;"

	$run = Invoke-TestWrapper -Lines $lines
	if ($null -eq $run.ExitCode) {
		$result.Passed = $false
		$result.Error = $true
		return $result
	}

	# Split the output into sections by file marker
	$current = "(preamble)"
	$sections = [ordered]@{ $current = (New-Object System.Collections.Generic.List[string]) }
	$testsStarted = $false
	foreach ($line in (Split-TestOutput $run.Output)) {
		if ($line -ceq ">>>DEBEE_PHASE: tests<<<") {
			$testsStarted = $true
			continue
		}
		if ($line -cmatch '^>>>DEBEE_FILE: (.+)<<<$') {
			$current = $matches[1]
			if (-not $sections.Contains($current)) {
				$sections[$current] = New-Object System.Collections.Generic.List[string]
			}
		}
		else {
			$sections[$current].Add($line)
		}
	}

	$result.Error = $run.ExitCode -ne 0
	$result.SetupFailed = $result.Error -and -not $testsStarted
	foreach ($sectionName in @($sections.Keys)) {
		$sectionLines = [string[]]$sections[$sectionName].ToArray()
		$section = New-TestResult
		Add-TestLineCounts -Lines $sectionLines -Result $section
		$result.PassCount += $section.PassCount
		$result.FailCount += $section.FailCount
		$result.SkipCount += $section.SkipCount
		$result.KnownCount += $section.KnownCount
		$result.ErrorCount += $section.ErrorCount
		if ($ShowDetail -or $section.FailCount -gt 0 -or $section.ErrorCount -gt 0) {
			if ($sectionName -ne "(preamble)" -and ($ShowDetail -or $sectionLines.Count -gt 0)) {
				Write-Host ""
				Write-Info "  -- $sectionName --"
			}
			Write-TestLines -Lines $sectionLines -ShowDetail:$ShowDetail
		}
	}

	if ($result.SetupFailed) {
		Write-Host ""
		Write-Host "  SETUP FAILED - tests not run" -ForegroundColor Red
	}
	$result.Passed = $result.FailCount -eq 0 -and $result.ErrorCount -eq 0 -and -not $result.Error
	return $result
}

# Run files one by one (isolation none / database). Returns $true if one failed.
function Invoke-SuiteFiles {
	param (
		[string[]]$Files = @(),
		[hashtable]$Manifest,
		[object]$Result,
		[switch]$ShowDetail,
		[switch]$NoCount,
		[switch]$StopOnFailure
	)

	$failed = $false
	foreach ($f in $Files) {
		$name = Split-Path $f -Leaf
		if ($ShowDetail) {
			Write-Host ""
			Write-Info "  -- $name --"
		}
		$fileResult = Invoke-TestSqlFile -FilePath $f -Manifest $Manifest -ShowDetail:$ShowDetail
		if (-not $NoCount) {
			$Result.PassCount += $fileResult.PassCount
			$Result.FailCount += $fileResult.FailCount
			$Result.SkipCount += $fileResult.SkipCount
			$Result.KnownCount += $fileResult.KnownCount
			$Result.ErrorCount += $fileResult.ErrorCount
		}
		if (-not $fileResult.Passed) {
			if (-not $ShowDetail) {
				Write-Host ""
				Write-Info "  -- $name --"
			}
			$failed = $true
			if ($StopOnFailure) {
				break
			}
		}
	}
	return $failed
}

function Invoke-CleanupFiles {
	param ([string[]]$Files = @(), [hashtable]$Manifest, [switch]$ShowDetail)
	foreach ($f in $Files) {
		$name = Split-Path $f -Leaf
		if ($ShowDetail) {
			Write-Host ""
			Write-Info "  -- $name (cleanup) --"
		}
		$cleanupResult = Invoke-TestSqlFile -FilePath $f -Manifest $Manifest -ShowDetail:$ShowDetail
		if (-not $cleanupResult.Passed) {
			if (-not $ShowDetail) {
				Write-Host ""
				Write-Info "  -- $name (cleanup) --"
			}
			Write-Warning "Cleanup file $name had issues (non-fatal)"
		}
	}
}

# Run a folder-based test suite
function Invoke-SuiteTest {
	param (
		[Parameter(Mandatory)]
		[string]$SuiteDir,
		[object]$Defaults,
		# run only matching 001-899 files (from suite/file filters)
		[string[]]$FilePatterns,
		[switch]$ShowDetail
	)

	$manifest = Read-TestManifest -SuiteDir $SuiteDir -Defaults $Defaults
	$testsDir = Get-TestsDir

	if ($ShowDetail) {
		Write-Host ""
		Write-Info "=== Suite: $($manifest.Name) ==="
		if ($manifest.Description) {
			Write-Info $manifest.Description
		}
	}

	# Shared setup files (tests.json defaults + test.json), relative to the tests folder
	$sharedSetup = @()
	foreach ($setupPath in $manifest.Setup) {
		$resolved = Join-Path $testsDir $setupPath
		if (Test-Path $resolved -PathType Leaf) {
			$sharedSetup += (ConvertTo-PosixPath $resolved)
		}
		else {
			Write-Warning "Shared setup file not found: $setupPath"
		}
	}

	# Suite files NNN_*.sql: 000 = setup, 001-899 = tests, 900-999 = cleanup
	$setupFiles = @()
	$mainFiles = @()
	$cleanupFiles = @()
	foreach ($f in (Get-ChildItem -Path $SuiteDir -File | Sort-Object Name)) {
		$relative = ConvertTo-PosixPath (Join-Path $SuiteDir $f.Name)
		if ($f.Name -match '^(\d{3})_.*\.sql$') {
			$prefix = [int]$matches[1]
			if ($prefix -ge 900) { $cleanupFiles += $relative }
			elseif ($prefix -eq 0) { $setupFiles += $relative }
			else { $mainFiles += $relative }
		}
		elseif ($f.Name -ne "test.json") {
			Write-Warning "Skipping non-matching file in suite: $($f.Name)"
		}
	}

	# suite/file filter: setup (000) and cleanup (900+) still run, tests only when they match
	if ($FilePatterns -and $FilePatterns.Count -gt 0) {
		$mainFiles = @($mainFiles | Where-Object {
				$leaf = Split-Path $_ -Leaf
				@($FilePatterns | Where-Object { Test-TestNameMatch -Name $leaf -Pattern $_ }).Count -gt 0
			})
		$selectedNames = ($mainFiles | ForEach-Object { Split-Path $_ -Leaf }) -join ", "
		Write-Info "  $(Split-Path $SuiteDir -Leaf): running only $selectedNames"
	}

	if ($manifest.Isolation -eq "transaction") {
		$result = Invoke-SuiteTransaction -Manifest $manifest -SetupFiles ($sharedSetup + $setupFiles) -MainFiles $mainFiles -ShowDetail:$ShowDetail
		$mainFailed = -not $result.Passed
	}
	else {
		$result = New-TestResult -Name $manifest.Name -IsSuite $true
		if ($manifest.Isolation -eq "database") {
			# Recreate / restore failures are reported by those steps; they do not fail the test run itself
			$failedBefore = $script:DebeeFailed
			Write-Info "  [database isolation] Recreating database..."
			Recreate-Database | Out-Host
			if ($Env:DBBACKUPFILE) {
				Write-Info "  [database isolation] Restoring database..."
				Restore-Database | Out-Host
			}
			$script:DebeeFailed = $failedBefore
			if ($Env:DBDESTDB) {
				Set-CurrentDatabase -databaseName $Env:DBDESTDB
			}
		}
		# Shared setup runs file by file and is not counted; 000_* files count like tests
		[void](Invoke-SuiteFiles -Files $sharedSetup -Manifest $manifest -Result $result -ShowDetail:$ShowDetail -NoCount)
		$mainFailed = Invoke-SuiteFiles -Files ($setupFiles + $mainFiles) -Manifest $manifest -Result $result -ShowDetail:$ShowDetail -StopOnFailure:(-not $manifest.ContinueOnFailure)
		$result.Passed = (-not $mainFailed) -and $result.FailCount -eq 0 -and $result.ErrorCount -eq 0
	}

	# Cleanup always runs individually, after the rollback in transaction mode
	if ($cleanupFiles.Count -gt 0 -and ($manifest.AlwaysCleanup -or -not $mainFailed)) {
		Invoke-CleanupFiles -Files $cleanupFiles -Manifest $manifest -ShowDetail:$ShowDetail
	}

	$result.Name = $manifest.Name
	$result.IsSuite = $true
	if ($result.Passed) {
		if ($ShowDetail -and -not $Silent) {
			Write-Host ""
			Write-Host "Suite $($manifest.Name): PASSED" -ForegroundColor Green
		}
	}
	else {
		Write-Host ""
		Write-Host "Error: Suite $($manifest.Name): FAILED" -ForegroundColor Red
	}
	return $result
}

# Run a flat test_*.sql file
function Invoke-FlatTest {
	param (
		[Parameter(Mandatory)]
		[string]$TestFile,
		[hashtable]$Manifest,
		[switch]$ShowDetail
	)

	$name = Split-Path $TestFile -Leaf
	if ($ShowDetail) {
		Write-Host ""
		Write-Info "--- $name ---"
	}
	$result = Invoke-TestSqlFile -FilePath $TestFile -Manifest $Manifest -ShowDetail:$ShowDetail
	if (-not $ShowDetail -and -not $result.Passed) {
		Write-Host ""
		Write-Host "--- $name --- " -NoNewline
		Write-Host "FAILED" -ForegroundColor Red
	}
	$result.IsSuite = $false
	return $result
}

# Run SQL test files and test suites from the tests folder (DBTESTSDIR, default tests).
# Returns $true when every test passed.
function Run-Tests {
	param (
		[string]$Filter = "all",
		[switch]$ShowDetail
	)

	$testsDir = Get-TestsDir

	if (-not (Test-Path $testsDir -PathType Container)) {
		Write-Warning "Tests directory not found: $testsDir"
		return $false
	}

	if (-not $Env:DBDESTDB) {
		Write-Host "Error: DBDESTDB not defined in environment" -ForegroundColor Red
		return $false
	}

	Set-CurrentDatabase -databaseName $Env:DBDESTDB

	# Discover test items: flat test_*.sql files + test_*/ directories
	$testItems = New-Object System.Collections.Generic.List[object]
	foreach ($entry in (Get-ChildItem -Path $testsDir | Sort-Object Name)) {
		$relative = ConvertTo-PosixPath (Join-Path $testsDir $entry.Name)
		if ($entry.PSIsContainer -and $entry.Name.StartsWith("test_")) {
			$testItems.Add([pscustomobject]@{ Type = "suite"; Path = $relative; Name = $entry.Name })
		}
		elseif (-not $entry.PSIsContainer -and $entry.Name.StartsWith("test_") -and $entry.Name.EndsWith(".sql")) {
			$testItems.Add([pscustomobject]@{ Type = "file"; Path = $relative; Name = $entry.Name })
		}
	}

	# Global ordering and defaults from tests.json
	$config = Read-TestsConfig -TestsDir $testsDir
	if ($config.Order.Count -gt 0) {
		$ordered = New-Object System.Collections.Generic.List[object]
		foreach ($name in $config.Order) {
			$match = $testItems | Where-Object { $_.Name -ceq $name } | Select-Object -First 1
			if ($match) {
				$ordered.Add($match)
				[void]$testItems.Remove($match)
			}
		}
		$ordered.AddRange($testItems)
		$testItems = $ordered
	}

	# Apply filter (terms, globs, @groups, suite/file, !exclusions)
	if ($testItems.Count -eq 0) {
		Write-Warning "No test items found in $testsDir"
		return $false
	}
	$selection = Select-TestItems -Items $testItems.ToArray() -Filter $Filter -Groups $config.Groups
	if ($null -eq $selection) {
		return $false
	}
	$selected = @($selection.Items)
	$suiteFilePatterns = $selection.FilePatterns

	$fileCount = @($selected | Where-Object { $_.Type -eq "file" }).Count
	$suiteCount = @($selected | Where-Object { $_.Type -eq "suite" }).Count
	if ($ShowDetail) {
		Write-Info "Running $($selected.Count) test item(s) ($fileCount file(s), $suiteCount suite(s))..."
	}

	$flatManifest = Get-DefaultTestManifest -Defaults $config.Defaults
	$results = New-Object System.Collections.Generic.List[object]
	foreach ($item in $selected) {
		if ($item.Type -eq "file") {
			$results.Add((Invoke-FlatTest -TestFile $item.Path -Manifest $flatManifest -ShowDetail:$ShowDetail))
		}
		else {
			$patterns = $null
			if ($suiteFilePatterns.ContainsKey($item.Name)) { $patterns = $suiteFilePatterns[$item.Name] }
			$results.Add((Invoke-SuiteTest -SuiteDir $item.Path -Defaults $config.Defaults -FilePatterns $patterns -ShowDetail:$ShowDetail))
		}
	}

	# Summary
	$totalPass = 0; $totalFail = 0; $totalSkip = 0; $totalKnown = 0; $totalErrors = 0
	$suitePassed = 0; $suiteFailed = 0; $filePassed = 0; $fileFailed = 0
	foreach ($r in $results) {
		$totalPass += $r.PassCount
		$totalFail += $r.FailCount
		$totalSkip += $r.SkipCount
		$totalKnown += $r.KnownCount
		# psql errors that are not FAIL assertions, plus runs that died without any counted line
		$totalErrors += $r.ErrorCount
		if ($r.Error -and $r.ErrorCount -eq 0 -and $r.FailCount -eq 0) { $totalErrors++ }
		if ($r.IsSuite) {
			if ($r.Passed) { $suitePassed++ } else { $suiteFailed++ }
		}
		else {
			if ($r.Passed) { $filePassed++ } else { $fileFailed++ }
		}
	}

	Write-Host ""
	Write-Info "=== Test Summary ==="
	if (-not $Silent) { Write-Host "PASSED: $totalPass" -ForegroundColor Green }
	if ($totalFail -gt 0 -or $totalErrors -gt 0) {
		Write-Host "Error: FAILED: $totalFail" -ForegroundColor Red
	}
	else {
		Write-Info "FAILED: $totalFail"
	}
	if ($totalSkip -gt 0 -and -not $Silent) {
		Write-Host "SKIPPED: $totalSkip" -ForegroundColor Yellow
	}
	if ($totalKnown -gt 0 -and -not $Silent) {
		Write-Host "KNOWN ISSUES: $totalKnown" -ForegroundColor Yellow
	}
	if ($totalErrors -gt 0) {
		Write-Host "Error: ERRORS: $totalErrors" -ForegroundColor Red
	}
	Write-Info "Total:  $($totalPass + $totalFail)"
	if ($suiteCount -gt 0) {
		Write-Info "Suites: $suitePassed passed, $suiteFailed failed"
	}
	if ($fileCount -gt 0) {
		Write-Info "Files:  $filePassed passed, $fileFailed failed"
	}

	return ($suiteFailed -eq 0 -and $fileFailed -eq 0)
}

# updateDebee and the daily update check: the same steps and messages as DEBEE_UPDATER_PY in debee.py /
# debee.sh (Python name -> here: fetch_release -> Get-DebeeRelease, get_update_plan -> Get-DebeeUpdatePlan,
# process_update_actions -> Install-DebeeUpdate, update_debee -> Update-Debee, ...). The functions carry
# "Debee" in their noun so they are easy to tell from the database operations around them.

#region Constants
$script:DebeeDefaultUpdateUrl = "https://github.com/KeenMate/debee/releases"
$script:DebeeScriptFiles = [ordered]@{ ps1 = "debee.ps1"; sh = "debee.sh"; py = "debee.py" }
$script:DebeeFeatureNames = @("AI", "VERSIONTABLE", "DOCS")
$script:DebeeOnValues = @("on", "true", "1", "yes")
$script:DebeeOffValues = @("off", "false", "0", "no")
$script:DebeeManifestPath = "debee/manifest.json"
$script:DebeeStateDirectory = ".debee"
$script:DebeeCheckFile = "$script:DebeeStateDirectory/update-check.json"
$script:DebeeCheckInterval = 24 * 60 * 60
$script:DebeeCheckTimeout = 2
$script:DebeeDownloadTimeout = 60
$script:DebeeFirstRelease = "1.5.0"
$script:DebeeVersionPattern = "^[0-9A-Za-z._-]+$"
$script:DebeeZipPattern = "^debee-[0-9A-Za-z._-]+\.zip$"
$script:DebeeSha256Pattern = "^[0-9a-fA-F]{64}$"
$script:DebeeUpdateCommandHint = ".\debee.ps1 -Operations updateDebee"
#endregion

# Set when the user answers anything but "yes": the operation loop then adds no error line
$script:DebeeAborted = $false

function Get-DebeeFullPath {
	param([string]$Path)
	if ([System.IO.Path]::IsPathRooted($Path)) { return [System.IO.Path]::GetFullPath($Path) }
	return [System.IO.Path]::GetFullPath((Join-Path (Get-Location).ProviderPath $Path))
}

# Paths and group names compare case-sensitively, as in the Python updater
function New-DebeeFileMap {
	return , (New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal))
}

function New-DebeeNameSet {
	return , (New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal))
}

function Test-DebeeJsonObject {
	param($Value)
	return $Value -is [System.Management.Automation.PSCustomObject]
}

function Get-DebeeReleaseSourceUrl {
	$baseUrl = "$Env:DEBEEUPDATEURL".Trim()
	if ($baseUrl) { return $baseUrl }
	return $script:DebeeDefaultUpdateUrl
}

# Comparable key: 1.5 == 1.5.0, 1.5.0-rc1 < 1.5.0, anything unparsable is older than any version
function Get-DebeeVersionKey {
	param([string]$Value)
	$core, $suffix = $Value -split "-", 2
	$parts = New-Object System.Collections.Generic.List[int]
	foreach ($part in $core.Split(".")) {
		$number = 0
		if (-not [int]::TryParse($part, [ref]$number)) { return , @(-1) }
		$parts.Add($number)
	}
	while ($parts.Count -lt 3) { $parts.Add(0) }
	$parts.Add($(if ($suffix) { 0 } else { 1 }))
	return , $parts.ToArray()
}

function Compare-DebeeVersion {
	param([string]$Left, [string]$Right)
	$leftKey = Get-DebeeVersionKey -Value $Left
	$rightKey = Get-DebeeVersionKey -Value $Right
	for ($i = 0; $i -lt [Math]::Max($leftKey.Count, $rightKey.Count); $i++) {
		if ($i -ge $leftKey.Count) { return -1 }
		if ($i -ge $rightKey.Count) { return 1 }
		if ($leftKey[$i] -ne $rightKey[$i]) { return [Math]::Sign($leftKey[$i] - $rightKey[$i]) }
	}
	return 0
}

# A plain relative path inside the project folder
function Test-DebeeSafePath {
	param([string]$Path)
	return [bool]($Path -and -not $Path.StartsWith("/") -and -not $Path.StartsWith("\") -and -not $Path.Contains(":") `
		-and (($Path -replace "\\", "/").Split("/") -notcontains ".."))
}

# SHA-256 of bytes, or of a file with CRLF read as LF, so a checkout with Windows line endings matches the release
function Get-DebeeSha256 {
	param([byte[]]$Bytes, [string]$Path)
	if ($Path) {
		$latin1 = [System.Text.Encoding]::GetEncoding(28591)  # one char per byte: the replace keeps every other byte
		$text = $latin1.GetString([System.IO.File]::ReadAllBytes((Get-DebeeFullPath -Path $Path)))
		$Bytes = $latin1.GetBytes($text.Replace("`r`n", "`n"))
	}
	$sha = [System.Security.Cryptography.SHA256]::Create()
	try { return ([System.BitConverter]::ToString($sha.ComputeHash($Bytes)) -replace "-", "").ToLower() }
	finally { $sha.Dispose() }
}

# A file of the release source: GitHub (or another http server) or a local folder
function Invoke-DebeeReleaseDownload {
	param([string]$BaseUrl, [string]$Path, [int]$Timeout)
	if ($BaseUrl -match "^https?://") {
		$ProgressPreference = "SilentlyContinue"  # the progress bar slows Windows PowerShell 5.1 downloads a lot
		[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
		$file = [System.IO.Path]::GetTempFileName()
		try {
			Invoke-WebRequest -Uri ($BaseUrl.TrimEnd("/") + "/" + $Path) -OutFile $file -UseBasicParsing `
				-TimeoutSec $Timeout -Headers @{ "User-Agent" = "debee" } -ErrorAction Stop | Out-Null
			return , [System.IO.File]::ReadAllBytes($file)
		}
		finally { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
	}
	return , [System.IO.File]::ReadAllBytes((Get-DebeeFullPath -Path (Join-Path $BaseUrl $Path)))
}

# The release description debee.json ({version, zip, sha256}) of a version, or of the latest release
function Get-DebeeRelease {
	param([string]$BaseUrl, [string]$ReleaseVersion, [int]$Timeout)
	$path = if ($ReleaseVersion) { "download/v$ReleaseVersion/debee.json" } else { "latest/download/debee.json" }
	$bytes = Invoke-DebeeReleaseDownload -BaseUrl $BaseUrl -Path $path -Timeout $Timeout
	$release = [System.Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json
	if (-not (Test-DebeeJsonObject -Value $release) -or $release.version -isnot [string] -or $release.zip -isnot [string] -or
		$release.sha256 -isnot [string] -or $release.version -cnotmatch $script:DebeeVersionPattern -or
		$release.zip -cnotmatch $script:DebeeZipPattern -or $release.sha256 -cnotmatch $script:DebeeSha256Pattern) {
		throw "$path is not a debee release description"
	}
	return $release
}

# 'a; b,c' -> a, b, c
function Split-DebeeSettingList {
	param([string]$Value)
	return @(($Value -replace ",", ";").Split(";") | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

# DEBEESCRIPTS as groups (ps1, sh, py); default the scripts in the folder, else the running one
function Get-DebeeSelectedScript {
	param([string]$Running)
	$value = "$Env:DEBEESCRIPTS".Trim()
	$scripts = New-DebeeNameSet
	if (-not $value) {
		foreach ($group in $script:DebeeScriptFiles.Keys) {
			if (Test-Path -LiteralPath $script:DebeeScriptFiles[$group] -PathType Leaf) { [void]$scripts.Add($group) }
		}
		if ($scripts.Count -eq 0) { [void]$scripts.Add($Running) }
		return , $scripts
	}
	foreach ($item in Split-DebeeSettingList -Value $value) {
		$group = $item.ToLower().TrimStart(".")
		if (-not $script:DebeeScriptFiles.Contains($group)) { throw "DEBEESCRIPTS: unknown script '$item' (use ps1, sh, py)" }
		[void]$scripts.Add($group)
	}
	return , $scripts
}

# DEBEEFEATURES (NAME:on|off;...) as the set of features that are on; a mistake throws
function Get-DebeeEnabledFeature {
	$features = New-DebeeNameSet
	foreach ($name in $script:DebeeFeatureNames) { [void]$features.Add($name) }
	foreach ($item in Split-DebeeSettingList -Value "$Env:DEBEEFEATURES") {
		$written, $state = $item -split ":", 2
		$name = $written.Trim().ToUpper()
		$state = "$state".Trim().ToLower()
		if ($script:DebeeFeatureNames -notcontains $name) { throw "DEBEEFEATURES: unknown feature '$($written.Trim())' (use AI, VERSIONTABLE, DOCS)" }
		if ($script:DebeeOnValues -contains $state) { [void]$features.Add($name) }
		elseif ($script:DebeeOffValues -contains $state) { [void]$features.Remove($name) }
		else { throw "DEBEEFEATURES: '$item' must be NAME:on or NAME:off" }
	}
	return , $features
}

# DEBEEFEATURES for one feature: updateDebee reports mistakes; here anything but an off value keeps it on
function Test-DebeeFeature {
	param([string]$Name)
	$isEnabled = $true
	foreach ($item in Split-DebeeSettingList -Value "$Env:DEBEEFEATURES") {
		$itemName, $state = $item -split ":", 2
		if ($itemName.Trim().ToUpper() -eq $Name) { $isEnabled = $script:DebeeOffValues -notcontains "$state".Trim().ToLower() }
	}
	return $isEnabled
}

# Version and files of the installed debee/manifest.json; entries with unsafe paths are ignored
function Read-DebeeInstalledManifest {
	param([string]$Path)
	$result = @{ Version = ""; Files = (New-DebeeFileMap) }
	try {
		$data = [System.IO.File]::ReadAllText((Get-DebeeFullPath -Path $Path)) | ConvertFrom-Json
		if (-not (Test-DebeeJsonObject -Value $data)) { return $result }
		$version = if ($null -eq $data.version) { "" } else { $data.version }
		if ($version -isnot [string] -or ($null -ne $data.files -and -not (Test-DebeeJsonObject -Value $data.files))) { return $result }
		$result.Version = $version
		if ($null -eq $data.files) { return $result }
		foreach ($property in $data.files.PSObject.Properties) {
			if ((Test-DebeeSafePath -Path $property.Name) -and (Test-DebeeJsonObject -Value $property.Value)) {
				$result.Files[$property.Name] = @{ sha256 = "$($property.Value.sha256)"; group = "$($property.Value.group)" }
			}
		}
	}
	catch { $result = @{ Version = ""; Files = (New-DebeeFileMap) } }
	return $result
}

# Files of the release's debee/manifest.json, each checked against the extracted zip
function Read-DebeeReleaseManifest {
	param([string]$SourceRoot)
	$manifestPath = Join-Path $SourceRoot $script:DebeeManifestPath
	if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { throw "no $script:DebeeManifestPath" }
	$files = $null
	try { $files = ([System.IO.File]::ReadAllText($manifestPath) | ConvertFrom-Json).files } catch { }
	if (-not (Test-DebeeJsonObject -Value $files) -or @($files.PSObject.Properties).Count -eq 0) {
		throw "no files in $script:DebeeManifestPath"
	}
	$result = New-DebeeFileMap
	foreach ($property in $files.PSObject.Properties) {
		$path = $property.Name
		if (-not (Test-DebeeSafePath -Path $path) -or $path -ceq $script:DebeeManifestPath) {
			throw "unsafe path in $($script:DebeeManifestPath): $path"
		}
		$entry = $property.Value
		$source = Join-Path $SourceRoot $path
		if (-not (Test-DebeeJsonObject -Value $entry) -or -not (Test-Path -LiteralPath $source -PathType Leaf) -or
			(Get-DebeeSha256 -Path $source) -cne "$($entry.sha256)") {
			throw "$path does not match the release manifest"
		}
		$result[$path] = @{ sha256 = "$($entry.sha256)"; group = "$($entry.group)" }
	}
	return , $result
}

function Save-DebeeManifest {
	param([string]$SourceRoot)
	$manifest = Get-DebeeFullPath -Path $script:DebeeManifestPath
	New-Item -ItemType Directory -Path (Split-Path -Parent $manifest) -Force -ErrorAction Stop | Out-Null
	Copy-Item -LiteralPath (Join-Path $SourceRoot $script:DebeeManifestPath) -Destination $manifest -Force -ErrorAction Stop
}

function Initialize-DebeeStateDirectory {
	$directory = Get-DebeeFullPath -Path $script:DebeeStateDirectory
	if (-not (Test-Path -LiteralPath $directory)) { New-Item -ItemType Directory -Path $directory | Out-Null }
	$ignore = Join-Path $directory ".gitignore"
	if (-not (Test-Path -LiteralPath $ignore)) { [System.IO.File]::WriteAllText($ignore, "*`n") }  # the folder ignores itself
}

function ConvertTo-DebeeSortedArray {
	param([string[]]$Items)
	$array = [string[]]@($Items | Where-Object { $_ })
	[Array]::Sort($array, [StringComparer]::Ordinal)
	return $array
}

function Write-DebeeStderr {
	param([string]$Message, [ConsoleColor]$Color)
	if ([Console]::IsErrorRedirected) {
		[Console]::Error.WriteLine($Message)
		return
	}
	$previous = [Console]::ForegroundColor
	[Console]::ForegroundColor = $Color
	try { [Console]::Error.WriteLine($Message) }
	finally { [Console]::ForegroundColor = $previous }
}

function Write-DebeeKeptFile {
	param($Kept)
	foreach ($keptFile in $Kept) { Write-Host "Left in place, $($keptFile.Reason): $($keptFile.Path)" }
}

# At most once a day: one line on stderr when a newer release exists. Never fails the run.
function Invoke-DebeeUpdateCheck {
	try {
		$setting = "$Env:DEBEEUPDATECHECK".Trim().ToLower()
		if ($script:DebeeOffValues -contains $setting -or $Env:CI) { return }
		# Only on a terminal (scripts, containers and agents don't ask), unless DEBEEUPDATECHECK=true
		if ($script:DebeeOnValues -notcontains $setting -and [Console]::IsErrorRedirected) { return }
		$baseUrl = Get-DebeeReleaseSourceUrl
		$now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
		$isFresh = $false
		$latest = ""
		try {
			$state = [System.IO.File]::ReadAllText((Get-DebeeFullPath -Path $script:DebeeCheckFile)) | ConvertFrom-Json
			$age = $now - [double]$state.checked
			$isFresh = $state.url -ceq $baseUrl -and $age -ge 0 -and $age -lt $script:DebeeCheckInterval
			if ($state.latest -is [string]) { $latest = $state.latest }
		}
		catch { }
		if (-not $isFresh) {
			$latest = ""
			try { $latest = [string](Get-DebeeRelease -BaseUrl $baseUrl -ReleaseVersion $null -Timeout $script:DebeeCheckTimeout).version }
			catch { }  # offline, blocked, a bad answer: the check stays silent
			try {
				Initialize-DebeeStateDirectory
				$json = [ordered]@{ url = $baseUrl; checked = $now; latest = $latest } | ConvertTo-Json -Compress
				[System.IO.File]::WriteAllText((Get-DebeeFullPath -Path $script:DebeeCheckFile), $json)
			}
			catch { }
		}
		if ($latest -and (Compare-DebeeVersion -Left $latest -Right $DebeeVersion) -gt 0) {
			Write-DebeeStderr -Message "debee $latest is available (you have $DebeeVersion), update with: $script:DebeeUpdateCommandHint" -Color Yellow
		}
	}
	catch { }
}

function Expand-DebeeRelease {
	param([byte[]]$Bytes, [string]$Folder)
	Add-Type -AssemblyName System.IO.Compression.FileSystem
	$archivePath = Join-Path $Folder "release.zip"
	[System.IO.File]::WriteAllBytes($archivePath, $Bytes)
	$root = Join-Path $Folder "release"
	$archive = [System.IO.Compression.ZipFile]::OpenRead($archivePath)
	try {
		foreach ($entry in $archive.Entries) {
			if (-not (Test-DebeeSafePath -Path $entry.FullName)) { throw "unsafe path in the release zip: $($entry.FullName)" }
		}
	}
	finally { $archive.Dispose() }
	[System.IO.Compression.ZipFile]::ExtractToDirectory($archivePath, $root)
	return $root
}

function New-DebeeUpdateAction {
	param([string]$Verb, [string]$Path)
	return [pscustomobject]@{ Verb = $Verb; Path = $Path }
}

# What to add, update and remove; local changes in the way (conflicts); files left alone and why
function Get-DebeeUpdatePlan {
	param($NewFiles, $OldFiles, $Wanted)
	$actions = New-Object System.Collections.Generic.List[object]
	$conflicts = New-Object System.Collections.Generic.List[string]
	$kept = New-Object System.Collections.Generic.List[object]
	foreach ($path in ConvertTo-DebeeSortedArray -Items @($Wanted)) {
		if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
			$actions.Add((New-DebeeUpdateAction -Verb "add" -Path $path))
			continue
		}
		$current = Get-DebeeSha256 -Path $path
		if ($current -ceq $NewFiles[$path].sha256) { continue }
		$installed = if ($OldFiles.ContainsKey($path)) { $OldFiles[$path].sha256 } else { "" }
		if ($installed -and $current -cne $installed) { $conflicts.Add($path) }
		$actions.Add((New-DebeeUpdateAction -Verb "update" -Path $path))
	}
	$others = New-DebeeNameSet
	foreach ($path in @($OldFiles.Keys) + @($NewFiles.Keys)) { if (-not $Wanted.Contains($path)) { [void]$others.Add($path) } }
	foreach ($path in ConvertTo-DebeeSortedArray -Items @($others)) {
		if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
		$installed = if ($OldFiles.ContainsKey($path)) { $OldFiles[$path].sha256 } else { "" }
		$released = if ($NewFiles.ContainsKey($path)) { $NewFiles[$path].sha256 } else { "" }
		if (-not $installed) {
			$kept.Add([pscustomobject]@{ Path = $path; Reason = "not installed by updateDebee" })
		}
		elseif (@($installed, $released) -ccontains (Get-DebeeSha256 -Path $path)) {
			$actions.Add((New-DebeeUpdateAction -Verb "remove" -Path $path))
		}
		else {
			$kept.Add([pscustomobject]@{ Path = $path; Reason = "changed locally" })
		}
	}
	return [pscustomobject]@{ Actions = $actions; Conflicts = $conflicts; Kept = $kept }
}

function Remove-DebeeEmptyFolder {
	param([string]$Path)
	$folder = Split-Path -Parent $Path
	while ($folder -and ($folder -replace "\\", "/").Split("/")[0] -eq "debee" -and (Test-Path -LiteralPath $folder -PathType Container) `
			-and -not (Get-ChildItem -LiteralPath $folder -Force)) {
		Remove-Item -LiteralPath $folder -Force
		$folder = Split-Path -Parent $folder
	}
}

function Get-DebeeStagedPath {
	param([string]$Path)
	return (Get-DebeeFullPath -Path $Path) + ".debee-new"
}

function Remove-DebeeStagedFile {
	param($Steps)
	foreach ($step in $Steps) {
		$staged = Get-DebeeStagedPath -Path $step.Path
		if ($step.Verb -ne "remove" -and (Test-Path -LiteralPath $staged)) { Remove-Item -LiteralPath $staged -Force }
	}
}

# Stage every new file and back up every replaced one, then swap them in; on an error undo what was done
function Install-DebeeUpdate {
	param($Actions, [string]$SourceRoot, [string]$BackupDirectory)
	$ErrorActionPreference = "Stop"
	$steps = New-Object System.Collections.Generic.List[object]
	foreach ($action in $Actions) { $steps.Add($action) }
	$manifestVerb = if (Test-Path -LiteralPath $script:DebeeManifestPath -PathType Leaf) { "update" } else { "add" }
	$steps.Add((New-DebeeUpdateAction -Verb $manifestVerb -Path $script:DebeeManifestPath))
	try {
		foreach ($step in $steps) {
			$target = Get-DebeeFullPath -Path $step.Path
			if ($step.Verb -ne "add" -and (Test-Path -LiteralPath $target -PathType Leaf)) {
				$copy = Get-DebeeFullPath -Path (Join-Path $BackupDirectory $step.Path)
				New-Item -ItemType Directory -Path (Split-Path -Parent $copy) -Force | Out-Null
				Copy-Item -LiteralPath $target -Destination $copy -Force
			}
			if ($step.Verb -ne "remove") {
				$staged = Get-DebeeStagedPath -Path $step.Path
				New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
				Copy-Item -LiteralPath (Join-Path $SourceRoot $step.Path) -Destination $staged -Force
				if ($step.Path.EndsWith(".sh") -and ($IsLinux -or $IsMacOS)) { chmod 755 $staged }
			}
		}
	}
	catch {
		Remove-DebeeStagedFile -Steps $steps
		throw
	}
	$done = New-Object System.Collections.Generic.List[object]
	try {
		foreach ($step in $steps) {
			$target = Get-DebeeFullPath -Path $step.Path
			if ($step.Verb -eq "remove") {
				Remove-Item -LiteralPath $target -Force
				Remove-DebeeEmptyFolder -Path $step.Path
			}
			elseif (Test-Path -LiteralPath $target -PathType Leaf) {
				[System.IO.File]::Replace((Get-DebeeStagedPath -Path $step.Path), $target, [NullString]::Value)
			}
			else {
				[System.IO.File]::Move((Get-DebeeStagedPath -Path $step.Path), $target)
			}
			$done.Add($step)
		}
	}
	catch {
		$message = $_.Exception.Message
		try {
			for ($i = $done.Count - 1; $i -ge 0; $i--) {
				$step = $done[$i]
				$target = Get-DebeeFullPath -Path $step.Path
				if ($step.Verb -eq "add") {
					Remove-Item -LiteralPath $target -Force
					Remove-DebeeEmptyFolder -Path $step.Path
				}
				else {
					New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
					Copy-Item -LiteralPath (Get-DebeeFullPath -Path (Join-Path $BackupDirectory $step.Path)) -Destination $target -Force
				}
			}
			Remove-DebeeStagedFile -Steps $steps
		}
		catch {
			throw "$message; undoing it failed too ($($_.Exception.Message)), copies of the replaced files are in $BackupDirectory"
		}
		throw "$message; nothing was changed"
	}
}

function Confirm-DebeeUpdate {
	$answer = $null
	try { $answer = Read-Host 'Type "yes" to update (anything else aborts)' } catch { $answer = $null }
	return ($null -ne $answer -and "$answer".Trim().ToLower() -eq "yes")
}

# updateDebee: install a release in the current folder. Fails through Set-Failed like the other operations.
function Update-Debee {
	param([string]$ToVersion, [switch]$AssumeYes, [switch]$Force)
	$baseUrl = Get-DebeeReleaseSourceUrl
	$ToVersion = "$ToVersion".Trim()
	if ($ToVersion -match "^v") { $ToVersion = $ToVersion.Substring(1) }
	try {
		$scripts = Get-DebeeSelectedScript -Running "ps1"
		$features = Get-DebeeEnabledFeature
	}
	catch {
		Set-Failed $_.Exception.Message
		return
	}
	try { $release = Get-DebeeRelease -BaseUrl $baseUrl -ReleaseVersion $ToVersion -Timeout $script:DebeeDownloadTimeout }
	catch {
		if ($ToVersion) {
			Set-Failed ("cannot read the release $ToVersion from ${baseUrl}: $($_.Exception.Message)" +
				" (updateDebee installs releases from $script:DebeeFirstRelease on)")
		}
		else {
			Set-Failed "cannot read the release from ${baseUrl}: $($_.Exception.Message)"
		}
		return
	}
	$releaseVersion = $release.version
	if (-not $ToVersion -and (Compare-DebeeVersion -Left $releaseVersion -Right $DebeeVersion) -lt 0) {
		Write-Host "debee $DebeeVersion is newer than the latest release $releaseVersion, nothing to update"
		return
	}

	$folder = Join-Path ([System.IO.Path]::GetTempPath()) ("debee-update-" + [guid]::NewGuid().ToString("N"))
	New-Item -ItemType Directory -Path $folder | Out-Null
	try {
		try { $archive = Invoke-DebeeReleaseDownload -BaseUrl $baseUrl -Path "download/v$releaseVersion/$($release.zip)" -Timeout $script:DebeeDownloadTimeout }
		catch {
			Set-Failed "cannot download $($release.zip): $($_.Exception.Message)"
			return
		}
		if ((Get-DebeeSha256 -Bytes $archive) -cne $release.sha256.ToLower()) {
			Set-Failed "$($release.zip): SHA-256 does not match the release, nothing was changed"
			return
		}
		try {
			$sourceRoot = Expand-DebeeRelease -Bytes $archive -Folder $folder
			$newFiles = Read-DebeeReleaseManifest -SourceRoot $sourceRoot
		}
		catch {
			Set-Failed "$($release.zip): $($_.Exception.Message)"
			return
		}

		$installed = Read-DebeeInstalledManifest -Path $script:DebeeManifestPath
		$installedVersion = if ($installed.Version -cmatch $script:DebeeVersionPattern) { $installed.Version } else { $DebeeVersion }
		$wanted = New-DebeeNameSet
		foreach ($path in $newFiles.Keys) {
			$group = $newFiles[$path].group
			if ($scripts.Contains($group) -or $features.Contains($group)) { [void]$wanted.Add($path) }
		}
		try { $plan = Get-DebeeUpdatePlan -NewFiles $newFiles -OldFiles $installed.Files -Wanted $wanted }
		catch {
			Set-Failed "cannot compare the files in this folder: $($_.Exception.Message)"
			return
		}

		if ($plan.Actions.Count -eq 0) {
			if ($installedVersion -cne $releaseVersion) {
				try { Save-DebeeManifest -SourceRoot $sourceRoot }
				catch {
					Set-Failed "cannot write $($script:DebeeManifestPath): $($_.Exception.Message)"
					return
				}
			}
			Write-Host "debee $releaseVersion is installed, nothing to update"
			Write-DebeeKeptFile -Kept $plan.Kept
			return
		}

		if ($installedVersion -cne $releaseVersion) { Write-Host "debee $installedVersion -> $releaseVersion" }
		else { Write-Host "debee $releaseVersion" }
		foreach ($action in $plan.Actions) { Write-Host ("  " + $action.Verb.PadRight(7) + " " + $action.Path) }
		Write-DebeeKeptFile -Kept $plan.Kept
		foreach ($action in $plan.Actions) {
			if ($action.Verb -eq "remove" -and $action.Path -ceq $script:DebeeScriptFiles["ps1"]) {
				Write-Host "Warning: debee.ps1 removes itself (ps1 is not in DEBEESCRIPTS)" -ForegroundColor Yellow
			}
		}
		$backupDirectory = "$script:DebeeStateDirectory/backup/$installedVersion-" + (Get-Date -Format "yyyyMMddHHmmss")
		if ($plan.Conflicts.Count -gt 0 -and -not $Force) {
			Set-Failed ("changed locally since the last update: " + ($plan.Conflicts -join ", ") +
				". Run again with -Force to overwrite them (copies go to $backupDirectory)")
			return
		}

		if (-not $AssumeYes -and -not (Confirm-DebeeUpdate)) {
			$script:DebeeAborted = $true
			Set-Failed "Update aborted by user."
			return
		}

		try {
			Initialize-DebeeStateDirectory
			Install-DebeeUpdate -Actions $plan.Actions -SourceRoot $sourceRoot -BackupDirectory $backupDirectory
		}
		catch {
			Set-Failed "update failed: $($_.Exception.Message)"
			return
		}
	}
	finally { Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue }

	$count = $plan.Actions.Count
	Write-Host "Updated debee to $releaseVersion ($count $(if ($count -eq 1) { 'file' } else { 'files' }))" -ForegroundColor Green
	if (@($plan.Actions | Where-Object { $_.Verb -ne "add" }).Count -gt 0) {
		Write-Host "Copies of the replaced files: $backupDirectory"
	}
	$notes = "debee/release-notes/$releaseVersion.md"
	if (Test-Path -LiteralPath $notes -PathType Leaf) { Write-Host "Release notes: $notes" }
}

if ($Operations -contains "updateDebee" -and $Operations.Count -gt 1) {
	Write-Host "Error: updateDebee runs on its own, without other operations" -ForegroundColor Red
	exit 1
}
if ($Operations -notcontains "updateDebee") {
	if ($ToVersion) { Write-Host "Warning: -ToVersion only applies to updateDebee, ignored" -ForegroundColor Yellow }
	if ($Force) { Write-Host "Warning: -Force only applies to updateDebee, ignored" -ForegroundColor Yellow }
}
if ($Online -and $Operations -notcontains "checkProject") {
	Write-Host "Warning: -Online only applies to checkProject, ignored" -ForegroundColor Yellow
}
if ($Operations -notcontains "investigate") {
	if ($Investigation) { Write-Host "Warning: -Investigation only applies to investigate, ignored" -ForegroundColor Yellow }
	if ($Param) { Write-Host "Warning: -Param only applies to investigate, ignored" -ForegroundColor Yellow }
	if ($AllowWrites) { Write-Host "Warning: -AllowWrites only applies to investigate, ignored" -ForegroundColor Yellow }
}

if (-not (Test-Path $envFilePath)) {
	Write-Host "Error: Could not find $envFilePath" -ForegroundColor Red
	exit 1
}

# Read the env files: the DEBEEBASEENV chain root first, then the chosen file
$chain = Get-EnvFileChain -Path $envFilePath
if ($null -eq $chain) { exit 1 }
foreach ($path in $chain) {
	Prepare-Environment -envFilePath $path
}

# Read the local env file of the chosen environment if it exists
if (Test-Path -LiteralPath $localEnvFilePath -PathType Leaf) {
	Prepare-Environment -envFilePath $localEnvFilePath
}

if ($PrintEnv -or $ExportEnv) {
	Write-DebeeEnv -Export:$ExportEnv
	exit 0
}

if ($operationsFromEnv) { Write-Info "Operations from DBOPERATIONS: $operationsFromEnv" }

# psql variables for every SQL file debee runs: DBDESTDB, DBENVIRONMENT (the -e name, empty without)
# and the settings named in DBPSQLVARS, so one script can serve every environment (:"DBDESTDB")
$PsqlVariables = @("-v", "DBDESTDB=$Env:DBDESTDB", "-v", "DBENVIRONMENT=$Environment")
foreach ($name in @(([string]$Env:DBPSQLVARS) -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
	if ($name -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') {
		Write-Host "Warning: DBPSQLVARS: invalid name '$name', skipped" -ForegroundColor Yellow
	}
	elseif ($name.ToUpper().Contains("PASSWORD")) {
		Write-Host "Warning: DBPSQLVARS: $name not passed, passwords stay out of the psql command line" -ForegroundColor Yellow
	}
	elseif (-not $script:EnvFileKeys.ContainsKey($name)) {
		Write-Host "Warning: DBPSQLVARS: $name is not set in the environment files, skipped" -ForegroundColor Yellow
	}
	else {
		$PsqlVariables += @("-v", ("$name=" + [System.Environment]::GetEnvironmentVariable($name)))
	}
}

# Resolve migration range: CLI param wins; otherwise fall back to env vars loaded above.
if ($UpdateStartNumber -eq -1 -and [int]$Env:DBUPDATESTARTNUMBER -gt 0) {
	$UpdateStartNumber = [int]$Env:DBUPDATESTARTNUMBER
}
if ($UpdateEndNumber -eq -1 -and [int]$Env:DBUPDATEENDNUMBER -ge 1) {
	$UpdateEndNumber = [int]$Env:DBUPDATEENDNUMBER
}

# Production confirmation
# checkProject: $DebeeCheckPy with Python (every environment, or only -Environment; -Online connects).
# An error found marks the run failed. Python's lines go straight to the output (no return value).
function Invoke-CheckProject {
	$pythonCmd = if (Get-Command python3 -ErrorAction SilentlyContinue) { "python3" } else { "python" }
	if (-not (Get-Command $pythonCmd -ErrorAction SilentlyContinue)) {
		Write-Host "Error: checkProject needs Python 3 (python3 or python on PATH)" -ForegroundColor Red
		$script:DebeeFailed = $true
		return
	}
	$checkFile = Join-Path ([System.IO.Path]::GetTempPath()) ("debee-check-" + [guid]::NewGuid().ToString("N") + ".py")
	try {
		[System.IO.File]::WriteAllText($checkFile, $DebeeCheckPy, (New-Object System.Text.UTF8Encoding($false)))
		$checkArguments = @()
		if (-not [string]::IsNullOrWhiteSpace($Environment)) { $checkArguments += "--environment=$Environment" }
		if ($Online) { $checkArguments += "--online" }
		if ($Env:NO_COLOR) { $checkArguments += "--no-color" }
		$Env:PYTHONIOENCODING = "utf-8"
		& $pythonCmd $checkFile @checkArguments
		if ($LASTEXITCODE -ne 0) { $script:DebeeFailed = $true }
	}
	finally {
		Remove-Item -LiteralPath $checkFile -Force -ErrorAction SilentlyContinue
	}
}

# investigate: $DebeeInvestigatePy with Python (-Investigation files, else DBINVESTIGATIONS).
function Invoke-Investigate {
	$pythonCmd = if (Get-Command python3 -ErrorAction SilentlyContinue) { "python3" } else { "python" }
	if (-not (Get-Command $pythonCmd -ErrorAction SilentlyContinue)) {
		Write-Host "Error: investigate needs Python 3 (python3 or python on PATH)" -ForegroundColor Red
		$script:DebeeFailed = $true
		return
	}
	$investigateFile = Join-Path ([System.IO.Path]::GetTempPath()) ("debee-investigate-" + [guid]::NewGuid().ToString("N") + ".py")
	try {
		[System.IO.File]::WriteAllText($investigateFile, $DebeeInvestigatePy, (New-Object System.Text.UTF8Encoding($false)))
		$investigateArguments = @()
		foreach ($item in @($Investigation | ForEach-Object { $_ -split ";" })) {
			if (-not [string]::IsNullOrWhiteSpace($item)) { $investigateArguments += "--file=$($item.Trim())" }
		}
		foreach ($item in @($Param)) {
			if ($item) { $investigateArguments += "--param=$item" }
		}
		if ($AllowWrites) { $investigateArguments += "--allow-writes" }
		if (-not [string]::IsNullOrWhiteSpace($Environment)) { $investigateArguments += "--environment=$Environment" }
		$investigateArguments += "--debee-version=$DebeeVersion"
		for ($index = 1; $index -lt $PsqlVariables.Count; $index += 2) {
			$investigateArguments += ("-v" + $PsqlVariables[$index])
		}
		if ($Env:NO_COLOR) { $investigateArguments += "--no-color" }
		$Env:PYTHONIOENCODING = "utf-8"
		& $pythonCmd $investigateFile @investigateArguments
		if ($LASTEXITCODE -ne 0) { $script:DebeeFailed = $true }
	}
	finally {
		Remove-Item -LiteralPath $investigateFile -Force -ErrorAction SilentlyContinue
	}
}

function Confirm-Production {
	$prodFlag = if ($Env:DBPRODENVIRONMENT) { $Env:DBPRODENVIRONMENT.Trim().ToLower() } else { "" }
	if ($prodFlag -ne "true" -and $prodFlag -ne "1") {
		return
	}
	# checkProject only reads, and so does investigate without -AllowWrites
	if (@($Operations | Where-Object { $_ -ne "checkProject" -and ($_ -ne "investigate" -or $AllowWrites) }).Count -eq 0) {
		return
	}
	if ($Yes) {
		return
	}

	$opsCsv = $Operations -join ","
	$sep = "=" * 50

	Write-Host ""
	Write-Host $sep -ForegroundColor Red
	Write-Host "  PRODUCTION ENVIRONMENT - CONFIRMATION REQUIRED" -ForegroundColor Red
	Write-Host $sep -ForegroundColor Red
	Write-Host ""
	if ($Environment) {
		Write-Host "  Environment:  $Environment"
	}
	$pgHost = if ($Env:PGHOST) { $Env:PGHOST } else { "localhost" }
	$pgPort = if ($Env:PGPORT) { $Env:PGPORT } else { "5432" }
	$pgUser = if ($Env:PGUSER) { $Env:PGUSER } else { "<unset>" }
	$destDb = if ($Env:DBDESTDB) { $Env:DBDESTDB } else { "<unset>" }
	Write-Host "  Host:         ${pgHost}:${pgPort}"
	Write-Host "  User:         $pgUser"
	Write-Host "  Target DB:    $destDb"
	Write-Host "  Operations:   $opsCsv"
	if ($Operations -contains "execSql") {
		if ($SqlFile) {
			Write-Host "  SQL file:     $SqlFile"
		}
		elseif ($Sql) {
			Write-Host "  SQL command:  $Sql"
		}
		else {
			Write-Host "  SQL:          (interactive psql session)"
		}
	}
	if ($Operations -contains "updateDatabase") {
		$rangeText = if ($UpdateStartNumber -eq -1 -and $UpdateEndNumber -eq -1) { "all" }
			elseif ($UpdateEndNumber -eq -1) { "$UpdateStartNumber onwards" }
			elseif ($UpdateStartNumber -eq -1) { "up to $UpdateEndNumber" }
			else { "$UpdateStartNumber -> $UpdateEndNumber" }
		Write-Host "  Migration range: $rangeText"
	}
	Write-Host ""

	# Non-interactive runs (no console, empty stdin) get $null or throw: both abort
	$response = $null
	try {
		$response = Read-Host '  Type "yes" to proceed (anything else aborts)'
	}
	catch {
		$response = $null
	}
	Write-Host ""

	if ($null -eq $response -or "$response".Trim().ToLower() -ne "yes") {
		Write-Host "Production run aborted by user." -ForegroundColor Red
		exit 1
	}
}

if ($Operations -notcontains "updateDebee") {
	if (-not $Silent) {
		Invoke-DebeeUpdateCheck
	}
	# updateDebee asks on its own
	Confirm-Production
}

# Split the operation parameter for multiple operations in one go
# Iterate through each script path
foreach ($o in $Operations) {
	Write-Info "processing: "$o
	switch ($o) {
  "recreateDatabase" {
			Write-Info "Performing recreate operation..."
			Recreate-Database
  }
  "restoreDatabase" {
			Write-Info "Performing restore operation..."
			Restore-Database
  }
  "updateDatabase" {
			Write-Info "Performing update operation..."
			Update-Database
  }
  "preUpdateScripts" {
			Write-Info "Performing pre update operation..."
			Run-PreUpdateScripts
  }
  "postUpdateScripts" {
			Write-Info "Performing post update operation..."
			Run-PostUpdateScripts
  }
  "prepareVersionTable" {
			Write-Info "Performing prepare version table operation..."
			Prepare-VersionTable
  }
  "execSql" {
			Write-Info "Performing exec SQL operation..."
			Exec-Sql -File $SqlFile -Command $Sql
  }
  "runTests" {
			Write-Info "Performing run tests operation..."
			if (-not (Run-Tests -Filter $TestFilter -ShowDetail:$TestVerbose)) {
				$script:DebeeFailed = $true
			}
  }
  "updateDebee" {
			Write-Info "Performing update debee operation..."
			Update-Debee -ToVersion $ToVersion -AssumeYes:$Yes -Force:$Force
  }
  "checkProject" {
			Write-Info "Performing check project operation..."
			Invoke-CheckProject
  }
  "investigate" {
			Write-Info "Performing investigate operation..."
			Invoke-Investigate
  }
  "fullService" {
			Write-Info "Performing full service operation for us, lazy boys..."
			Recreate-Database
			Restore-Database
			Run-PreUpdateScripts
			Update-Database
			Run-PostUpdateScripts
  }
  Default {
			Write-Error "Invalid Operation specified: $o. Valid values are 'restore', 'recreate', or 'update'."
			Exit 1
  }
	}

	if ($script:DebeeFailed) {
		if (-not $script:DebeeAborted) {
			Write-Host "Error: Operation failed: $o" -ForegroundColor Red
		}
		exit 1
	}
}

if (-not $Silent) {
	Write-Host "All operations completed successfully!" -ForegroundColor Green
}
exit 0

