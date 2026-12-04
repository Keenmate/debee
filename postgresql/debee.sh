#!/usr/bin/env bash

# Debee - PostgreSQL Migration Orchestrator (Bash Version)
# Pure orchestration script - all database logic lives in external SQL files

DEBEE_VERSION="1.5.0"

set -e  # Exit on error

# Default values
ENVIRONMENT=""
OPERATIONS=("fullService")
UPDATE_START_NUMBER=-1
UPDATE_END_NUMBER=-1
SQL_FILE=""
SQL_COMMAND=""
TEST_FILTER="all"
TEST_VERBOSE=false
# runTests suite/file filters: suite name -> newline-separated file patterns
declare -A _FILE_PATTERNS=()
SILENT=false
ASSUME_YES=false
TO_VERSION=""
FORCE=false

# Color output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Functions
print_error() {
    echo -e "${RED}Error: $1${NC}" >&2
}

print_warning() {
    echo -e "${YELLOW}Warning: $1${NC}"
}

print_success() {
    [[ "$SILENT" == true ]] && return 0
    echo -e "${GREEN}$1${NC}"
}

print_info() {
    [[ "$SILENT" == true ]] && return 0
    echo "$1"
}

# Set environment variable
set_env_var() {
    local key=$1
    local value=$2
    export "$key=$value"
}

# Prepare environment from .env file
prepare_environment() {
    local env_file=$1

    if [[ -f "$env_file" ]]; then
        print_info "Loading environment from $env_file"

        # Read file line by line
        while IFS= read -r line || [[ -n "$line" ]]; do
            # Skip empty lines and comments
            if [[ -z "$line" ]] || [[ "$line" =~ ^[[:space:]]*# ]]; then
                continue
            fi

            # Check if line contains =
            if [[ "$line" == *"="* ]]; then
                # Extract key and value
                key="${line%%=*}"
                value="${line#*=}"

                # Remove leading/trailing whitespace
                key=$(echo "$key" | xargs)
                value=$(echo "$value" | xargs)

                # Remove quotes if present
                value="${value%\"}"
                value="${value#\"}"
                value="${value%\'}"
                value="${value#\'}"

                # Set environment variable
                set_env_var "$key" "$value"
            else
                print_warning "Skipping invalid line: $line"
            fi
        done < "$env_file"

        print_success "Environment variables set successfully from $env_file"
    else
        print_error "File not found: $env_file"
        return 1
    fi
}

# Set current database
set_current_database() {
    local database_name=$1
    set_env_var "PGDATABASE" "$database_name"
}

# Get files by numeric prefix
get_files_by_numeric_prefix() {
    local start_num=$1
    local end_num=$2

    local range_text
    if [[ $start_num -eq -1 && $end_num -eq -1 ]]; then
        range_text="all"
    elif [[ $end_num -eq -1 ]]; then
        range_text="${start_num} onwards"
    elif [[ $start_num -eq -1 ]]; then
        range_text="up to ${end_num}"
    else
        range_text="${start_num} -> ${end_num}"
    fi
    print_warning "Scripts to run: ${range_text}" >&2

    # Validate range
    if [[ $start_num -gt $end_num ]] && [[ $end_num -ne -1 ]]; then
        print_error "StartNumber ($start_num) cannot be greater than EndNumber ($end_num)."
        return 1
    fi

    # Find matching files
    local matching_files=()

    for file in [0-9][0-9][0-9]_*; do
        if [[ ! -f "$file" ]]; then
            continue
        fi

        if [[ ! "$file" =~ ^[0-9]{3}_.*\.[sS][qQ][lL]$ ]]; then
            print_info "Skipping file (not matching pattern XXX_*.sql): $file" >&2
            continue
        fi

        # Extract numeric prefix
        prefix="${file:0:3}"
        prefix=$((10#$prefix))  # Convert to decimal (remove leading zeros)

        # Check if within range
        if { [[ $prefix -ge $start_num ]] || [[ $start_num -eq -1 ]]; } && \
           { [[ $prefix -le $end_num ]] || [[ $end_num -eq -1 ]]; }; then
            print_info "File: $file is within the update range." >&2
            matching_files+=("$file")
        fi
    done

    print_info "Number of matching files: ${#matching_files[@]}" >&2

    # Return files (as string, separated by newlines)
    printf '%s\n' "${matching_files[@]}"
}

# Recreate database
recreate_database() {
    set_current_database "$DBCONNECTDB"

    print_info "Recreating database on host: $PGHOST, connected to: $PGDATABASE"

    if [[ -z "$DBRECREATESCRIPT" ]] || [[ ! -f "$DBRECREATESCRIPT" ]]; then
        print_error "Recreation script not found: $DBRECREATESCRIPT"
        return 1
    fi

    $DBPSQLFILE -v ON_ERROR_STOP=1 -f "$DBRECREATESCRIPT"
}

# Restore database
restore_database() {
    local backup_filepath="${1:-$DBBACKUPFILE}"
    local backup_type="${2:-$DBBACKUPTYPE}"

    print_info "Calculating backup type and path"

    if [[ -z "$backup_filepath" ]]; then
        print_warning "No restore file defined, skipping"
        return 0
    fi

    local job_count=1
    if [[ -n "$DBRESTOREJOBCOUNT" ]] && [[ $DBRESTOREJOBCOUNT -gt 0 ]]; then
        job_count=$DBRESTOREJOBCOUNT
    fi

    print_warning "Restoring database with $job_count jobs"

    case "$backup_type" in
        "file")
            print_info "Restoring from file: $backup_filepath"
            set_current_database "$DBDESTDB"
            $DBPSQLFILE -v ON_ERROR_STOP=1 -f "$backup_filepath"
            ;;
        "dir")
            print_info "Restoring from directory: $backup_filepath"
            set_current_database "$DBDESTDB"

            if [[ "$DBCREATEONRESTORE" == "true" ]]; then
                $DBPGRESTOREFILE -v -F d -C -d "$DBCONNECTDB" "$backup_filepath"
            else
                $DBPGRESTOREFILE -v -F d -d "$DBDESTDB" "$backup_filepath"
            fi
            ;;
        "custom")
            print_info "Restoring from custom archive: $backup_filepath"
            set_current_database "$DBDESTDB"

            if [[ "$DBCREATEONRESTORE" == "true" ]]; then
                $DBPGRESTOREFILE -v -F c -C -d "$DBCONNECTDB" "$backup_filepath"
            else
                $DBPGRESTOREFILE -v -F c -d "$DBDESTDB" "$backup_filepath"
            fi
            ;;
        *)
            print_error "Unknown backup type: $backup_type"
            return 1
            ;;
    esac
}

# Update database with files
update_database_with_files() {
    print_info "Updating database..."
    set_current_database "$DBDESTDB"

    # Process files passed as arguments
    for file in "$@"; do
        if [[ -f "$file" ]] && [[ -s "$file" ]]; then
            print_info ".. with file: $file"
            $DBPSQLFILE -q -b -n --csv -v ON_ERROR_STOP=1 -f "$file"
        fi
    done
}

