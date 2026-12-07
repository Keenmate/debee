#!/usr/bin/env python3
"""
Debee - PostgreSQL Migration Orchestrator (Python Version)
Pure orchestration script - all database logic lives in external SQL files
"""

__version__ = "1.8.0-rc5"

import os
import sys
import argparse
import subprocess
import re
import json
import tempfile
import fnmatch
from pathlib import Path
from typing import List, Dict, Optional, Tuple
from dataclasses import dataclass, field
from enum import Enum

# Color output support
class Colors:
    RED = '\033[0;31m'
    GREEN = '\033[0;32m'
    YELLOW = '\033[1;33m'
    NC = '\033[0m'  # No Color

    @classmethod
    def disable(cls):
        cls.RED = ''
        cls.GREEN = ''
        cls.YELLOW = ''
        cls.NC = ''

# Check if output supports colors
if not sys.stdout.isatty():
    Colors.disable()

class Operation(Enum):
    RECREATE_DATABASE = "recreateDatabase"
    RESTORE_DATABASE = "restoreDatabase"
    UPDATE_DATABASE = "updateDatabase"
    PRE_UPDATE_SCRIPTS = "preUpdateScripts"
    POST_UPDATE_SCRIPTS = "postUpdateScripts"
    PREPARE_VERSION_TABLE = "prepareVersionTable"
    EXEC_SQL = "execSql"
    RUN_TESTS = "runTests"
    FULL_SERVICE = "fullService"
    UPDATE_DEBEE = "updateDebee"
    CHECK_PROJECT = "checkProject"
    INVESTIGATE = "investigate"

@dataclass
class TestManifest:
    """Manifest for a test suite directory (also the tests.json defaults for flat files)"""
    name: str = ""
    description: str = ""
    always_cleanup: bool = True
    isolation: str = "none"
    setup: List[str] = field(default_factory=list)
    continue_on_failure: bool = True
    search_path: str = ""
    helpers: bool = True

@dataclass
class TestResult:
    """Result of running a single test SQL file or suite"""
    name: str = ""
    passed: bool = True
    pass_count: int = 0
    fail_count: int = 0
    skip_count: int = 0
    known_count: int = 0
    error_count: int = 0
    error: bool = False
    setup_failed: bool = False
    is_suite: bool = False


# Keys accepted in tests.json "defaults" and in a suite test.json
TEST_DEFAULT_KEYS = {"isolation", "always_cleanup", "continue_on_failure", "search_path", "setup", "helpers"}
TEST_MANIFEST_KEYS = TEST_DEFAULT_KEYS | {"name", "description", "inherit_setup"}
SEARCH_PATH_VALID = re.compile(r'^[A-Za-z0-9_$", ]+$')
SUITE_FILE_PATTERN = re.compile(r'^(\d{3})_.*\.sql$', re.IGNORECASE)

# runTests result detection: one result per line, whole words only (PASSWORD is not a PASS).
# The psql:file:line: prefix is ignored, as are lines that echo SQL source on errors
# (CONTEXT / QUERY / LINE n / SQL statement "..." / PL/pgSQL function ...).
TEST_PSQL_PREFIX = re.compile(r'^psql:.*?:\d+: ')
TEST_CONTEXT_LINE = re.compile(r'^\s*(CONTEXT:|QUERY:|STATEMENT:|HINT:|LINE \d+:|SQL statement "|SQL function "|PL/pgSQL function |\^)')
TEST_FAIL_TOKEN = re.compile(r'(^|[^A-Za-z])FAIL([^A-Za-z]|$)')
TEST_KNOWN_TOKEN = re.compile(r'(^|[^A-Za-z])KNOWN ISSUE:')
TEST_SKIP_TOKEN = re.compile(r'(^|[^A-Za-z])SKIP([^A-Za-z]|$)')
TEST_PASS_TOKEN = re.compile(r'(^|[^A-Za-z])PASS([^A-Za-z]|$)')


def classify_test_line(line: str) -> Optional[str]:
    """PASS / FAIL / SKIP / KNOWN / ERROR (an error that is not a FAIL assertion) or None"""
    text = TEST_PSQL_PREFIX.sub('', line)
    if TEST_CONTEXT_LINE.match(text):
        return None
    if TEST_KNOWN_TOKEN.search(text):
        return "KNOWN"
    if TEST_FAIL_TOKEN.search(text):
        return "FAIL"
    if "ERROR:" in text:
        return "ERROR"
    if TEST_SKIP_TOKEN.search(text):
        return "SKIP"
    if TEST_PASS_TOKEN.search(text):
        return "PASS"
    return None


# Test helper library, created in pg_temp before every test file / suite (PostgreSQL 13+).
# Keep byte-identical with DEBEE_TEST_HELPERS_SQL in debee.sh and debee.ps1.
DEBEE_TEST_HELPERS_SQL = r"""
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
"""


# updateDebee and the daily update check, run in-process by run_updater().
# Keep byte-identical with DEBEE_UPDATER_PY in debee.sh; debee.ps1 has the same steps natively.
DEBEE_UPDATER_PY = r'''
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
'''
# checkProject: read-only checks of the project, run in-process by check_project().
# Keep byte-identical with DEBEE_CHECK_PY in debee.sh and debee.ps1 (both run it with Python).
DEBEE_CHECK_PY = r'''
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
'''

# investigate: runs investigation files, run in-process by investigate().
# Keep byte-identical with DEBEE_INVESTIGATE_PY in debee.sh and debee.ps1 (both run it with Python).
DEBEE_INVESTIGATE_PY = r'''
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
'''

UPDATE_COMMAND_HINT = "python debee.py -o updateDebee"
_updater_namespace: Optional[dict] = None


def load_updater() -> dict:
    """DEBEE_UPDATER_PY compiled once: its functions and constants (run as a script by debee.sh)"""
    global _updater_namespace
    if _updater_namespace is None:
        _updater_namespace = {"__name__": "debee_updater"}
        exec(compile(DEBEE_UPDATER_PY, "debee-updater", "exec"), _updater_namespace)
    return _updater_namespace


