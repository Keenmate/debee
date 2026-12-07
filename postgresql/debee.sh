#!/usr/bin/env bash

# Debee - PostgreSQL Migration Orchestrator (Bash Version)
# Pure orchestration script - all database logic lives in external SQL files

DEBEE_VERSION="1.8.0-rc5"

set -e  # Exit on error

# Default values
ENVIRONMENT=""
OPERATIONS=("fullService")
OPERATIONS_GIVEN=false
# Keys loaded from the env files -> the file that set them last (DBPSQLVARS only passes these)
declare -A _ENV_FILE_KEYS=()
_ENV_FILES=()
_CURRENT_ENV_FILE=""
# --print-env / --export-env: print the loaded settings and stop
SHOW_ENV=""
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
ONLINE=false
INVESTIGATIONS=()
INVESTIGATION_PARAMS=()
ALLOW_WRITES=false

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
    _ENV_FILE_KEYS["$key"]="$_CURRENT_ENV_FILE"
}

# DEBEEBASEENV of an env file (the last one wins), quotes removed; empty when not set
read_base_env() {
    local file="$1" line base=""
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        if [[ "$line" =~ ^[[:space:]]*DEBEEBASEENV[[:space:]]*=(.*)$ ]]; then
            base="${BASH_REMATCH[1]}"
            base="${base#"${base%%[![:space:]]*}"}"
            base="${base%"${base##*[![:space:]]}"}"
            if [[ ${#base} -ge 2 && "${base:0:1}" == "${base: -1}" && ( "${base:0:1}" == '"' || "${base:0:1}" == "'" ) ]]; then
                base="${base:1:${#base}-2}"
            fi
        fi
    done < "$file"
    printf '%s' "$base"
}

# The env file and its DEBEEBASEENV parents, root first, in _ENV_CHAIN. Returns 1 (error printed) on a
# loop or a missing parent.
resolve_env_chain() {
    local chain=("$1") base f joined i
    while true; do
        base=$(read_base_env "${chain[${#chain[@]}-1]}")
        [[ -z "$base" ]] && break
        for f in "${chain[@]}"; do
            if [[ "$f" == "$base" ]]; then
                joined=""
                for f in "${chain[@]}" "$base"; do joined+="${joined:+ -> }$f"; done
                print_error "DEBEEBASEENV loop: $joined"
                return 1
            fi
        done
        if [[ ! -f "$base" ]]; then
            print_error "DEBEEBASEENV in ${chain[${#chain[@]}-1]}: $base not found"
            return 1
        fi
        chain+=("$base")
    done
    _ENV_CHAIN=()
    for (( i=${#chain[@]}-1; i>=0; i-- )); do _ENV_CHAIN+=("${chain[$i]}"); done
}

# --print-env: the merged settings with the file each came from, passwords masked.
# --export-env: KEY=value lines in env file format, nothing else (for other scripts).
print_env() {
    local key value joined="" f
    if [[ "$SHOW_ENV" != "export" ]]; then
        for f in "${_ENV_FILES[@]}"; do joined+="${joined:+ -> }$f"; done
        echo "Environment files: $joined"
    fi
    while IFS= read -r key; do
        [[ -z "$key" ]] && continue
        value="${!key}"
        if [[ "$SHOW_ENV" == "export" ]]; then
            printf '%s=%s\n' "$key" "$value"
        else
            [[ "${key^^}" == *PASSWORD* && -n "$value" ]] && value="********"
            printf '%s=%s  (%s)\n' "$key" "$value" "${_ENV_FILE_KEYS[$key]}"
        fi
    done < <(printf '%s\n' "${!_ENV_FILE_KEYS[@]}" | LC_ALL=C sort)
}

# Prepare environment from .env file
prepare_environment() {
    local env_file=$1

    if [[ -f "$env_file" ]]; then
        print_info "Loading environment from $env_file"
        _CURRENT_ENV_FILE="$env_file"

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

                # Remove leading/trailing whitespace (CR of CRLF files too). Not with xargs: it
                # reads \ as an escape (e:\Programs\psql lost its backslashes) and fails on a '
                key="${key#"${key%%[![:space:]]*}"}"
                key="${key%"${key##*[![:space:]]}"}"
                value="${value#"${value%%[![:space:]]*}"}"
                value="${value%"${value##*[![:space:]]}"}"

                # Remove one pair of matching quotes around the whole value
                if [[ ${#value} -ge 2 && "${value:0:1}" == "${value: -1}" && ( "${value:0:1}" == '"' || "${value:0:1}" == "'" ) ]]; then
                    value="${value:1:${#value}-2}"
                fi

                # Set environment variable
                set_env_var "$key" "$value"
            else
                print_warning "Skipping invalid line: $line"
            fi
        done < "$env_file"

        print_success "Environment variables set successfully from $env_file"
        _ENV_FILES+=("$env_file")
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

        # only NNN_*.sql counts; anything else (063_README.md, notes) is not debee's business
        if [[ ! "$file" =~ ^[0-9]{3}_.*\.[sS][qQ][lL]$ ]]; then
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

    $DBPSQLFILE -v ON_ERROR_STOP=1 "${PSQL_VARIABLES[@]}" -f "$DBRECREATESCRIPT"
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
            $DBPSQLFILE -v ON_ERROR_STOP=1 "${PSQL_VARIABLES[@]}" -f "$backup_filepath"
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
            $DBPSQLFILE -q -b -n --csv -v ON_ERROR_STOP=1 "${PSQL_VARIABLES[@]}" -f "$file"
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
    if ! is_feature_enabled VERSIONTABLE; then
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
        $DBPSQLFILE -v ON_ERROR_STOP=1 "${PSQL_VARIABLES[@]}" -f "$sql_file"
    elif [[ -n "$sql_command" ]]; then
        print_info "Executing SQL command"
        $DBPSQLFILE "${PSQL_VARIABLES[@]}" -c "$sql_command"
    else
        print_info "Opening interactive psql session against $DBDESTDB ..."
        $DBPSQLFILE "${PSQL_VARIABLES[@]}"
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
DEBEE_HELPERS_EOF
DEBEE_TEST_HELPERS_SQL="${DEBEE_TEST_HELPERS_SQL%$'\n'}"

# checkProject: read-only checks of the project, run with Python by check_project.
# Keep byte-identical with DEBEE_CHECK_PY in debee.py and debee.ps1.
IFS= read -r -d '' DEBEE_CHECK_PY <<'DEBEE_CHECK_EOF' || true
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
DEBEE_CHECK_EOF

# investigate: runs investigation files, run with Python by investigate.
# Keep byte-identical with DEBEE_INVESTIGATE_PY in debee.py and debee.ps1.
IFS= read -r -d '' DEBEE_INVESTIGATE_PY <<'DEBEE_INVESTIGATE_EOF' || true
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
DEBEE_INVESTIGATE_EOF

# updateDebee and the daily update check (Python 3).
# Keep byte-identical with DEBEE_UPDATER_PY in debee.py; debee.ps1 has the same steps natively.
IFS= read -r -d '' DEBEE_UPDATER_PY <<'DEBEE_UPDATER_EOF' || true
# debee updater: updateDebee and the update check (Python 3.7+, standard library only)
# Keep byte-identical with DEBEE_UPDATER_PY in debee.py and debee.sh; debee.ps1 has the same steps.
#   check  --current VERSION --command HINT
#   update --current VERSION --running sh|py [--to-version X] [--yes] [--force] [--end-run [--silent]]
# update exits 0 done, 1 failed, 3 aborted by the user (the caller adds no error line). With --end-run
# it ends the debee run itself (closing line, exit 0 or 1): debee.sh execs into it.
import argparse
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
from collections import namedtuple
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

UpdateAction = namedtuple("UpdateAction", "verb path")  # verb: add, update, remove
KeptFile = namedtuple("KeptFile", "path reason")  # not removed, and why
UpdatePlan = namedtuple("UpdatePlan", "actions conflicts kept")


def format_colored(color, text):
    return "\033[" + color + "m" + text + "\033[0m" if COLOR else text


def print_error(message):
    sys.stdout.flush()
    print(format_colored("0;31", "Error: " + message), file=sys.stderr)


def print_warning(message):
    print(format_colored("1;33", "Warning: " + message))


def print_kept_files(kept):
    for kept_file in kept:
        print("Left in place, " + kept_file.reason + ": " + kept_file.path)


def get_release_source_url():
    return os.environ.get("DEBEEUPDATEURL", "").strip() or DEFAULT_URL


def get_version_key(version):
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


def fetch_release_file(base_url, path, timeout):
    """A file of the release source: GitHub (or another http server) or a local folder"""
    if base_url.lower().startswith(("http://", "https://")):
        request = urllib.request.Request(base_url.rstrip("/") + "/" + path, headers={"User-Agent": "debee"})
        with urllib.request.urlopen(request, timeout=timeout) as response:
            return response.read()
    return (Path(base_url) / path).read_bytes()


def fetch_release(base_url, version, timeout):
    """The release description debee.json ({version, zip, sha256}) of a version, or of the latest release"""
    path = "download/v" + version + "/debee.json" if version else "latest/download/debee.json"
    release = json.loads(fetch_release_file(base_url, path, timeout).decode("utf-8"))
    if (not isinstance(release, dict)
            or not all(isinstance(release.get(key), str) for key in ("version", "zip", "sha256"))
            or not VERSION_PATTERN.match(release["version"]) or not ZIP_PATTERN.match(release["zip"])
            or not SHA256_PATTERN.match(release["sha256"])):
        raise ValueError(path + " is not a debee release description")
    return release


def parse_setting_list(value):
    """'a; b,c' -> ['a', 'b', 'c']"""
    return [item.strip() for item in value.replace(",", ";").split(";") if item.strip()]


def get_selected_scripts(running):
    """DEBEESCRIPTS as groups (ps1, sh, py); default the scripts in the folder, else the running one"""
    value = os.environ.get("DEBEESCRIPTS", "").strip()
    if not value:
        present = {group for group, name in SCRIPT_FILES.items() if Path(name).is_file()}
        return present or {running}
    scripts = set()
    for item in parse_setting_list(value):
        group = item.lower().lstrip(".")
        if group not in SCRIPT_FILES:
            raise ValueError("DEBEESCRIPTS: unknown script '" + item + "' (use ps1, sh, py)")
        scripts.add(group)
    return scripts


def get_enabled_features():
    """DEBEEFEATURES (NAME:on|off;...) as the set of features that are on; a mistake raises"""
    features = set(FEATURES)
    for item in parse_setting_list(os.environ.get("DEBEEFEATURES", "")):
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


def get_sha256(path):
    """SHA-256 with CRLF read as LF, so a checkout with Windows line endings matches the release"""
    return hashlib.sha256(Path(path).read_bytes().replace(b"\r\n", b"\n")).hexdigest()


def get_installed_manifest(path):
    """(version, files) of the installed debee/manifest.json; entries with unsafe paths are ignored"""
    try:
        data = json.loads(Path(path).read_text(encoding="utf-8"))
        version, files = data.get("version", ""), data.get("files", {})
        if not isinstance(version, str) or not isinstance(files, dict):
            return "", {}
        return version, {file_path: entry for file_path, entry in files.items()
                         if is_safe_path(file_path) and isinstance(entry, dict)}
    except (OSError, ValueError, AttributeError):
        return "", {}


def get_release_manifest(source_root):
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
        if not isinstance(entry, dict) or not source.is_file() or get_sha256(source) != entry.get("sha256"):
            raise ValueError(path + " does not match the release manifest")
    return files


def save_manifest(source_root):
    Path(MANIFEST).parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(str(source_root / MANIFEST), MANIFEST)


def ensure_state_dir():
    STATE_DIR.mkdir(exist_ok=True)
    ignore = STATE_DIR / ".gitignore"
    if not ignore.exists():
        ignore.write_text("*\n", encoding="utf-8")  # the folder ignores itself


def run_update_check(current, command):
    """At most once a day: one line on stderr when a newer release exists. Never fails the run."""
    if os.environ.get("DEBEEUPDATECHECK", "").strip().lower() in OFF_VALUES or os.environ.get("CI"):
        return 0
    base_url = get_release_source_url()
    try:
        state = json.loads(CHECK_FILE.read_text(encoding="utf-8"))
        is_fresh = state.get("url") == base_url and 0 <= time.time() - float(state.get("checked", 0)) < CHECK_INTERVAL
        latest = state.get("latest") or ""
    except (OSError, ValueError, TypeError, AttributeError):
        is_fresh, latest = False, ""
    if not is_fresh:
        try:
            latest = fetch_release(base_url, None, CHECK_TIMEOUT)["version"]
        except Exception:  # offline, blocked, a bad answer: the check stays silent
            latest = ""
        try:
            ensure_state_dir()
            state = {"url": base_url, "checked": int(time.time()), "latest": latest}
            CHECK_FILE.write_text(json.dumps(state, separators=(",", ":")), encoding="utf-8")  # as debee.ps1 writes it
        except OSError:
            pass
    if isinstance(latest, str) and latest and get_version_key(latest) > get_version_key(current):
        sys.stdout.flush()
        print(format_colored("1;33", "debee " + latest + " is available (you have " + current + "), update with: "
                             + command), file=sys.stderr)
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


def get_update_plan(new_files, old_files, wanted):
    """What to add, update and remove; local changes in the way (conflicts); files left alone and why"""
    actions, conflicts, kept = [], [], []
    for path in sorted(wanted):
        target = Path(path)
        if not target.is_file():
            actions.append(UpdateAction("add", path))
            continue
        current = get_sha256(target)
        if current == new_files[path]["sha256"]:
            continue
        installed = old_files.get(path, {}).get("sha256")
        if installed and current != installed:
            conflicts.append(path)
        actions.append(UpdateAction("update", path))
    for path in sorted((set(old_files) | set(new_files)) - wanted):
        target = Path(path)
        if not target.is_file():
            continue
        installed = old_files.get(path, {}).get("sha256")
        if not installed:
            kept.append(KeptFile(path, "not installed by updateDebee"))
        elif get_sha256(target) in (installed, new_files.get(path, {}).get("sha256")):
            actions.append(UpdateAction("remove", path))
        else:
            kept.append(KeptFile(path, "changed locally"))
    return UpdatePlan(actions, conflicts, kept)


def delete_empty_folders(path):
    folder = Path(path).parent
    while folder.parts and folder.parts[0] == "debee" and folder.is_dir() and not any(folder.iterdir()):
        folder.rmdir()
        folder = folder.parent


def get_staged_path(path):
    return Path(path).with_name(Path(path).name + ".debee-new")


def delete_staged_files(steps):
    for step in steps:
        if step.verb != "remove" and get_staged_path(step.path).exists():
            get_staged_path(step.path).unlink()


def process_update_actions(actions, source_root, backup_dir):
    """Stage every new file and back up every replaced one, then swap them in; on an error undo what was done"""
    steps = actions + [UpdateAction("update" if Path(MANIFEST).is_file() else "add", MANIFEST)]
    try:
        for step in steps:
            target = Path(step.path)
            if step.verb != "add" and target.is_file():
                copy = backup_dir / step.path
                copy.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(str(target), str(copy))
            if step.verb != "remove":
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(str(source_root / step.path), str(get_staged_path(step.path)))
                if step.path.endswith(".sh"):
                    os.chmod(str(get_staged_path(step.path)), 0o755)
    except OSError:
        delete_staged_files(steps)
        raise
    done = []
    try:
        for step in steps:
            if step.verb == "remove":
                Path(step.path).unlink()
                delete_empty_folders(step.path)
            else:
                os.replace(str(get_staged_path(step.path)), step.path)  # a running debee.sh keeps reading the old file
            done.append(step)
    except OSError as error:
        try:
            for step in reversed(done):
                if step.verb == "add":
                    Path(step.path).unlink()
                    delete_empty_folders(step.path)
                else:
                    Path(step.path).parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(str(backup_dir / step.path), step.path)
            delete_staged_files(steps)
        except OSError as undo_error:
            raise OSError(str(error) + "; undoing it failed too (" + str(undo_error) + "), copies of the replaced files"
                          + " are in " + backup_dir.as_posix())
        raise OSError(str(error) + "; nothing was changed")


def confirm_update():
    try:
        answer = input('Type "yes" to update (anything else aborts): ')
    except EOFError:
        answer = ""
    return answer.strip().lower() == "yes"


def update_debee(current, running, to_version, assume_yes, force):
    """updateDebee: install a release in the current folder"""
    base_url = get_release_source_url()
    to_version = to_version.strip()
    if to_version[:1] in ("v", "V"):
        to_version = to_version[1:]
    try:
        scripts = get_selected_scripts(running)
        features = get_enabled_features()
    except ValueError as error:
        print_error(str(error))
        return 1
    try:
        release = fetch_release(base_url, to_version or None, DOWNLOAD_TIMEOUT)
    except Exception as error:  # any download or format problem ends the update with its message
        if to_version:
            print_error("cannot read the release " + to_version + " from " + base_url + ": " + str(error)
                        + " (updateDebee installs releases from " + FIRST_RELEASE + " on)")
        else:
            print_error("cannot read the release from " + base_url + ": " + str(error))
        return 1
    version = release["version"]
    if not to_version and get_version_key(version) < get_version_key(current):
        print("debee " + current + " is newer than the latest release " + version + ", nothing to update")
        return 0

    with tempfile.TemporaryDirectory(prefix="debee-update-") as folder:
        try:
            archive = fetch_release_file(base_url, "download/v" + version + "/" + release["zip"], DOWNLOAD_TIMEOUT)
        except Exception as error:
            print_error("cannot download " + release["zip"] + ": " + str(error))
            return 1
        if hashlib.sha256(archive).hexdigest() != release["sha256"].lower():
            print_error(release["zip"] + ": SHA-256 does not match the release, nothing was changed")
            return 1
        try:
            source_root = extract_release(archive, folder)
            new_files = get_release_manifest(source_root)
        except Exception as error:  # a broken zip raises zipfile, OS and value errors alike
            print_error(release["zip"] + ": " + str(error))
            return 1

        installed_version, old_files = get_installed_manifest(MANIFEST)
        installed_version = installed_version if VERSION_PATTERN.match(installed_version) else current
        wanted = {path for path, entry in new_files.items() if entry.get("group") in scripts | features}
        try:
            plan = get_update_plan(new_files, old_files, wanted)
        except OSError as error:
            print_error("cannot compare the files in this folder: " + str(error))
            return 1

        if not plan.actions:
            if installed_version != version:
                try:
                    save_manifest(source_root)
                except OSError as error:
                    print_error("cannot write " + MANIFEST + ": " + str(error))
                    return 1
            print("debee " + version + " is installed, nothing to update")
            print_kept_files(plan.kept)
            return 0

        if installed_version != version:
            print("debee " + installed_version + " -> " + version)
        else:
            print("debee " + version)
        for action in plan.actions:
            print("  " + action.verb.ljust(7) + " " + action.path)
        print_kept_files(plan.kept)
        if UpdateAction("remove", SCRIPT_FILES[running]) in plan.actions:
            print_warning(SCRIPT_FILES[running] + " removes itself (" + running + " is not in DEBEESCRIPTS)")
        backup_dir = STATE_DIR / "backup" / (installed_version + "-" + time.strftime("%Y%m%d%H%M%S"))
        if plan.conflicts and not force:
            print_error("changed locally since the last update: " + ", ".join(plan.conflicts)
                        + ". Run again with --force to overwrite them (copies go to "
                        + backup_dir.as_posix() + ")")
            return 1

        if not assume_yes and not confirm_update():
            print_error("Update aborted by user.")
            return EXIT_ABORTED

        try:
            ensure_state_dir()
            process_update_actions(plan.actions, source_root, backup_dir)
        except OSError as error:
            print_error("update failed: " + str(error))
            return 1

    count = str(len(plan.actions)) + (" file" if len(plan.actions) == 1 else " files")
    print(format_colored("0;32", "Updated debee to " + version + " (" + count + ")"))
    if any(action.verb != "add" for action in plan.actions):
        print("Copies of the replaced files: " + backup_dir.as_posix())
    notes = Path("debee/release-notes/" + version + ".md")
    if notes.is_file():
        print("Release notes: " + notes.as_posix())
    return 0


def end_run_with_update(exit_code, silent):
    """The end of a debee run whose only operation was updateDebee: its closing line and exit code"""
    if exit_code == 0:
        if not silent:
            print(format_colored("0;32", "All operations completed successfully!"))
        return 0
    if exit_code != EXIT_ABORTED:
        print_error("Operation failed: updateDebee")
    return 1


def parse_arguments(argv):
    parser = argparse.ArgumentParser(prog="debee-updater")
    modes = parser.add_subparsers(dest="mode")
    modes.required = True
    check = modes.add_parser("check")
    check.add_argument("--current", required=True)
    check.add_argument("--command", required=True)
    update = modes.add_parser("update")
    update.add_argument("--current", required=True)
    update.add_argument("--running", required=True, choices=sorted(SCRIPT_FILES))
    update.add_argument("--to-version", default="")
    update.add_argument("--yes", action="store_true")
    update.add_argument("--force", action="store_true")
    update.add_argument("--end-run", action="store_true")
    update.add_argument("--silent", action="store_true")
    return parser.parse_args(argv)


def main(argv):
    arguments = parse_arguments(argv)
    if arguments.mode == "check":
        return run_update_check(arguments.current, arguments.command)
    exit_code = update_debee(arguments.current, arguments.running, arguments.to_version, arguments.yes,
                             arguments.force)
    return end_run_with_update(exit_code, arguments.silent) if arguments.end_run else exit_code


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
DEBEE_UPDATER_EOF
UPDATE_COMMAND_HINT="./debee.sh -o updateDebee"

# checkProject: DEBEE_CHECK_PY with Python (every environment, or only -e; --online connects)
check_project() {
    local python_cmd
    python_cmd=$(_debee_python)
    if ! command -v "$python_cmd" &> /dev/null; then
        print_error "checkProject needs Python 3 (python3 or python on PATH)"
        return 1
    fi
    local check_arguments=()
    [[ -n "$ENVIRONMENT" ]] && check_arguments+=("--environment=$ENVIRONMENT")
    [[ "$ONLINE" == true ]] && check_arguments+=(--online)
    [[ -n "$NO_COLOR" ]] && check_arguments+=(--no-color)
    PYTHONIOENCODING=utf-8 "$python_cmd" -c "$DEBEE_CHECK_PY" "${check_arguments[@]}"
}

# investigate: DEBEE_INVESTIGATE_PY with Python (--investigation files, else DBINVESTIGATIONS)
investigate() {
    local python_cmd
    python_cmd=$(_debee_python)
    if ! command -v "$python_cmd" &> /dev/null; then
        print_error "investigate needs Python 3 (python3 or python on PATH)"
        return 1
    fi
    local investigate_arguments=() item index
    for item in "${INVESTIGATIONS[@]}"; do investigate_arguments+=("--file=$item"); done
    for item in "${INVESTIGATION_PARAMS[@]}"; do investigate_arguments+=("--param=$item"); done
    [[ "$ALLOW_WRITES" == true ]] && investigate_arguments+=(--allow-writes)
    [[ -n "$ENVIRONMENT" ]] && investigate_arguments+=("--environment=$ENVIRONMENT")
    investigate_arguments+=("--debee-version=$DEBEE_VERSION")
    for ((index = 1; index < ${#PSQL_VARIABLES[@]}; index += 2)); do
        investigate_arguments+=("-v${PSQL_VARIABLES[index]}")
    done
    [[ -n "$NO_COLOR" ]] && investigate_arguments+=(--no-color)
    # from a file: the program is longer than Windows allows on a command line
    local program status
    program=$(mktemp "${TMPDIR:-/tmp}/debee-investigate-XXXXXX") || return 1
    printf '%s' "$DEBEE_INVESTIGATE_PY" > "$program"
    PYTHONIOENCODING=utf-8 "$python_cmd" "$program" "${investigate_arguments[@]}"
    status=$?
    rm -f "$program"
    return $status
}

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
    if [[ " $* " == *" --end-run "* ]]; then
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

# DEBEEFEATURES: NAME:on|off items separated by ; or , (updateDebee reports mistakes; here anything
# but an off value keeps the feature on). Succeeds when the feature is on.
is_feature_enabled() {
    local name="$1" is_enabled=true item item_name item_state items=()
    IFS=';,' read -ra items <<< "${DEBEEFEATURES:-}"
    for item in "${items[@]}"; do
        item_name="${item%%:*}"
        item_state=""
        [[ "$item" == *:* ]] && item_state="${item#*:}"
        item_name="${item_name//[[:space:]]/}"
        item_state="${item_state//[[:space:]]/}"
        if [[ "${item_name^^}" == "$name" ]]; then
            case "${item_state,,}" in
                off|false|0|no) is_enabled=false ;;
                *) is_enabled=true ;;
            esac
        fi
    done
    [[ "$is_enabled" == true ]]
}

# runTests result detection: one result per line, whole words only (PASSWORD is not a PASS).
# The psql:file:line: prefix is ignored, as are lines that echo SQL source on errors
# (CONTEXT / QUERY / LINE n / SQL statement "..." / PL/pgSQL function ...).
# Prints "<kind><TAB><line>" per input line; kind is P / F / S / K (known issue) / E or - (no result).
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
    } else if (text ~ /(^|[^A-Za-z])KNOWN ISSUE:/) {
        kind = "K"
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
    _WRAPPER_OUTPUT=$($DBPSQLFILE -X "${PSQL_VARIABLES[@]}" -f "$wrapper" 2>&1)
    _WRAPPER_CODE=$?
    set -e
    _WRAPPER_OUTPUT="${_WRAPPER_OUTPUT//$'\r'/}"
    rm -f "$wrapper"
}

# Classify output lines; sets _C_TAGGED and _C_PASS / _C_FAIL / _C_SKIP / _C_KNOWN / _C_ERR
classify_test_output() {
    local output="$1"
    if [[ -z "$output" ]]; then
        _C_TAGGED=""
        _C_PASS=0; _C_FAIL=0; _C_SKIP=0; _C_KNOWN=0; _C_ERR=0
        return 0
    fi
    _C_TAGGED=$(printf '%s\n' "$output" | awk "$_DEBEE_CLASSIFY_AWK")
    read -r _C_PASS _C_FAIL _C_SKIP _C_KNOWN _C_ERR < <(printf '%s\n' "$_C_TAGGED" | awk -F'\t' \
        '{c[$1]++} END {printf "%d %d %d %d %d\n", c["P"], c["F"], c["S"], c["K"], c["E"]}')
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
        elif [[ "$kind" == "S" || "$kind" == "K" ]]; then
            printf "  ${YELLOW}%s${NC}\n" "$line"
        else
            printf '  %s\n' "$line"
        fi
    done <<< "$tagged"
}

# Run one SQL test file in its own psql session (helpers + search_path first).
# Sets _TEST_RESULT_PASSED / _PASS_COUNT / _FAIL_COUNT / _SKIP_COUNT / _KNOWN_COUNT / _ERROR_COUNT / _ERROR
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
    _TEST_RESULT_KNOWN_COUNT=$_C_KNOWN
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
    _SUITE_KNOWN_COUNT=0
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
        _SUITE_KNOWN_COUNT=$((_SUITE_KNOWN_COUNT + _C_KNOWN))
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
            _SUITE_KNOWN_COUNT=$((_SUITE_KNOWN_COUNT + _TEST_RESULT_KNOWN_COUNT))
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
    _SUITE_KNOWN_COUNT=0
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

    local all_pass=() all_fail=() all_skip=() all_known=() all_err_count=() all_error=() all_passed=() all_is_suite=()
    for i in "${!item_types[@]}"; do
        if [[ "${item_types[$i]}" == "file" ]]; then
            _M_HELPERS="$flat_helpers"
            _M_SEARCH_PATH="$flat_search_path"
            invoke_flat_test "${item_paths[$i]}"
            all_pass+=("$_TEST_RESULT_PASS_COUNT")
            all_fail+=("$_TEST_RESULT_FAIL_COUNT")
            all_skip+=("$_TEST_RESULT_SKIP_COUNT")
            all_known+=("$_TEST_RESULT_KNOWN_COUNT")
            all_err_count+=("$_TEST_RESULT_ERROR_COUNT")
            all_error+=("$_TEST_RESULT_ERROR")
            all_passed+=("$_TEST_RESULT_PASSED")
            all_is_suite+=(false)
        else
            invoke_suite_test "${item_paths[$i]}"
            all_pass+=("$_SUITE_PASS_COUNT")
            all_fail+=("$_SUITE_FAIL_COUNT")
            all_skip+=("$_SUITE_SKIP_COUNT")
            all_known+=("$_SUITE_KNOWN_COUNT")
            all_err_count+=("$_SUITE_ERROR_COUNT")
            all_error+=("$_SUITE_ERROR")
            all_passed+=("$_SUITE_PASSED")
            all_is_suite+=(true)
        fi
    done

    # Summary
    local total_pass=0 total_fail=0 total_skip=0 total_known=0 total_errors=0
    local suite_passed_count=0 suite_failed_count=0
    local file_passed_count=0 file_failed_count=0
    for i in "${!all_passed[@]}"; do
        total_pass=$((total_pass + all_pass[i]))
        total_fail=$((total_fail + all_fail[i]))
        total_skip=$((total_skip + all_skip[i]))
        total_known=$((total_known + all_known[i]))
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
    if [[ $total_known -gt 0 ]] && [[ "$SILENT" != true ]]; then
        printf "${YELLOW}%s${NC}\n" "KNOWN ISSUES: $total_known"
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
                                execSql, runTests, fullService, updateDebee, checkProject,
                                investigate)
                               Default: DBOPERATIONS from the env file, else fullService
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
    --online                   checkProject: also connect read-only to the selected environment
    --investigation FILE       investigate: investigation file(s), ; separated (default DBINVESTIGATIONS)
    --param NAME=VALUE         investigate: override a -- debee:param (repeatable)
    --allow-writes             investigate: also run the steps marked writes (committed)
    -V, --version              Print version and exit
    -h, --help                 Show this help message
    --llm                      Print full CLI reference for LLM/AI assistants and exit
    --print-env                Print the loaded settings with their file (passwords masked) and exit
    --export-env               Print the loaded settings as KEY=value lines (for other scripts) and exit

Examples:
    $0 -e prod -o fullService
    $0 -e dev -o restoreDatabase,updateDatabase
    $0 -o updateDatabase -s 10 -n 20
    $0 -o execSql --sql "SELECT 1;"
    $0 -o execSql --sql-file script.sql
    $0 -o runTests
    $0 -o runTests --test-filter connection
    $0 -o updateDebee
    $0 -e prod -o investigate --investigation investigations/slow.sql --param user_id=5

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
            OPERATIONS_GIVEN=true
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
        --online)
            ONLINE=true
            shift
            ;;
        --investigation)
            IFS=';' read -r -a _investigation_files <<< "$2"
            for _investigation_file in "${_investigation_files[@]}"; do
                _investigation_file="${_investigation_file#"${_investigation_file%%[![:space:]]*}"}"
                _investigation_file="${_investigation_file%"${_investigation_file##*[![:space:]]}"}"
                [[ -n "$_investigation_file" ]] && INVESTIGATIONS+=("$_investigation_file")
            done
            shift 2
            ;;
        --param)
            INVESTIGATION_PARAMS+=("$2")
            shift 2
            ;;
        --allow-writes)
            ALLOW_WRITES=true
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
        --print-env)
            SHOW_ENV="print"
            SILENT=true
            shift
            ;;
        --export-env)
            SHOW_ENV="export"
            SILENT=true
            shift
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

# Load environment files: the DEBEEBASEENV chain root first, then the chosen file
resolve_env_chain "$ENV_FILE" || exit 1
for _env_file in "${_ENV_CHAIN[@]}"; do
    prepare_environment "$_env_file"
done

# Load local environment file if it exists
if [[ -f "$LOCAL_ENV_FILE" ]]; then
    prepare_environment "$LOCAL_ENV_FILE"
fi

if [[ -n "$SHOW_ENV" ]]; then
    print_env
    exit 0
fi

# Operations: -o wins, then DBOPERATIONS, then fullService
if [[ "$OPERATIONS_GIVEN" != true && -n "${DBOPERATIONS// /}" ]]; then
    IFS=',' read -ra OPERATIONS <<< "${DBOPERATIONS// /}"
    print_info "Operations from DBOPERATIONS: $DBOPERATIONS"
fi
if [[ " ${OPERATIONS[*]} " == *" updateDebee "* && ${#OPERATIONS[@]} -gt 1 ]]; then
    print_error "updateDebee runs on its own, without other operations"
    exit 1
fi
if [[ " ${OPERATIONS[*]} " != *" updateDebee "* ]]; then
    [[ -n "$TO_VERSION" ]] && print_warning "--to-version only applies to updateDebee, ignored"
    [[ "$FORCE" == true ]] && print_warning "--force only applies to updateDebee, ignored"
fi
if [[ "$ONLINE" == true && " ${OPERATIONS[*]} " != *" checkProject "* ]]; then
    print_warning "--online only applies to checkProject, ignored"
fi
if [[ " ${OPERATIONS[*]} " != *" investigate "* ]]; then
    [[ ${#INVESTIGATIONS[@]} -gt 0 ]] && print_warning "--investigation only applies to investigate, ignored"
    [[ ${#INVESTIGATION_PARAMS[@]} -gt 0 ]] && print_warning "--param only applies to investigate, ignored"
    [[ "$ALLOW_WRITES" == true ]] && print_warning "--allow-writes only applies to investigate, ignored"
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

# psql variables for every SQL file debee runs: DBDESTDB, DBENVIRONMENT (the -e name, empty without)
# and the settings named in DBPSQLVARS, so one script can serve every environment (:"DBDESTDB")
PSQL_VARIABLES=(-v "DBDESTDB=${DBDESTDB:-}" -v "DBENVIRONMENT=$ENVIRONMENT")
IFS=';' read -ra _psql_variable_names <<< "${DBPSQLVARS:-}"
for _name in "${_psql_variable_names[@]}"; do
    _name="${_name#"${_name%%[![:space:]]*}"}"
    _name="${_name%"${_name##*[![:space:]]}"}"
    if [[ -z "$_name" ]]; then
        continue
    elif [[ ! "$_name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
        print_warning "DBPSQLVARS: invalid name '$_name', skipped"
    elif [[ "${_name^^}" == *PASSWORD* ]]; then
        print_warning "DBPSQLVARS: $_name not passed, passwords stay out of the psql command line"
    elif [[ -z "${_ENV_FILE_KEYS[$_name]+x}" ]]; then
        print_warning "DBPSQLVARS: $_name is not set in the environment files, skipped"
    else
        PSQL_VARIABLES+=(-v "$_name=${!_name}")
    fi
done

# Production confirmation
confirm_production() {
    local prod_flag="${DBPRODENVIRONMENT,,}"  # lowercase
    if [[ "$prod_flag" != "true" && "$prod_flag" != "1" ]]; then
        return 0
    fi
    local operation read_only=true
    for operation in "${OPERATIONS[@]}"; do
        [[ "$operation" != "checkProject" && ( "$operation" != "investigate" || "$ALLOW_WRITES" == true ) ]] && read_only=false
    done
    [[ "$read_only" == true ]] && return 0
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
    # The updater checks DEBEEUPDATECHECK / CI too; skipping here saves starting Python. Only on a
    # terminal (scripts, containers and agents don't ask), unless DEBEEUPDATECHECK=true.
    case "${DEBEEUPDATECHECK,,}" in
        off|false|0|no) ;;
        *)
            is_check_wanted=false
            case "${DEBEEUPDATECHECK,,}" in
                on|true|1|yes) is_check_wanted=true ;;
                *) [[ -t 2 ]] && is_check_wanted=true ;;
            esac
            if [[ "$is_check_wanted" == true && "$SILENT" != true && -z "${CI:-}" ]] && update_check_due; then
                run_debee_updater check --current "$DEBEE_VERSION" --command "$UPDATE_COMMAND_HINT" || true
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
            update_arguments=(update --current "$DEBEE_VERSION" --running sh --end-run)
            [[ -n "$TO_VERSION" ]] && update_arguments+=("--to-version=$TO_VERSION")
            [[ "$ASSUME_YES" == true ]] && update_arguments+=(--yes)
            [[ "$FORCE" == true ]] && update_arguments+=(--force)
            [[ "$SILENT" == true ]] && update_arguments+=(--silent)
            # Returns only without Python; otherwise the updater ends the run (updateDebee runs on its own)
            run_debee_updater "${update_arguments[@]}"
            print_error "Operation failed: updateDebee"
            exit 1
            ;;
        "checkProject")
            print_info "Performing check project operation..."
            if ! check_project; then
                print_error "Operation failed: checkProject"
                exit 1
            fi
            ;;
        "investigate")
            print_info "Performing investigate operation..."
            if ! investigate; then
                print_error "Operation failed: investigate"
                exit 1
            fi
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
            print_info "Valid operations: recreateDatabase, restoreDatabase, updateDatabase, preUpdateScripts, postUpdateScripts, prepareVersionTable, execSql, runTests, fullService, updateDebee, checkProject, investigate"
            exit 1
            ;;
    esac
done

print_success "All operations completed successfully!"