# Update database
update_database() {
    # Get files and store in array
    mapfile -t files < <(get_files_by_numeric_prefix "$UPDATE_START_NUMBER" "$UPDATE_END_NUMBER")

    print_info "Number of returned files: ${#files[@]}"

    if [[ ${#files[@]} -gt 0 ]]; then
        # Sort files and update database
        IFS=$'\n' sorted_files=($(sort <<<"${files[*]}"))
        unset IFS

        update_database_with_files "${sorted_files[@]}"
    fi
}

# Run pre-update scripts
run_pre_update_scripts() {
    if [[ -z "$DBPREUPDATESCRIPTS" ]]; then
        print_info "No pre-update scripts, skipping the step"
        return 0
    fi

    # Split scripts by semicolon
    IFS=';' read -ra scripts <<< "$DBPREUPDATESCRIPTS"

    local scripts_to_run=()

    for script in "${scripts[@]}"; do
        # Trim whitespace
        script=$(echo "$script" | xargs)

        if [[ -f "$script" ]]; then
            scripts_to_run+=("$script")
            print_info "Pre-update script file: $script to be run."
        else
            print_warning "File does not exist: $script"
        fi
    done

    if [[ ${#scripts_to_run[@]} -gt 0 ]]; then
        update_database_with_files "${scripts_to_run[@]}"
    fi
}

# Run post-update scripts
run_post_update_scripts() {
    if [[ -z "$DBPOSTUPDATESCRIPTS" ]]; then
        print_info "No post-update scripts, skipping the step"
        return 0
    fi

    # Split scripts by semicolon
    IFS=';' read -ra scripts <<< "$DBPOSTUPDATESCRIPTS"

    local scripts_to_run=()

    for script in "${scripts[@]}"; do
        # Trim whitespace
        script=$(echo "$script" | xargs)

        if [[ -z "$script" ]]; then
            print_warning "Post-update script path empty, skipping"
            continue
        fi

        if [[ -f "$script" ]]; then
            scripts_to_run+=("$script")
            print_info "Post-update script file: $script to be run."
        else
            print_warning "File does not exist: $script"
        fi
    done

    if [[ ${#scripts_to_run[@]} -gt 0 ]]; then
        update_database_with_files "${scripts_to_run[@]}"
    fi
}

# Prepare version table
prepare_version_table() {
    if ! feature_enabled VERSIONTABLE; then
        print_error "prepareVersionTable is turned off (DEBEEFEATURES=VERSIONTABLE:off)"
        return 1
    fi

    print_info "Preparing version table - extracting database objects"

    # Get configuration values
    local formats_str="${DBVERSIONTABLEFORMATS:-json;md}"
    local output_folder="${DBVERSIONTABLEOUTPUTFOLDER:-.}"
    local base_filename="${DBVERSIONTABLEFILENAME:-db-objects}"

    # Remove comments from formats string (anything after #)
    formats_str="${formats_str%%#*}"
    formats_str="${formats_str%% }"  # trim trailing spaces

    # Parse formats
    IFS=';' read -ra formats_array <<< "$formats_str"
    local formats=()
    for fmt in "${formats_array[@]}"; do
        fmt=$(echo "$fmt" | tr '[:upper:]' '[:lower:]' | xargs)  # trim and lowercase
        if [[ -n "$fmt" ]]; then
            formats+=("$fmt")
        fi
    done

    if [[ ${#formats[@]} -eq 0 ]]; then
        print_warning "No version table formats specified, using default: json, md"
        formats=("json" "md")
    fi

    # Validate formats
    local valid_formats=("json" "md" "markdown" "csv" "html")
    local invalid_formats=()
    for fmt in "${formats[@]}"; do
        local valid=false
        for valid_fmt in "${valid_formats[@]}"; do
            if [[ "$fmt" == "$valid_fmt" ]]; then
                valid=true
                break
            fi
        done
        if [[ "$valid" == false ]]; then
            invalid_formats+=("$fmt")
        fi
    done

    if [[ ${#invalid_formats[@]} -gt 0 ]]; then
        print_error "Invalid formats: ${invalid_formats[*]}. Valid formats: json, md, csv, html"
        return 1
    fi

    # Normalize markdown format
    local normalized_formats=()
    for fmt in "${formats[@]}"; do
        if [[ "$fmt" == "md" ]]; then
            normalized_formats+=("markdown")
        else
            normalized_formats+=("$fmt")
        fi
    done
    formats=("${normalized_formats[@]}")

    print_info "Version table configuration:"
    print_info "  Formats: ${formats[*]}"
    print_info "  Output folder: $output_folder"
    print_info "  Base filename: $base_filename"

    # Check if extract-db-objects.py exists
    if [[ ! -f "extract-db-objects.py" ]]; then
        print_error "extract-db-objects.py not found in current directory"
        return 1
    fi

    # Create output folder if it doesn't exist
    if [[ ! -d "$output_folder" ]]; then
        if ! mkdir -p "$output_folder"; then
            print_error "Failed to create output folder: $output_folder"
            return 1
        fi
        print_info "Created output folder: $output_folder"
    fi

    # Determine Python command
    local python_cmd
    if command -v python3 &> /dev/null; then
        python_cmd="python3"
    elif command -v python &> /dev/null; then
        python_cmd="python"
    else
        print_error "Python not found. Please install Python 3.7+"
        return 1
    fi

    local generated_files=()
    local -A warnings_shown=()

    # Generate each requested format
    for fmt in "${formats[@]}"; do
        # Determine extension
        local extension="$fmt"
        if [[ "$fmt" == "markdown" ]]; then
            extension="md"
        fi

        local output_file="$output_folder/$base_filename.$extension"

        print_info "Generating ${fmt^^} format: $output_file"

        local output
        # stderr only: the warnings, or the error when it fails
        if ! output=$($python_cmd "extract-db-objects.py" --format "$fmt" --output "$output_file" 2>&1 >/dev/null); then
            print_error "Failed to generate $fmt: $output"
            return 1
        fi

        # Renames and directives the extractor could not follow (mostly the same for every format)
        local output_line
        while IFS= read -r output_line; do
            if [[ "$output_line" == "Warning: "* && -z "${warnings_shown[$output_line]:-}" ]]; then
                warnings_shown[$output_line]=1
                print_warning "${output_line#Warning: }"
            fi
        done <<< "$output"

        if [[ -f "$output_file" ]]; then
            print_success "Successfully generated $output_file"
            generated_files+=("$output_file")
        else
            print_error "$output_file was not created"
            return 1
        fi
    done

    if [[ ${#generated_files[@]} -gt 0 ]]; then
        print_success "Version table preparation completed successfully"
        print_info "Generated files: ${generated_files[*]}"
    else
        print_warning "No files were generated"
    fi

    return 0
}

# Execute SQL
exec_sql() {
    local sql_file="$1"
    local sql_command="$2"

    set_current_database "$DBDESTDB"

    if [[ -n "$sql_file" ]]; then
        print_info "Executing SQL file: $sql_file"
        $DBPSQLFILE -v ON_ERROR_STOP=1 -f "$sql_file"
    elif [[ -n "$sql_command" ]]; then
        print_info "Executing SQL command"
        $DBPSQLFILE -c "$sql_command"
    else
        print_info "Opening interactive psql session against $DBDESTDB ..."
        $DBPSQLFILE
    fi
}

# ----------------------------------------------------------------------------------------------
# runTests
# ----------------------------------------------------------------------------------------------

# Test helper library, created in pg_temp before every test file / suite (PostgreSQL 13+).
# Keep byte-identical with DEBEE_TEST_HELPERS_SQL in debee.py and debee.ps1.
IFS= read -r -d '' DEBEE_TEST_HELPERS_SQL <<'DEBEE_HELPERS_EOF' || true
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
		raise exception '  FAIL: context key "%" is not set', _key;
	end if;
	return __value;
end $debee$;

create function pg_temp.ctx_int(_key text) returns int language sql as $debee$ select nullif(pg_temp.ctx_get(_key), '')::int $debee$;
create function pg_temp.ctx_bigint(_key text) returns bigint language sql as $debee$ select nullif(pg_temp.ctx_get(_key), '')::bigint $debee$;
create function pg_temp.ctx_bool(_key text) returns boolean language sql as $debee$ select nullif(pg_temp.ctx_get(_key), '')::boolean $debee$;
create function pg_temp.ctx_date(_key text) returns date language sql as $debee$ select nullif(pg_temp.ctx_get(_key), '')::date $debee$;
create function pg_temp.ctx_jsonb(_key text) returns jsonb language sql as $debee$ select nullif(pg_temp.ctx_get(_key), '')::jsonb $debee$;
DEBEE_HELPERS_EOF
DEBEE_TEST_HELPERS_SQL="${DEBEE_TEST_HELPERS_SQL%$'\n'}"

# updateDebee and the daily update check (Python 3).
# Keep byte-identical with DEBEE_UPDATER_PY in debee.py; debee.ps1 has the same steps natively.
IFS= read -r -d '' DEBEE_UPDATER_PY <<'DEBEE_UPDATER_EOF' || true
# debee updater: updateDebee and the update check (Python 3.7+, standard library only)
# Keep byte-identical with DEBEE_UPDATER_PY in debee.py and debee.sh; debee.ps1 has the same steps.
# Arguments: check CURRENT RUNNING COMMAND
#            update CURRENT RUNNING COMMAND TO_VERSION YES FORCE FORCE_FLAG
#            run-update CURRENT RUNNING COMMAND TO_VERSION YES FORCE FORCE_FLAG SILENT
# Exit codes of update: 0 done, 1 failed, 3 aborted by the user (the caller adds no error line)
import hashlib
import json
import os
import re
import shutil
import sys
import tempfile
import time
import urllib.request
import zipfile
from pathlib import Path

DEFAULT_URL = "https://github.com/KeenMate/debee/releases"
SCRIPT_FILES = {"ps1": "debee.ps1", "sh": "debee.sh", "py": "debee.py"}
FEATURES = ("AI", "VERSIONTABLE", "DOCS")
ON_VALUES = ("on", "true", "1", "yes")
OFF_VALUES = ("off", "false", "0", "no")
MANIFEST = "debee/manifest.json"
STATE_DIR = Path(".debee")
CHECK_FILE = STATE_DIR / "update-check.json"
CHECK_INTERVAL = 24 * 60 * 60
CHECK_TIMEOUT = 2
DOWNLOAD_TIMEOUT = 60
FIRST_RELEASE = "1.5.0"
VERSION_PATTERN = re.compile(r"^[0-9A-Za-z._-]+$")
ZIP_PATTERN = re.compile(r"^debee-[0-9A-Za-z._-]+\.zip$")
SHA256_PATTERN = re.compile(r"^[0-9a-fA-F]{64}$")
EXIT_ABORTED = 3
COLOR = sys.stdout.isatty() and not os.environ.get("NO_COLOR")


def paint(color, text):
    return "\033[" + color + "m" + text + "\033[0m" if COLOR else text


def print_error(message):
    sys.stdout.flush()
    print(paint("0;31", "Error: " + message), file=sys.stderr)


def print_warning(message):
    print(paint("1;33", "Warning: " + message))


def version_key(version):
    """Comparable key: 1.5 == 1.5.0, 1.5.0-rc1 < 1.5.0, anything unparsable is older than any version"""
    core, _, suffix = version.partition("-")
    try:
        parts = [int(part) for part in core.split(".")]
    except ValueError:
        return (-1,)
    parts += [0] * (3 - len(parts))
    return tuple(parts) + (0 if suffix else 1,)


def is_safe_path(path):
    """A plain relative path inside the project folder"""
    return (isinstance(path, str) and path != "" and not path.startswith(("/", "\\")) and ":" not in path
            and ".." not in path.replace("\\", "/").split("/"))


def read_source(base, path, timeout):
    """A file of the release source: GitHub (or another http server) or a local folder"""
    if base.lower().startswith(("http://", "https://")):
        request = urllib.request.Request(base.rstrip("/") + "/" + path, headers={"User-Agent": "debee"})
        with urllib.request.urlopen(request, timeout=timeout) as response:
            return response.read()
    return (Path(base) / path).read_bytes()


def release_info(base, version, timeout):
    path = "download/v" + version + "/debee.json" if version else "latest/download/debee.json"
    info = json.loads(read_source(base, path, timeout).decode("utf-8"))
    if (not isinstance(info, dict) or not all(isinstance(info.get(key), str) for key in ("version", "zip", "sha256"))
            or not VERSION_PATTERN.match(info["version"]) or not ZIP_PATTERN.match(info["zip"])
            or not SHA256_PATTERN.match(info["sha256"])):
        raise ValueError(path + " is not a debee release description")
    return info


def split_list(value):
    return [item.strip() for item in value.replace(",", ";").split(";") if item.strip()]


def selected_scripts(running):
    value = os.environ.get("DEBEESCRIPTS", "").strip()
    if not value:
        present = {group for group, name in SCRIPT_FILES.items() if Path(name).is_file()}
        return present or {running}
    scripts = set()
    for item in split_list(value):
        group = item.lower().lstrip(".")
        if group not in SCRIPT_FILES:
            raise ValueError("DEBEESCRIPTS: unknown script '" + item + "' (use ps1, sh, py)")
        scripts.add(group)
    return scripts


def enabled_features():
    features = set(FEATURES)
    for item in split_list(os.environ.get("DEBEEFEATURES", "")):
        written, _, state = item.partition(":")
        name, state = written.strip().upper(), state.strip().lower()
        if name not in FEATURES:
            raise ValueError("DEBEEFEATURES: unknown feature '" + written.strip() + "' (use AI, VERSIONTABLE, DOCS)")
        if state in ON_VALUES:
            features.add(name)
        elif state in OFF_VALUES:
            features.discard(name)
        else:
            raise ValueError("DEBEEFEATURES: '" + item + "' must be NAME:on or NAME:off")
    return features


def sha256_of(path):
    """SHA-256 with CRLF read as LF, so a checkout with Windows line endings matches the release"""
    return hashlib.sha256(Path(path).read_bytes().replace(b"\r\n", b"\n")).hexdigest()


def read_manifest(path):
    """(version, files) of the installed debee/manifest.json; entries with unsafe paths are ignored"""
    try:
        data = json.loads(Path(path).read_text(encoding="utf-8"))
        version, files = data.get("version", ""), data.get("files", {})
        if not isinstance(version, str) or not isinstance(files, dict):
            return "", {}
        return version, {path: entry for path, entry in files.items()
                         if is_safe_path(path) and isinstance(entry, dict)}
    except (OSError, ValueError, AttributeError):
        return "", {}


def ensure_state_dir():
    STATE_DIR.mkdir(exist_ok=True)
    ignore = STATE_DIR / ".gitignore"
    if not ignore.exists():
        ignore.write_text("*\n", encoding="utf-8")  # the folder ignores itself


def check(current, command):
    """At most once a day: one line on stderr when a newer release exists. Never fails the run."""
    if os.environ.get("DEBEEUPDATECHECK", "").strip().lower() in OFF_VALUES or os.environ.get("CI"):
        return 0
    base = os.environ.get("DEBEEUPDATEURL", "").strip() or DEFAULT_URL
    try:
        state = json.loads(CHECK_FILE.read_text(encoding="utf-8"))
        fresh = state.get("url") == base and 0 <= time.time() - float(state.get("checked", 0)) < CHECK_INTERVAL
        latest = state.get("latest") or ""
    except (OSError, ValueError, TypeError, AttributeError):
        fresh, latest = False, ""
    if not fresh:
        try:
            latest = release_info(base, None, CHECK_TIMEOUT)["version"]
        except Exception:
            latest = ""
        try:
            ensure_state_dir()
            state = {"url": base, "checked": int(time.time()), "latest": latest}
            CHECK_FILE.write_text(json.dumps(state, separators=(",", ":")), encoding="utf-8")  # as debee.ps1 writes it
        except OSError:
            pass
    if isinstance(latest, str) and latest and version_key(latest) > version_key(current):
        sys.stdout.flush()
        print(paint("1;33", "debee " + latest + " is available (you have " + current + "), update with: " + command),
              file=sys.stderr)
    return 0


def extract_release(archive_bytes, folder):
    archive_path = Path(folder) / "release.zip"
    archive_path.write_bytes(archive_bytes)
    root = Path(folder) / "release"
    with zipfile.ZipFile(str(archive_path)) as archive:
        for name in archive.namelist():
            if not is_safe_path(name):
                raise ValueError("unsafe path in the release zip: " + name)
        archive.extractall(str(root))
    return root


def read_release_manifest(source_root):
    """files of the release's debee/manifest.json, each checked against the extracted zip"""
    manifest_path = source_root / MANIFEST
    if not manifest_path.is_file():
        raise ValueError("no " + MANIFEST)
    try:
        files = json.loads(manifest_path.read_text(encoding="utf-8")).get("files")
    except (ValueError, AttributeError):
        files = None
    if not isinstance(files, dict) or not files:
        raise ValueError("no files in " + MANIFEST)
    for path, entry in files.items():
        if not is_safe_path(path) or path == MANIFEST:
            raise ValueError("unsafe path in " + MANIFEST + ": " + path)
        source = source_root / path
        if not isinstance(entry, dict) or not source.is_file() or sha256_of(source) != entry.get("sha256"):
            raise ValueError(path + " does not match the release manifest")
    return files


def plan_update(new_files, old_files, wanted):
    """(actions [(verb, path)], conflicts, kept [(path, reason)])"""
    actions, conflicts, kept = [], [], []
    for path in sorted(wanted):
        target = Path(path)
        if not target.is_file():
            actions.append(("add", path))
            continue
        current = sha256_of(target)
        if current == new_files[path]["sha256"]:
            continue
        installed = old_files.get(path, {}).get("sha256")
        if installed and current != installed:
            conflicts.append(path)
        actions.append(("update", path))
    for path in sorted((set(old_files) | set(new_files)) - wanted):
        target = Path(path)
        if not target.is_file():
            continue
        installed = old_files.get(path, {}).get("sha256")
        if not installed:
            kept.append((path, "not installed by updateDebee"))
        elif sha256_of(target) in (installed, new_files.get(path, {}).get("sha256")):
            actions.append(("remove", path))
        else:
            kept.append((path, "changed locally"))
    return actions, conflicts, kept


def remove_empty_folders(path):
    folder = Path(path).parent
    while folder.parts and folder.parts[0] == "debee" and folder.is_dir() and not any(folder.iterdir()):
        folder.rmdir()
        folder = folder.parent


def staged_path(path):
    return Path(path).with_name(Path(path).name + ".debee-new")


def apply_update(actions, source_root, backup_dir):
    """Stage every new file and back up every replaced one, then swap them in; on an error undo what was done"""
    steps = actions + [("update" if Path(MANIFEST).is_file() else "add", MANIFEST)]
    try:
        for verb, path in steps:
            target = Path(path)
            if verb != "add" and target.is_file():
                copy = backup_dir / path
                copy.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(str(target), str(copy))
            if verb != "remove":
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(str(source_root / path), str(staged_path(path)))
                if path.endswith(".sh"):
                    os.chmod(str(staged_path(path)), 0o755)
    except OSError:
        for verb, path in steps:
            if verb != "remove" and staged_path(path).exists():
                staged_path(path).unlink()
        raise
    done = []
    try:
        for verb, path in steps:
            if verb == "remove":
                Path(path).unlink()
                remove_empty_folders(path)
            else:
                os.replace(str(staged_path(path)), path)  # a running debee.sh keeps reading the old file
            done.append((verb, path))
    except OSError as e:
        try:
            for verb, path in reversed(done):
                if verb == "add":
                    Path(path).unlink()
                    remove_empty_folders(path)
                else:
                    Path(path).parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(str(backup_dir / path), path)
            for verb, path in steps:
                if verb != "remove" and staged_path(path).exists():
                    staged_path(path).unlink()
        except OSError as undo_error:
            raise OSError(str(e) + "; undoing it failed too (" + str(undo_error) + "), copies of the replaced files"
                          + " are in " + backup_dir.as_posix())
        raise OSError(str(e) + "; nothing was changed")


def update(current, running, to_version, assume_yes, force, force_flag):
    base = os.environ.get("DEBEEUPDATEURL", "").strip() or DEFAULT_URL
    to_version = to_version.strip()
    if to_version[:1] in ("v", "V"):
        to_version = to_version[1:]
    try:
        scripts = selected_scripts(running)
        features = enabled_features()
    except ValueError as e:
        print_error(str(e))
        return 1
    try:
        info = release_info(base, to_version or None, DOWNLOAD_TIMEOUT)
    except Exception as e:
        if to_version:
            print_error("cannot read the release " + to_version + " from " + base + ": " + str(e)
                        + " (updateDebee installs releases from " + FIRST_RELEASE + " on)")
        else:
            print_error("cannot read the release from " + base + ": " + str(e))
        return 1
    version = info["version"]
    if not to_version and version_key(version) < version_key(current):
        print("debee " + current + " is newer than the latest release " + version + ", nothing to update")
        return 0

    with tempfile.TemporaryDirectory(prefix="debee-update-") as folder:
        try:
            archive = read_source(base, "download/v" + version + "/" + info["zip"], DOWNLOAD_TIMEOUT)
        except Exception as e:
            print_error("cannot download " + info["zip"] + ": " + str(e))
            return 1
        if hashlib.sha256(archive).hexdigest() != info["sha256"].lower():
            print_error(info["zip"] + ": SHA-256 does not match the release, nothing was changed")
            return 1
        try:
            source_root = extract_release(archive, folder)
            new_files = read_release_manifest(source_root)
        except Exception as e:
            print_error(info["zip"] + ": " + str(e))
            return 1

        installed_version, old_files = read_manifest(MANIFEST)
        installed_version = installed_version if VERSION_PATTERN.match(installed_version) else current
        wanted = {path for path, entry in new_files.items() if entry.get("group") in scripts | features}
        try:
            actions, conflicts, kept = plan_update(new_files, old_files, wanted)
        except OSError as e:
            print_error("cannot compare the files in this folder: " + str(e))
            return 1

        if not actions:
            if installed_version != version:
                try:
                    Path(MANIFEST).parent.mkdir(parents=True, exist_ok=True)
                    shutil.copyfile(str(source_root / MANIFEST), MANIFEST)
                except OSError as e:
                    print_error("cannot write " + MANIFEST + ": " + str(e))
                    return 1
            print("debee " + version + " is installed, nothing to update")
            for path, reason in kept:
                print("Left in place, " + reason + ": " + path)
            return 0

        if installed_version != version:
            print("debee " + installed_version + " -> " + version)
        else:
            print("debee " + version)
        for verb, path in actions:
            print("  " + verb.ljust(7) + " " + path)
        for path, reason in kept:
            print("Left in place, " + reason + ": " + path)
        if ("remove", SCRIPT_FILES[running]) in actions:
            print_warning(SCRIPT_FILES[running] + " removes itself (" + running + " is not in DEBEESCRIPTS)")
        backup_dir = STATE_DIR / "backup" / (installed_version + "-" + time.strftime("%Y%m%d%H%M%S"))
        if conflicts and not force:
            print_error("changed locally since the last update: " + ", ".join(conflicts)
                        + ". Run again with " + force_flag + " to overwrite them (copies go to "
                        + backup_dir.as_posix() + ")")
            return 1

        if not assume_yes:
            try:
                answer = input('Type "yes" to update (anything else aborts): ')
            except EOFError:
                answer = ""
            if answer.strip().lower() != "yes":
                print_error("Update aborted by user.")
                return EXIT_ABORTED

        try:
            ensure_state_dir()
            apply_update(actions, source_root, backup_dir)
        except OSError as e:
            print_error("update failed: " + str(e))
            return 1

    count = str(len(actions)) + (" file" if len(actions) == 1 else " files")
    print(paint("0;32", "Updated debee to " + version + " (" + count + ")"))
    if any(verb != "add" for verb, _ in actions):
        print("Copies of the replaced files: " + backup_dir.as_posix())
    notes = Path("debee/release-notes/" + version + ".md")
    if notes.is_file():
        print("Release notes: " + notes.as_posix())
    return 0


def run_update(current, running, to_version, assume_yes, force, force_flag, silent):
    """updateDebee as the end of a debee run, with its closing lines and exit code. debee.sh execs into this:
    bash keeps the script open while it runs, and Windows does not let anyone replace an open file."""
    code = update(current, running, to_version, assume_yes, force, force_flag)
    if code == 0:
        if not silent:
            print(paint("0;32", "All operations completed successfully!"))
        return 0
    if code != EXIT_ABORTED:
        print_error("Operation failed: updateDebee")
    return 1


def main(argv):
    if len(argv) >= 4 and argv[0] == "check":
        return check(argv[1], argv[3])
    if len(argv) >= 8 and argv[0] == "update":
        return update(argv[1], argv[2], argv[4], argv[5] == "1", argv[6] == "1", argv[7])
    if len(argv) >= 9 and argv[0] == "run-update":
        return run_update(argv[1], argv[2], argv[4], argv[5] == "1", argv[6] == "1", argv[7], argv[8] == "1")
    print_error("debee updater: unexpected arguments " + " ".join(argv))
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
DEBEE_UPDATER_EOF
UPDATE_COMMAND_HINT="./debee.sh -o updateDebee"

# Run DEBEE_UPDATER_PY; without Python the check is skipped and updateDebee fails
run_debee_updater() {
    local python_cmd
    python_cmd=$(_debee_python)
    if ! command -v "$python_cmd" &> /dev/null; then
        [[ "$1" == "check" ]] && return 0
        print_error "updateDebee needs Python 3 (python3 or python on PATH)"
        return 1
    fi
    export PYTHONIOENCODING=utf-8
    if [[ "$1" == "run-update" ]]; then
        # Bash keeps debee.sh open while it runs and Windows does not let the updater replace an open
        # file, so the updater takes over the process and ends the run itself
        exec "$python_cmd" -c "$DEBEE_UPDATER_PY" "$@"
    fi
    "$python_cmd" -c "$DEBEE_UPDATER_PY" "$@"
}

# False when .debee/update-check.json is younger than a day, is for this source and names no newer
# release: the updater would only read it, so Python is not started
update_check_due() {
    local check_file=".debee/update-check.json" url latest
    [[ -f "$check_file" && -n $(find "$check_file" -mmin -1440 2>/dev/null) ]] || return 0
    url=$(sed -n 's/.*"url": *"\([^"]*\)".*/\1/p' "$check_file")
    latest=$(sed -n 's/.*"latest": *"\([^"]*\)".*/\1/p' "$check_file")
    [[ "$url" != "${DEBEEUPDATEURL:-https://github.com/KeenMate/debee/releases}" ]] && return 0
    [[ -n "$latest" && "$latest" != "$DEBEE_VERSION" ]]
}

# DEBEEFEATURES: NAME:on|off items separated by ; or , (the updater validates them)
feature_enabled() {
    local name="$1" enabled=0 item item_name item_state
    local IFS=';,'
    for item in ${DEBEEFEATURES:-}; do
        item_name="${item%%:*}"
        item_state=""
        [[ "$item" == *:* ]] && item_state="${item#*:}"
        item_name="${item_name//[[:space:]]/}"
        item_state="${item_state//[[:space:]]/}"
        if [[ "${item_name^^}" == "$name" ]]; then
            case "${item_state,,}" in
                off|false|0|no) enabled=1 ;;
                *) enabled=0 ;;
            esac
        fi
    done
    return $enabled
}

# runTests result detection: one result per line, whole words only (PASSWORD is not a PASS).
# The psql:file:line: prefix is ignored, as are lines that echo SQL source on errors
# (CONTEXT / QUERY / LINE n / SQL statement "..." / PL/pgSQL function ...).
# Prints "<kind><TAB><line>" per input line; kind is P / F / S / E or - (no result).
_DEBEE_CLASSIFY_AWK='
{
    sub(/\r$/, "")
    line = $0
    text = line
    if (substr(text, 1, 5) == "psql:" && match(substr(text, 6), /:[0-9]+: /)) {
        text = substr(text, 6 + RSTART + RLENGTH - 1)
    }
    kind = "-"
    if (text ~ /^[ \t]*(CONTEXT:|QUERY:|STATEMENT:|HINT:|LINE [0-9]+:|SQL statement "|SQL function "|PL\/pgSQL function |\^)/) {
        kind = "-"
    } else if (text ~ /(^|[^A-Za-z])FAIL([^A-Za-z]|$)/) {
        kind = "F"
    } else if (index(text, "ERROR:") > 0) {
        kind = "E"
    } else if (text ~ /(^|[^A-Za-z])SKIP([^A-Za-z]|$)/) {
        kind = "S"
    } else if (text ~ /(^|[^A-Za-z])PASS([^A-Za-z]|$)/) {
        kind = "P"
    }
    print kind "\t" line
}'

# Reads tests.json and suite test.json (python, as before). Modes:
#   order <tests_dir>                 -> order names, one per line; W<TAB>warning lines
#   manifest <tests_dir> <suite|->    -> K<TAB>key<TAB>value lines; W<TAB>warning lines
#                                        ("-" = tests.json defaults only, used for flat files)
_DEBEE_TESTS_JSON_PY='
import json, os, re, sys
DEFAULT_KEYS = {"isolation", "always_cleanup", "continue_on_failure", "search_path", "setup", "helpers"}
MANIFEST_KEYS = DEFAULT_KEYS | {"name", "description", "inherit_setup"}
SEARCH_PATH_VALID = re.compile(r"^[A-Za-z0-9_$\x22, ]+$")
mode, tests_dir = sys.argv[1], sys.argv[2]
def warn(msg):
    print("W\t" + msg)
def read_config(report):
    path = os.path.join(tests_dir, "tests.json").replace(os.sep, "/")
    if not os.path.isfile(path):
        return [], {}
    try:
        with open(path, encoding="utf-8") as f:
            config = json.load(f)
    except (ValueError, OSError) as e:
        if report:
            warn("Failed to read %s: %s" % (path, e))
        return [], {}
    defaults = config.get("defaults", {})
    if not isinstance(defaults, dict):
        if report:
            warn("\x27defaults\x27 in %s must be an object, ignoring" % path)
        defaults = {}
    return config.get("order", []), defaults
m = {"name": "", "description": "", "always_cleanup": True, "isolation": "none", "setup": [],
     "continue_on_failure": True, "search_path": "", "helpers": True}
def apply(data, source):
    if "always_cleanup" in data:
        m["always_cleanup"] = bool(data["always_cleanup"])
    if "continue_on_failure" in data:
        m["continue_on_failure"] = bool(data["continue_on_failure"])
    if "helpers" in data:
        m["helpers"] = bool(data["helpers"])
    if "isolation" in data:
        if data["isolation"] in ("none", "transaction", "database"):
            m["isolation"] = data["isolation"]
        else:
            warn("Unknown isolation mode \x27%s\x27 in %s, using \x27%s\x27" % (data["isolation"], source, m["isolation"]))
    if "search_path" in data:
        value = str(data["search_path"] or "").strip()
        if value and not SEARCH_PATH_VALID.match(value):
            warn("Invalid search_path in %s, ignoring: %s" % (source, value))
        else:
            m["search_path"] = value
    if "setup" in data:
        if isinstance(data["setup"], list):
            m["setup"] = m["setup"] + [str(s) for s in data["setup"]]
        else:
            warn("\x27setup\x27 in %s must be a list, ignoring" % source)
    unknown = set(data) - MANIFEST_KEYS
    if unknown:
        warn("Unknown key(s) in %s: %s" % (source, ", ".join(sorted(unknown))))
if mode == "select":
    import fnmatch
    path = os.path.join(tests_dir, "tests.json").replace(os.sep, "/")
    groups = {}
    if os.path.isfile(path):
        try:
            with open(path, encoding="utf-8") as f:
                groups = json.load(f).get("groups", {})
        except (ValueError, OSError):
            groups = {}
        if not isinstance(groups, dict) or \
                not all(isinstance(v, list) and all(isinstance(t, str) for t in v) for v in groups.values()):
            warn("\x27groups\x27 in %s must map names to lists of strings, ignoring" % path)
            groups = {}
    test_filter = sys.argv[3]
    items = [a.split(":", 1) for a in sys.argv[4:]]
    def err(msg):
        print("E\t" + msg)
    def expand(terms, stack):
        out = []
        for raw in terms:
            term = raw.strip()
            if not term:
                continue
            negated = term.startswith("!")
            if negated:
                term = term[1:].strip()
            if term.startswith("@"):
                name = term[1:]
                if name not in groups:
                    err("Unknown test group: @%s" % name)
                    return None
                if name in stack:
                    err("Test group @%s includes itself: %s" % (name, " -> ".join("@" + g for g in stack + [name])))
                    return None
                inner = expand(groups[name], stack + [name])
                if inner is None:
                    return None
                out += [(neg != negated, t, "@" + name) for neg, t, _ in inner]
            else:
                out.append((negated, term, term))
        return out
    def matches(name, pattern):
        if any(c in pattern for c in "*?["):
            return fnmatch.fnmatchcase(name, pattern)
        return pattern in name
    def match_items(pattern, kind=None):
        candidates = [n for k, n in items if kind is None or k == kind]
        exact = [n for n in candidates if n == pattern]
        return exact or [n for n in candidates if matches(n, pattern)]
    suite_file = re.compile(r"^(\d{3})_.*\.sql$", re.IGNORECASE)
    def suite_files(name):
        d = os.path.join(tests_dir, name)
        return [f for f in sorted(os.listdir(d)) if os.path.isfile(os.path.join(d, f))
                and suite_file.match(f) and 0 < int(f[:3]) < 900]
    terms = expand(test_filter.split(","), [])
    if terms is None:
        sys.exit(0)
    positives = [(t, o) for neg, t, o in terms if not neg]
    negatives = [(t, o) for neg, t, o in terms if neg]
    whole = set()
    file_patterns = {}
    unmatched = []
    if not positives or any(t == "all" for t, _ in positives):
        whole = {n for _, n in items}
    for term, origin in positives:
        if term == "all":
            continue
        matched = False
        if "/" in term:
            suite_pattern, file_pattern = term.split("/", 1)
            for n in match_items(suite_pattern, "suite"):
                if any(matches(f, file_pattern) for f in suite_files(n)):
                    file_patterns.setdefault(n, []).append(file_pattern)
                    matched = True
        else:
            for n in match_items(term):
                whole.add(n)
                matched = True
        if not matched:
            unmatched.append(term if origin == term else "%s (from %s)" % (term, origin))
    excluded = set()
    for term, origin in negatives:
        if "/" in term:
            warn("Excluding single suite files is not supported, ignoring: !%s" % term)
            continue
        hits = set(match_items(term))
        if not hits:
            unmatched.append("!" + term if origin == term else "!%s (from %s)" % (term, origin))
        excluded |= hits
    for term in unmatched:
        warn("Test filter term matched nothing: " + term)
    selected = [n for _, n in items if (n in whole or n in file_patterns) and n not in excluded]
    if not selected:
        err("No test items found matching filter: " + test_filter)
    for n in selected:
        print("S\t" + n)
        if n not in whole:
            for p in file_patterns[n]:
                print("F\t%s\t%s" % (n, p))
    sys.exit(0)
if mode == "order":
    order, _ = read_config(True)
    for name in order:
        print(name)
    sys.exit(0)
_, defaults = read_config(False)
apply({k: v for k, v in defaults.items() if k in DEFAULT_KEYS}, "tests.json defaults")
suite_dir = sys.argv[3]
if suite_dir != "-":
    folder = os.path.basename(suite_dir.rstrip("/"))
    if folder.startswith("test_"):
        folder = folder[5:]
    m["name"] = folder.replace("_", " ").title()
    manifest_file = suite_dir.rstrip("/") + "/test.json"
    if os.path.isfile(manifest_file):
        try:
            with open(manifest_file, encoding="utf-8") as f:
                data = json.load(f)
            if "name" in data:
                m["name"] = data["name"]
            if "description" in data:
                m["description"] = data["description"]
            if data.get("inherit_setup", True) is False:
                m["setup"] = []
            apply(data, manifest_file)
        except (ValueError, OSError) as e:
            warn("Failed to read %s: %s" % (manifest_file, e))
for key in ("name", "description", "isolation", "search_path"):
    print("K\t%s\t%s" % (key, str(m[key]).replace("\n", " ")))
for key in ("always_cleanup", "continue_on_failure", "helpers"):
    print("K\t%s\t%s" % (key, "true" if m[key] else "false"))
for s in m["setup"]:
    print("K\tsetup\t" + s)
'

_debee_python() {
    if command -v python3 &> /dev/null; then
        echo "python3"
    else
        echo "python"
    fi
}

# Load a manifest into _M_* globals. $1 = suite dir, or "-" for the tests.json defaults (flat files)
load_test_manifest() {
    local suite_dir="$1"
    local tests_dir
    tests_dir=$(tests_dir_path)

    _M_NAME=""
    _M_DESCRIPTION=""
    _M_ISOLATION="none"
    _M_SEARCH_PATH=""
    _M_ALWAYS_CLEANUP=true
    _M_CONTINUE_ON_FAILURE=true
    _M_HELPERS=true
    _M_SETUP=()

    local data
    if ! data=$(PYTHONIOENCODING=utf-8 "$(_debee_python)" -c "$_DEBEE_TESTS_JSON_PY" manifest "$tests_dir" "$suite_dir" 2>&1); then
        print_warning "Failed to read test settings for $suite_dir: $data"
        return 0
    fi
    data="${data//$'\r'/}"

    local tag key value
    while IFS=$'\t' read -r tag key value; do
        if [[ "$tag" == "W" ]]; then
            # key holds the whole message when it contains no tab
            print_warning "$key${value:+	$value}"
        elif [[ "$tag" == "K" ]]; then
            case "$key" in
                name) _M_NAME="$value" ;;
                description) _M_DESCRIPTION="$value" ;;
                isolation) _M_ISOLATION="$value" ;;
                search_path) _M_SEARCH_PATH="$value" ;;
                always_cleanup) _M_ALWAYS_CLEANUP="$value" ;;
                continue_on_failure) _M_CONTINUE_ON_FAILURE="$value" ;;
                helpers) _M_HELPERS="$value" ;;
                setup) _M_SETUP+=("$value") ;;
            esac
        fi
    done <<< "$data"
}

# Folder with the tests: DBTESTSDIR, default tests
tests_dir_path() {
    echo "${DBTESTSDIR:-tests}"
}

# psql lines loading the helper library and setting search_path (uses _M_HELPERS, _M_SEARCH_PATH)
write_test_preamble() {
    echo "\\set QUIET on"
    if [[ "$_M_HELPERS" == true ]]; then
        echo "SELECT current_setting('server_version_num')::int >= 130000 AS debee_helpers_supported \\gset"
        echo "\\if :debee_helpers_supported"
        printf '%s\n' "$DEBEE_TEST_HELPERS_SQL"
        echo "\\else"
        echo "\\echo 'debee: test helpers need PostgreSQL 13+, not loaded'"
        echo "\\endif"
    fi
    if [[ -n "$_M_SEARCH_PATH" ]]; then
        echo "SET search_path = $_M_SEARCH_PATH;"
    fi
    echo "\\set QUIET off"
}

psql_include() {
    local path="$1"
    echo "\\i '${path//\'/\\\'}'"
}

# Run a wrapper file with psql; sets _WRAPPER_CODE and _WRAPPER_OUTPUT (CR stripped)
run_test_wrapper() {
    local wrapper="$1"
    set +e
    _WRAPPER_OUTPUT=$($DBPSQLFILE -X -f "$wrapper" 2>&1)
    _WRAPPER_CODE=$?
    set -e
    _WRAPPER_OUTPUT="${_WRAPPER_OUTPUT//$'\r'/}"
    rm -f "$wrapper"
}

# Classify output lines; sets _C_TAGGED and _C_PASS / _C_FAIL / _C_SKIP / _C_ERR
classify_test_output() {
    local output="$1"
    if [[ -z "$output" ]]; then
        _C_TAGGED=""
        _C_PASS=0; _C_FAIL=0; _C_SKIP=0; _C_ERR=0
        return 0
    fi
    _C_TAGGED=$(printf '%s\n' "$output" | awk "$_DEBEE_CLASSIFY_AWK")
    read -r _C_PASS _C_FAIL _C_SKIP _C_ERR < <(printf '%s\n' "$_C_TAGGED" | awk -F'\t' \
        '{c[$1]++} END {printf "%d %d %d %d\n", c["P"], c["F"], c["S"], c["E"]}')
}

# Verbose: every line, coloured. Otherwise only FAIL / ERROR lines. $1 = tagged lines
print_test_lines() {
    local tagged="$1"
    [[ -z "$tagged" ]] && return 0
    local kind line
    while IFS= read -r line; do
        kind="${line%%$'\t'*}"
        line="${line#*$'\t'}"
        if [[ "$kind" == "F" || "$kind" == "E" ]]; then
            printf "  ${RED}%s${NC}\n" "$line"
        elif [[ "$TEST_VERBOSE" != true ]]; then
            continue
        elif [[ "$kind" == "P" ]]; then
            printf "  ${GREEN}%s${NC}\n" "$line"
        elif [[ "$kind" == "S" ]]; then
            printf "  ${YELLOW}%s${NC}\n" "$line"
        else
            printf '  %s\n' "$line"
        fi
    done <<< "$tagged"
}

# Run one SQL test file in its own psql session (helpers + search_path first).
# Sets _TEST_RESULT_PASSED / _PASS_COUNT / _FAIL_COUNT / _SKIP_COUNT / _ERROR_COUNT / _ERROR
invoke_test_sql_file() {
    local file_path="$1"
    local wrapper
    wrapper=$(mktemp "${TMPDIR:-/tmp}/debee-test-XXXXXX")
    {
        write_test_preamble
        psql_include "$file_path"
    } > "$wrapper"
    run_test_wrapper "$wrapper"

    classify_test_output "$_WRAPPER_OUTPUT"
    _TEST_RESULT_PASS_COUNT=$_C_PASS
    _TEST_RESULT_FAIL_COUNT=$_C_FAIL
    _TEST_RESULT_SKIP_COUNT=$_C_SKIP
    _TEST_RESULT_ERROR_COUNT=$_C_ERR
    _TEST_RESULT_ERROR=false
    [[ $_WRAPPER_CODE -ne 0 ]] && _TEST_RESULT_ERROR=true
    _TEST_RESULT_PASSED=false
    if [[ $_C_FAIL -eq 0 && $_C_ERR -eq 0 && "$_TEST_RESULT_ERROR" == false ]]; then
        _TEST_RESULT_PASSED=true
    fi
    if [[ "$TEST_VERBOSE" == true || "$_TEST_RESULT_PASSED" == false ]]; then
        print_test_lines "$_C_TAGGED"
    fi
}

# Transaction isolation: shared setup + 000_* + test files in one BEGIN ... ROLLBACK.
# The setup phase stops at the first error; with continue_on_failure the test phase runs every
# statement in its own savepoint (ON_ERROR_ROLLBACK), so one failure does not hide the rest.
# Uses _TXN_SETUP_FILES / _TXN_MAIN_FILES; sets _SUITE_* counters.
invoke_suite_transaction() {
    _SUITE_PASS_COUNT=0
    _SUITE_FAIL_COUNT=0
    _SUITE_SKIP_COUNT=0
    _SUITE_ERROR_COUNT=0
    _SUITE_ERROR=false

    local wrapper f
    wrapper=$(mktemp "${TMPDIR:-/tmp}/debee-test-XXXXXX")
    {
        echo "\\set ON_ERROR_STOP on"
        echo "BEGIN;"
        write_test_preamble
        for f in "${_TXN_SETUP_FILES[@]}"; do
            [[ -z "$f" ]] && continue
            echo "\\echo '>>>DEBEE_FILE: $(basename "$f")<<<'"
            psql_include "$f"
        done
        echo "\\echo '>>>DEBEE_PHASE: tests<<<'"
        if [[ "$_M_CONTINUE_ON_FAILURE" == true ]]; then
            echo "\\set ON_ERROR_STOP off"
            echo "\\set ON_ERROR_ROLLBACK on"
        fi
        for f in "${_TXN_MAIN_FILES[@]}"; do
            [[ -z "$f" ]] && continue
            echo "\\echo '>>>DEBEE_FILE: $(basename "$f")<<<'"
            psql_include "$f"
        done
        echo "ROLLBACK;"
    } > "$wrapper"
    run_test_wrapper "$wrapper"

    # Split the output into sections by file marker
    local current="(preamble)"
    local tests_started=false
    local -A sections=()
    local -a order=("(preamble)")
    sections["(preamble)"]=""
    local line
    while IFS= read -r line; do
        if [[ "$line" == ">>>DEBEE_PHASE: tests<<<" ]]; then
            tests_started=true
            continue
        fi
        if [[ "$line" =~ ^\>\>\>DEBEE_FILE:\ (.+)\<\<\<$ ]]; then
            current="${BASH_REMATCH[1]}"
            if [[ -z "${sections[$current]+x}" ]]; then
                sections["$current"]=""
                order+=("$current")
            fi
        else
            sections["$current"]+="$line"$'\n'
        fi
    done <<< "$_WRAPPER_OUTPUT"

    [[ $_WRAPPER_CODE -ne 0 ]] && _SUITE_ERROR=true
    local setup_failed=false
    [[ "$_SUITE_ERROR" == true && "$tests_started" == false ]] && setup_failed=true

    local section_name section_text
    for section_name in "${order[@]}"; do
        section_text="${sections[$section_name]%$'\n'}"
        classify_test_output "$section_text"
        _SUITE_PASS_COUNT=$((_SUITE_PASS_COUNT + _C_PASS))
        _SUITE_FAIL_COUNT=$((_SUITE_FAIL_COUNT + _C_FAIL))
        _SUITE_SKIP_COUNT=$((_SUITE_SKIP_COUNT + _C_SKIP))
        _SUITE_ERROR_COUNT=$((_SUITE_ERROR_COUNT + _C_ERR))
        if [[ "$TEST_VERBOSE" == true || $_C_FAIL -gt 0 || $_C_ERR -gt 0 ]]; then
            if [[ "$section_name" != "(preamble)" ]] && { [[ "$TEST_VERBOSE" == true ]] || [[ -n "${sections[$section_name]}" ]]; }; then
                echo ""
                print_info "  -- $section_name --"
            fi
            print_test_lines "$_C_TAGGED"
        fi
    done

    if [[ "$setup_failed" == true ]]; then
        echo ""
        printf "  ${RED}%s${NC}\n" "SETUP FAILED - tests not run"
    fi
    _SUITE_PASSED=false
    if [[ $_SUITE_FAIL_COUNT -eq 0 && $_SUITE_ERROR_COUNT -eq 0 && "$_SUITE_ERROR" == false ]]; then
        _SUITE_PASSED=true
    fi
}

# Run files one by one (isolation none / database). Adds to _SUITE_* counters when $2 is true.
# $3 = stop on failure. Sets _FILES_FAILED.
run_suite_files() {
    local -n _files_ref="$1"
    local count="$2"
    local stop_on_failure="$3"
    _FILES_FAILED=false
    local f
    for f in "${_files_ref[@]}"; do
        [[ -z "$f" ]] && continue
        if [[ "$TEST_VERBOSE" == true ]]; then
            echo ""
            print_info "  -- $(basename "$f") --"
        fi
        invoke_test_sql_file "$f"
        if [[ "$count" == true ]]; then
            _SUITE_PASS_COUNT=$((_SUITE_PASS_COUNT + _TEST_RESULT_PASS_COUNT))
            _SUITE_FAIL_COUNT=$((_SUITE_FAIL_COUNT + _TEST_RESULT_FAIL_COUNT))
            _SUITE_SKIP_COUNT=$((_SUITE_SKIP_COUNT + _TEST_RESULT_SKIP_COUNT))
            _SUITE_ERROR_COUNT=$((_SUITE_ERROR_COUNT + _TEST_RESULT_ERROR_COUNT))
        fi
        if [[ "$_TEST_RESULT_PASSED" == false ]]; then
            if [[ "$TEST_VERBOSE" != true ]]; then
                echo ""
                print_info "  -- $(basename "$f") --"
            fi
            _FILES_FAILED=true
            [[ "$stop_on_failure" == true ]] && break
        fi
    done
    return 0
}

run_cleanup_files() {
    local f
    for f in "$@"; do
        [[ -z "$f" ]] && continue
        if [[ "$TEST_VERBOSE" == true ]]; then
            echo ""
            print_info "  -- $(basename "$f") (cleanup) --"
        fi
        invoke_test_sql_file "$f"
        if [[ "$_TEST_RESULT_PASSED" == false ]]; then
            if [[ "$TEST_VERBOSE" != true ]]; then
                echo ""
                print_info "  -- $(basename "$f") (cleanup) --"
            fi
            print_warning "Cleanup file $(basename "$f") had issues (non-fatal)"
        fi
    done
}

# Run a folder-based test suite; sets _SUITE_PASSED and _SUITE_* counters
# Glob (*, ?, [...]) against the whole name, otherwise substring (case-sensitive)
test_name_matches() {
    local name="$1" pattern="$2"
    if [[ "$pattern" == *[\*\?\[]* ]]; then
        [[ "$name" == $pattern ]]
    else
        [[ "$name" == *"$pattern"* ]]
    fi
}

invoke_suite_test() {
    local suite_dir="$1"
    local tests_dir
    tests_dir=$(tests_dir_path)
    local LC_COLLATE=C

    load_test_manifest "$suite_dir"

    if [[ "$TEST_VERBOSE" == true ]]; then
        echo ""
        print_info "=== Suite: $_M_NAME ==="
        if [[ -n "$_M_DESCRIPTION" ]]; then
            print_info "$_M_DESCRIPTION"
        fi
    fi

    # Shared setup files (tests.json defaults + test.json), relative to the tests folder
    local shared_setup=()
    local setup_path
    for setup_path in "${_M_SETUP[@]}"; do
        if [[ -f "$tests_dir/$setup_path" ]]; then
            shared_setup+=("$tests_dir/$setup_path")
        else
            print_warning "Shared setup file not found: $setup_path"
        fi
    done

    # Suite files NNN_*.sql: 000 = setup, 001-899 = tests, 900-999 = cleanup
    local setup_files=() main_files=() cleanup_files=()
    local f fname prefix
    for f in "$suite_dir"/*; do
        [[ ! -f "$f" ]] && continue
        fname=$(basename "$f")
        if [[ "$fname" =~ ^[0-9]{3}_.*\.[sS][qQ][lL]$ ]]; then
            prefix=$((10#${fname:0:3}))
            if [[ $prefix -ge 900 ]]; then
                cleanup_files+=("$f")
            elif [[ $prefix -eq 0 ]]; then
                setup_files+=("$f")
            else
                main_files+=("$f")
            fi
        elif [[ "$fname" != "test.json" ]]; then
            print_warning "Skipping non-matching file in suite: $fname"
        fi
    done

    # suite/file filter: setup (000) and cleanup (900+) still run, tests only when they match
    local patterns="${_FILE_PATTERNS[$(basename "$suite_dir")]}"
    if [[ -n "$patterns" ]]; then
        local kept=() pat keep joined=""
        for f in "${main_files[@]}"; do
            fname=$(basename "$f")
            keep=false
            while IFS= read -r pat; do
                [[ -z "$pat" ]] && continue
                if test_name_matches "$fname" "$pat"; then
                    keep=true
                    break
                fi
            done <<< "$patterns"
            if [[ "$keep" == true ]]; then
                kept+=("$f")
                joined+="${joined:+, }$fname"
            fi
        done
        main_files=("${kept[@]}")
        print_info "  $(basename "$suite_dir"): running only $joined"
    fi

    local main_failed=false
    if [[ "$_M_ISOLATION" == "transaction" ]]; then
        _TXN_SETUP_FILES=("${shared_setup[@]}" "${setup_files[@]}")
        _TXN_MAIN_FILES=("${main_files[@]}")
        invoke_suite_transaction
        [[ "$_SUITE_PASSED" == false ]] && main_failed=true
    else
        _SUITE_PASS_COUNT=0
        _SUITE_FAIL_COUNT=0
        _SUITE_SKIP_COUNT=0
        _SUITE_ERROR_COUNT=0
        _SUITE_ERROR=false
        if [[ "$_M_ISOLATION" == "database" ]]; then
            print_info "  [database isolation] Recreating database..."
            recreate_database || true
            if [[ -n "$DBBACKUPFILE" ]]; then
                print_info "  [database isolation] Restoring database..."
                restore_database || true
            fi
            if [[ -n "$DBDESTDB" ]]; then
                set_current_database "$DBDESTDB"
            fi
        fi
        # Shared setup runs file by file and is not counted; 000_* files count like tests
        run_suite_files shared_setup false false
        local test_files=("${setup_files[@]}" "${main_files[@]}")
        local stop_on_failure=true
        [[ "$_M_CONTINUE_ON_FAILURE" == true ]] && stop_on_failure=false
        run_suite_files test_files true "$stop_on_failure"
        main_failed=$_FILES_FAILED
        _SUITE_PASSED=false
        if [[ "$main_failed" == false && $_SUITE_FAIL_COUNT -eq 0 && $_SUITE_ERROR_COUNT -eq 0 ]]; then
            _SUITE_PASSED=true
        fi
    fi

    # Cleanup always runs individually, after the rollback in transaction mode
    if [[ ${#cleanup_files[@]} -gt 0 ]] && { [[ "$_M_ALWAYS_CLEANUP" == true ]] || [[ "$main_failed" == false ]]; }; then
        # Keep the suite result: cleanup runs reuse the _TEST_RESULT_* globals only
        run_cleanup_files "${cleanup_files[@]}"
    fi

    if [[ "$_SUITE_PASSED" == true ]]; then
        if [[ "$TEST_VERBOSE" == true ]]; then
            echo ""
            print_success "Suite $_M_NAME: PASSED"
        fi
    else
        echo ""
        print_error "Suite $_M_NAME: FAILED"
    fi
}

# Run a flat test_*.sql file (uses the tests.json defaults in _M_*)
invoke_flat_test() {
    local test_file="$1"
    if [[ "$TEST_VERBOSE" == true ]]; then
        echo ""
        print_info "--- $(basename "$test_file") ---"
    fi
    invoke_test_sql_file "$test_file"
    if [[ "$TEST_VERBOSE" != true ]] && [[ "$_TEST_RESULT_PASSED" == false ]]; then
        echo ""
        printf -- "--- %s --- ${RED}FAILED${NC}\n" "$(basename "$test_file")"
    fi
}

# Run SQL test files and test suites from the tests folder (DBTESTSDIR, default tests)
run_tests() {
    local filter="$1"
    local tests_dir
    tests_dir=$(tests_dir_path)
    local LC_COLLATE=C

    if [[ ! -d "$tests_dir" ]]; then
        print_warning "Tests directory not found: $tests_dir"
        return 1
    fi

    if [[ -z "$DBDESTDB" ]]; then
        print_error "DBDESTDB not defined in environment"
        return 1
    fi

    set_current_database "$DBDESTDB"

    # Discover test items: flat test_*.sql files + test_*/ directories
    local item_types=()
    local item_paths=()
    local entry name
    for entry in "$tests_dir"/test_*; do
        [[ ! -e "$entry" ]] && continue
        name=$(basename "$entry")
        if [[ -d "$entry" ]]; then
            item_types+=("suite")
            item_paths+=("$entry")
        elif [[ -f "$entry" ]] && [[ "$name" == *.sql ]]; then
            item_types+=("file")
            item_paths+=("$entry")
        fi
    done

    # Global ordering from tests.json
    local order_data
    if order_data=$(PYTHONIOENCODING=utf-8 "$(_debee_python)" -c "$_DEBEE_TESTS_JSON_PY" order "$tests_dir" 2>&1); then
        order_data="${order_data//$'\r'/}"
        local ordered_types=() ordered_paths=() used=() order_name i
        for i in "${!item_types[@]}"; do
            used+=("false")
        done
        while IFS= read -r order_name; do
            [[ -z "$order_name" ]] && continue
            if [[ "$order_name" == W$'\t'* ]]; then
                print_warning "${order_name#W$'\t'}"
                continue
            fi
            for i in "${!item_paths[@]}"; do
                if [[ "$(basename "${item_paths[$i]}")" == "$order_name" ]] && [[ "${used[$i]}" == "false" ]]; then
                    ordered_types+=("${item_types[$i]}")
                    ordered_paths+=("${item_paths[$i]}")
                    used[$i]="true"
                    break
                fi
            done
        done <<< "$order_data"
        for i in "${!item_types[@]}"; do
            if [[ "${used[$i]}" == "false" ]]; then
                ordered_types+=("${item_types[$i]}")
                ordered_paths+=("${item_paths[$i]}")
            fi
        done
        item_types=("${ordered_types[@]}")
        item_paths=("${ordered_paths[@]}")
    else
        print_warning "Failed to read $tests_dir/tests.json: $order_data"
    fi

    # Apply filter (terms, globs, @groups, suite/file, !exclusions)
    if [[ ${#item_types[@]} -eq 0 ]]; then
        print_warning "No test items found in $tests_dir"
        return 1
    fi
    local select_args=() select_data line rest sel_name sel_ok=true
    for i in "${!item_paths[@]}"; do
        select_args+=("${item_types[$i]}:$(basename "${item_paths[$i]}")")
    done
    if ! select_data=$(PYTHONIOENCODING=utf-8 "$(_debee_python)" -c "$_DEBEE_TESTS_JSON_PY" select "$tests_dir" "$filter" "${select_args[@]}" 2>&1); then
        print_error "Failed to apply test filter: $select_data"
        return 1
    fi
    select_data="${select_data//$'\r'/}"
    _FILE_PATTERNS=()
    local -A selected_set=()
    while IFS= read -r line; do
        case "$line" in
            W$'\t'*) print_warning "${line#W$'\t'}" ;;
            E$'\t'*) print_error "${line#E$'\t'}"; sel_ok=false ;;
            S$'\t'*) selected_set["${line#S$'\t'}"]=1 ;;
            F$'\t'*)
                rest="${line#F$'\t'}"
                sel_name="${rest%%$'\t'*}"
                _FILE_PATTERNS["$sel_name"]+="${rest#*$'\t'}"$'\n'
                ;;
        esac
    done <<< "$select_data"
    if [[ "$sel_ok" == false ]]; then
        return 1
    fi
    local selected_types=() selected_paths=()
    for i in "${!item_paths[@]}"; do
        if [[ -n "${selected_set[$(basename "${item_paths[$i]}")]}" ]]; then
            selected_types+=("${item_types[$i]}")
            selected_paths+=("${item_paths[$i]}")
        fi
    done
    item_types=("${selected_types[@]}")
    item_paths=("${selected_paths[@]}")

    local file_count=0
    local suite_count=0
    local t
    for t in "${item_types[@]}"; do
        [[ "$t" == "file" ]] && file_count=$((file_count + 1))
        [[ "$t" == "suite" ]] && suite_count=$((suite_count + 1))
    done

    if [[ "$TEST_VERBOSE" == true ]]; then
        print_info "Running ${#item_types[@]} test item(s) ($file_count file(s), $suite_count suite(s))..."
    fi

    # Flat files use the tests.json defaults
    load_test_manifest "-"
    local flat_helpers="$_M_HELPERS" flat_search_path="$_M_SEARCH_PATH"

    local all_pass=() all_fail=() all_skip=() all_err_count=() all_error=() all_passed=() all_is_suite=()
    for i in "${!item_types[@]}"; do
        if [[ "${item_types[$i]}" == "file" ]]; then
            _M_HELPERS="$flat_helpers"
            _M_SEARCH_PATH="$flat_search_path"
            invoke_flat_test "${item_paths[$i]}"
            all_pass+=("$_TEST_RESULT_PASS_COUNT")
            all_fail+=("$_TEST_RESULT_FAIL_COUNT")
            all_skip+=("$_TEST_RESULT_SKIP_COUNT")
            all_err_count+=("$_TEST_RESULT_ERROR_COUNT")
            all_error+=("$_TEST_RESULT_ERROR")
            all_passed+=("$_TEST_RESULT_PASSED")
            all_is_suite+=(false)
        else
            invoke_suite_test "${item_paths[$i]}"
            all_pass+=("$_SUITE_PASS_COUNT")
            all_fail+=("$_SUITE_FAIL_COUNT")
            all_skip+=("$_SUITE_SKIP_COUNT")
            all_err_count+=("$_SUITE_ERROR_COUNT")
            all_error+=("$_SUITE_ERROR")
            all_passed+=("$_SUITE_PASSED")
            all_is_suite+=(true)
        fi
    done

    # Summary
    local total_pass=0 total_fail=0 total_skip=0 total_errors=0
    local suite_passed_count=0 suite_failed_count=0
    local file_passed_count=0 file_failed_count=0
    for i in "${!all_passed[@]}"; do
        total_pass=$((total_pass + all_pass[i]))
        total_fail=$((total_fail + all_fail[i]))
        total_skip=$((total_skip + all_skip[i]))
        # psql errors that are not FAIL assertions, plus runs that died without any counted line
        total_errors=$((total_errors + all_err_count[i]))
        if [[ "${all_error[$i]}" == true && ${all_err_count[$i]} -eq 0 && ${all_fail[$i]} -eq 0 ]]; then
            total_errors=$((total_errors + 1))
        fi
        if [[ "${all_is_suite[$i]}" == true ]]; then
            if [[ "${all_passed[$i]}" == true ]]; then
                suite_passed_count=$((suite_passed_count + 1))
            else
                suite_failed_count=$((suite_failed_count + 1))
            fi
        else
            if [[ "${all_passed[$i]}" == true ]]; then
                file_passed_count=$((file_passed_count + 1))
            else
                file_failed_count=$((file_failed_count + 1))
            fi
        fi
    done

    echo ""
    print_info "=== Test Summary ==="
    print_success "PASSED: $total_pass"
    if [[ $total_fail -gt 0 ]] || [[ $total_errors -gt 0 ]]; then
        print_error "FAILED: $total_fail"
    else
        print_info "FAILED: $total_fail"
    fi
    if [[ $total_skip -gt 0 ]] && [[ "$SILENT" != true ]]; then
        printf "${YELLOW}%s${NC}\n" "SKIPPED: $total_skip"
    fi
    if [[ $total_errors -gt 0 ]]; then
        print_error "ERRORS: $total_errors"
    fi
    print_info "Total:  $((total_pass + total_fail))"
    if [[ $suite_count -gt 0 ]]; then
        print_info "Suites: $suite_passed_count passed, $suite_failed_count failed"
    fi
    if [[ $file_count -gt 0 ]]; then
        print_info "Files:  $file_passed_count passed, $file_failed_count failed"
    fi

    local p
    for p in "${all_passed[@]}"; do
        if [[ "$p" == false ]]; then
            return 1
        fi
    done
    return 0
}

# Show usage
show_usage() {
    cat << EOF
Usage: $0 [OPTIONS]

PostgreSQL Migration Orchestrator - Bash Version

Options:
    -e, --environment ENV       Environment name for configuration
    -o, --operations OPS        Comma-separated operations to perform
                               (recreateDatabase, restoreDatabase, updateDatabase,
                                preUpdateScripts, postUpdateScripts, prepareVersionTable,
                                execSql, runTests, fullService, updateDebee)
                               Default: fullService
    -s, --start-number NUM     Starting migration file number (default: -1 for all)
    -n, --end-number NUM       Ending migration file number (default: -1 for all)
    --sql-file FILE            SQL file to execute (for execSql operation)
    --sql "QUERY"              SQL command to execute inline (for execSql operation)
    --test-filter FILTER       Test filter for runTests: comma-separated name substrings, globs,
                               exact names, @group, suite/file, !exclude (default: all)
    --test-verbose             Show all test output including PASS lines (default: silent, only failures shown)
    -q, --silent               Suppress orchestration messages (env loading, operation banners,
                               final success). Warnings, errors, and psql output remain visible.
    -y, --yes                  Skip production confirmation prompt (required for automation
                               when DBPRODENVIRONMENT=true is set in the env file)
    --to-version VERSION       Release to install with updateDebee (default: the latest)
    --force                    updateDebee: overwrite files changed locally (copies go to .debee/backup/)
    -V, --version              Print version and exit
    -h, --help                 Show this help message
    --llm                      Print full CLI reference for LLM/AI assistants and exit

Examples:
    $0 -e prod -o fullService
    $0 -e dev -o restoreDatabase,updateDatabase
    $0 -o updateDatabase -s 10 -n 20
    $0 -o execSql --sql "SELECT 1;"
    $0 -o execSql --sql-file script.sql
    $0 -o runTests
    $0 -o runTests --test-filter connection
    $0 -o updateDebee

Environment files:
    debee.ENV.env              Environment-specific configuration
    .debee.ENV.env             Local overrides (git-ignored)
    debee.env                  Default configuration (when no environment specified)
    .debee.env                 Local default overrides

EOF
}

# Show full LLM/AI reference document
show_llm() {
    echo "debee v$DEBEE_VERSION - PostgreSQL Migration Orchestrator"
    cat << 'DEBEE_LLM_EOF'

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

OPERATIONS  (comma-separated; default: fullService)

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
  fullService          recreateDatabase + restoreDatabase + preUpdateScripts + updateDatabase +
                       postUpdateScripts, in sequence. Destructive - recreates and restores the DB.
  updateDebee          Update debee itself in the current folder from its releases (the latest, or
                       --to-version X): downloads the zip, checks its SHA-256, lists the files it adds /
                       updates / removes and asks first (-y skips). Stops when a file was changed
                       locally since the last update, unless --force (copies go to .debee/backup/).
                       Installs the scripts in DEBEESCRIPTS and the features in DEBEEFEATURES.
                       Runs on its own, without other operations.

MIGRATION FILE NAMING

  Pattern: NNN_description.sql
    NNN          exactly 3 digits (001, 060, 999) - the ordering/selection key
    _            underscore separator
    description  any text
    .sql         required extension
  Files not matching ^\d{3}_.*\.sql$ are ignored. The range is inclusive; -1 means unbounded on that
  end (start=-1, end=-1 -> all files). Start must not exceed a non-(-1) end.

OPTIONS  (PowerShell / Bash + Python)

  -Operations        / -o, --operations      Comma-separated operations (default fullService)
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
  -Version, -V       / -V, --version          Print version and exit
  -Help, -h          / -h, --help             Show short help
  -Llm               / --llm                  Print this reference document

ENVIRONMENT FILES  (loaded from the current directory)

  With -Environment/-e NAME:  debee.<NAME>.env   then  .debee.<NAME>.env   (local overrides, gitignored)
  Without an environment:     debee.env          then  .debee.env
  The base file must exist; the .local file is optional and layered on top (later wins).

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
    DBPRODENVIRONMENT     true -> require typed 'yes' confirmation before running (bypass with -Yes/-y)
  Tests:
    DBTESTSDIR            Folder with the runTests tests (default tests)
  Self-update (updateDebee):
    DEBEESCRIPTS          Scripts to install: ps1;sh;py (default: the ones in the folder)
    DEBEEFEATURES         NAME:on|off;... (default all on): AI (debee/ai), VERSIONTABLE
                          (extract-db-objects.py + template; off also stops prepareVersionTable),
                          DOCS (debee/docs, README, CHANGELOG, release notes, example tests)
    DEBEEUPDATECHECK      false -> no daily "debee X is available" line (also skipped with -q or CI set)
    DEBEEUPDATEURL        Release source, URL or local folder (default https://github.com/KeenMate/debee/releases)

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
  .\debee.ps1 -Operations updateDebee
DEBEE_LLM_EOF
}

# Parse command line arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        -e|--environment)
            ENVIRONMENT="$2"
            shift 2
            ;;
        -o|--operations)
            IFS=',' read -ra OPERATIONS <<< "$2"
            shift 2
            ;;
        -s|--start-number)
            UPDATE_START_NUMBER="$2"
            shift 2
            ;;
        -n|--end-number)
            UPDATE_END_NUMBER="$2"
            shift 2
            ;;
        --sql-file)
            SQL_FILE="$2"
            shift 2
            ;;
        --sql)
            SQL_COMMAND="$2"
            shift 2
            ;;
        --test-filter)
            TEST_FILTER="$2"
            shift 2
            ;;
        --test-verbose)
            TEST_VERBOSE=true
            shift
            ;;
        -q|--silent)
            SILENT=true
            shift
            ;;
        -y|--yes)
            ASSUME_YES=true
            shift
            ;;
        --to-version)
            TO_VERSION="$2"
            shift 2
            ;;
        --force)
            FORCE=true
            shift
            ;;
        -V|--version)
            echo "debee.sh $DEBEE_VERSION"
            exit 0
            ;;
        -h|--help)
            show_usage
            exit 0
            ;;
        --llm)
            show_llm
            exit 0
            ;;
        *)
            print_error "Unknown option: $1"
            show_usage
            exit 1
            ;;
    esac