class DebeeOrchestrator:
    """PostgreSQL migration orchestrator"""

    def __init__(self, environment: Optional[str] = None, silent: bool = False,
                 assume_yes: bool = False):
        self.environment = environment
        self.silent = silent
        self.assume_yes = assume_yes
        self.env_vars: Dict[str, str] = {}
        self.update_start_number = -1
        self.update_end_number = -1
        self.aborted = False
        self.psql_variables: List[str] = []
        self.env_sources: Dict[str, str] = {}   # key -> env file that set it last
        self.env_files: List[str] = []

    def print_error(self, message: str) -> None:
        """Print error message in red"""
        print(f"{Colors.RED}Error: {message}{Colors.NC}", file=sys.stderr)

    def print_warning(self, message: str) -> None:
        """Print warning message in yellow"""
        print(f"{Colors.YELLOW}Warning: {message}{Colors.NC}")

    def print_success(self, message: str) -> None:
        """Print success message in green"""
        if self.silent:
            return
        print(f"{Colors.GREEN}{message}{Colors.NC}")

    def print_info(self, message: str) -> None:
        """Print info message"""
        if self.silent:
            return
        print(message)

    def set_env_var(self, key: str, value: str, source: str = "") -> None:
        """Set environment variable"""
        os.environ[key] = value
        self.env_vars[key] = value
        if source:
            self.env_sources[key] = source

    def prepare_environment(self, env_file_path: str) -> bool:
        """Load environment variables from .env file"""
        if not Path(env_file_path).exists():
            self.print_error(f"File not found: {env_file_path}")
            return False

        self.print_info(f"Loading environment from {env_file_path}")

        try:
            with open(env_file_path, 'r', encoding='utf-8') as f:
                for line_num, line in enumerate(f, 1):
                    line = line.strip()

                    # Skip empty lines and comments
                    if not line or line.startswith('#'):
                        continue

                    # Check if line contains =
                    if '=' not in line:
                        self.print_warning(f"Skipping invalid line {line_num}: {line}")
                        continue

                    # Split key and value
                    key, value = line.split('=', 1)
                    key = key.strip()
                    value = value.strip()

                    # Remove quotes if present
                    if (value.startswith('"') and value.endswith('"')) or \
                       (value.startswith("'") and value.endswith("'")):
                        value = value[1:-1]

                    # Set environment variable
                    self.set_env_var(key, value, env_file_path)

            self.print_success(f"Environment variables set successfully from {env_file_path}")
            self.env_files.append(env_file_path)
            return True

        except Exception as e:
            self.print_error(f"Failed to read environment file: {e}")
            return False

    @staticmethod
    def read_base_env(env_file_path: str) -> str:
        """DEBEEBASEENV of an env file (the last one wins), quotes removed; empty when not set"""
        base = ""
        with open(env_file_path, 'r', encoding='utf-8') as f:
            for line in f:
                match = re.match(r'^\s*DEBEEBASEENV\s*=(.*)$', line.rstrip("\r\n"))
                if match:
                    base = match.group(1).strip()
                    if len(base) >= 2 and base[0] == base[-1] and base[0] in "\"'":
                        base = base[1:-1]
        return base

    def get_env_file_chain(self, env_file: str) -> Optional[List[str]]:
        """The env file and its DEBEEBASEENV parents, root first. None (error printed) on a loop or missing parent."""
        chain = [env_file]
        while True:
            base = self.read_base_env(chain[-1])
            if not base:
                return list(reversed(chain))
            if base in chain:
                self.print_error(f"DEBEEBASEENV loop: {' -> '.join(chain + [base])}")
                return None
            if not Path(base).is_file():
                self.print_error(f"DEBEEBASEENV in {chain[-1]}: {base} not found")
                return None
            chain.append(base)

    def load_environment(self) -> bool:
        """debee.env (or debee.<name>.env with -e) with its DEBEEBASEENV chain, root first, then its local
        .debee file. Only the chosen environment's local file is read, not the local files of its bases."""
        if self.environment:
            env_file = f"debee.{self.environment}.env"
            local_env_file = f".debee.{self.environment}.env"
        else:
            env_file = "debee.env"
            local_env_file = ".debee.env"

        if not Path(env_file).exists():
            self.print_error(f"Could not find {env_file}")
            return False
        chain = self.get_env_file_chain(env_file)
        if chain is None:
            return False
        for path in chain:
            if not self.prepare_environment(path):
                return False
        if Path(local_env_file).exists():
            self.prepare_environment(local_env_file)
        return True

    def print_env(self, export: bool) -> None:
        """--print-env: the merged settings with the file each came from, passwords masked.
        --export-env: KEY=value lines in env file format, nothing else (for other scripts).
        Redirected output is UTF-8: another program reads it (Windows would write the ANSI code page)."""
        if not sys.stdout.isatty():
            try:
                sys.stdout.reconfigure(encoding="utf-8")
            except (AttributeError, ValueError):
                pass
        if not export:
            print("Environment files: " + " -> ".join(self.env_files))
        for key in sorted(self.env_vars):
            value = self.env_vars[key]
            if export:
                print(f"{key}={value}")
            else:
                shown = "********" if "PASSWORD" in key.upper() and value else value
                print(f"{key}={shown}  ({self.env_sources.get(key, '')})")

    @staticmethod
    def is_feature_enabled(name: str) -> bool:
        """DEBEEFEATURES: NAME:on|off items; the last one for a name wins. Mistakes are left to updateDebee,
        which reports them; here anything but an off value keeps the feature on."""
        updater = load_updater()
        enabled = True
        for item in updater["parse_setting_list"](os.environ.get("DEBEEFEATURES", "")):
            item_name, _, state = item.partition(":")
            if item_name.strip().upper() == name:
                enabled = state.strip().lower() not in updater["OFF_VALUES"]
        return enabled

    @staticmethod
    def run_updater(*args: str) -> int:
        """Run DEBEE_UPDATER_PY with these arguments, in this process"""
        return load_updater()["main"](list(args))

    def check_for_update(self) -> None:
        """At most once a day: one line when a newer release exists. Only on a terminal (scripts, containers and
        agents don't ask), unless DEBEEUPDATECHECK=true; DEBEEUPDATECHECK=false turns it off."""
        setting = os.environ.get("DEBEEUPDATECHECK", "").strip().lower()
        if setting not in ("on", "true", "1", "yes") and not sys.stderr.isatty():
            return
        try:
            self.run_updater("check", "--current", __version__, "--command", UPDATE_COMMAND_HINT)
        except Exception:  # the check must never stop a run; the updater already swallows network errors
            pass

    def check_project(self) -> bool:
        """checkProject: DEBEE_CHECK_PY in this process (every environment, or only -e; --online connects)"""
        namespace = {"__name__": "debee_check"}
        exec(compile(DEBEE_CHECK_PY, "debee-check", "exec"), namespace)
        arguments = []
        if self.environment:
            arguments.append("--environment=" + self.environment)
        if self.online:
            arguments.append("--online")
        if os.environ.get("NO_COLOR"):
            arguments.append("--no-color")
        return namespace["main"](arguments) == 0

    def investigate(self) -> bool:
        """investigate: DEBEE_INVESTIGATE_PY in this process (--investigation files, else DBINVESTIGATIONS)"""
        namespace = {"__name__": "debee_investigate"}
        exec(compile(DEBEE_INVESTIGATE_PY, "debee-investigate", "exec"), namespace)
        arguments = ["--file=" + item for item in self.investigations]
        arguments += ["--param=" + item for item in self.investigation_params]
        if self.allow_writes:
            arguments.append("--allow-writes")
        if self.environment:
            arguments.append("--environment=" + self.environment)
        arguments.append("--debee-version=" + __version__)
        for index in range(0, len(self.psql_variables), 2):
            arguments.append("-v" + self.psql_variables[index + 1])
        if os.environ.get("NO_COLOR"):
            arguments.append("--no-color")
        sys.stdout.flush()
        exit_code = namespace["main"](arguments)
        sys.stdout.flush()
        return exit_code == 0

    def update_debee(self) -> bool:
        """updateDebee: install a release in the current folder"""
        arguments = ["update", "--current", __version__, "--running", "py"]
        if self.to_version:
            arguments.append("--to-version=" + self.to_version)
        if self.assume_yes:
            arguments.append("--yes")
        if self.force:
            arguments.append("--force")
        exit_code = self.run_updater(*arguments)
        self.aborted = exit_code == load_updater()["EXIT_ABORTED"]
        return exit_code == 0

    def prepare_psql_variables(self) -> None:
        """psql variables for every SQL file debee runs: DBDESTDB, DBENVIRONMENT (the -e name, empty without)
        and the settings named in DBPSQLVARS, so one script can serve every environment (:"DBDESTDB")"""
        variables = {"DBDESTDB": self.env_vars.get("DBDESTDB", ""), "DBENVIRONMENT": self.environment or ""}
        for name in self.env_vars.get("DBPSQLVARS", "").split(";"):
            name = name.strip()
            if not name:
                continue
            if not re.match(r'^[A-Za-z_][A-Za-z0-9_]*$', name):
                self.print_warning(f"DBPSQLVARS: invalid name '{name}', skipped")
            elif "PASSWORD" in name.upper():
                self.print_warning(f"DBPSQLVARS: {name} not passed, passwords stay out of the psql command line")
            elif name not in self.env_vars:
                self.print_warning(f"DBPSQLVARS: {name} is not set in the environment files, skipped")
            else:
                variables[name] = self.env_vars[name]
        self.psql_variables = []
        for name, value in variables.items():
            self.psql_variables += ["-v", f"{name}={value}"]

    def set_current_database(self, database_name: str) -> None:
        """Set current database for PostgreSQL operations"""
        self.set_env_var("PGDATABASE", database_name)

    def get_files_by_numeric_prefix(self, start_number: int, end_number: int) -> List[Path]:
        """Get migration files within numeric range"""
        if start_number == -1 and end_number == -1:
            range_text = "all"
        elif end_number == -1:
            range_text = f"{start_number} onwards"
        elif start_number == -1:
            range_text = f"up to {end_number}"
        else:
            range_text = f"{start_number} -> {end_number}"
        self.print_warning(f"Scripts to run: {range_text}")

        # Validate range
        if start_number > end_number and end_number != -1:
            self.print_error(f"StartNumber ({start_number}) cannot be greater than EndNumber ({end_number}).")
            return []

        # Find matching files
        matching_files = []
        pattern = re.compile(r'^(\d{3})_.*\.sql$', re.IGNORECASE)

        for file_path in sorted(Path('.').glob('[0-9][0-9][0-9]_*')):
            if not file_path.is_file():
                continue

            # only NNN_*.sql counts; anything else (063_README.md, notes) is not debee's business
            match = pattern.match(file_path.name)
            if match:
                prefix = int(match.group(1))

                # Check if within range
                if (prefix >= start_number or start_number == -1) and \
                   (prefix <= end_number or end_number == -1):
                    self.print_info(f"File: {file_path.name} is within the update range.")
                    matching_files.append(file_path)

        self.print_info(f"Number of matching files: {len(matching_files)}")
        return sorted(matching_files)

    def run_psql(self, sql_file: str) -> bool:
        """Execute SQL file using psql"""
        psql_cmd = self.env_vars.get("DBPSQLFILE", "psql")

        try:
            result = subprocess.run(
                [psql_cmd, "-q", "-b", "-n", "--csv", "-v", "ON_ERROR_STOP=1", *self.psql_variables, "-f", sql_file],
                capture_output=True,
                text=True,
                env=os.environ
            )

            if result.returncode != 0:
                self.print_error(f"psql failed with exit code {result.returncode}")
                if result.stderr:
                    self.print_error(result.stderr)
                return False

            return True

        except FileNotFoundError:
            self.print_error(f"psql command not found: {psql_cmd}")
            return False
        except Exception as e:
            self.print_error(f"Failed to execute SQL file: {e}")
            return False

    def recreate_database(self) -> bool:
        """Recreate database from script"""
        connect_db = self.env_vars.get("DBCONNECTDB")
        if not connect_db:
            self.print_error("DBCONNECTDB not defined in environment")
            return False

        self.set_current_database(connect_db)

        recreate_script = self.env_vars.get("DBRECREATESCRIPT")
        if not recreate_script or not Path(recreate_script).exists():
            self.print_error(f"Recreation script not found: {recreate_script}")
            return False

        pghost = self.env_vars.get("PGHOST", "localhost")
        pgdb = self.env_vars.get("PGDATABASE", "")
        self.print_info(f"Recreating database on host: {pghost}, connected to: {pgdb}")

        return self.run_psql(recreate_script)

    def restore_database(self, backup_filepath: Optional[str] = None,
                        backup_type: Optional[str] = None) -> bool:
        """Restore database from backup"""
        self.print_info("Calculating backup type and path")

        if not backup_filepath:
            backup_filepath = self.env_vars.get("DBBACKUPFILE")

        if not backup_filepath:
            self.print_warning("No restore file defined, skipping")
            return True

        if not backup_type:
            backup_type = self.env_vars.get("DBBACKUPTYPE", "custom")

        job_count = 1
        if self.env_vars.get("DBRESTOREJOBCOUNT"):
            try:
                job_count = int(self.env_vars["DBRESTOREJOBCOUNT"])
            except ValueError:
                pass

        self.print_warning(f"Restoring database with {job_count} jobs")

        dest_db = self.env_vars.get("DBDESTDB")
        if not dest_db:
            self.print_error("DBDESTDB not defined in environment")
            return False

        pg_restore = self.env_vars.get("DBPGRESTOREFILE", "pg_restore")
        psql_cmd = self.env_vars.get("DBPSQLFILE", "psql")

        try:
            if backup_type == "file":
                self.print_info(f"Restoring from file: {backup_filepath}")
                self.set_current_database(dest_db)
                return self.run_psql(backup_filepath)

            elif backup_type in ["dir", "custom"]:
                format_flag = "-Fd" if backup_type == "dir" else "-Fc"
                self.print_info(f"Restoring from {backup_type}: {backup_filepath}")
                self.set_current_database(dest_db)

                create_on_restore = self.env_vars.get("DBCREATEONRESTORE", "false").lower() == "true"

                if create_on_restore:
                    connect_db = self.env_vars.get("DBCONNECTDB", "postgres")
                    cmd = [pg_restore, "-v", format_flag, "-C", "-d", connect_db, backup_filepath]
                else:
                    cmd = [pg_restore, "-v", format_flag, "-d", dest_db, backup_filepath]

                if job_count > 1:
                    cmd.extend(["-j", str(job_count)])

                result = subprocess.run(cmd, capture_output=True, text=True, env=os.environ)

                if result.returncode != 0:
                    self.print_error(f"pg_restore failed with exit code {result.returncode}")
                    if result.stderr:
                        self.print_error(result.stderr)
                    return False

                return True

            else:
                self.print_error(f"Unknown backup type: {backup_type}")
                return False

        except FileNotFoundError as e:
            self.print_error(f"Command not found: {e}")
            return False
        except Exception as e:
            self.print_error(f"Failed to restore database: {e}")
            return False

    def update_database_with_files(self, files: List[Path]) -> bool:
        """Update database with SQL files"""
        self.print_info("Updating database...")

        dest_db = self.env_vars.get("DBDESTDB")
        if not dest_db:
            self.print_error("DBDESTDB not defined in environment")
            return False

        self.set_current_database(dest_db)

        for file_path in files:
            if file_path.exists() and file_path.stat().st_size > 0:
                self.print_info(f".. with file: {file_path.name}")
                if not self.run_psql(str(file_path)):
                    return False

        return True

    def update_database(self) -> bool:
        """Apply numbered migration files"""
        files = self.get_files_by_numeric_prefix(self.update_start_number, self.update_end_number)
        self.print_info(f"Number of returned files: {len(files)}")

        if files:
            return self.update_database_with_files(files)

        return True

    def run_pre_update_scripts(self) -> bool:
        """Run pre-update scripts"""
        scripts_str = self.env_vars.get("DBPREUPDATESCRIPTS", "")

        if not scripts_str:
            self.print_info("No pre-update scripts, skipping the step")
            return True

        scripts_to_run = []
        for script in scripts_str.split(';'):
            script = script.strip()
            if not script:
                continue

            script_path = Path(script)
            if script_path.exists():
                scripts_to_run.append(script_path)
                self.print_info(f"Pre-update script file: {script} to be run.")
            else:
                self.print_warning(f"File does not exist: {script}")

        if scripts_to_run:
            return self.update_database_with_files(scripts_to_run)

        return True

    def run_post_update_scripts(self) -> bool:
        """Run post-update scripts"""
        scripts_str = self.env_vars.get("DBPOSTUPDATESCRIPTS", "")

        if not scripts_str:
            self.print_info("No post-update scripts, skipping the step")
            return True

        scripts_to_run = []
        for script in scripts_str.split(';'):
            script = script.strip()
            if not script:
                self.print_warning("Post-update script path empty, skipping")
                continue

            script_path = Path(script)
            if script_path.exists():
                scripts_to_run.append(script_path)
                self.print_info(f"Post-update script file: {script} to be run.")
            else:
                self.print_warning(f"File does not exist: {script}")

        if scripts_to_run:
            return self.update_database_with_files(scripts_to_run)

        return True

    def prepare_version_table(self) -> bool:
        """Prepare version table by extracting database objects and generating specified formats"""
        if not self.is_feature_enabled("VERSIONTABLE"):
            self.print_error("prepareVersionTable is turned off (DEBEEFEATURES=VERSIONTABLE:off)")
            return False

        self.print_info("Preparing version table - extracting database objects")

        # Get configuration values
        formats_str = self.env_vars.get("DBVERSIONTABLEFORMATS", "json;md")
        output_folder = self.env_vars.get("DBVERSIONTABLEOUTPUTFOLDER", ".")
        base_filename = self.env_vars.get("DBVERSIONTABLEFILENAME", "db-objects")

        # Remove comments from formats string (anything after #)
        if '#' in formats_str:
            formats_str = formats_str.split('#')[0].strip()

        # Parse formats
        formats = [fmt.strip().lower() for fmt in formats_str.split(';') if fmt.strip()]

        if not formats:
            self.print_warning("No version table formats specified, using default: json, md")
            formats = ["json", "md"]

        # Validate formats
        valid_formats = {"json", "md", "markdown", "csv", "html"}
        invalid_formats = [fmt for fmt in formats if fmt not in valid_formats]
        if invalid_formats:
            self.print_error(f"Invalid formats: {', '.join(invalid_formats)}. Valid formats: json, md, csv, html")
            return False

        # Normalize markdown format
        formats = ["markdown" if fmt == "md" else fmt for fmt in formats]

        self.print_info(f"Version table configuration:")
        self.print_info(f"  Formats: {', '.join(formats)}")
        self.print_info(f"  Output folder: {output_folder}")
        self.print_info(f"  Base filename: {base_filename}")

        # Check if extract-db-objects.py exists
        extract_script = Path("extract-db-objects.py")
        if not extract_script.exists():
            self.print_error("extract-db-objects.py not found in current directory")
            return False

        # Create output folder if it doesn't exist
        output_path = Path(output_folder)
        if not output_path.exists():
            try:
                output_path.mkdir(parents=True, exist_ok=True)
                self.print_info(f"Created output folder: {output_folder}")
            except Exception as e:
                self.print_error(f"Failed to create output folder: {e}")
                return False

        # Determine Python command
        python_cmd = None
        for cmd in ["python3", "python"]:
            try:
                result = subprocess.run([cmd, "--version"], capture_output=True, text=True)
                if result.returncode == 0:
                    python_cmd = cmd
                    break
            except FileNotFoundError:
                continue

        if not python_cmd:
            self.print_error("Python not found. Please install Python 3.7+")
            return False

        generated_files = []
        warnings_shown = set()

        try:
            # Generate each requested format
            for fmt in formats:
                # Determine extension
                if fmt == "markdown":
                    extension = "md"
                else:
                    extension = fmt

                output_file = output_path / f"{base_filename}.{extension}"

                self.print_info(f"Generating {fmt.upper()} format: {output_file}")

                result = subprocess.run(
                    [python_cmd, str(extract_script), "--format", fmt, "--output", str(output_file)],
                    capture_output=True,
                    text=True,
                    encoding="utf-8",
                    errors="replace",
                    cwd=Path.cwd(),
                    env=os.environ
                )

                if result.returncode != 0:
                    self.print_error(f"Failed to generate {fmt}: {result.stderr}")
                    return False

                # Renames and directives the extractor could not follow (mostly the same for every format)
                for line in result.stderr.splitlines():
                    if line.startswith("Warning: ") and line not in warnings_shown:
                        warnings_shown.add(line)
                        self.print_warning(line[len("Warning: "):])

                if output_file.exists():
                    self.print_success(f"Successfully generated {output_file}")
                    generated_files.append(str(output_file))
                else:
                    self.print_error(f"{output_file} was not created")
                    return False

            if generated_files:
                self.print_success("Version table preparation completed successfully")
                self.print_info(f"Generated files: {', '.join(generated_files)}")
            else:
                self.print_warning("No files were generated")

            return True

        except Exception as e:
            self.print_error(f"Failed to prepare version table: {e}")
            return False

    def exec_sql(self, sql_file: Optional[str] = None, sql_command: Optional[str] = None) -> bool:
        """Execute ad-hoc SQL against the configured database"""
        dest_db = self.env_vars.get("DBDESTDB")
        if not dest_db:
            self.print_error("DBDESTDB not defined in environment")
            return False

        self.set_current_database(dest_db)
        psql_cmd = self.env_vars.get("DBPSQLFILE", "psql")

        try:
            if sql_file:
                self.print_info(f"Executing SQL file: {sql_file}")
                result = subprocess.run(
                    [psql_cmd, "-v", "ON_ERROR_STOP=1", *self.psql_variables, "-f", sql_file],
                    env=os.environ
                )
            elif sql_command:
                self.print_info("Executing SQL command")
                result = subprocess.run(
                    [psql_cmd, *self.psql_variables, "-c", sql_command],
                    env=os.environ
                )
            else:
                self.print_info(f"Opening interactive psql session against {dest_db} ...")
                result = subprocess.run(
                    [psql_cmd, *self.psql_variables],
                    env=os.environ
                )

            return result.returncode == 0

        except FileNotFoundError:
            self.print_error(f"psql command not found: {psql_cmd}")
            return False
        except Exception as e:
            self.print_error(f"Failed to execute SQL: {e}")
            return False

    def _tests_dir(self) -> Path:
        """Folder with the tests: DBTESTSDIR, default tests"""
        return Path(self.env_vars.get("DBTESTSDIR") or "tests")

    def _apply_test_settings(self, manifest: TestManifest, data: dict, source: str) -> None:
        """Apply runner settings from tests.json "defaults" or a suite test.json onto a manifest"""
        if "always_cleanup" in data:
            manifest.always_cleanup = bool(data["always_cleanup"])
        if "continue_on_failure" in data:
            manifest.continue_on_failure = bool(data["continue_on_failure"])
        if "helpers" in data:
            manifest.helpers = bool(data["helpers"])
        if "isolation" in data:
            if data["isolation"] in ("none", "transaction", "database"):
                manifest.isolation = data["isolation"]
            else:
                self.print_warning(f"Unknown isolation mode '{data['isolation']}' in {source}, using '{manifest.isolation}'")
        if "search_path" in data:
            value = str(data["search_path"] or "").strip()
            if value and not SEARCH_PATH_VALID.match(value):
                self.print_warning(f"Invalid search_path in {source}, ignoring: {value}")
            else:
                manifest.search_path = value
        if "setup" in data:
            if isinstance(data["setup"], list):
                manifest.setup = manifest.setup + [str(s) for s in data["setup"]]
            else:
                self.print_warning(f"'setup' in {source} must be a list, ignoring")
        unknown = set(data) - TEST_MANIFEST_KEYS
        if unknown:
            self.print_warning(f"Unknown key(s) in {source}: {', '.join(sorted(unknown))}")

    def _read_tests_config(self, tests_dir: Path) -> Tuple[List[str], dict, dict]:
        """Read tests.json: (order, defaults, groups)"""
        tests_json = tests_dir / "tests.json"
        if not tests_json.is_file():
            return [], {}, {}
        try:
            with open(tests_json, "r", encoding="utf-8") as f:
                config = json.load(f)
        except (json.JSONDecodeError, OSError) as e:
            self.print_warning(f"Failed to read {tests_json}: {e}")
            return [], {}, {}
        defaults = config.get("defaults", {})
        if not isinstance(defaults, dict):
            self.print_warning(f"'defaults' in {tests_json} must be an object, ignoring")
            defaults = {}
        groups = config.get("groups", {})
        if not isinstance(groups, dict) or \
                not all(isinstance(v, list) and all(isinstance(t, str) for t in v) for v in groups.values()):
            self.print_warning(f"'groups' in {tests_json} must map names to lists of strings, ignoring")
            groups = {}
        return config.get("order", []), defaults, groups

    def _expand_test_filter(self, terms: List[str], groups: dict, stack: List[str]) -> Optional[List[Tuple[bool, str, str]]]:
        """Flatten filter terms: @group references expand inline (recursively), a leading ! negates.
        Returns [(negated, term, origin)] or None for an unknown or recursive group."""
        expanded = []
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
                    self.print_error(f"Unknown test group: @{name}")
                    return None
                if name in stack:
                    self.print_error(f"Test group @{name} includes itself: {' -> '.join('@' + g for g in stack + [name])}")
                    return None
                inner = self._expand_test_filter(groups[name], groups, stack + [name])
                if inner is None:
                    return None
                # an outer ! flips the group's own entries
                expanded += [(neg != negated, t, f"@{name}") for neg, t, _ in inner]
            else:
                expanded.append((negated, term, term))
        return expanded

    @staticmethod
    def _test_name_matches(name: str, pattern: str) -> bool:
        """Glob (*, ?, [...]) against the whole name, otherwise substring"""
        if any(c in pattern for c in "*?["):
            return fnmatch.fnmatchcase(name, pattern)
        return pattern in name

    def _match_test_items(self, test_items: list, pattern: str, kind: Optional[str] = None) -> List[Path]:
        """Items whose name matches; a pattern equal to a name selects only that item"""
        candidates = [p for k, p in test_items if kind is None or k == kind]
        exact = [p for p in candidates if p.name == pattern]
        return exact or [p for p in candidates if self._test_name_matches(p.name, pattern)]

    @staticmethod
    def _suite_test_files(suite_dir: Path) -> List[str]:
        """Names of the 001-899 test files of a suite"""
        names = []
        for f in sorted(suite_dir.iterdir()):
            match = SUITE_FILE_PATTERN.match(f.name)
            if f.is_file() and match and 0 < int(match.group(1)) < 900:
                names.append(f.name)
        return names

    def _select_test_items(self, test_items: list, test_filter: str, groups: dict):
        """Apply --test-filter. Comma-separated terms; each is a substring or glob of a test name,
        @group (tests.json "groups"), suite/file to run single files of a suite, or !term to exclude.
        Returns (items, {suite name: [file patterns]}) or None when nothing / an unknown group matched."""
        terms = self._expand_test_filter(test_filter.split(","), groups, [])
        if terms is None:
            return None
        positives = [(t, o) for neg, t, o in terms if not neg]
        negatives = [(t, o) for neg, t, o in terms if neg]

        whole = set()      # item names selected as a whole
        file_patterns: Dict[str, List[str]] = {}
        unmatched = []
        if not positives or any(t == "all" for t, _ in positives):
            whole = {p.name for _, p in test_items}
        for term, origin in positives:
            if term == "all":
                continue
            matched = False
            if "/" in term:
                suite_pattern, file_pattern = term.split("/", 1)
                for path in self._match_test_items(test_items, suite_pattern, kind="suite"):
                    if any(self._test_name_matches(f, file_pattern) for f in self._suite_test_files(path)):
                        file_patterns.setdefault(path.name, []).append(file_pattern)
                        matched = True
            else:
                for path in self._match_test_items(test_items, term):
                    whole.add(path.name)
                    matched = True
            if not matched:
                unmatched.append(term if origin == term else f"{term} (from {origin})")

        excluded = set()
        for term, origin in negatives:
            if "/" in term:
                self.print_warning(f"Excluding single suite files is not supported, ignoring: !{term}")
                continue
            hits = {p.name for p in self._match_test_items(test_items, term)}
            if not hits:
                unmatched.append(f"!{term}" if origin == term else f"!{term} (from {origin})")
            excluded |= hits

        for term in unmatched:
            self.print_warning(f"Test filter term matched nothing: {term}")

        selected = [(k, p) for k, p in test_items
                    if (p.name in whole or p.name in file_patterns) and p.name not in excluded]
        if not selected:
            self.print_error(f"No test items found matching filter: {test_filter}")
            return None
        # a suite selected as a whole runs all of its files
        return selected, {name: pats for name, pats in file_patterns.items() if name not in whole}

    def _default_manifest(self, defaults: dict) -> TestManifest:
        """Manifest with the tests.json defaults applied (used as-is for flat test files)"""
        manifest = TestManifest()
        self._apply_test_settings(manifest, {k: v for k, v in defaults.items() if k in TEST_DEFAULT_KEYS},
                                  "tests.json defaults")
        return manifest

    def _read_test_manifest(self, suite_dir: Path, defaults: dict) -> TestManifest:
        """Suite manifest: built-in defaults -> tests.json defaults -> suite test.json"""
        manifest = self._default_manifest(defaults)
        folder_name = suite_dir.name
        if folder_name.startswith("test_"):
            folder_name = folder_name[5:]
        manifest.name = folder_name.replace("_", " ").title()

        manifest_file = suite_dir / "test.json"
        if manifest_file.is_file():
            try:
                with open(manifest_file, "r", encoding="utf-8") as f:
                    data = json.load(f)
                if "name" in data:
                    manifest.name = data["name"]
                if "description" in data:
                    manifest.description = data["description"]
                if data.get("inherit_setup", True) is False:
                    manifest.setup = []
                self._apply_test_settings(manifest, data, str(manifest_file))
            except (json.JSONDecodeError, OSError) as e:
                self.print_warning(f"Failed to read {manifest_file}: {e}")

        return manifest

    def _test_preamble(self, manifest: TestManifest) -> List[str]:
        """psql lines loading the helper library and setting search_path"""
        lines = ["\\set QUIET on"]
        if manifest.helpers:
            lines += [
                "SELECT current_setting('server_version_num')::int >= 130000 AS debee_helpers_supported \\gset",
                "\\if :debee_helpers_supported",
                DEBEE_TEST_HELPERS_SQL.strip("\n"),
                "\\else",
                "\\echo 'debee: test helpers need PostgreSQL 13+, not loaded'",
                "\\endif",
            ]
        if manifest.search_path:
            lines.append(f"SET search_path = {manifest.search_path};")
        lines.append("\\set QUIET off")
        return lines

    @staticmethod
    def _psql_include(path: Path) -> str:
        return "\\i '" + path.as_posix().replace("'", "\\'") + "'"

    def _run_test_wrapper(self, lines: List[str]) -> Tuple[Optional[int], str]:
        """Write lines to a temp file, run it with psql, return (exit code, output); None = psql missing"""
        psql_cmd = self.env_vars.get("DBPSQLFILE", "psql")
        tmp_fd, tmp_path = tempfile.mkstemp(prefix="debee-test-", suffix=".sql")
        try:
            with os.fdopen(tmp_fd, "w", encoding="utf-8") as f:
                f.write("\n".join(lines) + "\n")
            try:
                proc = subprocess.run([psql_cmd, "-X", *self.psql_variables, "-f", tmp_path], stdout=subprocess.PIPE,
                                      stderr=subprocess.STDOUT, text=True, encoding="utf-8",
                                      errors="replace", env=os.environ)
            except FileNotFoundError:
                self.print_error(f"psql command not found: {psql_cmd}")
                return None, ""
            return proc.returncode, proc.stdout or ""
        finally:
            if os.path.exists(tmp_path):
                os.remove(tmp_path)

    @staticmethod
    def _count_test_lines(lines: List[str], result: TestResult) -> None:
        for line in lines:
            kind = classify_test_line(line)
            if kind == "PASS":
                result.pass_count += 1
            elif kind == "FAIL":
                result.fail_count += 1
            elif kind == "SKIP":
                result.skip_count += 1
            elif kind == "KNOWN":
                result.known_count += 1
            elif kind == "ERROR":
                result.error_count += 1

    @staticmethod
    def _print_test_lines(lines: List[str], verbose: bool) -> None:
        """Verbose: every line, coloured. Otherwise only FAIL / ERROR lines."""
        for line in lines:
            kind = classify_test_line(line)
            if kind in ("FAIL", "ERROR"):
                print(f"  {Colors.RED}{line}{Colors.NC}")
            elif not verbose:
                continue
            elif kind == "PASS":
                print(f"  {Colors.GREEN}{line}{Colors.NC}")
            elif kind in ("SKIP", "KNOWN"):
                print(f"  {Colors.YELLOW}{line}{Colors.NC}")
            else:
                print(f"  {line}")

    def _invoke_test_sql_file(self, file_path: Path, manifest: TestManifest, verbose: bool = False) -> TestResult:
        """Run one SQL test file in its own psql session (helpers + search_path first)"""
        result = TestResult(name=file_path.name)
        code, output = self._run_test_wrapper(self._test_preamble(manifest) + [self._psql_include(file_path)])
        if code is None:
            result.passed = False
            result.error = True
            return result

        lines = output.splitlines()
        self._count_test_lines(lines, result)
        result.error = code != 0
        result.passed = result.fail_count == 0 and result.error_count == 0 and not result.error
        if verbose or not result.passed:
            self._print_test_lines(lines, verbose)
        return result

    def _invoke_suite_transaction(self, manifest: TestManifest, setup_files: List[Path],
                                  main_files: List[Path], verbose: bool = False) -> TestResult:
        """Transaction isolation: shared setup + 000_* + test files in one BEGIN ... ROLLBACK.
        The setup phase stops at the first error; with continue_on_failure the test phase runs every
        statement in its own savepoint (ON_ERROR_ROLLBACK), so one failure does not hide the rest."""
        result = TestResult(name=manifest.name, is_suite=True)

        lines = ["\\set ON_ERROR_STOP on", "BEGIN;"] + self._test_preamble(manifest)
        for f in setup_files:
            lines.append(f"\\echo '>>>DEBEE_FILE: {f.name}<<<'")
            lines.append(self._psql_include(f))
        lines.append("\\echo '>>>DEBEE_PHASE: tests<<<'")
        if manifest.continue_on_failure:
            lines += ["\\set ON_ERROR_STOP off", "\\set ON_ERROR_ROLLBACK on"]
        for f in main_files:
            lines.append(f"\\echo '>>>DEBEE_FILE: {f.name}<<<'")
            lines.append(self._psql_include(f))
        lines.append("ROLLBACK;")

        code, output = self._run_test_wrapper(lines)
        if code is None:
            result.passed = False
            result.error = True
            return result

        # Split the output into sections by file marker
        current = "(preamble)"
        sections: Dict[str, List[str]] = {current: []}
        tests_started = False
        for line in output.splitlines():
            if line == ">>>DEBEE_PHASE: tests<<<":
                tests_started = True
                continue
            marker = re.match(r'^>>>DEBEE_FILE: (.+)<<<$', line)
            if marker:
                current = marker.group(1)
                sections.setdefault(current, [])
            else:
                sections[current].append(line)

        result.error = code != 0
        result.setup_failed = result.error and not tests_started
        for section_name, section_lines in sections.items():
            section = TestResult()
            self._count_test_lines(section_lines, section)
            result.pass_count += section.pass_count
            result.fail_count += section.fail_count
            result.skip_count += section.skip_count
            result.known_count += section.known_count
            result.error_count += section.error_count
            if verbose or section.fail_count or section.error_count:
                if section_name != "(preamble)" and (verbose or section_lines):
                    print()
                    self.print_info(f"  -- {section_name} --")
                self._print_test_lines(section_lines, verbose)

        if result.setup_failed:
            print()
            print(f"  {Colors.RED}SETUP FAILED - tests not run{Colors.NC}")
        result.passed = result.fail_count == 0 and result.error_count == 0 and not result.error
        return result

    def _run_suite_files(self, files: List[Path], manifest: TestManifest, result: TestResult,
                         verbose: bool, count: bool = True, stop_on_failure: bool = True) -> bool:
        """Run files one by one (isolation none / database). Returns True if one failed."""
        failed = False
        for f in files:
            if verbose:
                print()
                self.print_info(f"  -- {f.name} --")
            file_result = self._invoke_test_sql_file(f, manifest, verbose=verbose)
            if count:
                result.pass_count += file_result.pass_count
                result.fail_count += file_result.fail_count
                result.skip_count += file_result.skip_count
                result.known_count += file_result.known_count
                result.error_count += file_result.error_count
            if not file_result.passed:
                if not verbose:
                    print()
                    self.print_info(f"  -- {f.name} --")
                failed = True
                if stop_on_failure:
                    break
        return failed

    def _run_cleanup_files(self, files: List[Path], manifest: TestManifest, verbose: bool) -> None:
        for f in files:
            if verbose:
                print()
                self.print_info(f"  -- {f.name} (cleanup) --")
            cleanup_result = self._invoke_test_sql_file(f, manifest, verbose=verbose)
            if not cleanup_result.passed:
                if not verbose:
                    print()
                    self.print_info(f"  -- {f.name} (cleanup) --")
                self.print_warning(f"Cleanup file {f.name} had issues (non-fatal)")

    def _invoke_suite_test(self, suite_dir: Path, defaults: dict,
                           file_patterns: Optional[List[str]] = None) -> TestResult:
        """Run a folder-based test suite (file_patterns: run only matching 001-899 files, from suite/file filters)"""
        verbose = getattr(self, 'test_verbose', False)
        manifest = self._read_test_manifest(suite_dir, defaults)
        tests_dir = self._tests_dir()

        if verbose:
            print()
            self.print_info(f"=== Suite: {manifest.name} ===")
            if manifest.description:
                self.print_info(manifest.description)

        # Shared setup files (tests.json defaults + test.json), relative to the tests folder
        shared_setup = []
        for setup_path in manifest.setup:
            resolved = tests_dir / setup_path
            if resolved.is_file():
                shared_setup.append(resolved)
            else:
                self.print_warning(f"Shared setup file not found: {setup_path}")

        # Suite files NNN_*.sql: 000 = setup, 001-899 = tests, 900-999 = cleanup
        setup_files, main_files, cleanup_files = [], [], []
        for f in sorted(suite_dir.iterdir()):
            if not f.is_file():
                continue
            match = SUITE_FILE_PATTERN.match(f.name)
            if match:
                prefix = int(match.group(1))
                if prefix >= 900:
                    cleanup_files.append(f)
                elif prefix == 0:
                    setup_files.append(f)
                else:
                    main_files.append(f)
            elif f.name != "test.json":
                self.print_warning(f"Skipping non-matching file in suite: {f.name}")

        # suite/file filter: setup (000) and cleanup (900+) still run, tests only when they match
        if file_patterns:
            main_files = [f for f in main_files if any(self._test_name_matches(f.name, p) for p in file_patterns)]
            self.print_info(f"  {suite_dir.name}: running only {', '.join(f.name for f in main_files)}")

        if manifest.isolation == "transaction":
            result = self._invoke_suite_transaction(manifest, shared_setup + setup_files, main_files, verbose)
            main_failed = not result.passed
        else:
            result = TestResult(name=manifest.name, is_suite=True)
            if manifest.isolation == "database":
                self.print_info("  [database isolation] Recreating database...")
                self.recreate_database()
                if self.env_vars.get("DBBACKUPFILE"):
                    self.print_info("  [database isolation] Restoring database...")
                    self.restore_database()
                dest_db = self.env_vars.get("DBDESTDB")
                if dest_db:
                    self.set_current_database(dest_db)
            # Shared setup runs file by file and is not counted; 000_* files count like tests
            self._run_suite_files(shared_setup, manifest, result, verbose, count=False, stop_on_failure=False)
            main_failed = self._run_suite_files(setup_files + main_files, manifest, result, verbose,
                                                stop_on_failure=not manifest.continue_on_failure)
            result.passed = not main_failed and result.fail_count == 0 and result.error_count == 0

        # Cleanup always runs individually, after the rollback in transaction mode
        if cleanup_files and (manifest.always_cleanup or not main_failed):
            self._run_cleanup_files(cleanup_files, manifest, verbose)

        result.name = manifest.name
        result.is_suite = True
        if result.passed:
            if verbose:
                print()
                self.print_success(f"Suite {manifest.name}: PASSED")
        else:
            print()
            self.print_error(f"Suite {manifest.name}: FAILED")
        return result

    def _invoke_flat_test(self, test_file: Path, manifest: TestManifest) -> TestResult:
        """Run a flat test_*.sql file"""
        verbose = getattr(self, 'test_verbose', False)
        if verbose:
            print()
            self.print_info(f"--- {test_file.name} ---")
        result = self._invoke_test_sql_file(test_file, manifest, verbose=verbose)
        if not verbose and not result.passed:
            print()
            print(f"--- {test_file.name} --- {Colors.RED}FAILED{Colors.NC}")
        result.is_suite = False
        return result

    def run_tests(self, test_filter: str = "all") -> bool:
        """Run SQL test files and test suites from the tests folder (DBTESTSDIR, default tests)"""
        tests_dir = self._tests_dir()

        if not tests_dir.is_dir():
            self.print_warning(f"Tests directory not found: {tests_dir}")
            return False

        dest_db = self.env_vars.get("DBDESTDB")
        if not dest_db:
            self.print_error("DBDESTDB not defined in environment")
            return False

        self.set_current_database(dest_db)

        # Discover test items: flat test_*.sql files + test_*/ directories
        test_items = []
        for item in sorted(tests_dir.iterdir()):
            if item.is_file() and item.name.startswith("test_") and item.name.endswith(".sql"):
                test_items.append(("file", item))
            elif item.is_dir() and item.name.startswith("test_"):
                test_items.append(("suite", item))

        # Global ordering and defaults from tests.json
        order_list, defaults, groups = self._read_tests_config(tests_dir)
        if order_list:
            ordered = []
            remaining = list(test_items)
            for name in order_list:
                for item in remaining:
                    if item[1].name == name:
                        ordered.append(item)
                        remaining.remove(item)
                        break
            test_items = ordered + remaining

        # Apply filter (terms, globs, @groups, suite/file, !exclusions)
        if not test_items:
            self.print_warning(f"No test items found in {tests_dir}")
            return False
        selection = self._select_test_items(test_items, test_filter, groups)
        if selection is None:
            return False
        test_items, file_patterns = selection

        file_count = sum(1 for t, _ in test_items if t == "file")
        suite_count = sum(1 for t, _ in test_items if t == "suite")
        verbose = getattr(self, 'test_verbose', False)
        if verbose:
            self.print_info(f"Running {len(test_items)} test item(s) ({file_count} file(s), {suite_count} suite(s))...")

        flat_manifest = self._default_manifest(defaults)
        results: List[TestResult] = []
        for item_type, item_path in test_items:
            if item_type == "file":
                results.append(self._invoke_flat_test(item_path, flat_manifest))
            else:
                results.append(self._invoke_suite_test(item_path, defaults, file_patterns.get(item_path.name)))

        # Summary
        total_pass = sum(r.pass_count for r in results)
        total_fail = sum(r.fail_count for r in results)
        total_skip = sum(r.skip_count for r in results)
        total_known = sum(r.known_count for r in results)
        # psql errors that are not FAIL assertions, plus runs that died without any counted line
        total_errors = sum(r.error_count for r in results) + \
            sum(1 for r in results if r.error and r.error_count == 0 and r.fail_count == 0)

        suite_passed = sum(1 for r in results if r.is_suite and r.passed)
        suite_failed = sum(1 for r in results if r.is_suite and not r.passed)
        file_passed = sum(1 for r in results if not r.is_suite and r.passed)
        file_failed = sum(1 for r in results if not r.is_suite and not r.passed)

        print()
        self.print_info("=== Test Summary ===")
        self.print_success(f"PASSED: {total_pass}")
        if total_fail > 0 or total_errors > 0:
            self.print_error(f"FAILED: {total_fail}")
        else:
            self.print_info(f"FAILED: {total_fail}")
        if total_skip > 0 and not self.silent:
            print(f"{Colors.YELLOW}SKIPPED: {total_skip}{Colors.NC}")
        if total_known > 0 and not self.silent:
            print(f"{Colors.YELLOW}KNOWN ISSUES: {total_known}{Colors.NC}")
        if total_errors > 0:
            self.print_error(f"ERRORS: {total_errors}")
        self.print_info(f"Total:  {total_pass + total_fail}")
        if suite_count > 0:
            self.print_info(f"Suites: {suite_passed} passed, {suite_failed} failed")
        if file_count > 0:
            self.print_info(f"Files:  {file_passed} passed, {file_failed} failed")

        return all(r.passed for r in results)

    def confirm_production(self, operations: List[Operation]) -> bool:
        """If DBPRODENVIRONMENT is true, require typed 'yes' confirmation.
        Returns True if execution should proceed, False if user aborted.
        Bypassed by self.assume_yes. Output always visible regardless of silent."""
        prod_flag = self.env_vars.get("DBPRODENVIRONMENT", "").strip().lower()
        if prod_flag not in ("true", "1"):
            return True
        if all(operation == Operation.CHECK_PROJECT or (operation == Operation.INVESTIGATE and not self.allow_writes)
               for operation in operations):
            return True  # read-only
        if self.assume_yes:
            return True

        ops_csv = ",".join(op.value for op in operations)
        op_values = {op.value for op in operations}

        sys.stdout.flush()
        sep = "=" * 50
        print(f"\n{Colors.RED}{sep}{Colors.NC}", file=sys.stderr)
        print(f"{Colors.RED}  PRODUCTION ENVIRONMENT - CONFIRMATION REQUIRED{Colors.NC}", file=sys.stderr)
        print(f"{Colors.RED}{sep}{Colors.NC}\n", file=sys.stderr)
        if self.environment:
            print(f"  Environment:  {self.environment}", file=sys.stderr)
        print(f"  Host:         {self.env_vars.get('PGHOST', 'localhost')}:{self.env_vars.get('PGPORT', '5432')}", file=sys.stderr)
        print(f"  User:         {self.env_vars.get('PGUSER', '<unset>')}", file=sys.stderr)
        print(f"  Target DB:    {self.env_vars.get('DBDESTDB', '<unset>')}", file=sys.stderr)
        print(f"  Operations:   {ops_csv}", file=sys.stderr)
        if "execSql" in op_values:
            if self.sql_file:
                print(f"  SQL file:     {self.sql_file}", file=sys.stderr)
            elif self.sql_command:
                print(f"  SQL command:  {self.sql_command}", file=sys.stderr)
            else:
                print(f"  SQL:          (interactive psql session)", file=sys.stderr)
        if "updateDatabase" in op_values:
            start, end = self.update_start_number, self.update_end_number
            if start == -1 and end == -1:
                range_text = "all"
            elif end == -1:
                range_text = f"{start} onwards"
            elif start == -1:
                range_text = f"up to {end}"
            else:
                range_text = f"{start} -> {end}"
            print(f"  Migration range: {range_text}", file=sys.stderr)
        print("", file=sys.stderr)

        try:
            response = input('  Type "yes" to proceed (anything else aborts): ')
        except EOFError:
            response = ""
        print("", file=sys.stderr)

        if response.strip().lower() != "yes":
            self.print_error("Production run aborted by user.")
            return False
        return True

    def execute_operation(self, operation: Operation) -> bool:
        """Execute a single operation"""
        self.print_info(f"Processing: {operation.value}")

        if operation == Operation.RECREATE_DATABASE:
            self.print_info("Performing recreate operation...")
            return self.recreate_database()

        elif operation == Operation.RESTORE_DATABASE:
            self.print_info("Performing restore operation...")
            return self.restore_database()

        elif operation == Operation.UPDATE_DATABASE:
            self.print_info("Performing update operation...")
            return self.update_database()

        elif operation == Operation.PRE_UPDATE_SCRIPTS:
            self.print_info("Performing pre-update operation...")
            return self.run_pre_update_scripts()

        elif operation == Operation.POST_UPDATE_SCRIPTS:
            self.print_info("Performing post-update operation...")
            return self.run_post_update_scripts()

        elif operation == Operation.PREPARE_VERSION_TABLE:
            self.print_info("Performing prepare version table operation...")
            return self.prepare_version_table()

        elif operation == Operation.EXEC_SQL:
            self.print_info("Performing exec SQL operation...")
            return self.exec_sql(self.sql_file, self.sql_command)

        elif operation == Operation.RUN_TESTS:
            self.print_info("Performing run tests operation...")
            return self.run_tests(self.test_filter)

        elif operation == Operation.UPDATE_DEBEE:
            self.print_info("Performing update debee operation...")
            return self.update_debee()

        elif operation == Operation.CHECK_PROJECT:
            self.print_info("Performing check project operation...")
            return self.check_project()

        elif operation == Operation.INVESTIGATE:
            self.print_info("Performing investigate operation...")
            return self.investigate()

        elif operation == Operation.FULL_SERVICE:
            self.print_info("Performing full service operation...")
            operations = [
                self.recreate_database(),
                self.restore_database(),
                self.run_pre_update_scripts(),
                self.update_database(),
                self.run_post_update_scripts()
            ]
            return all(operations)

        else:
            self.print_error(f"Invalid operation: {operation.value}")
            return False

    def run(self, operations: Optional[List[Operation]],
            start_number: int = -1,
            end_number: int = -1,
            sql_file: Optional[str] = None,
            sql_command: Optional[str] = None,
            test_filter: str = "all",
            test_verbose: bool = False,
            to_version: Optional[str] = None,
            force: bool = False,
            show_env: Optional[str] = None,
            online: bool = False,
            investigations: Optional[List[str]] = None,
            investigation_params: Optional[List[str]] = None,
            allow_writes: bool = False) -> bool:
        """Run orchestration with specified operations (None: DBOPERATIONS from the env file, else fullService)"""
        self.to_version = to_version
        self.force = force
        self.show_env = show_env  # "print" / "export": show the loaded settings and stop
        self.online = online
        self.investigations = investigations or []
        self.investigation_params = investigation_params or []
        self.allow_writes = allow_writes
        self.update_start_number = start_number
        self.update_end_number = end_number
        self.sql_file = sql_file
        self.sql_command = sql_command
        self.test_filter = test_filter
        self.test_verbose = test_verbose

        # Load environment files (with their DEBEEBASEENV chain)
        if not self.load_environment():
            return False
        if self.show_env is not None:
            self.print_env(export=self.show_env == "export")
            return True

        # Operations: -o wins, then DBOPERATIONS, then fullService
        if operations is None:
            configured = self.env_vars.get("DBOPERATIONS", "").strip()
            try:
                operations = parse_operations(configured or "fullService")
            except ValueError as e:
                self.print_error(f"DBOPERATIONS: {e}")
                return False
            if configured:
                self.print_info(f"Operations from DBOPERATIONS: {configured}")
        if Operation.UPDATE_DEBEE in operations and len(operations) > 1:
            self.print_error("updateDebee runs on its own, without other operations")
            return False
        if Operation.UPDATE_DEBEE not in operations:
            for flag, value in (("--to-version", to_version), ("--force", force)):
                if value:
                    self.print_warning(f"{flag} only applies to updateDebee, ignored")
        if online and Operation.CHECK_PROJECT not in operations:
            self.print_warning("--online only applies to checkProject, ignored")
        if Operation.INVESTIGATE not in operations:
            for flag, value in (("--investigation", self.investigations), ("--param", self.investigation_params),
                                ("--allow-writes", allow_writes)):
                if value:
                    self.print_warning(f"{flag} only applies to investigate, ignored")

        # Resolve migration range: CLI args win; otherwise fall back to env vars loaded above.
        if self.update_start_number == -1 and self.env_vars.get("DBUPDATESTARTNUMBER"):
            try:
                self.update_start_number = int(self.env_vars["DBUPDATESTARTNUMBER"])
            except ValueError:
                pass
        if self.update_end_number == -1 and self.env_vars.get("DBUPDATEENDNUMBER"):
            try:
                self.update_end_number = int(self.env_vars["DBUPDATEENDNUMBER"])
            except ValueError:
                pass

        # Set default tool paths if not defined
        if "DBPSQLFILE" not in self.env_vars:
            self.set_env_var("DBPSQLFILE", "psql")
        if "DBPGRESTOREFILE" not in self.env_vars:
            self.set_env_var("DBPGRESTOREFILE", "pg_restore")
        self.prepare_psql_variables()

        if Operation.UPDATE_DEBEE not in operations:
            if not self.silent:
                self.check_for_update()

            # Production confirmation (updateDebee asks on its own)
            if not self.confirm_production(operations):
                return False

        # Execute operations
        for operation in operations:
            if not self.execute_operation(operation):
                if not self.aborted:
                    self.print_error(f"Operation failed: {operation.value}")
                return False

        self.print_success("All operations completed successfully!")
        return True


def parse_operations(operations_str: str) -> List[Operation]:
    """Parse comma-separated operations string"""
    operations = []
    operation_map = {op.value: op for op in Operation}

    for op_str in operations_str.split(','):
        op_str = op_str.strip()
        if op_str in operation_map:
            operations.append(operation_map[op_str])
        else:
            raise ValueError(f"Invalid operation: {op_str}")

    return operations


LLM_REFERENCE_BODY = r"""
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
"""


def format_llm_output() -> str:
    """Return a single self-contained reference document for LLM/AI assistants."""
    header = f"debee v{__version__} - PostgreSQL Migration Orchestrator"
    return header + "\n" + LLM_REFERENCE_BODY


def main():
    """Main entry point"""
    # Redirected output on Windows is cp1252: a character it lacks (Czech in a test failure) must not end the run
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(errors="replace")
        except (AttributeError, ValueError):
            pass
    parser = argparse.ArgumentParser(
        description='PostgreSQL Migration Orchestrator - Python Version',
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""
Examples:
    %(prog)s -e prod -o fullService
    %(prog)s -e dev -o restoreDatabase,updateDatabase
    %(prog)s -o updateDatabase -s 10 -n 20
    %(prog)s -o execSql --sql "SELECT 1;"
    %(prog)s -o execSql --sql-file script.sql
    %(prog)s -o runTests
    %(prog)s -o runTests --test-filter connection
    %(prog)s -o updateDebee
    %(prog)s -e prod -o investigate --investigation investigations/slow.sql --param user_id=5

Environment files:
    debee.ENV.env              Environment-specific configuration
    .debee.ENV.env             Local overrides (git-ignored)
    debee.env                  Default configuration (when no environment specified)
    .debee.env                 Local default overrides
        """
    )

    parser.add_argument('-e', '--environment',
                        help='Environment name for configuration')
    parser.add_argument('-o', '--operations',
                        help='Comma-separated operations to perform '
                             '(recreateDatabase, restoreDatabase, updateDatabase, '
                             'preUpdateScripts, postUpdateScripts, prepareVersionTable, '
                             'execSql, runTests, fullService, updateDebee, checkProject, investigate); '
                             'default: DBOPERATIONS from the env file, else fullService')
    parser.add_argument('-s', '--start-number',
                        type=int,
                        default=-1,
                        help='Starting migration file number (default: -1 for all)')
    parser.add_argument('-n', '--end-number',
                        type=int,
                        default=-1,
                        help='Ending migration file number (default: -1 for all)')
    parser.add_argument('--sql-file',
                        help='SQL file to execute (for execSql operation)')
    parser.add_argument('--sql',
                        help='SQL command to execute inline (for execSql operation)')
    parser.add_argument('--test-filter',
                        default='all',
                        help="Test filter for runTests: comma-separated name substrings, globs, exact names, @group, suite/file, !exclude (default: all)")
    parser.add_argument('--test-verbose',
                        action='store_true',
                        help='Show all test output including PASS lines (default: silent, only failures shown)')
    parser.add_argument('--to-version',
                        help='Release to install with updateDebee (default: the latest)')
    parser.add_argument('--force',
                        action='store_true',
                        help='updateDebee: overwrite files changed locally (copies go to .debee/backup/)')
    parser.add_argument('--online',
                        action='store_true',
                        help='checkProject: also connect read-only to the selected environment')
    parser.add_argument('--investigation',
                        action='append', default=[],
                        help='investigate: investigation file(s), ; separated (default: DBINVESTIGATIONS)')
    parser.add_argument('--param',
                        action='append', default=[], metavar='NAME=VALUE',
                        help='investigate: override a -- debee:param of the investigation (repeatable)')
    parser.add_argument('--allow-writes',
                        action='store_true',
                        help='investigate: also run the steps marked writes (committed)')
    parser.add_argument('--print-env',
                        action='store_true',
                        help='Print the settings the env files give (with the file each came from, '
                             'passwords masked) and exit')
    parser.add_argument('--export-env',
                        action='store_true',
                        help='Print the settings as KEY=value lines (env file format, passwords included) '
                             'for other scripts, and exit')
    parser.add_argument('--no-color',
                        action='store_true',
                        help='Disable colored output')
    parser.add_argument('-q', '--silent',
                        action='store_true',
                        help='Suppress orchestration messages (env loading, operation banners, '
                             'final success). Warnings, errors, and psql output remain visible.')
    parser.add_argument('-y', '--yes',
                        action='store_true',
                        help='Skip production confirmation prompt (required for automation when '
                             'DBPRODENVIRONMENT=true is set in the env file).')
    parser.add_argument('-V', '--version',
                        action='version',
                        version=f'debee.py {__version__}')
    parser.add_argument('--llm',
                        action='store_true',
                        help='Print a full CLI reference document for LLM/AI assistants and exit')

    args = parser.parse_args()

    # Print LLM reference and exit
    if args.llm:
        print(format_llm_output())
        return 0

    # Disable colors if requested
    if args.no_color:
        Colors.disable()
        os.environ["NO_COLOR"] = "1"  # the updater paints its own output

    # Parse operations (none given: resolved from DBOPERATIONS once the env file is loaded)
    try:
        operations = parse_operations(args.operations) if args.operations is not None else None
    except ValueError as e:
        print(f"Error: {e}", file=sys.stderr)
        print("Valid operations: recreateDatabase, restoreDatabase, updateDatabase, "
              "preUpdateScripts, postUpdateScripts, prepareVersionTable, execSql, runTests, fullService, "
              "updateDebee, checkProject, investigate")
        return 1

    # Create orchestrator and run
    show_env = "export" if args.export_env else "print" if args.print_env else None
    orchestrator = DebeeOrchestrator(environment=args.environment, silent=args.silent or show_env is not None,
                                     assume_yes=args.yes)

    if orchestrator.run(operations, args.start_number, args.end_number,
                        sql_file=args.sql_file, sql_command=args.sql,
                        test_filter=args.test_filter,
                        test_verbose=args.test_verbose,
                        to_version=args.to_version, force=args.force, show_env=show_env,
                        online=args.online,
                        investigations=[item.strip() for value in args.investigation for item in value.split(";")
                                        if item.strip()],
                        investigation_params=args.param, allow_writes=args.allow_writes):
        return 0
    else:
        return 1


if __name__ == '__main__':
    sys.exit(main())