done

# Main execution

if [[ " ${OPERATIONS[*]} " == *" updateDebee "* && ${#OPERATIONS[@]} -gt 1 ]]; then
    print_error "updateDebee runs on its own, without other operations"
    exit 1
fi
if [[ " ${OPERATIONS[*]} " != *" updateDebee "* ]]; then
    [[ -n "$TO_VERSION" ]] && print_warning "--to-version only applies to updateDebee, ignored"
    [[ "$FORCE" == true ]] && print_warning "--force only applies to updateDebee, ignored"
fi

# Define environment file paths
if [[ -n "$ENVIRONMENT" ]]; then
    ENV_FILE="debee.$ENVIRONMENT.env"
    LOCAL_ENV_FILE=".debee.$ENVIRONMENT.env"
else
    ENV_FILE="debee.env"
    LOCAL_ENV_FILE=".debee.env"
fi

# Check if environment file exists
if [[ ! -f "$ENV_FILE" ]]; then
    print_error "Could not find $ENV_FILE"
    exit 1
fi

# Load environment files
prepare_environment "$ENV_FILE"

# Load local environment file if it exists
if [[ -f "$LOCAL_ENV_FILE" ]]; then
    prepare_environment "$LOCAL_ENV_FILE"
fi

# Resolve migration range: CLI flags win; otherwise fall back to env vars loaded above.
if [[ $UPDATE_START_NUMBER -eq -1 ]] && [[ -n "$DBUPDATESTARTNUMBER" ]] && [[ $DBUPDATESTARTNUMBER -gt 0 ]]; then
    UPDATE_START_NUMBER=$DBUPDATESTARTNUMBER
fi
if [[ $UPDATE_END_NUMBER -eq -1 ]] && [[ -n "$DBUPDATEENDNUMBER" ]] && [[ $DBUPDATEENDNUMBER -ge 1 ]]; then
    UPDATE_END_NUMBER=$DBUPDATEENDNUMBER
fi

# Set default tool paths if not defined
: ${DBPSQLFILE:=psql}
: ${DBPGRESTOREFILE:=pg_restore}

# Production confirmation
confirm_production() {
    local prod_flag="${DBPRODENVIRONMENT,,}"  # lowercase
    if [[ "$prod_flag" != "true" && "$prod_flag" != "1" ]]; then
        return 0
    fi
    if [[ "$ASSUME_YES" == true ]]; then
        return 0
    fi

    local ops_csv
    ops_csv=$(IFS=,; echo "${OPERATIONS[*]}")

    # Always print, even in silent mode — confirmation must be visible
    echo "" >&2
    echo -e "${RED}==============================================${NC}" >&2
    echo -e "${RED}  PRODUCTION ENVIRONMENT - CONFIRMATION REQUIRED${NC}" >&2
    echo -e "${RED}==============================================${NC}" >&2
    echo "" >&2
    [[ -n "$ENVIRONMENT" ]] && echo "  Environment:  $ENVIRONMENT" >&2
    echo "  Host:         ${PGHOST:-localhost}:${PGPORT:-5432}" >&2
    echo "  User:         ${PGUSER:-<unset>}" >&2
    echo "  Target DB:    ${DBDESTDB:-<unset>}" >&2
    echo "  Operations:   $ops_csv" >&2
    if [[ " ${OPERATIONS[*]} " == *" execSql "* ]]; then
        if [[ -n "$SQL_FILE" ]]; then
            echo "  SQL file:     $SQL_FILE" >&2
        elif [[ -n "$SQL_COMMAND" ]]; then
            echo "  SQL command:  $SQL_COMMAND" >&2
        else
            echo "  SQL:          (interactive psql session)" >&2
        fi
    fi
    if [[ " ${OPERATIONS[*]} " == *" updateDatabase "* ]]; then
        local range_text
        if [[ $UPDATE_START_NUMBER -eq -1 && $UPDATE_END_NUMBER -eq -1 ]]; then
            range_text="all"
        elif [[ $UPDATE_END_NUMBER -eq -1 ]]; then
            range_text="${UPDATE_START_NUMBER} onwards"
        elif [[ $UPDATE_START_NUMBER -eq -1 ]]; then
            range_text="up to ${UPDATE_END_NUMBER}"
        else
            range_text="${UPDATE_START_NUMBER} -> ${UPDATE_END_NUMBER}"
        fi
        echo "  Migration range: ${range_text}" >&2
    fi
    echo "" >&2

    local response=""
    read -r -p '  Type "yes" to proceed (anything else aborts): ' response || true
    echo "" >&2

    local response_lower="${response,,}"
    if [[ "$response_lower" != "yes" ]]; then
        print_error "Production run aborted by user."
        exit 1
    fi
}

if [[ " ${OPERATIONS[*]} " != *" updateDebee "* ]]; then
    # The updater checks DEBEEUPDATECHECK / CI too; skipping here saves starting Python
    case "${DEBEEUPDATECHECK,,}" in
        off|false|0|no) ;;
        *)
            if [[ "$SILENT" != true && -z "${CI:-}" ]] && update_check_due; then
                run_debee_updater check "$DEBEE_VERSION" sh "$UPDATE_COMMAND_HINT" || true
            fi
            ;;
    esac
    # updateDebee asks on its own
    confirm_production
fi

# Process operations
for operation in "${OPERATIONS[@]}"; do
    print_info "Processing: $operation"

    case "$operation" in
        "recreateDatabase")
            print_info "Performing recreate operation..."
            recreate_database
            ;;
        "restoreDatabase")
            print_info "Performing restore operation..."
            restore_database
            ;;
        "updateDatabase")
            print_info "Performing update operation..."
            update_database
            ;;
        "preUpdateScripts")
            print_info "Performing pre-update operation..."
            run_pre_update_scripts
            ;;
        "postUpdateScripts")
            print_info "Performing post-update operation..."
            run_post_update_scripts
            ;;
        "prepareVersionTable")
            print_info "Performing prepare version table operation..."
            prepare_version_table
            ;;
        "execSql")
            print_info "Performing exec SQL operation..."
            exec_sql "$SQL_FILE" "$SQL_COMMAND"
            ;;
        "runTests")
            print_info "Performing run tests operation..."
            run_tests "$TEST_FILTER"
            ;;
        "updateDebee")
            print_info "Performing update debee operation..."
            # Returns only without Python; otherwise the updater ends the run (updateDebee runs on its own)
            run_debee_updater run-update "$DEBEE_VERSION" sh "$UPDATE_COMMAND_HINT" "$TO_VERSION" \
                "$([[ "$ASSUME_YES" == true ]] && echo 1 || echo 0)" "$([[ "$FORCE" == true ]] && echo 1 || echo 0)" --force \
                "$([[ "$SILENT" == true ]] && echo 1 || echo 0)"
            print_error "Operation failed: updateDebee"
            exit 1
            ;;
        "fullService")
            print_info "Performing full service operation..."
            recreate_database
            restore_database
            run_pre_update_scripts
            update_database
            run_post_update_scripts
            ;;
        *)
            print_error "Invalid operation specified: $operation"
            print_info "Valid operations: recreateDatabase, restoreDatabase, updateDatabase, preUpdateScripts, postUpdateScripts, prepareVersionTable, execSql, runTests, fullService, updateDebee"
            exit 1
            ;;
    esac
done

print_success "All operations completed successfully!"
